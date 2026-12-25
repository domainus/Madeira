// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import Security

// DLsite Play v4 + download v3 API: the account's owned Windows PC games, metadata,
// cover artwork, and authenticated download resolution (direct archive, multi-part
// split archive, or serial-required download). Authentication uses an interactive
// web sign-in in a private WKWebView so the player handles any 2FA or verification
// directly; the resulting DLsite session cookies are kept in the device Keychain.

enum DLsiteAPIError: LocalizedError {
    case signedOut
    case sessionExpired
    case regionRestricted
    case htmlDownloadResponse
    case http(Int)
    case invalid(String)
    case noDownload
    case unsupportedRedirect

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to DLsite in Settings › DLsite."
        case .sessionExpired: return "Your DLsite session expired. Sign in to DLsite again in Settings › DLsite."
        case .regionRestricted: return "DLsite restricted access to this work from your region."
        case .htmlDownloadResponse: return "DLsite returned a web page instead of the game download. Check your sign-in and regional access on DLsite."
        case .http(let code): return "DLsite answered with an error (HTTP \(code)). Try again later."
        case .invalid(let what): return "DLsite sent something Madeira could not read (\(what))."
        case .noDownload: return "This work has no Windows download available on DLsite."
        case .unsupportedRedirect: return "DLsite redirected this download to a page Madeira cannot download automatically."
        }
    }

    /// A short code for the log.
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

/// An owned DLsite Windows PC work in the player's library.
struct DLsiteOwnedWork: Codable, Identifiable, Hashable, Sendable {
    /// Product ID such as "RJ01234567", "VJ012345", or "BJ012345".
    var id: String
    var title: String
    var maker: String?
    /// DLsite work_type code ("RPG", "ADV", "ACN", "SLN", "SOF", ...).
    var workType: String
    var cover: URL?
    var thumb: URL?
    /// PC archive byte size reported by DLsite, 0 when unknown.
    var pcFileSize: Int64
    /// Last release or upgrade timestamp, used to detect updates.
    var updatedAt: String
    var purchasedAt: String?
    var ageCategory: String?
    var storeURL: URL?
}

/// One downloadable file in a DLsite download plan (direct or one split part).
struct DLsiteDownloadFile: Equatable, Sendable {
    /// nil for a single direct download; 1-based part number for split downloads.
    var partNumber: Int?
    var url: URL
}

/// A serial number shown on DLsite's serial download page. Never logged.
struct DLsiteSerialNumber: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var label: String
    var value: String
    var description: String { "\(label): <redacted>" }
    var debugDescription: String { "DLsiteSerialNumber(label: \(label), value: <redacted>)" }
}

/// Resolved download plan for a DLsite work.
struct DLsiteDownloadPlan: Equatable, Sendable {
    var workID: String
    var files: [DLsiteDownloadFile]
    var serialNumbers: [DLsiteSerialNumber]
}

/// Classification of the redirect returned by /api/v3/download?workno=...
enum DLsiteDownloadResolution: Equatable, Sendable {
    case direct(URL)
    case split(URL)
    case serial(URL)
    case unknown(URL)
}

/// One persisted DLsite session cookie kept in the Keychain.
struct DLsiteSessionCookie: Codable, Equatable, Sendable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Date?
    var secure: Bool
    var httpOnly: Bool
}

struct DLsiteSession: Codable, Equatable, Sendable {
    var customerID: String
    var cookies: [DLsiteSessionCookie]
}

enum DLsiteFormat {
    static let allowedHosts: Set<String> = ["www.dlsite.com", "login.dlsite.com", "play.dlsite.com"]
    static let cookieDomains: Set<String> = ["dlsite.com", "www.dlsite.com", "login.dlsite.com", "play.dlsite.com"]

