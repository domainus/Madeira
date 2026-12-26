// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import Security

// FANZA / DMM Games store integration: owned Windows PC games across FANZA (dmm.co.jp)
// and DMM (dmm.com) web libraries (DL Soft, Doujin PC games) plus optional DMM Game
// Player v5 catalog sync, cover artwork, and authenticated download resolution (direct
// archives, multi-part archives, SFX/installers, serial keys, DRM/region detection, and
// interactive WKWebView download handoff).
//
// Authentication uses an interactive sign-in inside a private non-persistent WKWebView
// so the player completes login, 2FA, age checks, or verification challenges directly.
// Filtered session cookies are stored strictly in a device-only Keychain item and sent
// only over HTTPS to matching .dmm.co.jp / .dmm.com hosts.

enum DMMAPIError: LocalizedError, Equatable {
    case signedOut
    case sessionExpired
    case regionRestricted(String?)
    case htmlDownloadResponse
    case http(Int)
    case invalid(String)
    case noDownload
    case unsupportedRedirect

    var errorDescription: String? {
        switch self {
        case .signedOut:
            return "Sign in to FANZA / DMM in Settings › FANZA / DMM."
        case .sessionExpired:
            return "Your FANZA / DMM session expired. Sign in again in Settings › FANZA / DMM."
        case .regionRestricted(let detail):
            if let detail, !detail.isEmpty { return detail }
            return "FANZA / DMM Games restricted access from your region (HTTP 403 / code 801). Connect via a Japan network or VPN and try again."
        case .htmlDownloadResponse:
            return "FANZA / DMM returned a web page instead of the game file. Check your sign-in, regional access, or try the web download handoff."
        case .http(let code):
            return "FANZA / DMM answered with an error (HTTP \(code)). Try again later."
        case .invalid(let what):
            return "FANZA / DMM sent something Madeira could not read (\(what))."
        case .noDownload:
            return "This title has no standalone Windows download available directly from FANZA / DMM."
        case .unsupportedRedirect:
            return "FANZA / DMM redirected this download to a page Madeira cannot fetch automatically."
        }
    }

    /// A short code for logs (never contains cookies, tokens, URLs, or serial keys).
    var reason: String {
        switch self {
        case .signedOut: return "signed-out"
        case .sessionExpired: return "session-expired"
        case .regionRestricted: return "region-restricted"
        case .htmlDownloadResponse: return "html-download-response"
        case .http(let code): return "http-\(code)"
        case .invalid(let what): return "invalid-" + what
        case .noDownload: return "no-download"
        case .unsupportedRedirect: return "unsupported-redirect"
        }
    }
}

/// Site family on DMM: FANZA (dmm.co.jp) or DMM (dmm.com).
enum DMMSite: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case fanza
    case dmm

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fanza: return "FANZA"
        case .dmm: return "DMM"
        }
    }

    var rootDomain: String {
        switch self {
        case .fanza: return "dmm.co.jp"
        case .dmm: return "dmm.com"
        }
    }

    var loginURL: URL {
        switch self {
        case .fanza: return URL(string: "https://accounts.dmm.co.jp/service/login/password")!
        case .dmm: return URL(string: "https://accounts.dmm.com/service/login/password")!
        }
    }

    var myLibraryURL: URL {
        switch self {
        case .fanza: return URL(string: "https://www.dmm.co.jp/mylibrary/")!
        case .dmm: return URL(string: "https://www.dmm.com/mylibrary/")!
        }
    }

    var libraryPages: [(url: URL, floor: DMMFloor)] {
        switch self {
        case .fanza:
            return [
                (URL(string: "https://www.dmm.co.jp/mylibrary/")!, .dlsoft),
                (URL(string: "https://dlsoft.dmm.co.jp/mylibrary/")!, .dlsoft),
                (URL(string: "https://www.dmm.co.jp/dc/doujin/-/mylibrary/")!, .doujin),
            ]
        case .dmm:
            return [
                (URL(string: "https://www.dmm.com/mylibrary/")!, .dlsoft),
                (URL(string: "https://dlsoft.dmm.com/mylibrary/")!, .dlsoft),
                (URL(string: "https://www.dmm.com/dc/doujin/-/mylibrary/")!, .doujin),
            ]
        }
    }
}

/// Supported PC game store floors on FANZA / DMM.
enum DMMFloor: String, Codable, CaseIterable, Hashable, Sendable {
    case dlsoft
    case doujin
    case gameplayer

    var displayName: String {
        switch self {
        case .dlsoft: return "PC Games"
        case .doujin: return "Doujin"
        case .gameplayer: return "DMM Game Player"
        }
    }
}

/// Download/DRM requirement detected for a FANZA / DMM title.
enum DMMDownloadProtection: String, Codable, Equatable, Sendable {
    case direct
    case softDenchi
    case gamePlayer
    case browserConfirmation
}

/// An owned FANZA / DMM Windows PC game in the player's library.
struct DMMOwnedGame: Codable, Identifiable, Hashable, Sendable {
    /// Product ID (`cid`), normalized lowercase (e.g. "d_123456", "hobc_0012").
    var id: String
    var title: String
    var maker: String?
    var floor: DMMFloor
    var site: DMMSite
    var cover: URL?
    var thumb: URL?
    /// Archive byte size when reported by DMM, 0 when unknown.
    var fileSize: Int64
    /// Release or update timestamp used for update detection.
    var updatedAt: String
    var purchasedAt: String?
    var detailURL: URL?
    var downloadURL: URL?

    var storeURL: URL? {
        if let detailURL { return detailURL }
        return DMMFormat.storePageURL(productID: id, site: site, floor: floor)
    }
}

/// One downloadable file in a resolved FANZA / DMM download plan.
struct DMMDownloadFile: Equatable, Sendable {
    var partNumber: Int?
    var filename: String?
    var url: URL
}

/// A serial or activation key shown on a FANZA / DMM download page. Never logged.
struct DMMSerialNumber: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var label: String
    var value: String
    var description: String { "\(label): <redacted>" }
    var debugDescription: String { "DMMSerialNumber(label: \(label), value: <redacted>)" }
}

/// Resolved download plan for a FANZA / DMM game.
struct DMMDownloadPlan: Equatable, Sendable {
    var productID: String
    var files: [DMMDownloadFile]
    var serialNumbers: [DMMSerialNumber]
    var protection: DMMDownloadProtection
    var interactiveURL: URL?
    var note: String?
}

/// Result of syncing FANZA / DMM web libraries + optional Game Player v5 catalog.
struct DMMLibrarySyncResult: Equatable, Sendable {
    var games: [DMMOwnedGame]
    /// Non-nil when an endpoint (such as DMM Game Player v5) returned a region block
    /// while web library results remained usable.
    var regionNotice: String?
}

/// One persisted FANZA / DMM session cookie kept in the Keychain. Never logged.
struct DMMSessionCookie: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Date?
    var secure: Bool
    var httpOnly: Bool

    var description: String { "DMMSessionCookie(name: \(name), domain: \(domain), value: <redacted>)" }
    var debugDescription: String { description }
}

struct DMMSession: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var site: DMMSite
    var accountLabel: String
    var cookies: [DMMSessionCookie]

    var description: String { "DMMSession(site: \(site.rawValue), cookies: <redacted:\(cookies.count)>)" }
    var debugDescription: String { description }
}

enum DMMFormat {
    static let regionHint = "FANZA / DMM Games restricted access from your region (HTTP 403 / code 801). Connect via a Japan network or VPN and try again."

    private static let blockedCookiePrefixes: [String] = [
        "_ga", "_gid", "_gat", "_gcl_", "_fbp", "_fbc", "_tt_", "_clck", "_clsk",
        "cf_", "__cf", "_hj", "optimizely", "ajs_", "_uetsid", "_uetvid", "g_state",
        "amp_", "cto_", "_ym_", "_pin_", "utm_", "amcv_", "amcvs_", "s_cc", "s_sq", "s_vi",
    ]

