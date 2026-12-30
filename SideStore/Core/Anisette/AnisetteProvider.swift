//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
        } else {
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await fetchRemote(handler: handler)
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let servers = await signInServers()
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: servers,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        if let freshBlob = newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return anisetteData
    }

    /// Servers in the order sign-in asks them.
    private static func signInServers() async -> [URL] {
        var active = await AnisetteServersManager.shared.getActiveServerURLs()
        if active.isEmpty {
            // The list is not synced at launch while On-Device Anisette is on.
            _ = try? await AnisetteServersManager.shared.syncWithRemote()
            active = await AnisetteServersManager.shared.getActiveServerURLs()
        }
        let preferred = AppConstants.Anisette.Servers.preferredForSignIn
        if active.isEmpty { active = preferred }

        let selected = UserDefaults.standard.menuAnisetteURL
        if UserDefaults.standard.disableAnisetteRotation, let url = URL(string: selected) {
            return [url]
        }

        let ordered = active.filter { $0 == selected }
            + preferred.filter { $0 != selected && active.contains($0) }
            + active.filter { $0 != selected && !preferred.contains($0) }
        return ordered.compactMap { URL(string: $0) }
    }
}