    /// DLsite work_type codes for PC games and Windows software.
    static let pcGameWorkTypes: Set<String> = [
        "ACN", "ADV", "DNV", "ETC", "GAM", "PZL", "QIZ", "RPG", "SLN", "SOF", "STG", "TBL", "TOL", "TYP",
    ]
    /// DLsite work_type codes that are definitely non-game media (comics, audio, video, novels).
    static let nonGameWorkTypes: Set<String> = [
        "3DC", "AVI", "CG", "ET3", "ICG", "IMG", "KSV", "MNG", "MOV", "MUS", "NOV", "NRE", "PDF", "SCM", "SOU", "TXT", "VCM", "WBM",
    ]

    static func isPCGameWorkType(_ code: String, hasPCContent: Bool? = nil) -> Bool {
        let upper = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if pcGameWorkTypes.contains(upper) { return true }
        if nonGameWorkTypes.contains(upper) { return false }
        return hasPCContent == true
    }

    static func isValidWorkID(_ raw: String) -> Bool {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard id.count >= 6, id.count <= 16 else { return false }
        let prefix = id.prefix(2)
        guard prefix == "RJ" || prefix == "VJ" || prefix == "BJ" else { return false }
        return id.dropFirst(2).allSatisfy(\.isNumber)
    }

    static func storePageURL(workID: String, ageCategory: String? = nil) -> URL? {
        guard isValidWorkID(workID) else { return nil }
        let section = ageCategory?.lowercased() == "r18" ? "maniax" : "home"
        return URL(string: "https://www.dlsite.com/\(section)/work/=/product_id/\(workID.uppercased()).html")
    }

