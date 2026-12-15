import Foundation

/// Rules shared by profile selection and signing. A wildcard is a permission,
/// never a concrete CFBundleIdentifier or application-identifier.
enum SigningProfileRules {
    struct InvalidProfile: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Use the signed entitlement, never the profile's wildcard or the embedded guest's ID.
    static func canOpenIPAInPlace(bundleID: String?, applicationID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty, !bundleID.contains("*"),
              let applicationID, !applicationID.contains("*"),
              let dot = applicationID.firstIndex(of: "."), dot != applicationID.startIndex else {
            return false
        }
        return applicationID[applicationID.index(after: dot)...] == bundleID
    }

    static func matches(_ pattern: String, _ identifier: String) -> Bool {
        guard !identifier.isEmpty, !identifier.contains("*") else { return false }
        if !pattern.contains("*") { return pattern == identifier }
        guard pattern.last == "*", pattern.filter({ $0 == "*" }).count == 1 else { return false }
        let prefix = String(pattern.dropLast())
        return identifier.hasPrefix(prefix) && identifier.count > prefix.count
    }

    /// Candidates have already been filtered by certificate and expiration.
    static func automaticProfileID(for bundleID: String, candidates: [String]) throws -> String {
        if candidates.contains(bundleID) { return bundleID }
        if let pattern = candidates.filter({ matches($0, bundleID) }).max(by: { $0.count < $1.count }) {
            return pattern
        }
        let fixed = Set(candidates.filter { !$0.contains("*") && !$0.isEmpty })
        guard let id = fixed.first else {
            throw InvalidProfile(reason: "Import a valid provisioning profile for the selected P12 and Bundle ID.")
        }
        guard fixed.count == 1 else {
            throw InvalidProfile(reason: "Multiple fixed IDs are available for this P12. Enable Customize Provisioning Profile to select one.")
        }
        return try matchedID(profileID: id, requestedID: bundleID)
    }

    static func bundleIdentifier(profileID: String, requestedID: String) throws -> String {
        guard matches(profileID, requestedID) else {
            throw InvalidProfile(reason: "Profile '\(profileID)' does not allow bundle ID '\(requestedID)'. Select a matching profile or customize the app's bundle ID.")
        }
        return requestedID
    }

    /// A wildcard is a constraint, not a source of a unique replacement ID.
    static func matchedID(profileID: String, requestedID: String) throws -> String {
        let candidate = profileID.contains("*") ? requestedID : profileID
        guard !candidate.isEmpty, candidate.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
        }), !candidate.hasPrefix("."), !candidate.hasSuffix("."), !candidate.contains("..") else {
            throw InvalidProfile(reason: "Invalid Bundle ID '\(candidate)'.")
        }
        return try bundleIdentifier(profileID: profileID, requestedID: candidate)
    }

    static func validateDevice(profileData: Data, deviceID: String?) throws {
        guard let start = profileData.range(of: Data("<?xml".utf8)),
              let end = profileData.range(of: Data("</plist>".utf8), in: start.lowerBound..<profileData.endIndex),
              let plist = try PropertyListSerialization.propertyList(
                from: profileData[start.lowerBound..<end.upperBound], options: [], format: nil
              ) as? [String: Any] else {
            throw InvalidProfile(reason: "Cannot read device permissions from the profile.")
        }
        if plist["ProvisionsAllDevices"] as? Bool == true { return }
        guard let devices = plist["ProvisionedDevices"] as? [String], !devices.isEmpty else {
            throw InvalidProfile(reason: "This profile does not allow direct device installation. Import a development, Ad Hoc, or enterprise profile.")
        }
        guard let deviceID, devices.contains(where: { $0.caseInsensitiveCompare(deviceID) == .orderedSame }) else {
            throw InvalidProfile(reason: "This device is not included in the imported provisioning profile.")
        }
    }

    static func entitlements(profile: [String: any Sendable],
                             application: [String: any Sendable],
                             bundleID: String) throws -> [String: any Sendable] {
        guard let permittedAppID = profile["application-identifier"] as? String,
              let separator = permittedAppID.firstIndex(of: ".") else {
            throw InvalidProfile(reason: "The profile has no valid application-identifier.")
        }
        // App ID prefixes can differ from TeamIdentifier for older accounts.
        let prefix = String(permittedAppID[..<separator])
        let appID = prefix + "." + bundleID
        guard matches(permittedAppID, appID) else {
            throw InvalidProfile(reason: "The profile does not authorize '\(appID)'.")
        }

        var result: [String: any Sendable] = [:]
        for (key, allowed) in profile {
            if key == "application-identifier" {
                result[key] = appID
            } else if key == "com.apple.developer.team-identifier" || key == "get-task-allow" {
                result[key] = allowed
            } else if key == "keychain-access-groups" {
                guard let permitted = allowed as? [String] else { continue }
                let requested = application[key] as? [String] ?? [appID]
                let groups = try requested.map { group -> String in
                    guard let dot = group.firstIndex(of: ".") else {
                        throw InvalidProfile(reason: "Invalid keychain access group '\(group)'.")
                    }
                    let remapped = prefix + String(group[dot...])
                    guard permitted.contains(where: { matches($0, remapped) }) else {
                        throw InvalidProfile(reason: "The profile does not allow keychain access group '\(remapped)'.")
                    }
                    return remapped
                }
                result[key] = groups
            } else if let requested = application[key] {
                // Keep only capabilities authorized by the selected profile.
                // Arrays must be subsets; scalar/dictionary values must match.
                if let values = requested as? [String], let permitted = allowed as? [String] {
                    guard values.allSatisfy({ value in permitted.contains { matches($0, value) } }) else {
                        throw InvalidProfile(reason: "The profile does not allow the requested '\(key)' entitlement.")
                    }
                    result[key] = values
                } else if let value = requested as? String, let pattern = allowed as? String, matches(pattern, value) {
                    result[key] = value
                } else {
                    guard NSDictionary(dictionary: ["value": requested]).isEqual(to: ["value": allowed]) else {
                        throw InvalidProfile(reason: "The profile does not allow the requested '\(key)' entitlement.")
                    }
                    result[key] = requested
                }
            }
        }
        return result
    }

    /// Entitlements for installers that keep the app's own Bundle ID and embed the profile's
    /// application identifier verbatim, the way Feather and similar signing tools do. iOS verifies
    /// the binary's entitlements against the embedded profile, not the Info.plist bundle ID.
    ///
    /// Wildcard values are made concrete so the signed binary never carries a literal `*`.
    static func profileEntitlements(_ profile: [String: any Sendable], bundleID: String) -> [String: any Sendable] {
        var result = profile

        if let appID = result["application-identifier"] as? String, appID.hasSuffix(".*"),
           let dot = appID.firstIndex(of: ".") {
            let concrete = String(appID[...dot]) + bundleID
            result["application-identifier"] = matches(appID, concrete) ? concrete : String(appID.dropLast()) + bundleID
        }

        if let groups = result["keychain-access-groups"] as? [String] {
            result["keychain-access-groups"] = groups.map { group -> String in
                guard group.hasSuffix(".*") else { return group }
                return String(group.dropLast(2)) + "." + bundleID
            }
        }

        return result
    }
}
