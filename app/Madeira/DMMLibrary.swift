// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// The FANZA / DMM Games account's Windows PC games and their downloads.
//
// Authentication uses an interactive web sign-in in a private WKWebView (capturing
// filtered .dmm.co.jp / .dmm.com cookies into the device-only Keychain). Owned PC
// games are synced across FANZA & DMM web libraries (DL Soft + Doujin) with an
// optional DMM Game Player v5 check that gracefully surfaces Japan-region hints on
// HTTP 403 / error code 801. Downloads unpack single .zip/.7z archives natively with
// Shift-JIS filename support, join split .001/.002 archives with low-memory
// autoreleasepool streaming, and run WinRAR/7z SFX or Windows installers once in
// the Wine desktop into C:\DMM\<productID>; afterwards Play starts the game.
// `env.MADEIRA_DMM = 0` turns the whole thing off.
// Log tags: [dmm-library], [dmm-download], [dmm-setup] (product IDs, counts, and
// short reason codes; never cookies, session IDs, tokens, or serial keys).

/// A FANZA / DMM game Madeira installed: where, which version, and how it starts.
struct DMMInstalledGame: Codable, Sendable {
    var productID: String
    var title: String
    /// Install folder relative to drive_c ("DMM/d_123456").
    var folder: String
    /// Last release/update timestamp from FANZA / DMM when installed.
    var version: String
    /// Program relative to the install folder, with "/" separators.
    var launchExe: String
    var installBytes: Int64
    var site: DMMSite = .fanza
    var floor: DMMFloor = .dlsoft
    /// Set while a downloaded SFX or installer has not finished running yet.
    var setup: DMMSetup.Kind? = nil
    /// When the installer/SFX was downloaded: a folder it made elsewhere is newer.
    var setupSince: Date? = nil
    var programPath: String { folder + "/" + launchExe }
}

struct DMMDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, downloading, unpacking }
    var phase: Phase = .preparing
    var partIndex: Int = 1
    var partCount: Int = 1
    var totalBytes: UInt64 = 0
    var doneBytes: UInt64 = 0
    var bytesPerSecond: Double = 0
    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

enum DMMInstallError: LocalizedError {
    case diskSpace(needed: Int64)
    case unsupportedFile(String)
    case rarOnly(folder: String)
    case noProgram
    case interactiveRequired(String)

    var errorDescription: String? {
        switch self {
        case .diskSpace(let needed):
            return "Not enough free space on this device: this download needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more. Free some space, then try again."
        case .unsupportedFile(let name):
            return "This title comes as \(name), which Madeira cannot unpack yet. Archives (.zip, .7z, split .001, self-extracting .exe) and Windows installers (.exe, .msi) install automatically."
        case .rarOnly(let folder):
            return "This title downloaded as a .rar archive, which Madeira cannot unpack natively. The archive was saved in drive_c\\\(folder.replacingOccurrences(of: "/", with: "\\")); unpack it with another app in Files, then add the game's .exe with + in the library."
        case .noProgram:
            return "Madeira could not tell which program starts this game. Open its folder in drive_c\\DMM and add the game's .exe with + in the library."
        case .interactiveRequired(let note):
            return note
        }
    }

    var reason: String {
        switch self {
        case .diskSpace: return "disk-space"
        case .unsupportedFile: return "unsupported-file"
        case .rarOnly: return "rar-only"
        case .noProgram: return "no-program"
        case .interactiveRequired: return "interactive-required"
        }
    }
}

/// Self-extracting archives (WinRAR SFX `.part1.exe` + `.part2.rar`, 7-Zip SFX) and Windows
/// installers (Inno Setup, NSIS, MSI, other), executed once in the Wine desktop into the
/// game's own folder (`C:\DMM\<productID>`).
enum DMMSetup {
    enum Kind: String, Codable, Sendable { case winrarSFX, sevenZipSFX, inno, nsis, msi, other }
    static let folderName = ".madeira-setup"
    static let scriptName = "install.bat"
    static let ranName = "ran"