    private static let blockedCookieNames: Set<String> = [
        "criteo", "doubleclick", "ide", "nid", "fbc", "fbp", "fr", "tr",
    ]

    private static let reservedProductIDs: Set<String> = [
        "mylibrary", "login", "logout", "detail", "download", "index", "search",
        "top", "home", "service", "password", "auth", "verify", "doujin", "dlsoft",
        "pcgame", "game", "games", "cart", "basket", "account", "accounts", "age_check",
    ]

    private static let nonGameFloorKeywords: [String] = [
        "comic", "manga", "ebook", "book", "books", "voice", "audio", "asmr",
        "video", "videoa", "videoc", "anime", "movie", "cinema", "cg", "illust",
        "photo", "gravure", "mono", "dvd", "blu-ray", "rental", "akb", "livechat",
        "digital_video", "digital_comic", "novel",
    ]

    private static let downloadExtensions: Set<String> = [
        "zip", "7z", "exe", "msi", "rar", "001", "002", "003", "004", "005", "006", "007", "008", "009", "010",
    ]

    // MARK: Host & Cookie Scoping

    static func isDMMCoJpHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "dmm.co.jp" || lower.hasSuffix(".dmm.co.jp")
    }

    static func isDMMComHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "dmm.com" || lower.hasSuffix(".dmm.com")
    }

    static func isAllowedHost(_ host: String) -> Bool {
        isDMMCoJpHost(host) || isDMMComHost(host)
    }

    static func site(forHost host: String) -> DMMSite? {
        if isDMMCoJpHost(host) { return .fanza }
        if isDMMComHost(host) { return .dmm }
        return nil
    }

    static func isLoginURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "accounts.dmm.co.jp" || host == "accounts.dmm.com" { return true }
        let path = url.path.lowercased()
        return path.contains("/service/login") || path.contains("/my/-/login") || path.hasPrefix("/login")
    }

    /// Recognizes post-login FANZA / DMM pages once the user finishes signing in, 2FA, or age check.
    static func isSignInReturnURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil,
              let host = url.host?.lowercased(), isAllowedHost(host) else { return false }
        if isLoginURL(url) { return false }
        let path = url.path.lowercased()
        if path.contains("age_check") || path.contains("two-factor") || path.contains("/mfa") || path.contains("/verify") {
            return false
        }
        return true
    }

    /// Filters browser cookies strictly to `.dmm.co.jp` / `.dmm.com` over HTTPS,
    /// dropping expired, foreign, Cloudflare, and tracking/analytics cookies.
    static func filterCookies(_ raw: [DMMSessionCookie], now: Date = Date()) -> [DMMSessionCookie] {
        var result: [DMMSessionCookie] = []
        var seen = Set<String>()
        for cookie in raw {
            if let exp = cookie.expires, exp < now { continue }
            guard !cookie.name.isEmpty else { continue }
            let rawDomain = cookie.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let leadingDot = rawDomain.hasPrefix(".")
            let bareDomain = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard isAllowedHost(bareDomain) else { continue }

            let lowerName = cookie.name.lowercased()
            if blockedCookieNames.contains(lowerName) || blockedCookiePrefixes.contains(where: { lowerName.hasPrefix($0) }) {
                continue
            }

            let storedDomain: String
            if bareDomain == "dmm.co.jp" || bareDomain == "dmm.com" {
                storedDomain = "." + bareDomain
            } else if leadingDot {
                storedDomain = "." + bareDomain
            } else {
                storedDomain = bareDomain
            }
            let path = cookie.path.isEmpty ? "/" : cookie.path
            let key = "\(cookie.name)\u{0}\(storedDomain)\u{0}\(path)"
            guard seen.insert(key).inserted else { continue }
            result.append(DMMSessionCookie(
                name: cookie.name,
                value: cookie.value,
                domain: storedDomain,
                path: path,
                expires: cookie.expires,
                secure: true,
                httpOnly: cookie.httpOnly
            ))
        }
        return result
    }

    /// Builds an HTTPS-only Cookie header scoped strictly to `.dmm.co.jp` vs `.dmm.com`.
    /// Never emits cookies over HTTP, never to foreign hosts, and never crosses dmm.co.jp <-> dmm.com.
    static func cookieHeader(for url: URL, cookies: [DMMSessionCookie], now: Date = Date()) -> String? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              let targetSite = site(forHost: host) else { return nil }
        let urlPath = url.path.isEmpty ? "/" : url.path
        var pairs: [String] = []
        for cookie in cookies {
            if let exp = cookie.expires, exp < now { continue }
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            guard site(forHost: bare) == targetSite else { continue }

            let domainMatches: Bool
            if domain.hasPrefix(".") {
                domainMatches = host == bare || host.hasSuffix(domain)
            } else {
                domainMatches = host == domain
            }
            guard domainMatches else { continue }

            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathMatches = cookiePath == "/"
                || urlPath == cookiePath
                || (urlPath.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || urlPath.dropFirst(cookiePath.count).first == "/"))
            guard pathMatches else { continue }
            pairs.append("\(cookie.name)=\(cookie.value)")
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }

    static func cookies(for site: DMMSite, in cookies: [DMMSessionCookie], now: Date = Date()) -> [DMMSessionCookie] {
        cookies.filter { cookie in
            if let exp = cookie.expires, exp < now { return false }
            let bare = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return self.site(forHost: bare) == site
        }
    }

    // MARK: IDs, URLs, & Primitives

    static func normalizeProductID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 3, trimmed.count <= 64 else { return nil }
        guard !reservedProductIDs.contains(trimmed) else { return nil }
        let valid = trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "_" || scalar == "-"
        }
        guard valid, trimmed.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return trimmed
    }

    static func storePageURL(productID: String, site: DMMSite, floor: DMMFloor) -> URL? {
        guard let id = normalizeProductID(productID) else { return nil }
        switch (site, floor) {
        case (.fanza, .dlsoft):
            return URL(string: "https://dlsoft.dmm.co.jp/detail/\(id)/")
        case (.dmm, .dlsoft):
            return URL(string: "https://dlsoft.dmm.com/detail/\(id)/")
        case (.fanza, .doujin):
            return URL(string: "https://www.dmm.co.jp/dc/doujin/-/detail/=/cid=\(id)/")
        case (.dmm, .doujin):
            return URL(string: "https://www.dmm.com/dc/doujin/-/detail/=/cid=\(id)/")
        case (.fanza, .gameplayer):
            return URL(string: "https://dlsoft.dmm.co.jp/detail/\(id)/")
        case (.dmm, .gameplayer):
            return URL(string: "https://dlsoft.dmm.com/detail/\(id)/")
        }
    }

    static func normalizeImageURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let full = trimmed.hasPrefix("//") ? "https:" + trimmed : trimmed
        guard let url = URL(string: full),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              !host.isEmpty else { return nil }
        if scheme == "http" {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            return comps?.url
        }
        return url
    }

    static func httpsURL(_ raw: String?, relativeTo base: URL? = nil) -> URL? {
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
        guard let url = candidate, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        if scheme == "http" {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            return comps?.url
        }
        return url
    }

    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let n as NSNumber: return n.int64Value
        case let s as String: return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        int64(value).flatMap { Int(exactly: $0) }
    }

    static func string(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Floor Classification & Region Error Detection

    static func classifyFloor(floorRaw: String?, category: String? = nil, url: URL? = nil, fallback: DMMFloor? = nil) -> DMMFloor? {
        let combined = [floorRaw, category, url?.host, url?.path]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        // Explicitly reject non-game media unless marked as a PC game / software.
        let explicitGame = combined.contains("game") || combined.contains("dlsoft") || combined.contains("pcsoft")
            || combined.contains("ソフト") || combined.contains("ゲーム") || combined.contains("gameplayer")
        if !explicitGame, nonGameFloorKeywords.contains(where: { combined.contains($0) }) {
            return nil
        }
        // Even on doujin floor, skip pure comic/CG/voice works when category says so.
        if let cat = category?.lowercased(), !cat.isEmpty {
            let catGame = cat.contains("game") || cat.contains("rpg") || cat.contains("adv") || cat.contains("slg")
                || cat.contains("act") || cat.contains("sim") || cat.contains("soft") || cat.contains("ゲーム") || cat.contains("ソフト")
            if !catGame && nonGameFloorKeywords.contains(where: { cat.contains($0) }) {
                return nil
            }
        }

        if combined.contains("gameplayer") || combined.contains("dmmgameplayer") || combined.contains("netgame") || combined.contains("pcplay") {
            return .gameplayer
        }
        if combined.contains("doujin") || combined.contains("/dc/doujin") {
            return .doujin
        }
        if combined.contains("dlsoft") || combined.contains("pcgame") || combined.contains("pc_game") || combined.contains("pcsoft") {
            return .dlsoft
        }
        return fallback
    }

    /// Detects DMM/FANZA regional restriction (HTTP 403, error code 801, or region notice page).
    static func isRegionBlocked(status: Int, body: Data, finalURL: URL?) -> Bool {
        if let path = finalURL?.path.lowercased(),
           path.contains("not-available-in-your-region") || path.contains("region") || path.contains("country") {
            return true
        }
        if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let code = int(obj["result_code"]) ?? int(obj["error_code"]) ?? int(obj["code"])
            if code == 801 { return true }
            if let error = obj["error"] as? [String: Any],
               (int(error["code"]) == 801 || int(error["error_code"]) == 801) {
                return true
            }
            let message = (string(obj["error_message"]) ?? string(obj["message"]) ?? "").lowercased()
            if message.contains("country") || message.contains("region") || message.contains("not allowed") {
                return true
            }
        }
        let snippet = String(decoding: body.prefix(8192), as: UTF8.self).lowercased()
        if snippet.contains("not available in your region")
            || snippet.contains("not-available-in-your-region")
            || snippet.contains("このサービスはお住まいの地域")
            || snippet.contains("お住まいの地域からはご利用いただけません")
            || snippet.contains("country_not_allowed") {
            return true
        }
        if status == 403 {
            // DMM Game Player API returns HTTP 403 for non-JP IPs.
            if let host = finalURL?.host?.lowercased(), host.contains("apidgp-gameplayer") || host.contains("games.dmm") {
                return true
            }
            if snippet.contains("403 forbidden") || snippet.contains("access denied") || snippet.contains("region") {
                return true
            }
        }
        return false
    }

    // MARK: Web Library Parsing (HTML + __NEXT_DATA__ + JSON-LD + inline JS)

    static func parseLibraryPage(html: String, pageURL: URL, site: DMMSite, defaultFloor: DMMFloor) -> [DMMOwnedGame] {
        var collected: [String: DMMOwnedGame] = [:]

        func merge(_ game: DMMOwnedGame) {
            if var existing = collected[game.id] {
                if existing.title == existing.id && game.title != game.id { existing.title = game.title }
                if existing.maker == nil { existing.maker = game.maker }
                if existing.cover == nil { existing.cover = game.cover }
                if existing.thumb == nil { existing.thumb = game.thumb }
                if existing.fileSize == 0 && game.fileSize > 0 { existing.fileSize = game.fileSize }
                if existing.updatedAt.isEmpty { existing.updatedAt = game.updatedAt }
                if existing.purchasedAt == nil { existing.purchasedAt = game.purchasedAt }
                if existing.detailURL == nil { existing.detailURL = game.detailURL }
                if existing.downloadURL == nil { existing.downloadURL = game.downloadURL }
                if existing.floor == .dlsoft && game.floor != .dlsoft { existing.floor = game.floor }
                collected[game.id] = existing
            } else {
                collected[game.id] = game
            }
        }

        // 1. Next.js __NEXT_DATA__ embedded JSON
        if let nextJSON = extractScriptContent(html: html, marker: "id=\"__NEXT_DATA__\"")
            ?? extractScriptContent(html: html, marker: "id='__NEXT_DATA__'"),
           let data = nextJSON.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) {
            for game in extractGamesFromJSON(root, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
                merge(game)
            }
        }

        // 2. JSON-LD blocks (<script type="application/ld+json">)
        for block in extractAllScripts(html: html, marker: "application/ld+json") {
            if let data = block.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) {
                for game in extractGamesFromJSON(root, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
                    merge(game)
                }
            }
        }

        // 3. Inline JS state objects (e.g. window.__INITIAL_STATE__ = {...})
        for stateMarker in ["window.__INITIAL_STATE__", "window.__PRELOADED_STATE__", "window.__NUXT__"] {
            if let json = extractAssignedJSON(html: html, marker: stateMarker),
               let data = json.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: data) {
                for game in extractGamesFromJSON(root, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
                    merge(game)
                }
            }
        }

        // 4. HTML card / anchor fallback
        for game in parseLibraryHTMLCards(html: html, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
            merge(game)
        }

        return collected.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private static func extractGamesFromJSON(_ value: Any, pageURL: URL, site: DMMSite, defaultFloor: DMMFloor, depth: Int = 0) -> [DMMOwnedGame] {
        guard depth < 14 else { return [] }
        var out: [DMMOwnedGame] = []
        if let dict = value as? [String: Any] {
            if let game = parseJSONProductDict(dict, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
                out.append(game)
            }
            for child in dict.values {
                if child is [String: Any] || child is [Any] {
                    out.append(contentsOf: extractGamesFromJSON(child, pageURL: pageURL, site: site, defaultFloor: defaultFloor, depth: depth + 1))
                }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if child is [String: Any] || child is [Any] {
                    out.append(contentsOf: extractGamesFromJSON(child, pageURL: pageURL, site: site, defaultFloor: defaultFloor, depth: depth + 1))
                }
            }
        }
        return out
    }

    private static func parseJSONProductDict(_ dict: [String: Any], pageURL: URL, site: DMMSite, defaultFloor: DMMFloor) -> DMMOwnedGame? {
        let rawID = string(dict["cid"])
            ?? string(dict["content_id"])
            ?? string(dict["contentId"])
            ?? string(dict["product_id"])
            ?? string(dict["productId"])
            ?? string(dict["sku"])
            ?? extractCIDFromURLString(string(dict["url"]) ?? string(dict["detail_url"]) ?? string(dict["detailUrl"]))
        guard let cid = normalizeProductID(rawID) else { return nil }

        let title = string(dict["title"])
            ?? string(dict["product_name"])
            ?? string(dict["productName"])
            ?? string(dict["name"])
        guard let title else { return nil }

        let detailURL = httpsURL(string(dict["detail_url"]) ?? string(dict["detailUrl"]) ?? string(dict["url"]), relativeTo: pageURL)
        let downloadURL = httpsURL(string(dict["download_url"]) ?? string(dict["downloadUrl"]) ?? string(dict["dl_url"]), relativeTo: pageURL)
        let floorRaw = string(dict["floor"]) ?? string(dict["floor_code"]) ?? string(dict["floorCode"]) ?? string(dict["service"])
        let categoryRaw = string(dict["category"]) ?? string(dict["genre"]) ?? string(dict["media_type"]) ?? string(dict["@type"])
        guard let floor = classifyFloor(floorRaw: floorRaw, category: categoryRaw, url: detailURL ?? downloadURL ?? pageURL, fallback: defaultFloor) else {
            return nil
        }

        let itemSite = (detailURL?.host).flatMap(site(forHost:))
            ?? (downloadURL?.host).flatMap(site(forHost:))
            ?? site

        let maker: String? = {
            if let m = string(dict["maker"]) ?? string(dict["circle"]) ?? string(dict["brand"]) ?? string(dict["developer"]) { return m }
            if let obj = (dict["maker"] as? [String: Any]) ?? (dict["circle"] as? [String: Any]) ?? (dict["brand"] as? [String: Any]) {
                return string(obj["name"]) ?? string(obj["title"])
            }
            return nil
        }()

        let coverRaw: String? = {
            if let direct = string(dict["package_image_url"]) ?? string(dict["image_url"]) ?? string(dict["imageUrl"])
                ?? string(dict["cover_url"]) ?? string(dict["coverUrl"]) ?? string(dict["image"]) {
                return direct
            }
            if let imageObj = (dict["imageURL"] as? [String: Any]) ?? (dict["images"] as? [String: Any]) {
                return string(imageObj["large"]) ?? string(imageObj["main"]) ?? string(imageObj["list"]) ?? string(imageObj["small"])
            }
            return nil
        }()
        let thumbRaw: String? = {
            if let direct = string(dict["thumbnail_url"]) ?? string(dict["thumbnailUrl"]) ?? string(dict["thumb"]) { return direct }
            if let imageObj = (dict["imageURL"] as? [String: Any]) ?? (dict["images"] as? [String: Any]) {
                return string(imageObj["small"]) ?? string(imageObj["list"])
            }
            return nil
        }()
        let cover = normalizeImageURL(coverRaw)
        let thumb = normalizeImageURL(thumbRaw)

        let size = max(0, int64(dict["file_size"]) ?? int64(dict["fileSize"]) ?? int64(dict["size"]) ?? 0)
        let updatedAt = string(dict["update_date"]) ?? string(dict["updatedAt"]) ?? string(dict["release_date"]) ?? string(dict["releaseDate"]) ?? ""
        let purchasedAt = string(dict["purchase_date"]) ?? string(dict["purchasedAt"]) ?? string(dict["order_date"])

        return DMMOwnedGame(
            id: cid,
            title: decodeHTMLEntities(title),
            maker: maker.map(decodeHTMLEntities),
            floor: floor,
            site: itemSite,
            cover: cover ?? thumb,
            thumb: thumb ?? cover,
            fileSize: size,
            updatedAt: updatedAt,
            purchasedAt: purchasedAt,
            detailURL: detailURL ?? storePageURL(productID: cid, site: itemSite, floor: floor),
            downloadURL: downloadURL
        )
    }

    private static func parseLibraryHTMLCards(html: String, pageURL: URL, site: DMMSite, defaultFloor: DMMFloor) -> [DMMOwnedGame] {
        var games: [DMMOwnedGame] = []
        // Match product blocks (<li ...>...</li>, <article ...>...</article>, <div ...data-cid=...>...</div>)
        // or standalone anchors linking to detail/download with a cid.
        let blockPattern = #"<(?:li|article|div|tr)[^>]{0,400}(?:data-cid|data-product-id|cid=|/detail/)[\s\S]{0,3500}?</(?:li|article|div|tr)>"#
        if let regex = try? NSRegularExpression(pattern: blockPattern, options: [.caseInsensitive]) {
            let ns = html as NSString
            let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let snippet = ns.substring(with: match.range)
                if let game = parseHTMLCardSnippet(snippet, pageURL: pageURL, site: site, defaultFloor: defaultFloor) {
                    games.append(game)
                }
            }
        }

        // Also scan anchor tags directly in case cards aren't wrapped cleanly in li/article/div/tr.
        let anchorPattern = #"<a\b([^>]+href=["']([^"']+)["'][^>]*)>([\s\S]{0,800}?)</a>"#
        if let regex = try? NSRegularExpression(pattern: anchorPattern, options: [.caseInsensitive]) {
            let ns = html as NSString
            let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges >= 4 {
                let attrs = ns.substring(with: match.range(at: 1))
                let href = ns.substring(with: match.range(at: 2))
                let inner = ns.substring(with: match.range(at: 3))
                guard let cid = extractCIDFromURLString(href) ?? extractAttribute("data-cid", from: attrs),
                      let normalized = normalizeProductID(cid) else { continue }
                let resolved = httpsURL(href, relativeTo: pageURL)
                guard let floor = classifyFloor(floorRaw: nil, category: nil, url: resolved ?? pageURL, fallback: defaultFloor) else { continue }
                let img = extractImageFromHTML(inner)
                let title = extractAttribute("title", from: attrs)
                    ?? extractAttribute("alt", from: inner)
                    ?? stripTags(inner)
                guard let cleanTitle = string(title), cleanTitle.count >= 2 else { continue }
                let itemSite = resolved?.host.flatMap(self.site(forHost:)) ?? site
                let isDownload = isDownloadLink(resolved)
                games.append(DMMOwnedGame(
                    id: normalized,
                    title: decodeHTMLEntities(cleanTitle),
                    maker: nil,
                    floor: floor,
                    site: itemSite,
                    cover: img,
                    thumb: img,
                    fileSize: 0,
                    updatedAt: "",
                    purchasedAt: nil,
                    detailURL: isDownload ? storePageURL(productID: normalized, site: itemSite, floor: floor) : (resolved ?? storePageURL(productID: normalized, site: itemSite, floor: floor)),
                    downloadURL: isDownload ? resolved : nil
                ))
            }
        }
        return games
    }

    private static func parseHTMLCardSnippet(_ snippet: String, pageURL: URL, site: DMMSite, defaultFloor: DMMFloor) -> DMMOwnedGame? {
        let cidRaw = extractAttribute("data-cid", from: snippet)
            ?? extractAttribute("data-product-id", from: snippet)
            ?? extractCIDFromURLString(snippet)
        guard let cid = normalizeProductID(cidRaw) else { return nil }

        let floorAttr = extractAttribute("data-floor", from: snippet) ?? extractAttribute("data-service", from: snippet)
        let catAttr = extractAttribute("data-category", from: snippet) ?? extractAttribute("data-genre", from: snippet)

        let links = extractAllHrefs(in: snippet, relativeTo: pageURL)
        let detailURL = links.first { ($0.path.contains("/detail/") || $0.absoluteString.contains("cid=\(cid)")) && !isDownloadLink($0) }
        let downloadURL = links.first { isDownloadLink($0) }

        guard let floor = classifyFloor(floorRaw: floorAttr, category: catAttr, url: detailURL ?? downloadURL ?? pageURL, fallback: defaultFloor) else {
            return nil
        }

        let title = extractFirstMatch(pattern: #"class=["'][^"']*(?:title|name)[^"']*["'][^>]*>([\s\S]{1,300}?)</"#, in: snippet).flatMap(stripTags)
            ?? extractAttribute("data-title", from: snippet)
            ?? extractAttribute("alt", from: snippet)
            ?? extractAttribute("title", from: snippet)
        guard let cleanTitle = string(title) else { return nil }

        let maker = extractFirstMatch(pattern: #"class=["'][^"']*(?:maker|circle|brand)[^"']*["'][^>]*>([\s\S]{1,200}?)</"#, in: snippet).flatMap(stripTags)
        let cover = extractImageFromHTML(snippet)
        let date = extractFirstMatch(pattern: #"(\d{4}[-/]\d{2}[-/]\d{2})"#, in: snippet)
        let itemSite = (detailURL?.host).flatMap(self.site(forHost:)) ?? (downloadURL?.host).flatMap(self.site(forHost:)) ?? site

        return DMMOwnedGame(
            id: cid,
            title: decodeHTMLEntities(cleanTitle),
            maker: maker.map(decodeHTMLEntities),
            floor: floor,
            site: itemSite,
            cover: cover,
            thumb: cover,
            fileSize: 0,
            updatedAt: date ?? "",
            purchasedAt: date,
            detailURL: detailURL ?? storePageURL(productID: cid, site: itemSite, floor: floor),
            downloadURL: downloadURL
        )
    }

    // MARK: DMM Game Player v5 API Parsing

    /// Parses DMM Game Player v5 (`/v5/mygame` or `/v5/list`) JSON responses.
    /// Recognizes error code 801 (country not allowed) and throws `DMMAPIError.regionRestricted`.
    static func parseGamePlayerLibrary(_ data: Data, site: DMMSite = .dmm) throws -> [DMMOwnedGame] {
        guard data.count < 64 << 20, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DMMAPIError.invalid("gameplayer-json")
        }
        if let code = int(obj["result_code"]) ?? int(obj["error_code"]) ?? int(obj["code"]) {
            if code == 801 {
                throw DMMAPIError.regionRestricted(regionHint)
            }
            if code == 100 || code == 101 || code == 102 || code == 200 || code == 201 || code == 401 {
                throw DMMAPIError.sessionExpired
            }
            if code != 0 && code != 1000 && code != 2000 && obj["data"] == nil {
                throw DMMAPIError.invalid("gameplayer-code-\(code)")
            }
        }
        let rows: [[String: Any]]
        if let list = obj["data"] as? [[String: Any]] {
            rows = list
        } else if let dataObj = obj["data"] as? [String: Any],
                  let list = (dataObj["list"] as? [[String: Any]]) ?? (dataObj["mygames"] as? [[String: Any]]) ?? (dataObj["games"] as? [[String: Any]]) {
            rows = list
        } else if let list = (obj["list"] as? [[String: Any]]) ?? (obj["games"] as? [[String: Any]]) {
            rows = list
        } else {
            return []
        }

        var games: [DMMOwnedGame] = []
        var seen = Set<String>()
        for row in rows {
            let rawID = string(row["product_id"]) ?? string(row["cid"]) ?? string(row["content_id"]) ?? string(row["id"])
            guard let cid = normalizeProductID(rawID), seen.insert(cid).inserted else { continue }
            let title = string(row["title"]) ?? string(row["name"]) ?? cid
            let maker = string(row["maker"]) ?? string(row["developer"]) ?? string(row["brand"])
            let cover = normalizeImageURL(string(row["package_image_url"]) ?? string(row["image_url"]) ?? string(row["cover_url"]))
            let thumb = normalizeImageURL(string(row["thumbnail_url"]) ?? string(row["icon_url"]))
            let size = max(0, int64(row["file_size"]) ?? int64(row["size"]) ?? 0)
            let updatedAt = string(row["update_date"]) ?? string(row["release_date"]) ?? ""
            let purchasedAt = string(row["purchase_date"]) ?? string(row["registered_date"])
            let detailURL = httpsURL(string(row["detail_url"]) ?? string(row["store_url"]))
            let itemSite: DMMSite = (string(row["site"])?.lowercased() == "fanza" || detailURL?.host.map(isDMMCoJpHost) == true) ? .fanza : site
            games.append(DMMOwnedGame(
                id: cid,
                title: title,
                maker: maker,
                floor: .gameplayer,
                site: itemSite,
                cover: cover ?? thumb,
                thumb: thumb ?? cover,
                fileSize: size,
                updatedAt: updatedAt,
                purchasedAt: purchasedAt,
                detailURL: detailURL ?? storePageURL(productID: cid, site: itemSite, floor: .gameplayer),
                downloadURL: nil
            ))
        }
        return games.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // MARK: Download Page Parsing (Direct, Multi-part, Serials, SoftDenchi, Game Player)

    static func parseDownloadPage(html: String, pageURL: URL, productID: String, floor: DMMFloor) -> DMMDownloadPlan {
        let lower = html.lowercased()
        let serials = parseSerialNumbers(html: html)
        let files = parseDownloadFiles(html: html, pageURL: pageURL)

        let hasSoftDenchi = lower.contains("softdenchi") || lower.contains("ソフト電池") || lower.contains("sdenchi") || lower.contains(".sde")
        let hasGamePlayer = lower.contains("dmmgameplayer://")
            || lower.contains("dmm game player")
            || lower.contains("dmmgameplayer")
            || (floor == .gameplayer && files.isEmpty)

        if !files.isEmpty {
            if hasSoftDenchi {
                return DMMDownloadPlan(
                    productID: productID,
                    files: files,
                    serialNumbers: serials,
                    protection: .softDenchi,
                    interactiveURL: pageURL,
                    note: "This title uses SoftDenchi DRM. Madeira can download the installer and show your activation key, though SoftDenchi activation may require additional Windows runtime setup."
                )
            }
            return DMMDownloadPlan(
                productID: productID,
                files: files,
                serialNumbers: serials,
                protection: .direct,
                interactiveURL: pageURL,
                note: nil
            )
        }

        if hasGamePlayer {
            return DMMDownloadPlan(
                productID: productID,
                files: [],
                serialNumbers: serials,
                protection: .gamePlayer,
                interactiveURL: pageURL,
                note: "This title is distributed through DMM Game Player rather than a standalone archive. Use the web page to check whether a direct PC archive is offered for your purchase."
            )
        }

        if hasSoftDenchi {
            return DMMDownloadPlan(
                productID: productID,
                files: [],
                serialNumbers: serials,
                protection: .softDenchi,
                interactiveURL: pageURL,
                note: "This title requires SoftDenchi activation or web confirmation before downloading. Open the authenticated download page to confirm and download."
            )
        }

        return DMMDownloadPlan(
            productID: productID,
            files: [],
            serialNumbers: serials,
            protection: .browserConfirmation,
            interactiveURL: pageURL,
            note: "This title requires interactive confirmation on FANZA / DMM before the download link is issued. Open the authenticated download page in Madeira to start the download."
        )
    }

    static func parseDownloadFiles(html: String, pageURL: URL) -> [DMMDownloadFile] {
        var candidates: [(part: Int?, url: URL, filename: String?)] = []
        var seen = Set<String>()

        for raw in extractQuotedValues(html) {
            let unescaped = raw.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "&amp;", with: "&")
            guard let url = httpsURL(unescaped, relativeTo: pageURL),
                  isDownloadLink(url),
                  let host = url.host?.lowercased(),
                  isAllowedHost(host) || host.hasSuffix(".dmm.co.jp") || host.hasSuffix(".dmm.com") || host.contains("dmm") else { continue }
            guard seen.insert(url.absoluteString).inserted else { continue }
            let part = detectPartNumber(in: url)
            let last = url.lastPathComponent
            let name = (!last.isEmpty && !last.hasSuffix(".html") && !last.hasSuffix(".php") && last.contains(".")) ? last : nil
            candidates.append((part, url, name))
        }

        // Sort numbered parts ascending; if we have both numbered and unnumbered, prefer the numbered set when count > 1.
        let numbered = candidates.filter { $0.part != nil }.sorted { ($0.part ?? 0) < ($1.part ?? 0) }
        let chosen = numbered.count > 1 ? numbered : candidates
        return chosen.enumerated().map { idx, item in
            let partNum: Int? = chosen.count > 1 ? (item.part ?? (idx + 1)) : item.part
            return DMMDownloadFile(partNumber: partNum, filename: item.filename, url: item.url)
        }
    }

    static func parseSerialNumbers(html: String) -> [DMMSerialNumber] {
        var results: [DMMSerialNumber] = []
        var seenValues = Set<String>()

        func add(label: String, value: String) {
            let cleanLabel = decodeHTMLEntities(label).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanValue = decodeHTMLEntities(value).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanValue.isEmpty, cleanValue.count >= 6, cleanValue.count <= 128,
                  !cleanValue.lowercased().contains("http"),
                  seenValues.insert(cleanValue).inserted else { return }
            results.append(DMMSerialNumber(label: cleanLabel.isEmpty ? "Serial key" : cleanLabel, value: cleanValue))
        }

        // 1. Table rows (<th>Serial...</th><td>KEY</td>) and definition lists (<dt>...</dt><dd>...</dd>)
        let rowPatterns = [
            #"<tr[^>]*>[\s\S]{0,400}?<th[^>]*>([\s\S]{1,160}?)</th>[\s\S]{0,200}?<td[^>]*>([\s\S]{1,260}?)</td>[\s\S]{0,200}?</tr>"#,
            #"<dt[^>]*>([\s\S]{1,160}?)</dt>[\s\S]{0,120}?<dd[^>]*>([\s\S]{1,260}?)</dd>"#,
        ]
        for pattern in rowPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let ns = html as NSString
            for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 3 {
                guard let label = stripTags(ns.substring(with: match.range(at: 1))),
                      let val = stripTags(ns.substring(with: match.range(at: 2))) else { continue }
                let low = label.lowercased()
                if low.contains("serial") || low.contains("license") || low.contains("activation") || low.contains("product key")
                    || label.contains("シリアル") || label.contains("ライセンス") || label.contains("認証キー") || label.contains("プロダクトキー") {
                    add(label: label, value: val)
                }
            }
        }

        // 2. Embedded JSON keys: "serial_code": "...", "license_key": "...", "activationKey": "..."
        let jsonKeyPattern = #""(serial(?:_?(?:code|key|number|no))?|license_?key|activation_?key|product_?key)"\s*:\s*"([^"\\]{6,128})""#
        if let regex = try? NSRegularExpression(pattern: jsonKeyPattern, options: [.caseInsensitive]) {
            let ns = html as NSString
            for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 3 {
                let key = ns.substring(with: match.range(at: 1))
                let val = ns.substring(with: match.range(at: 2))
                add(label: key, value: val)
            }
        }

        return results
    }

    static func isDownloadLink(_ url: URL?) -> Bool {
        guard let url else { return false }
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()
        if downloadExtensions.contains(ext) { return true }
        if path.contains("/download/") || path.contains("/dl/") || path.contains("file_download")
            || path.contains("pcgame_download") || path.contains("download.php") {
            if !path.hasSuffix(".html") && !path.hasSuffix("/mylibrary/") { return true }
        }
        return false
    }

    private static func detectPartNumber(in url: URL) -> Int? {
        let lower = url.lastPathComponent.lowercased()
        // .001, .002, ...
        if let extNum = Int(url.pathExtension), extNum > 0, url.pathExtension.count == 3 {
            return extNum
        }
        // .part1.exe / .part02.rar / _part2.zip
        if let raw = extractFirstMatch(pattern: #"(?:part|vol|disc|disk|split)[._-]?0*(\d+)"#, in: lower), let n = Int(raw), n > 0 {
            return n
        }
        // Query parameters: part=1, number=2, vol=3, file_no=1
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false), let items = comps.queryItems {
            for item in items where ["part", "number", "vol", "file_no", "no", "index"].contains(item.name.lowercased()) {
                if let v = item.value, let n = Int(v), n > 0 { return n }
            }
        }
        return nil
    }

    // MARK: Download Filename & Response Validation

    static func suggestedFilename(contentDisposition: String?, responseURL: URL?, fallbackProductID: String) -> String {
        if let cd = contentDisposition {
            if let range = cd.range(of: "filename*=", options: .caseInsensitive) {
                var raw = String(cd[range.upperBound...]).split(separator: ";").first.map(String.init) ?? ""
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if let quote2 = raw.range(of: "''") {
                    let encoded = String(raw[quote2.upperBound...])
                    if let decoded = encoded.removingPercentEncoding, !decoded.isEmpty {
                        return (decoded as NSString).lastPathComponent
                    }
                }
            }
            if let range = cd.range(of: "filename=", options: .caseInsensitive) {
                var raw = String(cd[range.upperBound...]).split(separator: ";").first.map(String.init) ?? ""
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if !raw.isEmpty { return (raw as NSString).lastPathComponent }
            }
        }
        if let name = responseURL?.lastPathComponent, !name.isEmpty, !name.hasSuffix(".html"), !name.hasSuffix(".php") {
            return name
        }
        return "\(fallbackProductID).zip"
    }

    static func validateDownloadedFile(at url: URL, filename: String, responseURL: URL?, contentType: String?) throws {
        if let responseURL, isLoginURL(responseURL) {
            throw DMMAPIError.sessionExpired
        }
        let lowerName = filename.lowercased()
        let lowerPath = responseURL?.path.lowercased() ?? ""
        if lowerName.contains("not-available-in-your-region") || lowerPath.contains("not-available-in-your-region") {
            throw DMMAPIError.regionRestricted(regionHint)
        }
        if let contentType, contentType.lowercased().contains("text/html") {
            throw DMMAPIError.htmlDownloadResponse
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 2048)) ?? Data()
        var slice = sample[...]
        if slice.starts(with: [0xEF, 0xBB, 0xBF]) { slice = slice.dropFirst(3) }
        while let first = slice.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            slice = slice.dropFirst()
        }
        let prefix = String(decoding: slice.prefix(128), as: UTF8.self).lowercased()
        if prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") {
            if isRegionBlocked(status: 200, body: sample, finalURL: responseURL) {
                throw DMMAPIError.regionRestricted(regionHint)
            }
            throw DMMAPIError.htmlDownloadResponse
        }
    }

    // MARK: HTML & Script Extraction Helpers

    private static func extractCIDFromURLString(_ text: String?) -> String? {
        guard let text else { return nil }
        for pattern in [
            #"(?:[/?&=]|/)cid=([A-Za-z0-9_-]{3,64})"#,
            #"/detail/(?:=/cid=)?([A-Za-z0-9_-]{3,64})(?:/|\?|$|"|')"#,
            #"product_id=([A-Za-z0-9_-]{3,64})"#,
        ] {
            if let match = extractFirstMatch(pattern: pattern, in: text),
               let normalized = normalizeProductID(match) {
                return normalized
            }
        }
        return nil
    }

    private static func extractScriptContent(html: String, marker: String) -> String? {
        guard let markerRange = html.range(of: marker, options: .caseInsensitive) else { return nil }
        guard let gt = html[markerRange.upperBound...].firstIndex(of: ">") else { return nil }
        let start = html.index(after: gt)
        guard let end = html[start...].range(of: "</script>", options: .caseInsensitive) else { return nil }
        return String(html[start..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractAllScripts(html: String, marker: String) -> [String] {
        var results: [String] = []
        var cursor = html.startIndex
        while let markerRange = html[cursor...].range(of: marker, options: .caseInsensitive),
              let gt = html[markerRange.upperBound...].firstIndex(of: ">") {
            let start = html.index(after: gt)
            guard let end = html[start...].range(of: "</script>", options: .caseInsensitive) else { break }
            results.append(String(html[start..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            cursor = end.upperBound
        }
        return results
    }

    private static func extractAssignedJSON(html: String, marker: String) -> String? {
        guard let range = html.range(of: marker) else { return nil }
        guard let eq = html[range.upperBound...].firstIndex(of: "=") else { return nil }
        var idx = html.index(after: eq)
        while idx < html.endIndex && html[idx].isWhitespace { idx = html.index(after: idx) }
        guard idx < html.endIndex, html[idx] == "{" || html[idx] == "[" else { return nil }
        let openChar = html[idx]
        let closeChar: Character = openChar == "{" ? "}" : "]"
        var depth = 0
        var inString = false
        var escaped = false
        var cur = idx
        while cur < html.endIndex {
            let ch = html[cur]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                if ch == "\"" { inString = true }
                else if ch == openChar { depth += 1 }
                else if ch == closeChar {
                    depth -= 1
                    if depth == 0 {
                        return String(html[idx...cur])
                    }
                }
            }
            cur = html.index(after: cur)
        }
        return nil
    }

    private static func extractAllHrefs(in html: String, relativeTo base: URL) -> [URL] {
        var out: [URL] = []
        guard let regex = try? NSRegularExpression(pattern: #"href=["']([^"']+)["']"#, options: [.caseInsensitive]) else { return out }
        let ns = html as NSString
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 2 {
            let raw = ns.substring(with: match.range(at: 1)).replacingOccurrences(of: "&amp;", with: "&")
            if let url = httpsURL(raw, relativeTo: base) { out.append(url) }
        }
        return out
    }

    private static func extractImageFromHTML(_ html: String) -> URL? {
        for attr in ["data-original", "data-src", "src"] {
            let pattern = #"<img\b[^>]*\b"# + attr + #"=["']([^"']+)["']"#
            if let raw = extractFirstMatch(pattern: pattern, in: html),
               let url = normalizeImageURL(raw) {
                return url
            }
        }
        return nil
    }

    private static func extractAttribute(_ name: String, from html: String) -> String? {
        let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"=["']([^"']+)["']"#
        return extractFirstMatch(pattern: pattern, in: html).map(decodeHTMLEntities)
    }

    private static func extractFirstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else { return nil }
        let raw = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func extractQuotedValues(_ text: String) -> [String] {
        var values: [String] = []
        for quote in [Character("\""), Character("'")] {
            var start: String.Index?
            var index = text.startIndex
            while index < text.endIndex {
                if text[index] == quote {
                    if let open = start {
                        let s = String(text[open..<index])
                        if s.count >= 6 && s.count <= 2048 { values.append(s) }
                        start = nil
                    } else {
                        start = text.index(after: index)
                    }
                }
                index = text.index(after: index)
            }
        }
        return values
    }

    private static func stripTags(_ html: String) -> String? {
        var out = ""
        var inTag = false
        for ch in html {
            if ch == "<" { inTag = true }
            else if ch == ">" { inTag = false }
            else if !inTag { out.append(ch) }
        }
        let decoded = decodeHTMLEntities(out)
        let normalized = decoded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}

/// Keychain storage for FANZA / DMM session cookies: device-only, never synchronised.
enum DMMSessionStore {
    private static let service = "madeira.dmm.session"
    private static let account = "madeira.dmm.session"

    static func load() -> DMMSession? {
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
        return try? JSONDecoder().decode(DMMSession.self, from: data)
    }

    @discardableResult static func save(_ session: DMMSession) -> Bool {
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

/// URLSession delegate that stops on HTTP 3xx redirects so we enforce domain-scoped cookies
/// on every hop and detect login/download redirects cleanly.
private final class DMMNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor DMMAPI {
    static let shared = DMMAPI()
    static let fanzaLoginURL = DMMSite.fanza.loginURL
    static let dmmLoginURL = DMMSite.dmm.loginURL
    static let gamePlayerMyGameURL = URL(string: "https://apidgp-gameplayer.games.dmm.com/v5/mygame")!
    static let gamePlayerListURL = URL(string: "https://apidgp-gameplayer.games.dmm.com/v5/list")!

    private var session: DMMSession? = DMMSessionStore.load()
    private let noRedirectSession: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        self.noRedirectSession = URLSession(configuration: config, delegate: DMMNoRedirectDelegate(), delegateQueue: nil)
    }

    var signedIn: Bool { session != nil }
    var activeSite: DMMSite { session?.site ?? .fanza }
    var accountLabel: String? { session?.accountLabel }
    var currentCookies: [DMMSessionCookie] { session?.cookies ?? [] }

    /// Validates cookies captured from the private WKWebView and saves the session in Keychain.
    func signIn(cookies rawCookies: [DMMSessionCookie], site: DMMSite) async throws -> String {
        let filtered = DMMFormat.filterCookies(rawCookies)
        guard !filtered.isEmpty else { throw DMMAPIError.sessionExpired }

        let (data, status, finalURL, _) = try await fetchFollowingDMMRedirects(url: site.myLibraryURL, cookies: filtered)
        if let finalURL, DMMFormat.isLoginURL(finalURL) {
            throw DMMAPIError.sessionExpired
        }
        if DMMFormat.isRegionBlocked(status: status, body: data, finalURL: finalURL) {
            throw DMMAPIError.regionRestricted(DMMFormat.regionHint)
        }
        if status == 401 { throw DMMAPIError.sessionExpired }
        guard (200..<300).contains(status) else { throw DMMAPIError.http(status) }

        let hasFanza = !DMMFormat.cookies(for: .fanza, in: filtered).isEmpty
        let hasDMM = !DMMFormat.cookies(for: .dmm, in: filtered).isEmpty
        let label = (hasFanza && hasDMM) ? "FANZA / DMM" : site.displayName
        let newSession = DMMSession(site: site, accountLabel: label, cookies: filtered)
        guard DMMSessionStore.save(newSession) else { throw DMMAPIError.invalid("keychain") }
        session = newSession
        return label
    }

    func signOut() {
        DMMSessionStore.delete()
        session = nil
    }

    func accountName() async -> String? {
        guard let current = session else { return nil }
        do {
            let (data, status, finalURL, _) = try await fetchFollowingDMMRedirects(url: current.site.myLibraryURL, cookies: current.cookies)
            if let finalURL, DMMFormat.isLoginURL(finalURL) { return nil }
            if status == 401 { return nil }
            if DMMFormat.isRegionBlocked(status: status, body: data, finalURL: finalURL) {
                return current.accountLabel
            }
            guard (200..<300).contains(status) else { return current.accountLabel }
            return current.accountLabel
        } catch {
            return current.accountLabel
        }
    }

    /// Syncs owned Windows PC games from FANZA (`dmm.co.jp`) and DMM (`dmm.com`) web libraries
    /// plus an optional DMM Game Player v5 check that degrades gracefully on geo-block (403/801).
    func ownedGames() async throws -> DMMLibrarySyncResult {
        guard let current = session else { throw DMMAPIError.signedOut }

        var sitesToQuery: [DMMSite] = [current.site]
        let sibling: DMMSite = current.site == .fanza ? .dmm : .fanza
        if !DMMFormat.cookies(for: sibling, in: current.cookies).isEmpty {
            sitesToQuery.append(sibling)
        }

        var merged: [String: DMMOwnedGame] = [:]
        var anyWebSuccess = false
        var authFailures = 0
        var regionNotice: String?

        func mergeGames(_ incoming: [DMMOwnedGame]) {
            for game in incoming {
                if var existing = merged[game.id] {
                    if existing.title == existing.id && game.title != game.id { existing.title = game.title }
                    if existing.maker == nil { existing.maker = game.maker }
                    if existing.cover == nil { existing.cover = game.cover }
                    if existing.thumb == nil { existing.thumb = game.thumb }
                    if existing.fileSize == 0 && game.fileSize > 0 { existing.fileSize = game.fileSize }
                    if existing.updatedAt.isEmpty { existing.updatedAt = game.updatedAt }
                    if existing.purchasedAt == nil { existing.purchasedAt = game.purchasedAt }
                    if existing.detailURL == nil { existing.detailURL = game.detailURL }
                    if existing.downloadURL == nil { existing.downloadURL = game.downloadURL }
                    merged[game.id] = existing
                } else {
                    merged[game.id] = game
                }
            }
        }

        for site in sitesToQuery {
            for page in site.libraryPages {
                try Task.checkCancellation()
                do {
                    let (data, status, finalURL, _) = try await fetchFollowingDMMRedirects(url: page.url, cookies: current.cookies)
                    if let finalURL, DMMFormat.isLoginURL(finalURL) {
                        authFailures += 1
                        continue
                    }
                    if DMMFormat.isRegionBlocked(status: status, body: data, finalURL: finalURL) {
                        regionNotice = DMMFormat.regionHint
                        continue
                    }
                    if status == 401 {
                        authFailures += 1
                        continue
                    }
                    guard (200..<300).contains(status) else { continue }
                    anyWebSuccess = true
                    let html = String(decoding: data.prefix(2 * 1024 * 1024), as: UTF8.self)
                    let parsed = DMMFormat.parseLibraryPage(html: html, pageURL: finalURL ?? page.url, site: site, defaultFloor: page.floor)
                    mergeGames(parsed)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue
                }
            }
        }

        // Optional DMM Game Player v5 check: gracefully handles geo-block (HTTP 403 / code 801)
        // without failing or discarding web library games.
        let gpResult = await fetchGamePlayerGames(cookies: current.cookies, site: current.site)
        if !gpResult.games.isEmpty {
            anyWebSuccess = true
            mergeGames(gpResult.games)
        }
        if let gpRegion = gpResult.regionNotice, regionNotice == nil {
            regionNotice = gpRegion
        }

        if !anyWebSuccess {
            if let regionNotice {
                throw DMMAPIError.regionRestricted(regionNotice)
            }
            if authFailures > 0 {
                throw DMMAPIError.sessionExpired
            }
        }

        let sorted = merged.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return DMMLibrarySyncResult(games: sorted, regionNotice: regionNotice)
    }

    private func fetchGamePlayerGames(cookies: [DMMSessionCookie], site: DMMSite) async -> DMMLibrarySyncResult {
        for endpoint in [Self.gamePlayerMyGameURL, Self.gamePlayerListURL] {
            do {
                let (data, status, finalURL, _) = try await fetchFollowingDMMRedirects(
                    url: endpoint,
                    cookies: cookies,
                    accept: "application/json"
                )
                if DMMFormat.isRegionBlocked(status: status, body: data, finalURL: finalURL) {
                    return DMMLibrarySyncResult(games: [], regionNotice: DMMFormat.regionHint)
                }
                guard (200..<300).contains(status) else { continue }
                let games = try DMMFormat.parseGamePlayerLibrary(data, site: site)
                if !games.isEmpty {
                    return DMMLibrarySyncResult(games: games, regionNotice: nil)
                }
            } catch DMMAPIError.regionRestricted(let msg) {
                return DMMLibrarySyncResult(games: [], regionNotice: msg ?? DMMFormat.regionHint)
            } catch {
                continue
            }
        }
        return DMMLibrarySyncResult(games: [], regionNotice: nil)
    }

    /// Resolves download files, serial/activation keys, and DRM/browser confirmation status for a title.
    func resolveDownload(for game: DMMOwnedGame) async throws -> DMMDownloadPlan {
        guard let current = session else { throw DMMAPIError.signedOut }
        guard let cid = DMMFormat.normalizeProductID(game.id) else { throw DMMAPIError.invalid("product-id") }

        // If we already have a direct archive/installer URL, still probe detail page best-effort for serial keys.
        if let directURL = game.downloadURL, DMMFormat.isDownloadLink(directURL) {
            var serials: [DMMSerialNumber] = []
            if let detailURL = game.detailURL,
               let (data, status, _, _) = try? await fetchFollowingDMMRedirects(url: detailURL, cookies: current.cookies),
               (200..<300).contains(status) {
                let html = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
                serials = DMMFormat.parseSerialNumbers(html: html)
            }
            return DMMDownloadPlan(
                productID: cid,
                files: [DMMDownloadFile(partNumber: nil, filename: nil, url: directURL)],
                serialNumbers: serials,
                protection: .direct,
                interactiveURL: game.detailURL,
                note: nil
            )
        }

        guard let targetURL = game.downloadURL ?? game.detailURL ?? DMMFormat.storePageURL(productID: cid, site: game.site, floor: game.floor) else {
            throw DMMAPIError.noDownload
        }

        let (data, status, finalURL, response) = try await fetchFollowingDMMRedirects(url: targetURL, cookies: current.cookies)
        if let finalURL, DMMFormat.isLoginURL(finalURL) { throw DMMAPIError.sessionExpired }
        if DMMFormat.isRegionBlocked(status: status, body: data, finalURL: finalURL) {
            throw DMMAPIError.regionRestricted(DMMFormat.regionHint)
        }
        if status == 401 { throw DMMAPIError.sessionExpired }
        if status == 404 { throw DMMAPIError.noDownload }
        guard (200..<300).contains(status) else { throw DMMAPIError.http(status) }

        let contentType = response?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let disposition = response?.value(forHTTPHeaderField: "Content-Disposition")
        if disposition?.lowercased().contains("attachment") == true
            || contentType.contains("application/zip")
            || contentType.contains("application/octet-stream")
            || contentType.contains("application/x-7z-compressed") {
            let direct = finalURL ?? targetURL
            let name = DMMFormat.suggestedFilename(contentDisposition: disposition, responseURL: direct, fallbackProductID: cid)
            return DMMDownloadPlan(
                productID: cid,
                files: [DMMDownloadFile(partNumber: nil, filename: name, url: direct)],
                serialNumbers: [],
                protection: .direct,
                interactiveURL: targetURL,
                note: nil
            )
        }

        let html = String(decoding: data.prefix(1024 * 1024), as: UTF8.self)
        return DMMFormat.parseDownloadPage(html: html, pageURL: finalURL ?? targetURL, productID: cid, floor: game.floor)
    }

    /// Creates an authenticated URLRequest for downloading one FANZA / DMM file with strict
    /// domain + HTTPS cookie scoping.
    func downloadRequest(for url: URL, site: DMMSite) throws -> (URLRequest, [DMMSessionCookie]) {
        guard let current = session else { throw DMMAPIError.signedOut }
        guard url.scheme?.lowercased() == "https" else { throw DMMAPIError.unsupportedRedirect }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.\(site.rootDomain)/", forHTTPHeaderField: "Referer")
        if let header = DMMFormat.cookieHeader(for: url, cookies: current.cookies) {
            req.setValue(header, forHTTPHeaderField: "Cookie")
        }
        return (req, current.cookies)
    }

    private func fetchFollowingDMMRedirects(
        url startURL: URL,
        cookies: [DMMSessionCookie],
        accept: String = "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
        maxRedirects: Int = 6
    ) async throws -> (Data, Int, URL?, HTTPURLResponse?) {
        var currentURL = startURL
        for _ in 0...maxRedirects {
            var req = URLRequest(url: currentURL, timeoutInterval: 30)
            req.httpMethod = "GET"
            req.setValue("Madeira", forHTTPHeaderField: "User-Agent")
            req.setValue(accept, forHTTPHeaderField: "Accept")
            req.setValue("ja,en-US;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            if let header = DMMFormat.cookieHeader(for: currentURL, cookies: cookies) {
                req.setValue(header, forHTTPHeaderField: "Cookie")
            }
            let (data, response) = try await noRedirectSession.data(for: req)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if (300..<400).contains(status),
               let rawLocation = http?.value(forHTTPHeaderField: "Location"),
               let nextURL = URL(string: rawLocation, relativeTo: currentURL)?.absoluteURL {
                if DMMFormat.isLoginURL(nextURL) {
                    return (data, status, nextURL, http)
                }
                guard nextURL.scheme?.lowercased() == "https",
                      let nextHost = nextURL.host?.lowercased(),
                      DMMFormat.isAllowedHost(nextHost) else {
                    return (data, status, nextURL, http)
                }
                currentURL = nextURL
                continue
            }
            return (data, status, http?.url ?? currentURL, http)
        }
        throw DMMAPIError.unsupportedRedirect
    }
}

enum DMMLog {
    static func event(_ message: String) { LogStore.shared.log(message) }
}
