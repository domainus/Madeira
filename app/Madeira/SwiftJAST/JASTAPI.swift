// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import Security

// JAST USA v2 shop API (app.jaststore.com, the canonical host that app.jastusa.com
// redirects to): email/password authentication exchanging for a JWT access token and
// refresh token (stored in Keychain; the password is never saved), owned game catalog
// via GET /shop/account/user-games, per-locale Windows downloads via
// GET /shop/account/game-translations/<id>, and signed download URLs via
// POST /shop/account/user-games/generate-link.

enum JASTAPIError: LocalizedError {
    case signedOut
    case invalidCredentials
    case sessionExpired
    case http(Int)
    case invalid(String)
    case noWindowsDownload

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to JAST USA in Settings › JAST USA."
        case .invalidCredentials: return "JAST USA did not accept that email or password. Check your credentials and try again."
        case .sessionExpired: return "Your JAST USA session expired. Sign in again in Settings › JAST USA."
        case .http(let code): return "JAST USA answered with an error (HTTP \(code)). Try again later."
        case .invalid(let what): return "JAST USA sent something Madeira could not read (\(what))."
        case .noWindowsDownload: return "This game has no Windows download on JAST USA."
        }
    }

    var reason: String {
        switch self {
        case .signedOut: return "signed-out"
        case .invalidCredentials: return "invalid-credentials"
        case .sessionExpired: return "session-expired"
        case .http(let code): return "http-\(code)"
        case .invalid(let what): return "invalid-" + what
        case .noWindowsDownload: return "no-windows-download"
        }
    }
}

/// An owned JAST USA Windows game in the player's library.
struct JASTOwnedGame: Codable, Identifiable, Hashable, Sendable {
    /// JAST gameId (stable positive integer).
    var id: Int
    var productCode: String
    var title: String
    var cover: URL?
    var enTranslationID: Int?
    var jaTranslationID: Int?
    var zhHansTranslationID: Int?
    var zhHantTranslationID: Int?
    var storeURL: URL?

    /// Best translation ID for fetching download links (prefers English, then Japanese, then Chinese).
    var preferredTranslationID: Int? {
        enTranslationID ?? jaTranslationID ?? zhHansTranslationID ?? zhHantTranslationID
    }
}

/// One downloadable file entry returned by /shop/account/game-translations/<id>.
struct JASTDownloadEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case game, patch, extra }
    var gameID: Int
    var gameLinkID: Int
    var label: String
    var version: String
    var kind: Kind
    var platforms: [String]

    var id: Int { gameLinkID }
}

/// Persisted JAST USA JWT session kept in Keychain (never stores the user's password).
struct JASTSession: Codable, Equatable, Sendable {
    var email: String
    var token: String
    var refreshToken: String
    var customer: String?
}

