import Foundation

@main
struct SigningProfileRulesTests {
    static func rejects(_ operation: () throws -> Void) {
        do {
            try operation()
            fatalError("Expected the invalid profile or entitlement to be rejected")
        } catch {}
    }

    static func main() throws {
        let requested = "com.example.app"
        for (candidates, expected) in [
            (["*", "com.example.*", requested], requested),
            (["com.*", "com.example.*", "*", "com.other.app"], "com.example.*"),
            (["com.other.app", "com.other.app"], "com.other.app")
        ] {
            let selected = try SigningProfileRules.automaticProfileID(for: requested, candidates: candidates)
            assert(selected == expected)
        }
        for candidates in [[], ["com.other.*"], ["com.a", "com.b"]] {
            rejects { _ = try SigningProfileRules.automaticProfileID(for: requested, candidates: candidates) }
        }

        let host = "com.kdt.livecontainer.ABC123"
        assert(SigningProfileRules.canOpenIPAInPlace(bundleID: host, applicationID: "PREFIX." + host))
        assert(SigningProfileRules.canOpenIPAInPlace(bundleID: "com.SideStore.SideStore", applicationID: "TEAM.com.SideStore.SideStore"))
        for invalid: String? in [nil, "", host, "." + host, "PREFIX.*", "PREFIX.com.kdt.*",
                                "PREFIX.com.SideStore.SideStore", "PREFIX.other." + host, "PREFIX." + host + ".widget"] {
            assert(!SigningProfileRules.canOpenIPAInPlace(bundleID: host, applicationID: invalid))
        }
        assert(!SigningProfileRules.canOpenIPAInPlace(bundleID: nil, applicationID: "PREFIX." + host))
        assert(!SigningProfileRules.canOpenIPAInPlace(bundleID: "", applicationID: "PREFIX."))

        assert(SigningProfileRules.matches("*", "com.example.app"))
        assert(SigningProfileRules.matches("com.example.*", "com.example.app"))
        assert(!SigningProfileRules.matches("com.example.*", "com.other.app"))
        assert(!SigningProfileRules.matches("com.example.*", "com.example"))
        assert(!SigningProfileRules.matches("com.example.*", "com.example."))
        assert(!SigningProfileRules.matches("com.*.app", "com.example.app"))
        assert(!SigningProfileRules.matches("*", "*"))
        assert(!SigningProfileRules.matches("*", ""))
        assert(!SigningProfileRules.matches("com.example.app", "com.example.other"))
        let concrete = try SigningProfileRules.bundleIdentifier(profileID: "*", requestedID: "com.example.app")
        assert(concrete == "com.example.app")
        rejects { _ = try SigningProfileRules.bundleIdentifier(profileID: "com.other.*", requestedID: "com.example.app") }

        let fixed = try SigningProfileRules.matchedID(profileID: "com.example.b", requestedID: "com.example.a")
        assert(fixed == "com.example.b")
        for pattern in ["*", "com.example.*", fixed] {
            let target = try SigningProfileRules.matchedID(profileID: pattern, requestedID: fixed)
            assert(target == fixed)
            let signed = SigningProfileRules.profileEntitlements(["application-identifier": "PREFIX." + pattern], bundleID: target)
            assert(signed["application-identifier"] as? String == "PREFIX.com.example.b")
        }
        for invalid in ["", "com.other.*", "com.*.bad", "com..a", "../a"] {
            rejects { _ = try SigningProfileRules.matchedID(profileID: invalid, requestedID: fixed) }
        }

        let profile: [String: any Sendable] = [
            "application-identifier": "LEGACY.*",
            "com.apple.developer.team-identifier": "NEWTEAM",
            "keychain-access-groups": ["LEGACY.*"],
            "get-task-allow": false,
            "com.apple.security.application-groups": ["group.example.shared"],
            "aps-environment": "production"
        ]
        let application: [String: any Sendable] = [
            "application-identifier": "OLD.com.example.app",
            "keychain-access-groups": ["OLD.com.example.app"],
            "com.apple.security.application-groups": ["group.example.shared"],
            "aps-environment": "production",
            "unapproved-entitlement": true
        ]
        let result = try SigningProfileRules.entitlements(profile: profile, application: application, bundleID: "com.example.app")
        assert(result["application-identifier"] as? String == "LEGACY.com.example.app")
        assert(result["com.apple.developer.team-identifier"] as? String == "NEWTEAM")
        assert(result["keychain-access-groups"] as? [String] == ["LEGACY.com.example.app"])
        assert(result["get-task-allow"] as? Bool == false)
        assert(result["unapproved-entitlement"] == nil)
        assert(result["com.apple.security.application-groups"] as? [String] == ["group.example.shared"])

        let extensionResult = try SigningProfileRules.entitlements(profile: profile, application: [:], bundleID: "com.example.app.widget")
        assert(extensionResult["application-identifier"] as? String == "LEGACY.com.example.app.widget")
        assert(extensionResult["keychain-access-groups"] as? [String] == ["LEGACY.com.example.app.widget"])

        var explicitProfile = profile
        explicitProfile["application-identifier"] = "LEGACY.com.example.app"
        rejects { _ = try SigningProfileRules.entitlements(profile: explicitProfile, application: [:], bundleID: "com.example.app.widget") }
        var restricted = profile
        restricted["keychain-access-groups"] = ["LEGACY.com.other"]
        rejects { _ = try SigningProfileRules.entitlements(profile: restricted, application: application, bundleID: "com.example.app") }
        var forbidden = application
        forbidden["com.apple.security.application-groups"] = ["group.other"]
        rejects { _ = try SigningProfileRules.entitlements(profile: profile, application: forbidden, bundleID: "com.example.app") }
        forbidden = application
        forbidden["aps-environment"] = "development"
        rejects { _ = try SigningProfileRules.entitlements(profile: profile, application: forbidden, bundleID: "com.example.app") }

        func cms(_ plist: [String: Any]) throws -> Data {
            var data = Data([0x30, 0x82, 0x00, 0xff])
            data.append(try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
            data.append(Data([0xff, 0x00]))
            return data
        }
        let development = try cms(["ProvisionedDevices": ["TEST-DEVICE"]])
        try SigningProfileRules.validateDevice(profileData: development, deviceID: "test-device")
        rejects { try SigningProfileRules.validateDevice(profileData: development, deviceID: "OTHER-DEVICE") }
        rejects { try SigningProfileRules.validateDevice(profileData: development, deviceID: nil) }
        try SigningProfileRules.validateDevice(profileData: cms(["ProvisionsAllDevices": true]), deviceID: nil)
        rejects { try SigningProfileRules.validateDevice(profileData: cms(["ProvisionedDevices": []]), deviceID: nil) }
        rejects { try SigningProfileRules.validateDevice(profileData: cms(["Name": "App Store"]), deviceID: nil) }
        rejects { try SigningProfileRules.validateDevice(profileData: Data("invalid".utf8), deviceID: nil) }
        print("SigningProfileRules regression tests passed.")
    }
}