    /// Normalizes DLsite image URLs, including scheme-relative `//img.dlsite.jp/...` URLs.
    static func normalizeImageURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let full = trimmed.hasPrefix("//") ? "https:" + trimmed : trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        if scheme == "http" {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            return comps?.url
        }
        return url
    }

    static func localizedText(_ value: Any?, preferredLocales: [String] = ["en_US", "ja_JP", "zh_CN", "zh_TW", "ko_KR"]) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let map = value as? [String: Any] else { return nil }
        for locale in preferredLocales {
            if let s = map[locale] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        for key in map.keys.sorted() {
            if let s = map[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let n as NSNumber: return n.int64Value
        case let s as String: return Int64(s)
        default: return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        int64(value).flatMap { Int(exactly: $0) }
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// Parses GET https://play.dlsite.com/api/authorize.
    /// Anonymous sessions return `[]` or `{}`; authenticated sessions return `{"customer_id": "..."}`.
    static func parseAuthorize(_ data: Data) throws -> String? {
        guard data.count < 4 << 20, let raw = try? JSONSerialization.jsonObject(with: data) else {
            throw DLsiteAPIError.invalid("authorize")
        }
        if let array = raw as? [Any], array.isEmpty { return nil }
        guard let object = raw as? [String: Any] else { throw DLsiteAPIError.invalid("authorize") }
        if object.isEmpty { return nil }
        if let id = object["customer_id"] as? String {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "0" { return trimmed }
        } else if let n = object["customer_id"] as? NSNumber, n.int64Value > 0 {
            return String(n.int64Value)
        }
        throw DLsiteAPIError.invalid("customer-id")
    }

    /// Parses GET https://play.dlsite.com/api/v4/content/count?last=0.
    static func parseContentCount(_ data: Data) throws -> (user: Int, pageLimit: Int) {
        guard data.count < 4 << 20, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = int(object["user"]) else {
            throw DLsiteAPIError.invalid("count")
        }
        let limit = int(object["page_limit"]).flatMap { $0 > 0 ? $0 : nil } ?? 50
        return (user, limit)
    }

    /// Parses GET https://play.dlsite.com/api/v4/content/sales?last=0.
    static func parseSales(_ data: Data) throws -> [(workID: String, salesDate: String?)] {
        guard data.count < 64 << 20, let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DLsiteAPIError.invalid("sales")
        }
        var seen = Set<String>()
        var result: [(String, String?)] = []
        for row in array {
            guard let rawID = row["workno"] as? String else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard isValidWorkID(id), seen.insert(id).inserted else { continue }
            let date = (row["sales_date"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append((id, date?.isEmpty == true ? nil : date))
        }
        return result
    }

    /// Parses POST https://play.dlsite.com/api/v4/content/works (and v3 fallback shapes),
    /// returning owned Windows PC game/software works.
    static func parseWorks(_ data: Data, salesDates: [String: String] = [:]) throws -> [DLsiteOwnedWork] {
        guard data.count < 64 << 20, let raw = try? JSONSerialization.jsonObject(with: data) else {
            throw DLsiteAPIError.invalid("works")
        }
        let rows: [[String: Any]]
        if let obj = raw as? [String: Any], let list = obj["works"] as? [[String: Any]] {
            rows = list
        } else if let list = raw as? [[String: Any]] {
            rows = list
        } else {
            throw DLsiteAPIError.invalid("works")
        }
        var works: [DLsiteOwnedWork] = []
        for row in rows {
            guard let rawID = row["workno"] as? String else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard isValidWorkID(id) else { continue }
            let workType = (row["work_type"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let hasPC = bool(row["has_pc_download_content"])
            let downloadable = bool(row["downloadable"])
            if downloadable == false { continue }
            guard isPCGameWorkType(workType, hasPCContent: hasPC) else { continue }
            let title = localizedText(row["name"]) ?? id
            let makerObj = (row["original_maker"] as? [String: Any]) ?? (row["maker"] as? [String: Any])
            let maker = makerObj.flatMap { localizedText($0["name"]) }
            let images = (row["images"] as? [String: Any]) ?? (row["work_files"] as? [String: Any])
            let cover = normalizeImageURL(images?["main"] as? String)
            let thumb = normalizeImageURL((images?["thumb"] as? String) ?? (images?["sam"] as? String))
            let size = int64(row["pc_file_size"]) ?? int64(row["content_size"]) ?? 0
            let updatedAt = (row["last_release_date"] as? String)
                ?? (row["upgrade_date"] as? String)
                ?? (row["release_date"] as? String)
                ?? (row["regist_date"] as? String)
                ?? ""
            let age = (row["age"] as? String) ?? (row["age_category"] as? String)
            works.append(DLsiteOwnedWork(
                id: id,
                title: title,
                maker: maker,
                workType: workType,
                cover: cover ?? thumb,
                thumb: thumb ?? cover,
                pcFileSize: max(0, size),
                updatedAt: updatedAt,
                purchasedAt: salesDates[id],
                ageCategory: age,
                storeURL: storePageURL(workID: id, ageCategory: age)
            ))
        }
        return works
    }

    /// Detects a server-advertised batch limit in error headers or JSON body.
    static func detectBatchLimit(headers: [AnyHashable: Any], body: Data) -> Int? {
        for (k, v) in headers {
            let key = String(describing: k).lowercased()
            if ["x-batch-limit", "x-max-batch-size", "x-works-batch-limit", "x-dlsite-batch-limit"].contains(key),
               let n = Int(String(describing: v).trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 {
                return n
            }
        }
        guard let obj = try? JSONSerialization.jsonObject(with: body) else { return nil }
        return findBatchLimit(in: obj)
    }

    private static func findBatchLimit(in value: Any) -> Int? {
        let keys = ["expected_batch_size", "batch_size", "batchSize", "max_batch_size",
                    "maxBatchSize", "batch_limit", "batchLimit", "page_limit", "pageLimit"]
        if let dict = value as? [String: Any] {
            for key in keys {
                if let n = int(dict[key]), n > 0 { return n }
            }
            for child in dict.values {
                if let found = findBatchLimit(in: child) { return found }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if let found = findBatchLimit(in: child) { return found }
            }
        }
        return nil
    }

    /// Classifies the Location header from GET https://play.dlsite.com/api/v3/download?workno=...
    static func classifyDownloadRedirect(_ location: URL) -> DLsiteDownloadResolution {
        let host = location.host?.lowercased() ?? ""
        let path = location.path
        if host == "www.dlsite.com" && (path.hasPrefix("/home/download/split") || path.hasPrefix("/home/split")) {
            return .split(location)
        }
        if host == "www.dlsite.com" && (path.hasPrefix("/home/download/serial") || path.hasPrefix("/home/serial")) {
            return .serial(location)
        }
        if host == "www.dlsite.com" && path.hasPrefix("/home/download") {
            return .direct(location)
        }
        return .unknown(location)
    }

    /// Extracts ordered multi-part download URLs from DLsite's split download HTML page.
    static func parseSplitDownloadParts(pageURL: URL, html: String) -> [DLsiteDownloadFile] {
        var byNumber: [Int: URL] = [:]
        for url in extractDownloadLinks(pageURL: pageURL, html: html) {
            guard let part = splitPartNumber(in: url) else { continue }
            if byNumber[part] == nil { byNumber[part] = url }
        }
        return byNumber.keys.sorted().compactMap { num in
            byNumber[num].map { DLsiteDownloadFile(partNumber: num, url: $0) }
        }
    }

    /// Extracts the direct download URL and any serial numbers from DLsite's serial HTML page.
    static func parseSerialDownloadPage(pageURL: URL, html: String) -> (url: URL, serials: [DLsiteSerialNumber])? {
        let serials = parseSerialNumbers(html: html)
        for url in extractDownloadLinks(pageURL: pageURL, html: html) {
            if case .direct(let directURL) = classifyDownloadRedirect(url) {
                return (directURL, serials)
            }
        }
        return nil
    }

    static func parseSerialNumbers(html: String) -> [DLsiteSerialNumber] {
        let markers = ["<h2>シリアル番号</h2>", "<h2>Serial Number</h2>", "シリアル番号"]
        guard let markerRange = markers.compactMap({ html.range(of: $0) }).first else { return [] }
        let afterHeader = html[markerRange.lowerBound...]
        guard let tableStart = afterHeader.range(of: "<table") else { return [] }
        let fromTable = afterHeader[tableStart.lowerBound...]
        let table = fromTable.range(of: "</table>").map { String(fromTable[..<$0.lowerBound]) } ?? String(fromTable)
        var results: [DLsiteSerialNumber] = []
        var cursor = table.startIndex
        while let rowStart = table[cursor...].range(of: "<tr"),
              let rowEnd = table[rowStart.lowerBound...].range(of: "</tr>") {
            let row = String(table[rowStart.lowerBound..<rowEnd.lowerBound])
            if let label = extractElementText(row, tag: "th"),
               (label.contains("シリアル") || label.lowercased().contains("serial")),
               let value = extractElementText(row, tag: "td"), !value.isEmpty {
                results.append(DLsiteSerialNumber(label: label, value: value))
            }
            cursor = rowEnd.upperBound
        }
        return results
    }

    private static func extractDownloadLinks(pageURL: URL, html: String) -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for value in extractQuotedValues(html) {
            guard let url = URL(string: value, relativeTo: pageURL)?.absoluteURL else { continue }
            guard url.host?.lowercased() == "www.dlsite.com",
                  url.path.hasPrefix("/home/download"),
                  url.path.contains("product_id") else { continue }
            if seen.insert(url.absoluteString).inserted { urls.append(url) }
        }
        return urls
    }

    private static func extractQuotedValues(_ text: String) -> [String] {
        var values: [String] = []
        for quote in [Character("\""), Character("'")] {
            var start: String.Index?
            var index = text.startIndex
            while index < text.endIndex {
                if text[index] == quote {
                    if let open = start {
                        values.append(String(text[open..<index]))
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

    private static func splitPartNumber(in url: URL) -> Int? {
        let parts = url.pathComponents
        for idx in parts.indices where parts[idx] == "number" {
            let next = parts.index(after: idx)
            if next < parts.endIndex, let n = Int(parts[next]), n > 0 { return n }
        }
        return nil
    }

    private static func extractElementText(_ html: String, tag: String) -> String? {
        let open = "<" + tag, close = "</" + tag + ">"
        guard let start = html.range(of: open),
              let gt = html[start.upperBound...].firstIndex(of: ">") else { return nil }
        let contentStart = html.index(after: gt)
        guard let end = html[contentStart...].range(of: close) else { return nil }
        var out = ""
        var inTag = false
        for ch in html[contentStart..<end.lowerBound] {
            if ch == "<" { inTag = true }
            else if ch == ">" { inTag = false }
            else if !inTag { out.append(ch) }
        }
        let decoded = out
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
        let normalized = decoded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    /// Whether a WKWebView navigation is on DLsite's sign-in flow or an embedded verification challenge.
    static func isSignInReturnURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil,
              let host = url.host?.lowercased(),
              host == "www.dlsite.com" || host == "play.dlsite.com" else { return false }
        return !url.path.hasPrefix("/home/login")
    }

    /// Filters browser cookies down to non-Cloudflare DLsite session cookies, keeping host-scoped
    /// cookies narrow and marking them secure.
    static func filterCookies(_ raw: [DLsiteSessionCookie], now: Date = Date()) -> [DLsiteSessionCookie] {
        var result: [DLsiteSessionCookie] = []
        var seen = Set<String>()
        for cookie in raw {
            if let exp = cookie.expires, exp < now { continue }
            let trimmedDomain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            guard cookieDomains.contains(trimmedDomain) else { continue }
            let lowerName = cookie.name.lowercased()
            if lowerName.hasPrefix("cf_") || lowerName.hasPrefix("__cf") { continue }
            guard !cookie.name.isEmpty else { continue }
            let storedDomain = trimmedDomain == "dlsite.com" ? ".dlsite.com" : trimmedDomain
            let path = cookie.path.isEmpty ? "/" : cookie.path
            let key = "\(cookie.name)\u{0}\(storedDomain)\u{0}\(path)"
            guard seen.insert(key).inserted else { continue }
            result.append(DLsiteSessionCookie(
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

    /// Builds the HTTP Cookie header matching `url` from the stored DLsite session cookies.
    static func cookieHeader(for url: URL, cookies: [DLsiteSessionCookie], now: Date = Date()) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return nil }
        let urlPath = url.path.isEmpty ? "/" : url.path
        var pairs: [String] = []
        for cookie in cookies {
            if let exp = cookie.expires, exp < now { continue }
            let domain = cookie.domain.lowercased()
            let domainMatches: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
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

    /// Extracts a filename from Content-Disposition or the final URL path.
    static func suggestedFilename(contentDisposition: String?, responseURL: URL?, fallbackWorkID: String) -> String {
        if let cd = contentDisposition {
            // filename*=UTF-8''...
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
            // filename="..."
            if let range = cd.range(of: "filename=", options: .caseInsensitive) {
                var raw = String(cd[range.upperBound...]).split(separator: ";").first.map(String.init) ?? ""
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if !raw.isEmpty { return (raw as NSString).lastPathComponent }
            }
        }
        if let name = responseURL?.lastPathComponent, !name.isEmpty, !name.hasSuffix(".html") {
            return name
        }
        return "\(fallbackWorkID).zip"
    }

    /// Rejects DLsite regional access notices and HTTP 200 HTML error pages before staging an install.
    static func validateDownloadedFile(at url: URL, filename: String, responseURL: URL?, contentType: String?) throws {
        let lowerName = filename.lowercased()
        let lowerPath = responseURL?.path.lowercased() ?? ""
        if lowerName == "restricted-access-notice" || lowerPath.contains("restricted-access-notice") {
            throw DLsiteAPIError.regionRestricted
        }
        if let contentType, contentType.lowercased().contains("text/html") {
            throw DLsiteAPIError.htmlDownloadResponse
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 1024)) ?? Data()
        var slice = sample[...]
        if slice.starts(with: [0xEF, 0xBB, 0xBF]) { slice = slice.dropFirst(3) }
        while let first = slice.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            slice = slice.dropFirst()
        }
        let prefix = String(decoding: slice.prefix(64), as: UTF8.self).lowercased()
        if prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") {
            throw DLsiteAPIError.htmlDownloadResponse
        }
    }
}

/// Keychain storage for DLsite session cookies: device-only, never synchronised.
enum DLsiteSessionStore {
    private static let service = "madeira.dlsite.session"
    private static let account = "cookies"

    static func load() -> DLsiteSession? {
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
        return try? JSONDecoder().decode(DLsiteSession.self, from: data)
    }

    @discardableResult static func save(_ session: DLsiteSession) -> Bool {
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

/// URLSession delegate that stops on HTTP 3xx redirects so DLsite download routes can be classified.
private final class DLsiteNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor DLsiteAPI {
    static let shared = DLsiteAPI()
    static let signInURL = URL(string: "https://www.dlsite.com/home/login/=/skip_register/1")!
    static let authorizeURL = URL(string: "https://play.dlsite.com/api/authorize")!
    static let countURL = URL(string: "https://play.dlsite.com/api/v4/content/count?last=0")!
    static let salesURL = URL(string: "https://play.dlsite.com/api/v4/content/sales?last=0")!
    static let worksURL = URL(string: "https://play.dlsite.com/api/v4/content/works")!
    static let downloadBaseURL = URL(string: "https://play.dlsite.com/api/v3/download")!

    private var session: DLsiteSession? = DLsiteSessionStore.load()
    private var worksBatchLimit: Int = 50
    private let httpSession: URLSession
    private let noRedirectSession: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        self.httpSession = URLSession(configuration: config)
        self.noRedirectSession = URLSession(configuration: config, delegate: DLsiteNoRedirectDelegate(), delegateQueue: nil)
    }

    var signedIn: Bool { session != nil }
    var accountLabel: String? { session.map { "DLsite #\($0.customerID)" } }
    var currentCookies: [DLsiteSessionCookie] { session?.cookies ?? [] }

    /// Validates cookies captured from WKWebView and saves the session to Keychain.
    func signIn(cookies rawCookies: [DLsiteSessionCookie]) async throws -> String {
        let filtered = DLsiteFormat.filterCookies(rawCookies)
        guard !filtered.isEmpty else { throw DLsiteAPIError.sessionExpired }
        let (authData, authStatus, _) = try await request(url: Self.authorizeURL, cookies: filtered)
        if authStatus == 401 || authStatus == 403 { throw DLsiteAPIError.sessionExpired }
        guard (200..<300).contains(authStatus) else { throw DLsiteAPIError.http(authStatus) }
        guard let customerID = try DLsiteFormat.parseAuthorize(authData) else { throw DLsiteAPIError.sessionExpired }
        // Confirm Play v4 content API access with the same cookie subset.
        let (countData, countStatus, _) = try await request(url: Self.countURL, cookies: filtered)
        if countStatus == 401 || countStatus == 403 { throw DLsiteAPIError.sessionExpired }
        guard (200..<300).contains(countStatus) else { throw DLsiteAPIError.http(countStatus) }
        let (_, pageLimit) = try DLsiteFormat.parseContentCount(countData)
        worksBatchLimit = max(1, min(pageLimit, 1000))
        let newSession = DLsiteSession(customerID: customerID, cookies: filtered)
        guard DLsiteSessionStore.save(newSession) else { throw DLsiteAPIError.invalid("keychain") }
        session = newSession
        return "DLsite #\(customerID)"
    }

    func signOut() {
        DLsiteSessionStore.delete()
        session = nil
    }

    func accountName() async -> String? {
        guard let current = session else { return nil }
        do {
            let (data, status, _) = try await request(url: Self.authorizeURL, cookies: current.cookies)
            if status == 401 || status == 403 { return nil }
            guard (200..<300).contains(status), let id = try DLsiteFormat.parseAuthorize(data) else { return nil }
            return "DLsite #\(id)"
        } catch {
            return "DLsite #\(current.customerID)"
        }
    }

    /// Fetches all owned Windows PC game works via Play v4 content API.
    func ownedGames() async throws -> [DLsiteOwnedWork] {
        guard let current = session else { throw DLsiteAPIError.signedOut }
        let (countData, countStatus, _) = try await request(url: Self.countURL, cookies: current.cookies)
        if countStatus == 401 || countStatus == 403 { throw DLsiteAPIError.sessionExpired }
        guard (200..<300).contains(countStatus) else { throw DLsiteAPIError.http(countStatus) }
        let (_, pageLimit) = try DLsiteFormat.parseContentCount(countData)
        worksBatchLimit = max(1, min(pageLimit, 1000))

        let (salesData, salesStatus, _) = try await request(url: Self.salesURL, cookies: current.cookies)
        if salesStatus == 401 || salesStatus == 403 { throw DLsiteAPIError.sessionExpired }
        guard (200..<300).contains(salesStatus) else { throw DLsiteAPIError.http(salesStatus) }
        let sales = try DLsiteFormat.parseSales(salesData)
        if sales.isEmpty { return [] }

        let salesDates = Dictionary(uniqueKeysWithValues: sales.compactMap { row in row.salesDate.map { (row.workID, $0) } })
        let allIDs = sales.map(\.workID)
        var works: [DLsiteOwnedWork] = []
        var offset = 0
        var limit = max(1, worksBatchLimit)
        while offset < allIDs.count {
            try Task.checkCancellation()
            let end = min(offset + limit, allIDs.count)
            let batch = Array(allIDs[offset..<end])
            let body = try JSONSerialization.data(withJSONObject: ["worknos": batch])
            let (data, status, response) = try await request(url: Self.worksURL, method: "POST", body: body, cookies: current.cookies)
            if status == 401 || status == 403 { throw DLsiteAPIError.sessionExpired }
            if !(200..<300).contains(status) {
                if let smaller = DLsiteFormat.detectBatchLimit(headers: response?.allHeaderFields ?? [:], body: data),
                   smaller >= 1, smaller < batch.count {
                    limit = smaller
                    worksBatchLimit = smaller
                    continue
                }
                throw DLsiteAPIError.http(status)
            }
            works.append(contentsOf: try DLsiteFormat.parseWorks(data, salesDates: salesDates))
            offset = end
        }
        return works.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Resolves a work's download plan (direct archive, split archive parts, or serial page + direct).
    func downloadPlan(workID: String) async throws -> DLsiteDownloadPlan {
        guard let current = session else { throw DLsiteAPIError.signedOut }
        guard DLsiteFormat.isValidWorkID(workID) else { throw DLsiteAPIError.invalid("work-id") }
        var components = URLComponents(url: Self.downloadBaseURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "workno", value: workID.uppercased())]
        guard let probeURL = components.url else { throw DLsiteAPIError.invalid("download-url") }
        let (_, status, response) = try await request(url: probeURL, cookies: current.cookies, followRedirects: false)
        if status == 401 || status == 403 { throw DLsiteAPIError.sessionExpired }
        if status == 404 { throw DLsiteAPIError.noDownload }
        guard (300..<400).contains(status),
              let rawLocation = response?.value(forHTTPHeaderField: "Location"),
              let location = URL(string: rawLocation, relativeTo: probeURL)?.absoluteURL else {
            throw DLsiteAPIError.http(status)
        }
        switch DLsiteFormat.classifyDownloadRedirect(location) {
        case .direct(let directURL):
            let optionalSerial = await optionalSerialPage(workID: workID.uppercased(), cookies: current.cookies)
            let url = optionalSerial?.url ?? directURL
            let serials = optionalSerial?.serials ?? []
            return DLsiteDownloadPlan(workID: workID.uppercased(),
                                      files: [DLsiteDownloadFile(partNumber: nil, url: url)],
                                      serialNumbers: serials)
        case .split(let splitURL):
            let (htmlData, pageStatus, _) = try await request(url: splitURL, cookies: current.cookies)
            if pageStatus == 401 || pageStatus == 403 { throw DLsiteAPIError.sessionExpired }
            guard (200..<300).contains(pageStatus) else { throw DLsiteAPIError.http(pageStatus) }
            let html = String(decoding: htmlData.prefix(512 * 1024), as: UTF8.self)
            let parts = DLsiteFormat.parseSplitDownloadParts(pageURL: splitURL, html: html)
            guard !parts.isEmpty else { throw DLsiteAPIError.noDownload }
            return DLsiteDownloadPlan(workID: workID.uppercased(), files: parts, serialNumbers: [])
        case .serial(let serialURL):
            let (htmlData, pageStatus, _) = try await request(url: serialURL, cookies: current.cookies)
            if pageStatus == 401 || pageStatus == 403 { throw DLsiteAPIError.sessionExpired }
            guard (200..<300).contains(pageStatus) else { throw DLsiteAPIError.http(pageStatus) }
            let html = String(decoding: htmlData.prefix(512 * 1024), as: UTF8.self)
            guard let parsed = DLsiteFormat.parseSerialDownloadPage(pageURL: serialURL, html: html) else {
                throw DLsiteAPIError.noDownload
            }
            return DLsiteDownloadPlan(workID: workID.uppercased(),
                                      files: [DLsiteDownloadFile(partNumber: nil, url: parsed.url)],
                                      serialNumbers: parsed.serials)
        case .unknown:
            throw DLsiteAPIError.unsupportedRedirect
        }
    }

    /// Creates an authenticated URLRequest for downloading one DLsite file.
    func downloadRequest(for url: URL) throws -> (URLRequest, [DLsiteSessionCookie]) {
        guard let current = session else { throw DLsiteAPIError.signedOut }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.dlsite.com/", forHTTPHeaderField: "Referer")
        if let header = DLsiteFormat.cookieHeader(for: url, cookies: current.cookies) {
            req.setValue(header, forHTTPHeaderField: "Cookie")
        }
        return (req, current.cookies)
    }

    private func optionalSerialPage(workID: String, cookies: [DLsiteSessionCookie]) async -> (url: URL, serials: [DLsiteSerialNumber])? {
        guard let url = URL(string: "https://www.dlsite.com/home/serial/=/product_id/\(workID).html") else { return nil }
        guard let (data, status, _) = try? await request(url: url, cookies: cookies, followRedirects: false),
              (200..<300).contains(status) else { return nil }
        let html = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        return DLsiteFormat.parseSerialDownloadPage(pageURL: url, html: html)
    }

    private func request(url: URL, method: String = "GET", body: Data? = nil,
                         cookies: [DLsiteSessionCookie], followRedirects: Bool = true) async throws -> (Data, Int, HTTPURLResponse?) {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/html;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let cookieHeader = DLsiteFormat.cookieHeader(for: url, cookies: cookies) {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let targetSession = followRedirects ? httpSession : noRedirectSession
        let (data, response) = try await targetSession.data(for: req)
        let http = response as? HTTPURLResponse
        return (data, http?.statusCode ?? 0, http)
    }
}

enum DLsiteLog {
    static func event(_ message: String) { LogStore.shared.log(message) }
}
