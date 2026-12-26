// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// SteamGridDB API v2 client, artwork models, download validation, device-only
// Keychain storage for the user's personal API key, and feature settings.
//
// Users supply their own free SteamGridDB API key from
// https://www.steamgriddb.com/preferences/api. No key is ever bundled or logged.
// Off: env.MADEIRA_STEAMGRIDDB = 0.

import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(Security)
import Security
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Models & Errors

enum SGDBAssetKind: String, CaseIterable, Identifiable, Sendable {
    case grid
    case hero
    case logo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .grid: return "Cover"
        case .hero: return "Hero"
        case .logo: return "Logo"
        }
    }

    var endpointPath: String {
        switch self {
        case .grid: return "grids"
        case .hero: return "heroes"
        case .logo: return "logos"
        }
    }

    var fileExtension: String {
        switch self {
        case .grid, .hero: return "jpg"
        case .logo: return "png"
        }
    }

    var maxPixelDimension: Int {
        switch self {
        case .grid: return 1200
        case .hero: return 1920
        case .logo: return 1600
        }
    }
}

struct SGDBGame: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let types: [String]?
    let verified: Bool?
    let releaseDate: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, types, verified
        case releaseDate = "release_date"
    }

    /// Release year in UTC when SteamGridDB returns a positive Unix timestamp.
    var releaseYear: Int? {
        guard let releaseDate, releaseDate > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let year = calendar.component(.year, from: Date(timeIntervalSince1970: TimeInterval(releaseDate)))
        return (1970...2100).contains(year) ? year : nil
    }
}

struct SGDBAuthor: Codable, Hashable, Sendable {
    let name: String
    let steam64: String?
    let avatar: String?
}

struct SGDBAsset: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let score: Int?
    let style: String?
    let width: Int?
    let height: Int?
    let nsfw: Bool?
    let humor: Bool?
    let epilepsy: Bool?
    let mime: String?
    let language: String?
    let url: String
    let thumb: String
    let author: SGDBAuthor?

    var assetURL: URL? { URL(string: url) }
    var thumbURL: URL? { URL(string: thumb) }

    var dimensionsText: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }

    var styleLabel: String? {
        guard let style, !style.isEmpty else { return nil }
        return style
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

struct SGDBResponse<T: Decodable>: Decodable {
    let success: Bool
    let data: T?
    let errors: [String]?
}

enum SteamGridDBError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidAPIKey
    case rateLimited
    case http(Int)
    case network(String)
    case invalidURL
    case imageTooLarge
    case invalidImage

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Add your SteamGridDB API key first to browse custom artwork."
        case .invalidAPIKey:
            return "SteamGridDB rejected this API key. Check that you copied the full key from steamgriddb.com/preferences/api."
        case .rateLimited:
            return "SteamGridDB rate limit reached. Wait a moment and try again."
        case .http(let status):
            return "SteamGridDB returned an unexpected error (HTTP \(status))."
        case .network(let detail):
            return detail.isEmpty
                ? "Could not reach SteamGridDB. Check your internet connection."
                : "Could not reach SteamGridDB: \(detail)"
        case .invalidURL:
            return "The artwork link is not a valid HTTPS SteamGridDB address."
        case .imageTooLarge:
            return "This artwork file exceeds the 25 MB size limit."
        case .invalidImage:
            return "This artwork file could not be decoded as an image."
        }
    }
}

// MARK: - API Client

