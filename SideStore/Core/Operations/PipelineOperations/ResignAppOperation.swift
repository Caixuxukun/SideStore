//
//  ResignAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/7/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import SideSign

final class ResignAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[ResignAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[ResignAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        guard
            let appBundle = self.context.targetAppBundle,
            let profiles = self.context.provisioningProfiles,
            let certificate = self.context.targetSigningCertificate
        else {
            throw OperationError.invalidParameters("ResignAppOperation.main: " +
                                                   "self.context.targetAppBundle or " +
                                                   "self.context.provisioningProfiles or " +
                                                   "self.context.targetSigningCertificate is nil")
        }
        
        debugLog("[ResignAppOperation] Resigning app \(self.context.bundleIdentifier)...")
        
        self.setProgress(5)
        
        let effectiveBundleId = self.context.targetBundleIdentifier
        let appBundleURL = try await self.prepareAppBundle(for: appBundle, profiles: profiles, appexBundleIds: context.appexBundleIds ?? [:])
        
        self.setProgress(40)
        
        let resignedAppURL: URL
        if context.overrideProvisioningProfile != nil {
            try ImportedProfileSigner.sign(at: appBundleURL, certificate: certificate, profiles: profiles)
            resignedAppURL = appBundleURL
        } else if !context.customEntitlementsByBundleID.isEmpty, !context.useMainProfile,
                  let resignedApp = ALTApplication(fileURL: appBundleURL) {
            // SideSign keeps a profile entitlement only when the original binary declares it, which
            // drops user-requested capabilities such as Increased Memory Limit when the app never
            // had them. Sign with the profile entitlements instead (the profile was already
            // filtered against what the team can grant). Needs proper testing.
            let mappedProfiles = self.profilesByFinalBundleID(profiles,
                                                              appBundle: resignedApp,
                                                              mainBundleID: effectiveBundleId)
            self.debugLog("[ResignAppOperation] Signing with profile entitlements (customizations enabled): \(mappedProfiles.keys.sorted())")
            try ImportedProfileSigner.sign(at: appBundleURL, certificate: certificate, profiles: mappedProfiles)
            resignedAppURL = appBundleURL
        } else {
            let team = try await AuthManager.shared.getAuthenticatedTeam()
            resignedAppURL = try await self.resignAppBundle(at: appBundleURL, team: team, certificate: certificate, profiles: Array(profiles.values))
        }
        guard let resignedAppBundle = ALTApplication(fileURL: resignedAppURL) else {
            throw OperationError.invalidApp(reason: "Could not load resigned app bundle at '\(resignedAppURL.lastPathComponent)'")
        }
        
        self.debugLog("[ResignAppOperation] Resigned app \(self.context.bundleIdentifier) to \(resignedAppBundle.bundleIdentifier).")
        self.verboseLog("[ResignAppOperation] Signed entitlements: \(resignedAppBundle.entitlements.keys.sorted())")
        self.setProgress(100)
        
        return resignedAppBundle
    }

    /// Re-keys the fetched profiles by the bundle ID each bundle ends up with after renaming, so
    /// `ImportedProfileSigner` can look them up by the final IDs.
    private func profilesByFinalBundleID(_ profiles: [String: ALTProvisioningProfile],
                                         appBundle: ALTApplication,
                                         mainBundleID: String) -> [String: ALTProvisioningProfile] {
        let allProfiles = Array(profiles.values)
        guard let mainProfile = profiles[mainBundleID] ?? allProfiles.first else {
            return profiles
        }

        var mapped: [String: ALTProvisioningProfile] = [mainProfile.bundleIdentifier: mainProfile]
        for appExtension in appBundle.appExtensions {
            let extensionBundleID = appExtension.bundleIdentifier
            let matchedProfile = allProfiles.first { $0.bundleIdentifier == extensionBundleID }
                ?? allProfiles.first { extensionBundleID.hasSuffix($0.bundleIdentifier) || $0.bundleIdentifier.hasSuffix(extensionBundleID) }
                ?? mainProfile
            mapped[extensionBundleID] = matchedProfile
        }
        return mapped
    }

    
    private func prepareAppBundle(for targetAppBundle: ALTApplication, profiles: [String: ALTProvisioningProfile], appexBundleIds: [String: String]) async throws -> URL {

        let bundleIdentifier = context.targetBundleIdentifier
        let finalBundleIdentifier: String
        if let profile = context.useMainProfile ? profiles.values.first : profiles[bundleIdentifier] {
            // An imported profile keeps the app's own Bundle ID and embeds the profile's
            // application identifier, so no renaming is needed.
            finalBundleIdentifier = context.overrideProvisioningProfile != nil
                ? bundleIdentifier
                : profile.bundleIdentifier
        } else {
            finalBundleIdentifier = bundleIdentifier
        }
        
        // Use customized bundle ID if applicable
        let openURL = InstalledApp.openAppURL(targetBundleIdentifier: finalBundleIdentifier)
        let fileURL = targetAppBundle.fileURL

        let appBundleURL = self.context.temporaryDirectory.appendingPathComponent("App.app")
        if fileURL.path != appBundleURL.path {
            if FileManager.default.fileExists(atPath: appBundleURL.path) {
                try FileManager.default.removeItem(at: appBundleURL)
            }
            try FileManager.default.copyItem(at: fileURL, to: appBundleURL)
        }
        
        guard let appBundle = ALTApplication(fileURL: appBundleURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load bundle at '\(appBundleURL.lastPathComponent)'")
        }
        let infoDictionary = appBundle.infoPlist
        
        // replace scheme targets to match the bundle suffix so multiple instances can be correctly routed for helper apps like SideBackup
        var allURLSchemes = infoDictionary[Bundle.Info.urlTypes] as? [[String: Any]] ?? []
        allURLSchemes.removeAll { urlType in
            guard let schemes = urlType["CFBundleURLSchemes"] as? [String] else { return false }
            return schemes.contains { $0.hasPrefix("sidestore-") }
        }
        
        let altstoreURLScheme = ["CFBundleTypeRole": "Editor",
                                 "CFBundleURLName": finalBundleIdentifier,
                                 "CFBundleURLSchemes": [openURL.scheme!]] as [String : Any]
        allURLSchemes.append(altstoreURLScheme)
        
        var additionalValues: [String: Any] = [Bundle.Info.urlTypes: allURLSchemes]

        if targetAppBundle.isAltStoreApp {
            if let activeCert = CertificateManager.shared.activeCertificate {
                additionalValues[Bundle.Info.certificateID] = activeCert.serialNumber
                let certURL = appBundle.fileURL.appendingPathComponent("ALTCertificate.p12")
                try activeCert.p12Data.write(to: certURL, options: .atomic)
            } else {
                self.verboseLog("[ResignAppOperation] No activeCertificate found in CertificateManager. Embedded certificate + certificate identifier in app bundle will not be updated.")
            }
        }
        
        // Prepare app
        try self.prepare(appBundle, bundleID: bundleIdentifier, additionalInfoDictionaryValues: additionalValues, profiles: profiles, appexBundleIds: appexBundleIds)
        try self.removeMissingAppExtensionReferences(from: appBundle)

        // Drop private keys embedded by older builds (or carried by the source IPA). Only
        // SideStore itself keeps its own p12 for self-refresh recovery.
        if !targetAppBundle.isAltStoreApp {
            for name in ["ALTCertificate.p12", "ALTCertificate.der"] {
                let embeddedCertificateURL = appBundle.fileURL.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: embeddedCertificateURL.path) {
                    try? FileManager.default.removeItem(at: embeddedCertificateURL)
                    debugLog("[ResignAppOperation] Removed previously embedded \(name) from '\(targetAppBundle.bundleIdentifier)'.")
                }
            }
        }
        
        for appExtension in appBundle.appExtensions {
            let updatedAppExBundleId = bundleIdentifier + appExtension.bundleIdentifier.dropFirst(targetAppBundle.bundleIdentifier.count)
            try self.prepare(appExtension, bundleID: updatedAppExBundleId, profiles: profiles, appexBundleIds: appexBundleIds)
        }

        // ExtensionKit extensions live in Extensions/ rather than PlugIns/, so SideSign does not
        // manage them. Rename them into the new parent's namespace and embed the main profile so
        // iOS accepts the app extension placeholders. Needs proper testing with ExtensionKit apps.
        let mainProfile: ALTProvisioningProfile?
        if let overrideProfile = context.overrideProvisioningProfile {
            mainProfile = overrideProfile
        } else if context.useMainProfile {
            mainProfile = profiles.values.first
        } else {
            mainProfile = profiles[bundleIdentifier]
        }
        let updatedMainBundleID = (try? InfoPlistParser(plistURL: appBundle.infoPlistURL))?.bundleIdentifier ?? bundleIdentifier
        try self.prepareUnmanagedAppExtensions(in: appBundle,
                                               originalParentBundleID: targetAppBundle.bundleIdentifier,
                                               updatedParentBundleID: updatedMainBundleID,
                                               profile: mainProfile)

        // Inject opted-in dylibs (tweaks and ElleKit) before the signer seals the app.
        if !targetAppBundle.isAltStoreApp, let mainExecutableURL = appBundle.executableURL {
            try TweaksManager.shared.inject(into: appBundle.fileURL,
                                            mainExecutableURL: mainExecutableURL,
                                            appBundleID: context.bundleIdentifier)
        }

        return appBundleURL
    }

    /// ExtensionKit extensions are embedded in `Extensions/` instead of `PlugIns/`, so SideSign's
    /// `appExtensions` never sees them and leaves their bundle IDs untouched. iOS then rejects the
    /// install with "app extension placeholder ... does not match required prefix". Rename each one
    /// into the new parent namespace and embed the main profile, which is also what the signer uses
    /// for their entitlements.
    private func prepareUnmanagedAppExtensions(in appBundle: ALTApplication,
                                               originalParentBundleID: String,
                                               updatedParentBundleID: String,
                                               profile: ALTProvisioningProfile?) throws {
        let extensionsDirectoryURL = appBundle.fileURL.appendingPathComponent("Extensions", isDirectory: true)
        guard FileManager.default.fileExists(atPath: extensionsDirectoryURL.path) else { return }
        guard let enumerator = FileManager.default.enumerator(at: extensionsDirectoryURL,
                                                             includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: [.skipsHiddenFiles]) else {
            return
        }

        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "appex" else { continue }
            let extensionURL = url.resolvingSymlinksInPath()
            guard (try? extensionURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }

            let infoPlistURL = extensionURL.appendingPathComponent("Info.plist")
            guard let parser = try? InfoPlistParser(plistURL: infoPlistURL),
                  let originalBundleID = parser.bundleIdentifier else {
                self.debugLog("[ResignAppOperation] Skipping unreadable ExtensionKit extension at \(extensionURL.lastPathComponent).")
                continue
            }

            let suffix: String
            if originalBundleID.hasPrefix(originalParentBundleID + ".") {
                suffix = String(originalBundleID.dropFirst(originalParentBundleID.count))
            } else {
                suffix = "." + extensionURL.deletingPathExtension().lastPathComponent
            }
            let updatedBundleID = updatedParentBundleID + suffix

            var infoPlist = parser.rawDictionary as [String: Any]
            infoPlist[kCFBundleIdentifierKey as String] = updatedBundleID
            try InfoPlistParser(dictionary: infoPlist).write(to: infoPlistURL)

            if let profile = profile {
                try profile.data.write(to: extensionURL.appendingPathComponent("embedded.mobileprovision"), options: .atomic)
            }

            let codeSignatureURL = extensionURL.appendingPathComponent("_CodeSignature")
            if FileManager.default.fileExists(atPath: codeSignatureURL.path) {
                try FileManager.default.removeItem(at: codeSignatureURL)
            }

            self.debugLog("[ResignAppOperation] Prepared ExtensionKit extension '\(originalBundleID)' as '\(updatedBundleID)' (profile: \(profile?.name ?? "none")).")
            enumerator.skipDescendants()
        }
    }
    
    private func prepare(_ appBundle: ALTApplication, bundleID identifier: String?, additionalInfoDictionaryValues: [String: Any] = [:], profiles: [String: ALTProvisioningProfile], appexBundleIds: [String: String]) throws {
        guard let identifier else {
            throw OperationError.invalidParameters("Bundle is missing bundle identifier.")
        }
        guard let profile = context.useMainProfile ? profiles.values.first : profiles[identifier] else {
            throw OperationError.missingProvisioningProfile(reason: "No provisioning profile found for identifier '\(identifier)'.")
        }
        guard var parser = try? InfoPlistParser(plistURL: appBundle.infoPlistURL) else {
            throw OperationError.missingInfoPlist(reason: "Could not read Info.plist for bundle '\(identifier)'.")
        }
        var infoDictionary = parser.rawDictionary as [String: Any]
        
        let newBundleID: String
        if context.overrideProvisioningProfile != nil {
            // Keep the app's Bundle ID; the profile's application identifier goes into the entitlements.
            newBundleID = identifier
        } else {
            newBundleID = appexBundleIds[identifier] ?? profile.bundleIdentifier
        }
        infoDictionary[kCFBundleIdentifierKey as String] = newBundleID

        // Fix-up BGTaskScheduler identifiers so they stay under the new bundle ID.
        // Otherwise bg register() and submit() both succeed and the handler is never
        // called, with no error surfaced to the app.
        let sourceID = parser.bundleIdentifier ?? identifier
        if sourceID != newBundleID, let taskIDs = infoDictionary["BGTaskSchedulerPermittedIdentifiers"] as? [String] {
            let taskIDs = self.rewrittenTaskSchedulerIdentifiers(taskIDs, from: sourceID, to: newBundleID)
            infoDictionary["BGTaskSchedulerPermittedIdentifiers"] = taskIDs
        }

        infoDictionary.removeValue(forKey: "DTXcode")
        infoDictionary.removeValue(forKey: "DTXcodeBuild")

        for (key, value) in additionalInfoDictionaryValues {
            infoDictionary[key] = value
        }

        if let customPlist = context.customInfoPlistByBundleID[identifier] ?? context.customInfoPlistByBundleID[sourceID] {
            for (key, value) in customPlist {
                if key == (kCFBundleIdentifierKey as String) || key == "CFBundleIdentifier" {
                    continue
                }
                infoDictionary[key] = value
            }
        }

        if let appGroups = profile.entitlements[.appGroups] as? [String] {
            // To keep file providers working, remap the NSExtensionFileProviderDocumentGroup, if there is one.
            if var extensionInfo = infoDictionary["NSExtension"] as? [String: Any],
                let appGroup = extensionInfo["NSExtensionFileProviderDocumentGroup"] as? String,
                let localAppGroup = appGroups.filter({ $0.contains(appGroup) }).min(by: { $0.count < $1.count }) {
                extensionInfo["NSExtensionFileProviderDocumentGroup"] = localAppGroup
                infoDictionary["NSExtension"] = extensionInfo
            }
        }
        
        // Add app-specific exported UTI so we can check later if this app (extension) is installed or not.
        let installedAppUTI = ["UTTypeConformsTo": [],
                               "UTTypeDescription": "AltStore Installed App",
                               "UTTypeIconFiles": [],
                               "UTTypeIdentifier": InstalledApp.installedAppUTI(forBundleIdentifier: newBundleID),
                               "UTTypeTagSpecification": [:]] as [String : Any]
        
        var exportedUTIs = infoDictionary[Bundle.Info.exportedUTIs] as? [[String: Any]] ?? []
        exportedUTIs.append(installedAppUTI)
        infoDictionary[Bundle.Info.exportedUTIs] = exportedUTIs
        
        try InfoPlistParser(dictionary: infoDictionary).write(to: appBundle.infoPlistURL)
        
        // Remove _CodeSignature folder (if it exists) because it will be added when resigning and it may have files that aren't overwritten when resigning
        // These files might be the cause of some ApplicationVerificationFailed errors
        let codeSignatureURL = appBundle.fileURL.appendingPathComponent("_CodeSignature")
        if FileManager.default.fileExists(atPath: codeSignatureURL.path) {
            try FileManager.default.removeItem(at: codeSignatureURL)
            self.verboseLog("[ResignAppOperation] Removed _CodeSignature folder at \(codeSignatureURL.path)")
        }
    }
    
    private func resignAppBundle(at fileURL: URL, team: ALTTeam, certificate: ALTCertificate, profiles: [ALTProvisioningProfile]) async throws -> URL {
        let signer = ALTSigner(team: team, certificate: certificate)
        try await signer.signApp(at: fileURL, provisioningProfiles: profiles, progress: nil)
        return fileURL
    }
    
    private func removeMissingAppExtensionReferences(from appBundle: ALTApplication) throws {
        // If app extensions have been removed from an app (either by AltStore or the developer),
        // we must remove all references to them from SC_Info/Manifest.plist (if it exists).
        
        let scInfoURL = appBundle.fileURL.appendingPathComponent("SC_Info")
        let manifestPlistURL = scInfoURL.appendingPathComponent("Manifest.plist")
        
        guard let manifestPlist = try? InfoPlistParser(plistURL: manifestPlistURL),
              let sinfReplicationPaths = manifestPlist.rawDictionary["SinfReplicationPaths"] as? [String] else { return }
        
        // Remove references to missing files.
        let filteredReplicationPaths = sinfReplicationPaths.filter { path in
            guard let fileURL = URL(string: path, relativeTo: appBundle.fileURL) else { return false }
            
            let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
            return fileExists
        }
        
        var updatedManifest = manifestPlist.rawDictionary
        updatedManifest["SinfReplicationPaths"] = filteredReplicationPaths
        
        // Save updated Manifest.plist to disk.
        try InfoPlistParser(dictionary: updatedManifest).write(to: manifestPlistURL)
    }

    private func rewrittenTaskSchedulerIdentifiers(_ taskIDs: [String], from originalBundleID: String, to newBundleID: String) -> [String] {
        var seen = Set<String>()
        var rewrittenTaskIDs = [String]()
        for taskID in taskIDs {
            let rewritten: String
            if taskID == newBundleID || taskID.hasPrefix(newBundleID + ".") {
                rewritten = taskID
            } else if taskID == originalBundleID || taskID.hasPrefix(originalBundleID + ".") {
                rewritten = newBundleID + taskID.dropFirst(originalBundleID.count)
            } else {
                rewritten = taskID
            }
            if seen.insert(rewritten).inserted {
                rewrittenTaskIDs.append(rewritten)
            }
        }
        return rewrittenTaskIDs
    }
}