    /// Detects SFX or installer kind from filename and file header (first 2–8 MB).
    static func kind(fileName: String, head: Data) -> Kind? {
        let name = fileName.lowercased()
        if name.hasSuffix(".msi") || head.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) { return .msi }
        guard head.starts(with: [0x4D, 0x5A]) else { return nil }
        func hasBytes(_ bytes: [UInt8]) -> Bool { head.range(of: Data(bytes)) != nil }
        func has(_ marker: String) -> Bool { head.range(of: Data(marker.utf8)) != nil }
        if hasBytes([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .winrarSFX }
        if hasBytes([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZipSFX }
        if has("Inno Setup Setup Data") || has("JR.Inno.Setup") || has("InnoSetupLdrWindow") { return .inno }
        if has("NullsoftInst") || has("Nullsoft.NSIS") { return .nsis }
        if name.contains(".part1.exe") || name.contains("part01.exe") { return .other }
        let key = name.filter { $0.isLetter || $0.isNumber }
        if (key.contains("setup") || key.contains("install")) && !key.contains("uninst") { return .other }
        return nil
    }

    static func kind(of url: URL, fileName: String) -> Kind? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return kind(fileName: fileName, head: (try? handle.read(upToCount: 8 << 20)) ?? Data())
    }

    static func script(kind: Kind, installer rawInstaller: String, target rawTarget: String, title: String) -> String {
        let installer = rawInstaller.replacingOccurrences(of: "%", with: "%%")
        let target = rawTarget.replacingOccurrences(of: "%", with: "%%")
        let bare = ["^", "&", "|", "<", ">", "(", ")"].reduce(target) { $0.replacingOccurrences(of: $1, with: "^" + $1) }
        let command: String
        switch kind {
        case .winrarSFX:
            command = "start \"\" /wait \"\(installer)\" -y \"-d\(target)\""
        case .sevenZipSFX:
            command = "start \"\" /wait \"\(installer)\" -y \"-o\(target)\""
        case .inno:
            command = "start \"\" /wait \"\(installer)\" /SP- /SILENT /SUPPRESSMSGBOXES /NORESTART /NOCANCEL /DIR=\"\(target)\""
        case .nsis:
            command = "start \"\" /wait \"\(installer)\" /S /D=\(bare)"
        case .msi:
            command = "start \"\" /wait msiexec /i \"\(installer)\" /qb /norestart TARGETDIR=\"\(target)\" INSTALLDIR=\"\(target)\" INSTALLFOLDER=\"\(target)\""
        case .other:
            command = "start \"\" /wait \"\(installer)\""
        }
        let safeTitle = title.filter { $0 != "%" && $0 != "\r" && $0 != "\n" && $0 != "^" && $0 != "&" && $0 != "|" && $0 != "<" && $0 != ">" }
        return ["@echo off", "rem Madeira: FANZA/DMM setup/SFX for \(safeTitle) (DMMLibrary.swift).", command,
                "echo ran>\"%~dp0\(ranName)\"", ""]
            .joined(separator: "\r\n")
    }

    static func installer(in folder: URL) -> (Kind, String)? {
        let fm = FileManager.default
        let hidden = folder.appendingPathComponent(folderName, isDirectory: true)
        var found: [(Kind, String)] = []
        for name in ((try? fm.contentsOfDirectory(atPath: hidden.path)) ?? []).sorted()
            where name.lowercased() != scriptName && name != ranName {
            if let k = kind(of: hidden.appendingPathComponent(name), fileName: name) {
                found.append((k, folderName + "/" + name))
            }
        }
        if found.isEmpty, let walker = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
            for case let url as URL in walker {
                let relative = String(url.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(base.count + 1))
                if relative.split(separator: "/").count > 2 { walker.skipDescendants(); continue }
                let ext = url.pathExtension.lowercased()
                guard ext == "exe" || ext == "msi" else { continue }
                if let k = kind(of: url, fileName: url.lastPathComponent) { found.append((k, relative)) }
            }
        }
        return found.count == 1 ? found[0] : nil
    }

    /// Concatenates multi-part split archives (`.001`, `.002`, ...) into one archive file
    /// using an inner autoreleasepool so large multi-gigabyte games stay low-memory on iOS.
    static func joinSplitParts(_ parts: [URL], to combined: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: combined)
        guard fm.createFile(atPath: combined.path, contents: nil) else {
            throw ItchArchiveError.damaged("write")
        }
        let output = try FileHandle(forWritingTo: combined)
        defer { try? output.close() }
        let chunk = 1 << 20
        for part in parts {
            try Task.checkCancellation()
            let input = try FileHandle(forReadingFrom: part)
            defer { try? input.close() }
            while true {
                try Task.checkCancellation()
                let data = try autoreleasepool { try input.read(upToCount: chunk) } ?? Data()
                if data.isEmpty { break }
                try output.write(contentsOf: data)
            }
        }
    }
}