actor SteamGridDBAPI {
    static let shared = SteamGridDBAPI()

    static let baseURL = "https://www.steamgriddb.com/api/v2"
    static let preferencesURL = URL(string: "https://www.steamgriddb.com/preferences/api")!
    static let maxDownloadBytes = 25 * 1024 * 1024
    static let allowedDownloadHosts: Set<String> = [
        "steamgriddb.com",
        "www.steamgriddb.com",
        "cdn.steamgriddb.com",
        "cdn2.steamgriddb.com",
    ]

    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 45
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: Pure Helpers (tested on host)

    static func sanitizeKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func percentEncodePathSegment(_ term: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return term.addingPercentEncoding(withAllowedCharacters: allowed) ?? term
    }

    static func makeRequest(path: String, queryItems: [URLQueryItem] = [], apiKey: String) throws -> URLRequest {
        let trimmedKey = sanitizeKey(apiKey)
        guard !trimmedKey.isEmpty else { throw SteamGridDBError.missingAPIKey }

        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        guard var components = URLComponents(string: baseURL + normalizedPath) else {
            throw SteamGridDBError.invalidURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw SteamGridDBError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func isAllowedArtworkURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedDownloadHosts.contains(host)
    }

    static func decodeGames(from data: Data) throws -> [SGDBGame] {
        let envelope = try JSONDecoder().decode(SGDBResponse<[SGDBGame]>.self, from: data)
        guard envelope.success else { throw SteamGridDBError.http(200) }
        return envelope.data ?? []
    }

    static func decodeGame(from data: Data) throws -> SGDBGame? {
        let envelope = try JSONDecoder().decode(SGDBResponse<SGDBGame>.self, from: data)
        guard envelope.success else { return nil }
        return envelope.data
    }

    static func decodeAssets(from data: Data, includeNSFW: Bool = true) throws -> [SGDBAsset] {
        let envelope = try JSONDecoder().decode(SGDBResponse<[SGDBAsset]>.self, from: data)
        guard envelope.success else { throw SteamGridDBError.http(200) }
        let items = envelope.data ?? []
        if includeNSFW { return items }
        return items.filter { $0.nsfw != true }
    }

    static func normalizeArtworkData(_ data: Data, kind: SGDBAssetKind) throws -> Data {
        guard !data.isEmpty else { throw SteamGridDBError.invalidImage }
        guard data.count <= maxDownloadBytes else { throw SteamGridDBError.imageTooLarge }

        #if canImport(UIKit) && canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw SteamGridDBError.invalidImage
        }
        let maxPixel = kind.maxPixelDimension
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw SteamGridDBError.invalidImage
        }
        let image = UIImage(cgImage: cgImage)
        switch kind {
        case .logo:
            guard let png = image.pngData(), !png.isEmpty else {
                throw SteamGridDBError.invalidImage
            }
            return png
        case .grid, .hero:
            guard let jpeg = image.jpegData(compressionQuality: 0.88), !jpeg.isEmpty else {
                throw SteamGridDBError.invalidImage
            }
            return jpeg
        }
        #else
        return data
        #endif
    }

    // MARK: Network Operations

    /// Verifies a personal SteamGridDB API key against `/search/autocomplete/portal`.
    /// HTTP 200 with `success == true` returns `true`; HTTP 401 returns `false`.
    func verifyKey(_ key: String) async throws -> Bool {
        let trimmed = Self.sanitizeKey(key)
        guard !trimmed.isEmpty else { return false }

        let request = try Self.makeRequest(path: "/search/autocomplete/portal", apiKey: trimmed)
        let (data, status) = try await perform(request)
        if status == 401 { return false }
        if status == 429 { throw SteamGridDBError.rateLimited }
        guard status == 200 else { throw SteamGridDBError.http(status) }

        guard let envelope = try? JSONDecoder().decode(SGDBResponse<[SGDBGame]>.self, from: data) else {
            throw SteamGridDBError.http(status)
        }
        return envelope.success
    }

    func searchGames(term: String) async throws -> [SGDBGame] {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        let apiKey = try requireKey()
        let encoded = Self.percentEncodePathSegment(cleaned)
        let request = try Self.makeRequest(path: "/search/autocomplete/\(encoded)", apiKey: apiKey)
        let (data, status) = try await perform(request)
        if status == 404 { return [] }
        try validateStatus(status)
        do {
            return try Self.decodeGames(from: data)
        } catch let error as SteamGridDBError {
            throw error
        } catch {
            throw SteamGridDBError.http(status)
        }
    }

    func game(bySteamAppID steamAppID: Int) async throws -> SGDBGame? {
        guard steamAppID > 0 else { return nil }
        let apiKey = try requireKey()
        let request = try Self.makeRequest(path: "/games/steam/\(steamAppID)", apiKey: apiKey)
        let (data, status) = try await perform(request)
        if status == 404 { return nil }
        try validateStatus(status)
        do {
            return try Self.decodeGame(from: data)
        } catch let error as SteamGridDBError {
            throw error
        } catch {
            throw SteamGridDBError.http(status)
        }
    }

    func fetchAssets(gameID: Int, kind: SGDBAssetKind, includeNSFW: Bool) async throws -> [SGDBAsset] {
        guard gameID > 0 else { return [] }
        let apiKey = try requireKey()
        let nsfwValue = includeNSFW ? "any" : "false"

        switch kind {
        case .grid:
            let preferred = try await fetchAssetList(
                path: "/grids/game/\(gameID)",
                queryItems: [
                    URLQueryItem(name: "dimensions", value: "600x900,342x482"),
                    URLQueryItem(name: "types", value: "static"),
                    URLQueryItem(name: "nsfw", value: nsfwValue),
                ],
                apiKey: apiKey,
                includeNSFW: includeNSFW
            )
            if !preferred.isEmpty { return preferred }
            // Retry once without dimensions filter so non-standard aspect covers still show.
            return try await fetchAssetList(
                path: "/grids/game/\(gameID)",
                queryItems: [
                    URLQueryItem(name: "types", value: "static"),
                    URLQueryItem(name: "nsfw", value: nsfwValue),
                ],
                apiKey: apiKey,
                includeNSFW: includeNSFW
            )
        case .hero, .logo:
            return try await fetchAssetList(
                path: "/\(kind.endpointPath)/game/\(gameID)",
                queryItems: [
                    URLQueryItem(name: "types", value: "static"),
                    URLQueryItem(name: "nsfw", value: nsfwValue),
                ],
                apiKey: apiKey,
                includeNSFW: includeNSFW
            )
        }
    }

    /// Downloads and normalizes artwork bytes from a validated SteamGridDB HTTPS URL.
    /// Does not send the API Bearer token to CDN image endpoints.
    func downloadArtwork(from url: URL, kind: SGDBAssetKind) async throws -> Data {
        guard Self.isAllowedArtworkURL(url) else {
            throw SteamGridDBError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .returnCacheDataElseLoad

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SteamGridDBError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            if http.expectedContentLength > Int64(Self.maxDownloadBytes) {
                throw SteamGridDBError.imageTooLarge
            }
            guard (200..<300).contains(http.statusCode) else {
                throw SteamGridDBError.http(http.statusCode)
            }
        }
        guard data.count <= Self.maxDownloadBytes else {
            throw SteamGridDBError.imageTooLarge
        }
        return try Self.normalizeArtworkData(data, kind: kind)
    }

    // MARK: Private Helpers

    private func fetchAssetList(path: String, queryItems: [URLQueryItem], apiKey: String, includeNSFW: Bool) async throws -> [SGDBAsset] {
        let request = try Self.makeRequest(path: path, queryItems: queryItems, apiKey: apiKey)
        let (data, status) = try await perform(request)
        if status == 404 { return [] }
        try validateStatus(status)
        do {
            return try Self.decodeAssets(from: data, includeNSFW: includeNSFW)
        } catch let error as SteamGridDBError {
            throw error
        } catch {
            throw SteamGridDBError.http(status)
        }
    }

    private func requireKey() throws -> String {
        guard let key = SteamGridDBKeychain.loadKey(), !key.isEmpty else {
            throw SteamGridDBError.missingAPIKey
        }
        return key
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SteamGridDBError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw SteamGridDBError.network("No HTTP response received.")
        }
        return (data, http.statusCode)
    }

    private func validateStatus(_ status: Int) throws {
        switch status {
        case 200..<300: return
        case 401: throw SteamGridDBError.invalidAPIKey
        case 429: throw SteamGridDBError.rateLimited
        default: throw SteamGridDBError.http(status)
        }
    }
}

