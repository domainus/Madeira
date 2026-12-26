// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// The DLsite account's Windows PC games and their downloads.
//
// DLsite owns authentication via an interactive web sign-in (capturing session cookies
// into the device Keychain). Owned works come from Play v4 (content/sales + content/works),
// filtered to PC games and Windows software. Downloads resolve through Play v3:
// single .zip/.7z archives unpack natively (with Shift-JIS filename support for Japanese
// archives), multi-part .001/.002 archives join and unpack natively, and self-extracting
// archives (.part1.exe + .part2.rar, WinRAR/7z SFX) or Windows installers (.exe/.msi)
// run once in the Wine desktop into C:\DLsite\<workID>; afterwards Play starts the game.
// `env.MADEIRA_DLSITE = 0` turns the whole thing off.
// Log tags: [dlsite-library], [dlsite-download], [dlsite-setup] (work IDs, counts and
// short reason codes; never cookies, serials, or account credentials).

/// A DLsite game Madeira installed: where, which version, and how it starts.
struct DLsiteInstalledGame: Codable, Sendable {
    var workID: String
    var title: String
    /// Install folder relative to drive_c ("DLsite/RJ01234567").
    var folder: String
    /// Last release/upgrade timestamp from DLsite when installed.
    var version: String
    /// Program relative to the install folder, with "/" separators.
    var launchExe: String
    var installBytes: Int64
    /// Set while a downloaded SFX or installer has not finished running yet.
    var setup: DLsiteSetup.Kind? = nil
    /// When the installer/SFX was downloaded: a folder it made elsewhere is newer.
    var setupSince: Date? = nil
    var programPath: String { folder + "/" + launchExe }
}

struct DLsiteDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, downloading, unpacking }
    var phase: Phase = .preparing
    var partIndex: Int = 1
    var partCount: Int = 1
    var totalBytes: UInt64 = 0
    var doneBytes: UInt64 = 0
    var bytesPerSecond: Double = 0
    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

enum DLsiteInstallError: LocalizedError {
    case diskSpace(needed: Int64)
    case unsupportedFile(String)
    case rarOnly(folder: String)
    case noProgram

    var errorDescription: String? {
        switch self {
        case .diskSpace(let needed):
            return "Not enough free space on this device: this download needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more. Free some space, then try again."
        case .unsupportedFile(let name):
            return "This work comes as \(name), which Madeira cannot unpack yet. Archives (.zip, .7z, split .001, self-extracting .exe) and Windows installers (.exe, .msi) install automatically."
        case .rarOnly(let folder):
            return "This work downloaded as a .rar archive, which Madeira cannot unpack natively. The archive was saved in drive_c\\\(folder.replacingOccurrences(of: "/", with: "\\")); unpack it with another app in Files, then add the game's .exe with + in the library."
        case .noProgram:
            return "Madeira could not tell which program starts this game. Open its folder in drive_c\\DLsite and add the game's .exe with + in the library."
        }
    }

    var reason: String {
        switch self {
        case .diskSpace: return "disk-space"
        case .unsupportedFile: return "unsupported-file"
        case .rarOnly: return "rar-only"
        case .noProgram: return "no-program"
        }
    }
}

/// Self-extracting archives (WinRAR SFX `.part1.exe` + `.part2.rar`, 7-Zip SFX) and Windows
/// installers (Inno Setup, NSIS, MSI, other), executed once in the Wine desktop into the
/// game's own folder.
enum DLsiteSetup {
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
        // WinRAR SFX (very common for DLsite split .part1.exe + .part2.rar): "Rar!\x1a\x07"
        if hasBytes([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .winrarSFX }
        // 7-Zip SFX: "7z\xbc\xaf\x27\x1c"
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
        return ["@echo off", "rem Madeira: DLsite setup/SFX for \(safeTitle) (DLsiteLibrary.swift).", command,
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

    /// Concatenates multi-part split archives (`.001`, `.002`, ...) into one archive file.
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
                // FileHandle's reads are autoreleased: without a pool the whole archive stays in memory.
                let data = try autoreleasepool { try input.read(upToCount: chunk) } ?? Data()
                if data.isEmpty { break }
                try output.write(contentsOf: data)
            }
        }
    }
}