/// One authenticated FANZA / DMM file download with pause/resume data and strict
/// domain + HTTPS cookie enforcement across redirects.
final class DMMTransfer: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    struct Result {
        var filename: String
        var totalBytes: UInt64
    }

    private var continuation: CheckedContinuation<Result, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let destination: URL
    private let resumeFile: URL
    private let productID: String
    private let cookies: [DMMSessionCookie]
    private let progress: @Sendable (UInt64, UInt64) -> Void
    private var moveError: Error?
    private var resolvedFilename: String?
    private var finalBytes: UInt64 = 0

    init(destination: URL, resumeFile: URL, productID: String, cookies: [DMMSessionCookie],
         progress: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.destination = destination
        self.resumeFile = resumeFile
        self.productID = productID
        self.cookies = cookies
        self.progress = progress
    }

    func run(_ request: URLRequest) async throws -> Result {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                self.continuation = continuation
                let config = URLSessionConfiguration.default
                config.httpShouldSetCookies = false
                config.httpCookieAcceptPolicy = .never
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                self.session = session
                let task: URLSessionDownloadTask
                if let data = try? Data(contentsOf: resumeFile), !data.isEmpty {
                    task = session.downloadTask(withResumeData: data)
                } else {
                    task = session.downloadTask(with: request)
                }
                self.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            task?.cancel(byProducingResumeData: { [resumeFile] data in
                if let data { try? data.write(to: resumeFile, options: .atomic) }
            })
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var next = request
        next.setValue("Madeira", forHTTPHeaderField: "User-Agent")
        if let url = next.url, let cookieHeader = DMMFormat.cookieHeader(for: url, cookies: cookies) {
            next.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        } else {
            next.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let written = UInt64(max(0, totalBytesWritten))
        let expected = UInt64(max(0, totalBytesExpectedToWrite))
        finalBytes = written
        progress(written, expected)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 {
            moveError = DMMAPIError.sessionExpired
            return
        }
        if status == 403 {
            moveError = DMMAPIError.regionRestricted(DMMFormat.regionHint)
            return
        }
        guard (200..<300).contains(status) else {
            moveError = DMMAPIError.http(status)
            return
        }
        let candidateName = DMMFormat.suggestedFilename(
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            responseURL: http?.url,
            fallbackProductID: productID
        )
        do {
            try DMMFormat.validateDownloadedFile(
                at: location,
                filename: candidateName,
                responseURL: http?.url,
                contentType: http?.value(forHTTPHeaderField: "Content-Type")
            )
            resolvedFilename = candidateName
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            if let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? UInt64) {
                finalBytes = size
            }
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let resume = (error as? URLError)?.downloadTaskResumeData
        if let resume { try? resume.write(to: resumeFile, options: .atomic) }
        else if error == nil { try? FileManager.default.removeItem(at: resumeFile) }
        if let failure = error ?? moveError {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume(returning: Result(filename: resolvedFilename ?? "\(productID).zip", totalBytes: finalBytes))
        }
        continuation = nil
    }
}

@MainActor final class DMMLibrary: ObservableObject {
    static let shared = DMMLibrary()