enum JASTFormat {
    static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard data.count < 64 << 20, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw JASTAPIError.invalid("json")
        }
        return obj
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func httpsURL(_ raw: String?, base: URL? = nil) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: URL?
        if trimmed.hasPrefix("//") {
            candidate = URL(string: "https:" + trimmed)
        } else if trimmed.contains("://") {
            candidate = URL(string: trimmed)
        } else if let base {
            candidate = URL(string: trimmed, relativeTo: base)?.absoluteURL
        } else {
            candidate = nil
        }
        guard let url = candidate, let scheme = url.scheme?.lowercased(), url.host != nil else { return nil }
        if scheme == "https" { return url }
        if scheme == "http" {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            return comps?.url
        }
        return nil
    }

    /// Parses POST /shop/customers/token response.
    static func parseAuthResponse(_ data: Data) throws -> (token: String, refreshToken: String, customer: String?) {
        let obj = try jsonObject(data)
        guard let token = string(obj["token"]), let refresh = string(obj["refresh_token"]) else {
            throw JASTAPIError.invalid("auth-token")
        }
        return (token, refresh, string(obj["customer"]))
    }

    /// Parses POST /shop/authentication-refresh response.
    static func parseRefreshResponse(_ data: Data, fallbackRefreshToken: String) throws -> (token: String, refreshToken: String) {
        let obj = try jsonObject(data)
        guard let token = string(obj["token"]) else {
            throw JASTAPIError.invalid("refresh-token")
        }
        let refresh = string(obj["refresh_token"]) ?? fallbackRefreshToken
        return (token, refresh)
    }

    /// Extracts the best cover URL from variant.productImages + imageCdnUrl.
    static func coverURL(variant: [String: Any]) -> URL? {
        let cdnBase = httpsURL(string(variant["imageCdnUrl"]))
        guard let images = variant["productImages"] as? [String: Any], !images.isEmpty else { return nil }
        let preferredKeys = [
            "PRODUCT_LIBRARY_CAPSULE",
            "PRODUCT_MAIN_CAPSULE",
            "PRODUCT_VERTICAL_CAPSULE",
            "TAIL_PACKAGE_THUMBNAIL_HOMEPAGE",
            "WIDE_BANNER_THUMBNAIL_CATALOG",
            "PRODUCT_BACKGROUND",
        ]
        let orderedKeys = preferredKeys + images.keys.filter { !preferredKeys.contains($0) }.sorted()
        for key in orderedKeys {
            guard let img = images[key] as? [String: Any] else { continue }
            if let thumbs = img["thumbnails"] as? [String: Any] {
                for thumbKey in ["main", "tall", "tallCatalog", "background"] {
                    if let url = httpsURL(string(thumbs[thumbKey]), base: cdnBase) { return url }
                }
            }
            if let url = httpsURL(string(img["url"]), base: cdnBase) { return url }
            if let url = httpsURL(string(img["thumbnailUrl"]), base: cdnBase) { return url }
            if let url = httpsURL(string(img["path"]), base: cdnBase) { return url }
        }
        return nil
    }

    /// Parses one page of GET /shop/account/user-games.
    static func parseGamesPage(_ data: Data) throws -> (games: [JASTOwnedGame], pages: Int, total: Int) {
        let obj = try jsonObject(data)
        let products = obj["products"] as? [[String: Any]] ?? []
        let pages = max(1, int(obj["pages"]) ?? 1)
        let total = max(0, int(obj["total"]) ?? products.count)
        var games: [JASTOwnedGame] = []
        var seen = Set<Int>()
        for product in products {
            guard let variant = product["variant"] as? [String: Any] else { continue }
            let game = product["game"] as? [String: Any]
            guard let gameID = int(variant["gameId"]) ?? gameIDFromRoute(string(game?["@id"])), gameID > 0 else { continue }
            guard seen.insert(gameID).inserted else { continue }
            // Keep Windows games; if platforms is absent/empty, keep and let game-translations decide.
            if let rawPlatforms = variant["platforms"] as? [Any], !rawPlatforms.isEmpty {
                let names = rawPlatforms.compactMap { ($0 as? String)?.lowercased() }
                if !names.isEmpty && !names.contains("windows") { continue }
            }
            let title = string(variant["productName"]) ?? "JAST Game \(gameID)"
            let code = string(variant["productCode"]) ?? String(gameID)
            let translations = game?["translations"] as? [String: Any]
            func transID(_ locale: String) -> Int? {
                guard let entry = translations?[locale] as? [String: Any] else { return nil }
                return int(entry["id"]) ?? gameIDFromRoute(string(entry["@id"]))
            }
            let storeURL: URL? = code.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
                ? URL(string: "https://jastusa.com/games/\(code)")
                : nil
            games.append(JASTOwnedGame(
                id: gameID,
                productCode: code,
                title: title,
                cover: coverURL(variant: variant),
                enTranslationID: transID("en_US"),
                jaTranslationID: transID("ja"),
                zhHansTranslationID: transID("zh_Hans"),
                zhHantTranslationID: transID("zh_Hant"),
                storeURL: storeURL
            ))
        }
        return (games, pages, total)
    }

    private static func gameIDFromRoute(_ route: String?) -> Int? {
        guard let route, let last = route.split(separator: "/").last else { return nil }
        return Int(last)
    }

    /// Parses GET /shop/account/game-translations/<id>, returning Windows download entries.
    static func parseGameTranslations(_ data: Data) throws -> [JASTDownloadEntry] {
        let obj = try jsonObject(data)
        var results: [JASTDownloadEntry] = []
        let sections: [(String, JASTDownloadEntry.Kind)] = [
            ("gamePathLinks", .game),
            ("gamePatchLinks", .patch),
            ("gameExtraLinks", .extra),
        ]
        for (key, kind) in sections {
            let list = obj[key] as? [[String: Any]] ?? []
            for row in list {
                guard let gameID = int(row["gameId"]), let linkID = int(row["gameLinkId"]),
                      gameID > 0, linkID > 0 else { continue }
                let platforms = (row["platforms"] as? [Any] ?? []).compactMap { $0 as? String }
                if !platforms.isEmpty && !platforms.contains(where: { $0.lowercased() == "windows" }) { continue }
                let label = string(row["label"]) ?? "Windows Download"
                let version = string(row["version"]) ?? ""
                results.append(JASTDownloadEntry(
                    gameID: gameID,
                    gameLinkID: linkID,
                    label: label,
                    version: version,
                    kind: kind,
                    platforms: platforms
                ))
            }
        }
        return results
    }

    /// Picks the primary Windows game download from a translation's entries,
    /// preferring full builds over demos/extras and higher version numbers.
    static func chooseDownload(_ entries: [JASTDownloadEntry]) -> JASTDownloadEntry? {
        let games = entries.filter { $0.kind == .game }
        guard !games.isEmpty else { return nil }
        func score(_ entry: JASTDownloadEntry) -> (Int, Int, Int) {
            let lower = entry.label.lowercased()
            let notDemo = (lower.contains("demo") || lower.contains("trial")) ? 0 : 1
            let notExtra = (lower.contains("ost") || lower.contains("soundtrack") || lower.contains("manual") || lower.contains("artbook")) ? 0 : 1
            let prefersArchive = (lower.contains("zip") || lower.contains("7z") || lower.contains("installer") || lower.contains("windows")) ? 1 : 0
            return (notDemo, notExtra, prefersArchive)
        }
        return games.max { a, b in
            let sa = score(a), sb = score(b)
            if sa != sb { return sa < sb }
            return a.version.localizedStandardCompare(b.version) == .orderedAscending
        }
    }

    /// Parses POST /shop/account/user-games/generate-link response.
    static func parseGenerateLinkResponse(_ data: Data) throws -> URL {
        let obj = try jsonObject(data)
        guard let url = httpsURL(string(obj["url"])) else {
            throw JASTAPIError.invalid("download-link")
        }
        return url
    }

    /// Derives a safe filename from Content-Disposition or download URL path.
    static func suggestedFilename(contentDisposition: String?, responseURL: URL?, fallbackLabel: String, gameID: Int) -> String {
        if let cd = contentDisposition {
            if let range = cd.range(of: "filename*=", options: .caseInsensitive) {
                var raw = String(cd[range.upperBound...]).split(separator: ";").first.map(String.init) ?? ""
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if let quote2 = raw.range(of: "''"),
                   let decoded = String(raw[quote2.upperBound...]).removingPercentEncoding, !decoded.isEmpty {
                    return (decoded as NSString).lastPathComponent
                }
            }
            if let range = cd.range(of: "filename=", options: .caseInsensitive) {
                var raw = String(cd[range.upperBound...]).split(separator: ";").first.map(String.init) ?? ""
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if !raw.isEmpty { return (raw as NSString).lastPathComponent }
            }
        }
        if let name = responseURL?.lastPathComponent, !name.isEmpty, name.contains(".") {
            return name
        }
        let cleaned = fallbackLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "jast-\(gameID).zip" : cleaned
    }
}