/// One authenticated DLsite file download with pause/resume data and safe cross-host redirect cookies.
final class DLsiteTransfer: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    struct Result {
        var filename: String
        var totalBytes: UInt64
    }

    private var continuation: CheckedContinuation<Result, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let destination: URL
    private let resumeFile: URL
    private let workID: String
    private let cookies: [DLsiteSessionCookie]
    private let progress: @Sendable (UInt64, UInt64) -> Void
    private var moveError: Error?
    private var resolvedFilename: String?
    private var finalBytes: UInt64 = 0

    init(destination: URL, resumeFile: URL, workID: String, cookies: [DLsiteSessionCookie],
         progress: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.destination = destination
        self.resumeFile = resumeFile
        self.workID = workID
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
        if let url = next.url, let cookieHeader = DLsiteFormat.cookieHeader(for: url, cookies: cookies) {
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
        if status == 401 || status == 403 {
            moveError = DLsiteAPIError.sessionExpired
            return
        }
        guard (200..<300).contains(status) else {
            moveError = DLsiteAPIError.http(status)
            return
        }
        let candidateName = DLsiteFormat.suggestedFilename(
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            responseURL: http?.url,
            fallbackWorkID: workID
        )
        do {
            try DLsiteFormat.validateDownloadedFile(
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
            continuation?.resume(returning: Result(filename: resolvedFilename ?? "\(workID).zip", totalBytes: finalBytes))
        }
        continuation = nil
    }
}

@MainActor final class DLsiteLibrary: ObservableObject {
    static let shared = DLsiteLibrary()

    /// Off with `env.MADEIRA_DLSITE = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_DLSITE", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var owned: [DLsiteOwnedWork] = []
    @Published private(set) var installed: [String: DLsiteInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    /// Resolved download plan per work (files + optional serial numbers), loaded on demand.
    enum PlanState: Equatable { case ready(DLsiteDownloadPlan), unavailable(String) }
    @Published private(set) var plans: [String: PlanState] = [:]
    @Published var error: String?

    struct Download: Equatable {
        enum Kind: String { case install, update }
        enum State: Equatable { case queued, active, paused, failed(String) }
        var kind: Kind
        var state: State
        var progress = DLsiteDownloadProgress()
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
    private let api = DLsiteAPI.shared

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func work(_ id: String) -> DLsiteOwnedWork? { owned.first { $0.id == id } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "DLsite"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("dlsite-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("dlsite-installed.json") }
    private static var downloadsFolder: URL { support.appendingPathComponent("dlsite-downloads", isDirectory: true) }
    private static func workDownloadFolder(_ id: String) -> URL {
        downloadsFolder.appendingPathComponent(ItchLibrary.safeName(id), isDirectory: true)
    }
    private static func resumeURL(_ id: String, part: Int) -> URL {
        workDownloadFolder(id).appendingPathComponent("part-\(part).resume")
    }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var works: [DLsiteOwnedWork] }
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
            if let name { loadCache(account: name) }
            DLsiteLog.event("[dlsite-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count) installed=\(installed.count)")
            if signedIn, Date().timeIntervalSince(libraryUpdated ?? .distantPast) > 6 * 3600 {
                await refreshLibrary(interactive: false)
            }
        }
    }

    private func loadCache(account: String) {
        guard let data = try? Data(contentsOf: Self.cacheURL), data.count <= 32 << 20,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 1,
              cache.account == Self.accountKey(account) else { return }
        owned = cache.works
        libraryUpdated = cache.updated
    }

    private func writeCache() {
        guard let updated = libraryUpdated, let accountName else { return }
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(version: 1, updated: updated, account: Self.accountKey(accountName), works: owned))
            .write(to: Self.cacheURL, options: .atomic)
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: DLsiteInstalledGame].self, from: data) else { return }
        installed = records.filter { FileManager.default.fileExists(atPath: Self.drive.appendingPathComponent($0.value.programPath).path) }
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    func signIn(cookies: [DLsiteSessionCookie]) async throws {
        let name = try await api.signIn(cookies: cookies)
        signedIn = true
        accountName = name
        owned = []; libraryUpdated = nil; plans = [:]
        DLsiteLog.event("[dlsite-library] signed in")
        await refreshLibrary(interactive: true)
    }

    func signOut() {
        for id in Array(downloads.keys) { pause(id) }
        Task { await api.signOut() }
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; owned = []; libraryUpdated = nil; plans = [:]
        DLsiteLog.event("[dlsite-library] signed out")
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if case DLsiteAPIError.signedOut = error { signedIn = false; accountName = nil }
        if case DLsiteAPIError.sessionExpired = error { signedIn = false; accountName = nil }
        let reason = (error as? DLsiteAPIError)?.reason
            ?? (error as? ItchArchiveError)?.reason
            ?? (error as? DLsiteInstallError)?.reason
            ?? (error as? URLError).map { "url-\($0.code.rawValue)" }
            ?? String(describing: type(of: error))
        DLsiteLog.event("[dlsite-library] \(context) failed reason=\(reason)")
        if report { self.error = error.localizedDescription }
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool = true) async {
        guard Self.enabled, signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            owned = try await api.ownedGames()
            libraryUpdated = Date()
            writeCache()
            DLsiteLog.event("[dlsite-library] owned games=\(owned.count)")
        } catch {
            handle(error, context: "library", report: interactive)
        }
    }

    func loadPlan(_ id: String, force: Bool = false) async {
        guard signedIn, force || plans[id] == nil else { return }
        do {
            let plan = try await api.downloadPlan(workID: id)
            plans[id] = .ready(plan)
        } catch {
            let reason = (error as? DLsiteAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? "error"
            DLsiteLog.event("[dlsite-library] plan id=\(id) failed reason=\(reason)")
            if error is DLsiteAPIError { plans[id] = .unavailable(error.localizedDescription) }
        }
    }

    func updateAvailable(_ id: String) -> Bool {
        guard let record = installed[id], let work = work(id) else { return false }
        return !work.updatedAt.isEmpty && !record.version.isEmpty && work.updatedAt != record.version
    }

    func hasPartialDownload(_ id: String) -> Bool {
        let dir = Self.workDownloadFolder(id)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".resume") }
    }

    // MARK: Downloads

    func install(_ id: String) { enqueue(id, kind: installed[id] == nil ? .install : .update) }

    private func enqueue(_ id: String, kind: Download.Kind) {
        guard Self.enabled else { return }
        guard signedIn else { error = "Sign in to DLsite to download games."; return }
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
            try? FileManager.default.removeItem(at: Self.workDownloadFolder(id))
            DLsiteLog.event("[dlsite-download] cancelled id=\(id) partial-files-removed=1")
        }
    }

    func uninstall(_ id: String) {
        guard let record = installed[id], !inSession else { return }
        pause(id); downloads[id] = nil
        installed[id] = nil
        writeInstalled()
        LibraryModel.shared.removeDLsite(workID: id)
        let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        DLsiteLog.event("[dlsite-download] uninstalled id=\(id)")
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
            guard let work = self.work(id) else { throw DLsiteAPIError.invalid("unknown-work") }
            downloads[id]?.progress = DLsiteDownloadProgress(phase: .preparing)
            let plan = try await api.downloadPlan(workID: id)
            plans[id] = .ready(plan)
            guard !plan.files.isEmpty else { throw DLsiteAPIError.noDownload }

            let record = installed[id]
            let folder = record?.folder ?? (Self.installRoot + "/" + ItchLibrary.safeName(work.id))
            let target = Self.drive.appendingPathComponent(folder, isDirectory: true)
            let workDir = Self.workDownloadFolder(id)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            if let free = ItchLibrary.freeSpace(at: URL.documentsDirectory), work.pcFileSize > 0 {
                let needed = work.pcFileSize * 3 - free
                if needed > 0 { throw DLsiteInstallError.diskSpace(needed: needed) }
            }
            DLsiteLog.event("[dlsite-download] start id=\(id) kind=\(kind.rawValue) parts=\(plan.files.count) bytes=\(work.pcFileSize)")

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
                let (request, cookies) = try await api.downloadRequest(for: file.url)
                let estimatedPartBytes = partCount == 1 ? UInt64(max(0, work.pcFileSize)) : 0
                downloads[id]?.progress = DLsiteDownloadProgress(
                    phase: .downloading, partIndex: idx + 1, partCount: partCount, totalBytes: estimatedPartBytes
                )
                let started = Date()
                let transfer = DLsiteTransfer(destination: partStaging, resumeFile: Self.resumeURL(id, part: partNum),
                                              workID: id, cookies: cookies) { done, total in
                    Task { @MainActor in
                        guard var item = DLsiteLibrary.shared.downloads[id] else { return }
                        item.progress.phase = .downloading
                        item.progress.partIndex = idx + 1
                        item.progress.partCount = partCount
                        item.progress.doneBytes = done
                        if total > 0 { item.progress.totalBytes = total }
                        let elapsed = Date().timeIntervalSince(started)
                        if elapsed > 1 { item.progress.bytesPerSecond = Double(done) / elapsed }
                        DLsiteLibrary.shared.downloads[id] = item
                    }
                }
                let result = try await transfer.run(request)
                let safeFilename = ItchLibrary.safeName(result.filename)
                try? Data(safeFilename.utf8).write(to: metaFile, options: .atomic)
                downloadedParts.append((partStaging, safeFilename))
            }

            try Task.checkCancellation()
            downloads[id]?.progress = DLsiteDownloadProgress(phase: .unpacking, partIndex: partCount, partCount: partCount)
            let title = work.title
            let wasSetup = record?.setup != nil
            let installBytes: Int64 = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let report: (UInt64, UInt64) -> Void = { done, total in
                    Task { @MainActor in
                        DLsiteLibrary.shared.downloads[id]?.progress = DLsiteDownloadProgress(
                            phase: .unpacking, partIndex: partCount, partCount: partCount, totalBytes: total, doneBytes: done
                        )
                    }
                }

                // Case 1: Single .zip or .7z archive -> unpack natively with Shift-JIS filename support.
                if downloadedParts.count == 1,
                   let archive = downloadedParts.first,
                   var bytes = try ItchArchive.unpackAny(archive.url, to: target, preferShiftJIS: true, progress: report) {
                    if ItchProgram.find(in: target, title: title) == nil, DLsiteSetup.installer(in: target) == nil {
                        let inner = try ItchArchive.unpackInner(in: target, preferShiftJIS: true, progress: report)
                        if inner.rar { throw DLsiteInstallError.rarOnly(folder: folder) }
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
                    try DLsiteSetup.joinSplitParts(downloadedParts.map(\.url), to: combined)
                    if var bytes = try ItchArchive.unpackAny(combined, to: target, preferShiftJIS: true, progress: report) {
                        if ItchProgram.find(in: target, title: title) == nil, DLsiteSetup.installer(in: target) == nil {
                            let inner = try ItchArchive.unpackInner(in: target, preferShiftJIS: true, progress: report)
                            if inner.rar { throw DLsiteInstallError.rarOnly(folder: folder) }
                            bytes = bytes - min(bytes, inner.removed) + inner.unpacked
                        }
                        return Int64(bytes)
                    }
                }

                // Case 3: Self-extracting archive (.part1.exe + .part2.rar...) or Windows installer (.exe/.msi).
                if hasExePart {
                    let isSetup = downloadedParts.count > 1 || downloadedParts.contains { DLsiteSetup.kind(of: $0.url, fileName: $0.filename) != nil }
                    let keepGame = isSetup && record != nil && !wasSetup
                    if fm.fileExists(atPath: target.path) && !keepGame { try fm.removeItem(at: target) }
                    let place = isSetup ? target.appendingPathComponent(DLsiteSetup.folderName, isDirectory: true) : target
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
                    throw DLsiteInstallError.rarOnly(folder: folder)
                }

                let ext = downloadedParts.first.map { ($0.filename as NSString).pathExtension } ?? ""
                throw DLsiteInstallError.unsupportedFile(ext.isEmpty ? "an unknown file" : ".\(ext)")
            }.value

            try? FileManager.default.removeItem(at: workDir)

            var finished = DLsiteInstalledGame(
                workID: id, title: title, folder: folder, version: work.updatedAt,
                launchExe: "", installBytes: installBytes
            )
            let downloadedSetup = FileManager.default.fileExists(atPath: target.appendingPathComponent(DLsiteSetup.folderName).path)
            let program = downloadedSetup ? nil : ItchProgram.find(in: target, title: title)
            if let program {
                finished.launchExe = program
            } else if let (setupKind, installer) = DLsiteSetup.installer(in: target) {
                let script = target.appendingPathComponent(DLsiteSetup.folderName + "/" + DLsiteSetup.scriptName)
                try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(DLsiteSetup.script(
                    kind: setupKind,
                    installer: ItchSetup.windowsPath(folder + "/" + installer),
                    target: ItchSetup.windowsPath(folder),
                    title: title
                ).utf8).write(to: script, options: .atomic)
                finished.launchExe = DLsiteSetup.folderName + "/" + DLsiteSetup.scriptName
                finished.setup = setupKind
                finished.setupSince = Date()
                DLsiteLog.event("[dlsite-setup] ready id=\(id) kind=\(setupKind.rawValue)")
            } else {
                throw DLsiteInstallError.noProgram
            }

            installed[id] = finished
            writeInstalled()
            downloads[id] = nil
            await LibraryModel.shared.upsertDLsite(finished, cover: work.cover)
            DLsiteLog.event("[dlsite-download] done id=\(id) bytes=\(installBytes)")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if downloads[id] != nil { downloads[id]?.state = .paused }
                DLsiteLog.event("[dlsite-download] paused id=\(id)")
            } else {
                downloads[id]?.state = .failed(error.localizedDescription)
                handle(error, context: "download id=\(id)", report: false)
            }
        }
        active = nil
        pump()
    }

    // MARK: Installers & SFX

    func finishSetups() {
        guard !inSession else { return }
        for (id, record) in installed where record.setup != nil {
            let target = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
            guard FileManager.default.fileExists(atPath: target.appendingPathComponent(DLsiteSetup.folderName + "/" + DLsiteSetup.ranName).path) else { continue }
            var folder = record.folder
            var program = ItchProgram.find(in: target, title: record.title)
            if program == nil, let since = record.setupSince,
               let other = ItchSetup.installedElsewhere(drive: Self.drive, title: record.title, since: since) {
                program = ItchProgram.find(in: Self.drive.appendingPathComponent(other, isDirectory: true), title: record.title)
                if program != nil { folder = other }
            }
            guard let program else {
                try? FileManager.default.removeItem(at: target.appendingPathComponent(DLsiteSetup.folderName + "/" + DLsiteSetup.ranName))
                DLsiteLog.event("[dlsite-setup] nothing installed id=\(id)")
                continue
            }
            let fm = FileManager.default
            try? fm.removeItem(at: target.appendingPathComponent(DLsiteSetup.folderName, isDirectory: true))
            if folder != record.folder, ((try? fm.contentsOfDirectory(atPath: target.path)) ?? []).isEmpty { try? fm.removeItem(at: target) }
            var done = record
            done.folder = folder
            done.launchExe = program
            done.setup = nil
            done.setupSince = nil
            installed[id] = done
            writeInstalled()
            let cover = work(id)?.cover, finished = done
            Task { await LibraryModel.shared.upsertDLsite(finished, cover: cover, setupFinished: true) }
            DLsiteLog.event("[dlsite-setup] installed id=\(id) kind=\(record.setup?.rawValue ?? "") own-folder=\(folder == record.folder ? 1 : 0)")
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
        grace = UIApplication.shared.beginBackgroundTask(withName: "DLsite download") { [weak self] in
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
        DLsiteLog.event("[dlsite-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let ids = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for id in ids { enqueue(id, kind: downloads[id]?.kind ?? .install) }
    }
}