    /// Off with `env.MADEIRA_DMM = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_DMM", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var activeSite: DMMSite = .fanza
    @Published private(set) var owned: [DMMOwnedGame] = []
    @Published private(set) var installed: [String: DMMInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    @Published private(set) var regionNotice: String?
    /// Resolved download plan per product ID (files, serials, DRM/browser status), loaded on demand.
    enum PlanState: Equatable { case ready(DMMDownloadPlan), unavailable(String) }
    @Published private(set) var plans: [String: PlanState] = [:]
    @Published var error: String?

    struct Download: Equatable {
        enum Kind: String { case install, update }
        enum State: Equatable { case queued, active, paused, failed(String) }
        var kind: Kind
        var state: State
        var progress = DMMDownloadProgress()
    }
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (id: String, task: Task<Void, Never>)?
    private var inSession = false
    private var resumeAfterSession = Set<String>()
    private var resumeAfterBackground = Set<String>()
    private var started = false
    private var timer: Timer?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private let api = DMMAPI.shared

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ id: String) -> DMMOwnedGame? { owned.first { $0.id == id } }
    func currentCookies() async -> [DMMSessionCookie] { await api.currentCookies }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "DMM"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("dmm-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("dmm-installed.json") }
    private static var downloadsFolder: URL { support.appendingPathComponent("dmm-downloads", isDirectory: true) }
    private static func gameDownloadFolder(_ id: String) -> URL {
        downloadsFolder.appendingPathComponent(ItchLibrary.safeName(id), isDirectory: true)
    }
    private static func resumeURL(_ id: String, part: Int) -> URL {
        gameDownloadFolder(id).appendingPathComponent("part-\(part).resume")
    }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [DMMOwnedGame] }
    private static func accountKey(_ name: String) -> String {
        SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lifecycle

    func start() {
        guard Self.enabled, !started else { return }
        started = true
        finishSetups()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginGrace() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endGrace()
                self.resumeFromBackground()
                self.reconcileSession()
            }
        }
        Task {
            let name = await api.accountName()
            signedIn = await api.signedIn && name != nil
            accountName = name
            activeSite = await api.activeSite
            if let name { loadCache(account: name) }
            DMMLog.event("[dmm-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count) installed=\(installed.count)")
            if signedIn, Date().timeIntervalSince(libraryUpdated ?? .distantPast) > 6 * 3600 {
                await refreshLibrary(interactive: false)
            }
        }
    }

    private func loadCache(account: String) {
        guard let data = try? Data(contentsOf: Self.cacheURL), data.count <= 32 << 20,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 1,
              cache.account == Self.accountKey(account) else { return }
        owned = cache.games
        libraryUpdated = cache.updated
    }

    private func writeCache() {
        guard let updated = libraryUpdated, let accountName else { return }
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(version: 1, updated: updated, account: Self.accountKey(accountName), games: owned))
            .write(to: Self.cacheURL, options: .atomic)
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: DMMInstalledGame].self, from: data) else { return }
        installed = records.filter { FileManager.default.fileExists(atPath: Self.drive.appendingPathComponent($0.value.programPath).path) }
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    func signIn(cookies: [DMMSessionCookie], site: DMMSite) async throws {
        let name = try await api.signIn(cookies: cookies, site: site)
        signedIn = true
        accountName = name
        activeSite = site
        owned = []; libraryUpdated = nil; plans = [:]; regionNotice = nil
        DMMLog.event("[dmm-library] signed in site=\(site.rawValue)")
        await refreshLibrary(interactive: true)
    }

    func signOut() {
        for id in Array(downloads.keys) { pause(id) }
        Task { await api.signOut() }
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; owned = []; libraryUpdated = nil; plans = [:]; regionNotice = nil
        DMMLog.event("[dmm-library] signed out")
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if case DMMAPIError.signedOut = error { signedIn = false; accountName = nil }
        if case DMMAPIError.sessionExpired = error { signedIn = false; accountName = nil }
        if case DMMAPIError.regionRestricted(let msg) = error {
            regionNotice = msg ?? DMMFormat.regionHint
        }
        let reason = (error as? DMMAPIError)?.reason
            ?? (error as? ItchArchiveError)?.reason
            ?? (error as? DMMInstallError)?.reason
            ?? (error as? URLError).map { "url-\($0.code.rawValue)" }
            ?? String(describing: type(of: error))
        DMMLog.event("[dmm-library] \(context) failed reason=\(reason)")
        if report { self.error = error.localizedDescription }
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool = true) async {
        guard Self.enabled, signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let result = try await api.ownedGames()
            owned = result.games
            regionNotice = result.regionNotice
            libraryUpdated = Date()
            writeCache()
            DMMLog.event("[dmm-library] owned games=\(owned.count) region-notice=\(regionNotice != nil ? 1 : 0)")
        } catch {
            handle(error, context: "library", report: interactive)
        }
    }

    func loadPlan(_ id: String, force: Bool = false) async {
        guard signedIn, force || plans[id] == nil, let game = self.game(id) else { return }
        do {
            let plan = try await api.resolveDownload(for: game)
            plans[id] = .ready(plan)
        } catch {
            let reason = (error as? DMMAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? "error"
            DMMLog.event("[dmm-library] plan id=\(id) failed reason=\(reason)")
            if error is DMMAPIError { plans[id] = .unavailable(error.localizedDescription) }
        }
    }

    func updateAvailable(_ id: String) -> Bool {
        guard let record = installed[id], let game = game(id) else { return false }
        return !game.updatedAt.isEmpty && !record.version.isEmpty && game.updatedAt != record.version
    }

    func hasPartialDownload(_ id: String) -> Bool {
        let dir = Self.gameDownloadFolder(id)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".resume") }
    }

    // MARK: Downloads

    func install(_ id: String) { enqueue(id, kind: installed[id] == nil ? .install : .update) }

    /// Installs a file captured from the authenticated WKWebView interactive download handoff.
    func installFromInteractiveDownload(productID id: String, fileURL: URL, suggestedFilename: String) {
        guard Self.enabled, let game = self.game(id) else { return }
        let safeFilename = ItchLibrary.safeName(suggestedFilename)
        downloads[id] = Download(kind: installed[id] == nil ? .install : .update, state: .active,
                                 progress: DMMDownloadProgress(phase: .unpacking))
        Task {
            do {
                try await installDownloadedParts(id: id, game: game, parts: [(fileURL, safeFilename)])
                try? FileManager.default.removeItem(at: fileURL)
            } catch {
                downloads[id]?.state = .failed(error.localizedDescription)
                handle(error, context: "interactive-install id=\(id)", report: false)
            }
        }
    }

    private func enqueue(_ id: String, kind: Download.Kind) {
        guard Self.enabled else { return }
        guard signedIn else { error = "Sign in to FANZA / DMM to download games."; return }
        if active?.id == id || queue.contains(id) { return }
        if inSession { resumeAfterSession.insert(id); downloads[id] = Download(kind: kind, state: .paused); return }
        var item = downloads[id] ?? Download(kind: kind, state: .queued)
        item.state = .queued
        downloads[id] = item
        queue.append(id)
        startTimer()
        pump()
    }

    func pause(_ id: String) {
        if let current = active, current.id == id {
            current.task.cancel()
        } else if let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            downloads[id]?.state = .paused
        }
        resumeAfterSession.remove(id)
    }

    func cancel(_ id: String) {
        let running = active?.id == id ? active?.task : nil
        pause(id)
        downloads[id] = nil
        Task {
            await running?.value
            try? FileManager.default.removeItem(at: Self.gameDownloadFolder(id))
            DMMLog.event("[dmm-download] cancelled id=\(id) partial-files-removed=1")
        }
    }

    func uninstall(_ id: String) {
        guard let record = installed[id], !inSession else { return }
        pause(id); downloads[id] = nil
        installed[id] = nil
        writeInstalled()
        LibraryModel.shared.removeDMM(productID: id)
        let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        DMMLog.event("[dmm-download] uninstalled id=\(id)")
    }

    private func pump() {
        guard active == nil, !inSession, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        downloads[id]?.state = .active
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(id)
        }
        active = (id, task)
    }

    private func run(_ id: String) async {
        let kind = downloads[id]?.kind ?? .install
        do {
            guard let game = self.game(id) else { throw DMMAPIError.invalid("unknown-game") }
            downloads[id]?.progress = DMMDownloadProgress(phase: .preparing)
            let plan = try await api.resolveDownload(for: game)
            plans[id] = .ready(plan)
            if plan.files.isEmpty {
                throw DMMInstallError.interactiveRequired(plan.note ?? DMMAPIError.noDownload.localizedDescription)
            }

            let workDir = Self.gameDownloadFolder(id)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            if let free = ItchLibrary.freeSpace(at: URL.documentsDirectory), game.fileSize > 0 {
                let needed = game.fileSize * 3 - free
                if needed > 0 { throw DMMInstallError.diskSpace(needed: needed) }
            }
            DMMLog.event("[dmm-download] start id=\(id) kind=\(kind.rawValue) parts=\(plan.files.count) bytes=\(game.fileSize)")

            var downloadedParts: [(url: URL, filename: String)] = []
            let partCount = plan.files.count
            for (idx, file) in plan.files.enumerated() {
                try Task.checkCancellation()
                let partNum = file.partNumber ?? (idx + 1)
                let partStaging = workDir.appendingPathComponent("part-\(partNum).bin")
                let metaFile = workDir.appendingPathComponent("part-\(partNum).name")
                if FileManager.default.fileExists(atPath: partStaging.path),
                   let savedName = try? String(contentsOf: metaFile, encoding: .utf8), !savedName.isEmpty {
                    downloadedParts.append((partStaging, savedName))
                    continue
                }
                let (request, cookies) = try await api.downloadRequest(for: file.url, site: game.site)
                let estimatedPartBytes = partCount == 1 ? UInt64(max(0, game.fileSize)) : 0
                downloads[id]?.progress = DMMDownloadProgress(
                    phase: .downloading, partIndex: idx + 1, partCount: partCount, totalBytes: estimatedPartBytes
                )
                let started = Date()
                let transfer = DMMTransfer(destination: partStaging, resumeFile: Self.resumeURL(id, part: partNum),
                                           productID: id, cookies: cookies) { done, total in
                    Task { @MainActor in
                        guard var item = DMMLibrary.shared.downloads[id] else { return }
                        item.progress.phase = .downloading
                        item.progress.partIndex = idx + 1
                        item.progress.partCount = partCount
                        item.progress.doneBytes = done
                        if total > 0 { item.progress.totalBytes = total }
                        let elapsed = Date().timeIntervalSince(started)
                        if elapsed > 1 { item.progress.bytesPerSecond = Double(done) / elapsed }
                        DMMLibrary.shared.downloads[id] = item
                    }
                }
                let result = try await transfer.run(request)
                let safeFilename = ItchLibrary.safeName(file.filename ?? result.filename)
                try? Data(safeFilename.utf8).write(to: metaFile, options: .atomic)
                downloadedParts.append((partStaging, safeFilename))
            }

            try Task.checkCancellation()
            try await installDownloadedParts(id: id, game: game, parts: downloadedParts)
            try? FileManager.default.removeItem(at: workDir)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if downloads[id] != nil { downloads[id]?.state = .paused }
                DMMLog.event("[dmm-download] paused id=\(id)")
            } else {
                downloads[id]?.state = .failed(error.localizedDescription)
                handle(error, context: "download id=\(id)", report: false)
            }
        }
        active = nil
        pump()
    }

    private func installDownloadedParts(id: String, game: DMMOwnedGame, parts downloadedParts: [(url: URL, filename: String)]) async throws {
        let record = installed[id]
        let folder = record?.folder ?? (Self.installRoot + "/" + ItchLibrary.safeName(game.id))
        let target = Self.drive.appendingPathComponent(folder, isDirectory: true)
        let workDir = Self.gameDownloadFolder(id)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let partCount = max(1, downloadedParts.count)
        downloads[id]?.progress = DMMDownloadProgress(phase: .unpacking, partIndex: partCount, partCount: partCount)
        let title = game.title
        let wasSetup = record?.setup != nil
        let installBytes: Int64 = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let report: (UInt64, UInt64) -> Void = { done, total in
                Task { @MainActor in
                    DMMLibrary.shared.downloads[id]?.progress = DMMDownloadProgress(
                        phase: .unpacking, partIndex: partCount, partCount: partCount, totalBytes: total, doneBytes: done
                    )
                }
            }

            // Case 1: Single .zip or .7z archive -> unpack natively with Shift-JIS filename support.
            if downloadedParts.count == 1,
               let archive = downloadedParts.first,
               var bytes = try ItchArchive.unpackAny(archive.url, to: target, preferShiftJIS: true, progress: report) {
                if ItchProgram.find(in: target, title: title) == nil, DMMSetup.installer(in: target) == nil {
                    let inner = try ItchArchive.unpackInner(in: target, preferShiftJIS: true, progress: report)
                    if inner.rar { throw DMMInstallError.rarOnly(folder: folder) }
                    bytes = bytes - min(bytes, inner.removed) + inner.unpacked
                }
                return Int64(bytes)
            }

            // Case 2: Split archive parts (.001/.002... or split zip/7z) without a .exe SFX -> join and unpack.
            let hasExePart = downloadedParts.contains {
                let lower = $0.filename.lowercased()
                return lower.hasSuffix(".exe") || lower.hasSuffix(".msi")
            }
            let isNumericSplit = downloadedParts.count > 1 && downloadedParts.first?.filename.lowercased().hasSuffix(".001") == true
            if isNumericSplit || (!hasExePart && downloadedParts.count > 1 && (ItchArchive.isZip(downloadedParts[0].url) || ItchArchive.is7z(downloadedParts[0].url))) {
                let combined = workDir.appendingPathComponent("combined.archive")
                defer { try? fm.removeItem(at: combined) }
                try DMMSetup.joinSplitParts(downloadedParts.map(\.url), to: combined)
                if var bytes = try ItchArchive.unpackAny(combined, to: target, preferShiftJIS: true, progress: report) {
                    if ItchProgram.find(in: target, title: title) == nil, DMMSetup.installer(in: target) == nil {
                        let inner = try ItchArchive.unpackInner(in: target, preferShiftJIS: true, progress: report)
                        if inner.rar { throw DMMInstallError.rarOnly(folder: folder) }
                        bytes = bytes - min(bytes, inner.removed) + inner.unpacked
                    }
                    return Int64(bytes)
                }
            }

            // Case 3: Self-extracting archive (.part1.exe + .part2.rar...) or Windows installer (.exe/.msi).
            if hasExePart {
                let isSetup = downloadedParts.count > 1 || downloadedParts.contains { DMMSetup.kind(of: $0.url, fileName: $0.filename) != nil }
                let keepGame = isSetup && record != nil && !wasSetup
                if fm.fileExists(atPath: target.path) && !keepGame { try fm.removeItem(at: target) }
                let place = isSetup ? target.appendingPathComponent(DMMSetup.folderName, isDirectory: true) : target
                if isSetup, fm.fileExists(atPath: place.path) { try fm.removeItem(at: place) }
                try fm.createDirectory(at: place, withIntermediateDirectories: true)
                var totalSize: Int64 = 0
                for part in downloadedParts {
                    let dest = place.appendingPathComponent(part.filename)
                    try? fm.removeItem(at: dest)
                    try fm.moveItem(at: part.url, to: dest)
                    totalSize += (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
                }
                return totalSize
            }

            // Case 4: Plain .rar archive(s) without an .exe SFX -> keep in the game folder and inform user.
            if downloadedParts.contains(where: { $0.filename.lowercased().hasSuffix(".rar") }) {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                for part in downloadedParts {
                    let dest = target.appendingPathComponent(part.filename)
                    try? fm.removeItem(at: dest)
                    try fm.moveItem(at: part.url, to: dest)
                }
                throw DMMInstallError.rarOnly(folder: folder)
            }

            let ext = downloadedParts.first.map { ($0.filename as NSString).pathExtension } ?? ""
            throw DMMInstallError.unsupportedFile(ext.isEmpty ? "an unknown file" : ".\(ext)")
        }.value

        var finished = DMMInstalledGame(
            productID: id, title: title, folder: folder, version: game.updatedAt,
            launchExe: "", installBytes: installBytes, site: game.site, floor: game.floor
        )
        let downloadedSetup = FileManager.default.fileExists(atPath: target.appendingPathComponent(DMMSetup.folderName).path)
        let program = downloadedSetup ? nil : ItchProgram.find(in: target, title: title)
        if let program {
            finished.launchExe = program
        } else if let (setupKind, installer) = DMMSetup.installer(in: target) {
            let script = target.appendingPathComponent(DMMSetup.folderName + "/" + DMMSetup.scriptName)
            try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(DMMSetup.script(
                kind: setupKind,
                installer: ItchSetup.windowsPath(folder + "/" + installer),
                target: ItchSetup.windowsPath(folder),
                title: title
            ).utf8).write(to: script, options: .atomic)
            finished.launchExe = DMMSetup.folderName + "/" + DMMSetup.scriptName
            finished.setup = setupKind
            finished.setupSince = Date()
            DMMLog.event("[dmm-setup] ready id=\(id) kind=\(setupKind.rawValue)")
        } else {
            throw DMMInstallError.noProgram
        }

        installed[id] = finished
        writeInstalled()
        downloads[id] = nil
        await LibraryModel.shared.upsertDMM(finished, cover: game.cover)
        DMMLog.event("[dmm-download] done id=\(id) bytes=\(installBytes)")
    }

    // MARK: Installers & SFX

    func finishSetups() {
        guard !inSession else { return }
        for (id, record) in installed where record.setup != nil {
            let target = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
            guard FileManager.default.fileExists(atPath: target.appendingPathComponent(DMMSetup.folderName + "/" + DMMSetup.ranName).path) else { continue }
            var folder = record.folder
            var program = ItchProgram.find(in: target, title: record.title)
            if program == nil, let since = record.setupSince,
               let other = ItchSetup.installedElsewhere(drive: Self.drive, title: record.title, since: since) {
                program = ItchProgram.find(in: Self.drive.appendingPathComponent(other, isDirectory: true), title: record.title)
                if program != nil { folder = other }
            }
            guard let program else {
                try? FileManager.default.removeItem(at: target.appendingPathComponent(DMMSetup.folderName + "/" + DMMSetup.ranName))
                DMMLog.event("[dmm-setup] nothing installed id=\(id)")
                continue
            }
            let fm = FileManager.default
            try? fm.removeItem(at: target.appendingPathComponent(DMMSetup.folderName, isDirectory: true))
            if folder != record.folder, ((try? fm.contentsOfDirectory(atPath: target.path)) ?? []).isEmpty { try? fm.removeItem(at: target) }
            var done = record
            done.folder = folder
            done.launchExe = program
            done.setup = nil
            done.setupSince = nil
            installed[id] = done
            writeInstalled()
            let cover = game(id)?.cover, finished = done
            Task { await LibraryModel.shared.upsertDMM(finished, cover: cover, setupFinished: true) }
            DMMLog.event("[dmm-setup] installed id=\(id) kind=\(record.setup?.rawValue ?? "") own-folder=\(folder == record.folder ? 1 : 0)")
        }
    }

    // MARK: Sessions & background

    func sessionChanged(active running: Bool) {
        guard running != inSession else { return }
        inSession = running
        if running {
            if let current = active { resumeAfterSession.insert(current.id); current.task.cancel() }
            for id in queue { resumeAfterSession.insert(id); downloads[id]?.state = .paused }
            queue.removeAll()
        } else {
            finishSetups()
            let resume = resumeAfterSession.sorted()
            resumeAfterSession.removeAll()
            for id in resume { enqueue(id, kind: downloads[id]?.kind ?? .install) }
        }
    }

    var sessionRunning: Bool {
        LibraryModel.shared.current != nil || wine_process_is_running() != 0 || wineserver_is_running() != 0
    }

    func reconcileSession() { sessionChanged(active: sessionRunning) }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileSession()
                if !self.hasActiveDownload { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    private func beginGrace() {
        guard hasActiveDownload, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "FANZA/DMM download") { [weak self] in
            MainActor.assumeIsolated {
                self?.pauseForBackground()
                self?.endGrace()
            }
        }
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    private func pauseForBackground() {
        if let current = active { resumeAfterBackground.insert(current.id); current.task.cancel() }
        for id in queue { resumeAfterBackground.insert(id); downloads[id]?.state = .paused }
        queue.removeAll()
        DMMLog.event("[dmm-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let ids = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for id in ids { enqueue(id, kind: downloads[id]?.kind ?? .install) }
    }
}