// MARK: - Keychain & Settings

enum SteamGridDBKeychain {
    static let service = "madeira.steamgriddb.apikey"
    static let account = "madeira.steamgriddb.apikey"

    static var hasKey: Bool { loadKey() != nil }

    static func loadKey() -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let cleaned = SteamGridDBAPI.sanitizeKey(raw)
        return cleaned.isEmpty ? nil : cleaned
        #else
        return nil
        #endif
    }

    @discardableResult
    static func saveKey(_ raw: String) -> Bool {
        let cleaned = SteamGridDBAPI.sanitizeKey(raw)
        guard !cleaned.isEmpty else {
            clearKey()
            return false
        }
        #if canImport(Security)
        clearKey()
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data(cleaned.utf8),
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        return status == errSecSuccess
        #else
        return false
        #endif
    }

    static func clearKey() {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }
}

#if canImport(Combine)
@MainActor final class SteamGridDBSettings: ObservableObject {
    static let shared = SteamGridDBSettings()

    static let includeNSFWKey = "madeira.steamgriddb.includeNSFW"

    /// Off with `env.MADEIRA_STEAMGRIDDB = 0`.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_STEAMGRIDDB") }

    @Published var includeNSFW: Bool {
        didSet {
            UserDefaults.standard.set(includeNSFW, forKey: Self.includeNSFWKey)
        }
    }

    @Published private(set) var hasKey: Bool

    private init() {
        self.includeNSFW = UserDefaults.standard.object(forKey: Self.includeNSFWKey) as? Bool ?? false
        self.hasKey = SteamGridDBKeychain.hasKey
    }

    @discardableResult
    func saveKey(_ raw: String) -> Bool {
        let saved = SteamGridDBKeychain.saveKey(raw)
        hasKey = SteamGridDBKeychain.hasKey
        if saved {
            LogStore.shared.log("[steamgriddb] API key saved in device-only Keychain")
        }
        return saved
    }

    func clearKey() {
        SteamGridDBKeychain.clearKey()
        hasKey = false
        LogStore.shared.log("[steamgriddb] API key removed from Keychain")
    }

    func refreshKeyState() {
        hasKey = SteamGridDBKeychain.hasKey
    }
}
#endif