/// Keychain storage for JAST USA JWT access & refresh tokens: device-only, never synchronised.
enum JASTSessionStore {
    private static let service = "madeira.jast.session"
    private static let account = "tokens"

    static func load() -> JASTSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(JASTSession.self, from: data)
    }

    @discardableResult static func save(_ session: JASTSession) -> Bool {
        delete()
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

actor JASTAPI {
    static let shared = JASTAPI()
    /// Canonical JAST USA v2 API base URL (app.jastusa.com 301-redirects here).
    static let server = URL(string: "https://app.jaststore.com/api/v2")!

    private var session: JASTSession? = JASTSessionStore.load()

    var signedIn: Bool { session != nil }
    var accountName: String? { session?.email }

    /// Signs in with email & password, keeping only the JWT access + refresh tokens in Keychain.
    func signIn(email rawEmail: String, password: String) async throws -> String {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, email.contains("@"), !password.isEmpty else {
            throw JASTAPIError.invalidCredentials
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "password": password,
            "remember_me": 1,
        ])
        var request = URLRequest(url: Self.server.appendingPathComponent("shop/customers/token"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw JASTAPIError.invalidCredentials }
        guard (200..<300).contains(status) else { throw JASTAPIError.http(status) }
        let parsed = try JASTFormat.parseAuthResponse(data)
        let newSession = JASTSession(email: email, token: parsed.token, refreshToken: parsed.refreshToken, customer: parsed.customer)
        guard JASTSessionStore.save(newSession) else { throw JASTAPIError.invalid("keychain") }
        session = newSession
        return email
    }

    func signOut() {
        JASTSessionStore.delete()
        session = nil
    }

    /// Refreshes the JWT access token using the stored refresh token.
    func refreshSession() async throws {
        guard let current = session else { throw JASTAPIError.signedOut }
        let body = try JSONSerialization.data(withJSONObject: ["refresh_token": current.refreshToken])
        var request = URLRequest(url: Self.server.appendingPathComponent("shop/authentication-refresh"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            signOut()
            throw JASTAPIError.sessionExpired
        }
        guard (200..<300).contains(status) else { throw JASTAPIError.http(status) }
        let refreshed = try JASTFormat.parseRefreshResponse(data, fallbackRefreshToken: current.refreshToken)
        let updated = JASTSession(email: current.email, token: refreshed.token, refreshToken: refreshed.refreshToken, customer: current.customer)
        JASTSessionStore.save(updated)
        session = updated
    }

    /// Fetches all owned Windows games across all pages of /shop/account/user-games.
    func ownedGames() async throws -> [JASTOwnedGame] {
        guard session != nil else { throw JASTAPIError.signedOut }
        var all: [JASTOwnedGame] = []
        var seen = Set<Int>()
        for page in 1...100 {
            try Task.checkCancellation()
            let query = [
                URLQueryItem(name: "localeCode", value: "en_US"),
                URLQueryItem(name: "phrase", value: ""),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "itemsPerPage", value: "100"),
            ]
            let (data, status) = try await authenticatedRequest(path: "shop/account/user-games", query: query)
            if status == 404 && page > 1 { break }
            guard (200..<300).contains(status) else { throw JASTAPIError.http(status) }
            let parsed = try JASTFormat.parseGamesPage(data)
            for game in parsed.games where seen.insert(game.id).inserted { all.append(game) }
            if page >= parsed.pages || parsed.games.isEmpty { break }
        }
        return all.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Fetches Windows download entries for a game translation ID.
    func downloads(translationID: Int) async throws -> [JASTDownloadEntry] {
        guard session != nil else { throw JASTAPIError.signedOut }
        let (data, status) = try await authenticatedRequest(path: "shop/account/game-translations/\(translationID)")
        guard (200..<300).contains(status) else { throw JASTAPIError.http(status) }
        return try JASTFormat.parseGameTranslations(data)
    }

    /// Generates a signed download URL for a specific game link ID.
    func generateDownloadLink(gameID: Int, gameLinkID: Int) async throws -> URL {
        guard session != nil else { throw JASTAPIError.signedOut }
        let body = try JSONSerialization.data(withJSONObject: [
            "downloaded": true,
            "gameId": gameID,
            "gameLinkId": gameLinkID,
            "type": "default",
        ])
        let (data, status) = try await authenticatedRequest(
            path: "shop/account/user-games/generate-link",
            method: "POST",
            body: body
        )
        guard (200..<300).contains(status) else { throw JASTAPIError.http(status) }
        return try JASTFormat.parseGenerateLinkResponse(data)
    }

    private func authenticatedRequest(path: String, method: String = "GET",
                                      query: [URLQueryItem] = [], body: Data? = nil,
                                      allowRefresh: Bool = true) async throws -> (Data, Int) {
        guard let current = session else { throw JASTAPIError.signedOut }
        var components = URLComponents(url: Self.server.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, timeoutInterval: 30)
        request.httpMethod = method
        let bearerToken = current.token.removingPercentEncoding ?? current.token
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 && allowRefresh {
            try await refreshSession()
            return try await authenticatedRequest(path: path, method: method, query: query, body: body, allowRefresh: false)
        }
        if status == 401 {
            signOut()
            throw JASTAPIError.sessionExpired
        }
        return (data, status)
    }
}

enum JASTLog {
    static func event(_ message: String) { LogStore.shared.log(message) }
}
