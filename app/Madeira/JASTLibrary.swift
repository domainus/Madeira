// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// The JAST USA account's Windows games and their downloads.
//
// Authentication exchanges email + password for a JWT access token and refresh token
// kept in the device Keychain (never storing the password). Owned games come from
// /shop/account/user-games, Windows download entries from /shop/account/game-translations/<id>,
// and signed download URLs from /shop/account/user-games/generate-link.
// Archives (.zip, .7z) unpack natively (with Shift-JIS fallback for Japanese builds)
// into C:\JAST\<folder>; Windows installers (.exe, .msi) run once in the Wine desktop
// via ItchSetup/DLsiteSetup and then switch Play to the installed game executable.
// `env.MADEIRA_JAST = 0` turns the whole thing off.
// Log tags: [jast-library], [jast-download], [jast-setup] (game IDs, counts and short
// reason codes; never tokens, passwords, emails, or signed URLs).

struct JASTInstalledGame: Codable, Sendable {
    var gameID: Int
    var productCode: String
    var title: String
    /// Install folder relative to drive_c ("JAST/Game Name").
    var folder: String
    var gameLinkID: Int
    var version: String
    /// Program relative to the install folder, with "/" separators.
    var launchExe: String
    var installBytes: Int64
    /// Set while a downloaded installer or SFX has not finished running yet.
    var setup: DLsiteSetup.Kind? = nil
    var setupSince: Date? = nil
    var programPath: String { folder + "/" + launchExe }
}

struct JASTDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, downloading, unpacking }
    var phase: Phase = .preparing
    var totalBytes: UInt64 = 0
    var doneBytes: UInt64 = 0
    var bytesPerSecond: Double = 0
    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

enum JASTInstallError: LocalizedError {
    case diskSpace(needed: Int64)
    case unsupportedFile(String)
    case rarOnly(folder: String)
    case noProgram

    var errorDescription: String? {
        switch self {
        case .diskSpace(let needed):
            return "Not enough free space on this device: this download needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more. Free some space, then try again."
        case .unsupportedFile(let name):
            return "This game comes as \(name), which Madeira cannot unpack yet. Only .zip and .7z archives, .exe files and .msi installers install from JAST USA for now."
        case .rarOnly(let folder):
            return "This game downloaded as a .rar archive, which Madeira cannot unpack natively. The archive was saved in drive_c\\\(folder.replacingOccurrences(of: "/", with: "\\")); unpack it with another app in Files, then add the game's .exe with + in the library."
        case .noProgram:
            return "Madeira could not tell which program starts this game. Open its folder in drive_c\\JAST and add the game's .exe with + in the library."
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

/// One signed JAST USA file download with pause/resume data and filename detection.
final class JASTTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Result {
        var filename: String
        var totalBytes: UInt64
    }

    private var continuation: CheckedContinuation<Result, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let destination: URL
    private let resumeFile: URL
    private let gameID: Int
    private let fallbackLabel: String
    private let progress: @Sendable (UInt64, UInt64) -> Void
    private var moveError: Error?
    private var resolvedFilename: String?
    private var finalBytes: UInt64 = 0

    init(destination: URL, resumeFile: URL, gameID: Int, fallbackLabel: String,
         progress: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.destination = destination
        self.resumeFile = resumeFile
        self.gameID = gameID
        self.fallbackLabel = fallbackLabel
        self.progress = progress
    }

    func run(_ request: URLRequest) async throws -> Result {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                self.continuation = continuation
                let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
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
        guard (200..<300).contains(status) else {
            moveError = JASTAPIError.http(status)
            return
        }
        resolvedFilename = JASTFormat.suggestedFilename(
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            responseURL: http?.url,
            fallbackLabel: fallbackLabel,
            gameID: gameID
        )
        do {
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
            continuation?.resume(returning: Result(filename: resolvedFilename ?? "jast-\(gameID).zip", totalBytes: finalBytes))
        }
        continuation = nil
    }
}

@MainActor final class JASTLibrary: ObservableObject {
    static let shared = JASTLibrary()

    /// Off with `env.MADEIRA_JAST = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_JAST", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var owned: [JASTOwnedGame] = []
    @Published private(set) var installed: [Int: JASTInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    /// Available Windows downloads for each game, loaded on demand.
    enum Choice: Equatable { case entries([JASTDownloadEntry]), unavailable(String) }
    @Published private(set) var choices: [Int: Choice] = [:]
    @Published var error: String?

    struct Download: Equatable {
        enum Kind: String { case install, update }
        enum State: Equatable { case queued, active, paused, failed(String) }
        var kind: Kind
        var state: State
        var progress = JASTDownloadProgress()
    }
    @Published private(set) var downloads: [Int: Download] = [:]
    private var selectedLinks: [Int: Int] = [:]
    private var queue: [Int] = []
    private var active: (id: Int, task: Task<Void, Never>)?
    private var inSession = false
    private var resumeAfterSession = Set<Int>()
    private var resumeAfterBackground = Set<Int>()
    private var started = false
    private var timer: Timer?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private let api = JASTAPI.shared

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ id: Int) -> JASTOwnedGame? { owned.first { $0.id == id } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "JAST"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("jast-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("jast-installed.json") }
    private static var downloadsFolder: URL { support.appendingPathComponent("jast-downloads", isDirectory: true) }
    private static func archiveURL(_ id: Int, linkID: Int) -> URL {
        downloadsFolder.appendingPathComponent("\(id)-\(linkID).bin")
    }
    private static func nameURL(_ id: Int, linkID: Int) -> URL {
        downloadsFolder.appendingPathComponent("\(id)-\(linkID).name")
    }
    private static func resumeURL(_ id: Int) -> URL { downloadsFolder.appendingPathComponent("\(id).resume") }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [JASTOwnedGame] }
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
            signedIn = await api.signedIn
            accountName = await api.accountName
            if let name = accountName { loadCache(account: name) }
            JASTLog.event("[jast-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count) installed=\(installed.count)")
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
              let records = try? JSONDecoder().decode([Int: JASTInstalledGame].self, from: data) else { return }
        installed = records.filter { FileManager.default.fileExists(atPath: Self.drive.appendingPathComponent($0.value.programPath).path) }
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    func signIn(email: String, password: String) async throws {
        let name = try await api.signIn(email: email, password: password)
        signedIn = true
        accountName = name
        owned = []; libraryUpdated = nil; choices = [:]
        JASTLog.event("[jast-library] signed in")
        await refreshLibrary(interactive: true)
    }

    func signOut() {
        for id in Array(downloads.keys) { pause(id) }
        Task { await api.signOut() }
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; owned = []; libraryUpdated = nil; choices = [:]
        JASTLog.event("[jast-library] signed out")
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if case JASTAPIError.signedOut = error { signedIn = false; accountName = nil }
        if case JASTAPIError.sessionExpired = error { signedIn = false; accountName = nil }
        let reason = (error as? JASTAPIError)?.reason
            ?? (error as? ItchArchiveError)?.reason
            ?? (error as? JASTInstallError)?.reason
            ?? (error as? URLError).map { "url-\($0.code.rawValue)" }
            ?? String(describing: type(of: error))
        JASTLog.event("[jast-library] \(context) failed reason=\(reason)")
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
            JASTLog.event("[jast-library] owned games=\(owned.count)")
        } catch {
            handle(error, context: "library", report: interactive)
        }
    }

    func loadChoice(_ id: Int, force: Bool = false) async {
        guard signedIn, force || choices[id] == nil, let game = self.game(id) else { return }
        guard let transID = game.preferredTranslationID else {
            choices[id] = .unavailable(JASTAPIError.noWindowsDownload.localizedDescription)
            return
        }
        do {
            let entries = try await api.downloads(translationID: transID)
            if entries.contains(where: { $0.kind == .game }) {
                choices[id] = .entries(entries)
            } else {
                choices[id] = .unavailable(JASTAPIError.noWindowsDownload.localizedDescription)
            }
        } catch {
            let reason = (error as? JASTAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? "error"
            JASTLog.event("[jast-library] translations id=\(id) failed reason=\(reason)")
            if error is JASTAPIError { choices[id] = .unavailable(error.localizedDescription) }
        }
    }

    func primaryDownload(for id: Int) -> JASTDownloadEntry? {
        guard case .entries(let entries)? = choices[id] else { return nil }
        if let chosenLink = selectedLinks[id], let match = entries.first(where: { $0.gameLinkID == chosenLink }) {
            return match
        }
        return JASTFormat.chooseDownload(entries)
    }

    func updateAvailable(_ id: Int) -> Bool {
        guard let record = installed[id], let chosen = primaryDownload(for: id) else { return false }
        return chosen.gameLinkID != record.gameLinkID || (!chosen.version.isEmpty && chosen.version != record.version)
    }

    func hasPartialDownload(_ id: Int) -> Bool { FileManager.default.fileExists(atPath: Self.resumeURL(id).path) }

    // MARK: Downloads

    func install(_ id: Int, linkID: Int? = nil) {
        if let linkID { selectedLinks[id] = linkID }
        enqueue(id, kind: installed[id] == nil ? .install : .update)
    }

    private func enqueue(_ id: Int, kind: Download.Kind) {
        guard Self.enabled else { return }
        guard signedIn else { error = "Sign in to JAST USA to download games."; return }
        if active?.id == id || queue.contains(id) { return }
        if inSession { resumeAfterSession.insert(id); downloads[id] = Download(kind: kind, state: .paused); return }
        var item = downloads[id] ?? Download(kind: kind, state: .queued)
        item.state = .queued
        downloads[id] = item
        queue.append(id)
        startTimer()
        pump()
    }

    func pause(_ id: Int) {
        if let current = active, current.id == id {
            current.task.cancel()
        } else if let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            downloads[id]?.state = .paused
        }
        resumeAfterSession.remove(id)
    }

    func cancel(_ id: Int) {
        let running = active?.id == id ? active?.task : nil
        pause(id)
        downloads[id] = nil
        Task {
            await running?.value
            let fm = FileManager.default
            try? fm.removeItem(at: Self.resumeURL(id))
            for name in (try? fm.contentsOfDirectory(atPath: Self.downloadsFolder.path)) ?? [] where name.hasPrefix("\(id)-") {
                try? fm.removeItem(at: Self.downloadsFolder.appendingPathComponent(name))
            }
            JASTLog.event("[jast-download] cancelled id=\(id) partial-files-removed=1")
        }
    }

    func uninstall(_ id: Int) {
        guard let record = installed[id], !inSession else { return }
        pause(id); downloads[id] = nil
        installed[id] = nil
        writeInstalled()
        LibraryModel.shared.removeJAST(gameID: id)
        let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        JASTLog.event("[jast-download] uninstalled id=\(id)")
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

    private func run(_ id: Int) async {
        let kind = downloads[id]?.kind ?? .install
        do {
            guard let game = self.game(id) else { throw JASTAPIError.invalid("unknown-game") }
            downloads[id]?.progress = JASTDownloadProgress(phase: .preparing)
            await loadChoice(id, force: true)
            guard let chosen = primaryDownload(for: id) else { throw JASTAPIError.noWindowsDownload }

            let record = installed[id]
            let folder = record?.folder ?? (Self.installRoot + "/" + ItchLibrary.safeName(game.title))
            let target = Self.drive.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: Self.downloadsFolder, withIntermediateDirectories: true)

            let archive = Self.archiveURL(id, linkID: chosen.gameLinkID)
            let nameFile = Self.nameURL(id, linkID: chosen.gameLinkID)
            let filename: String
            if FileManager.default.fileExists(atPath: archive.path),
               let savedName = try? String(contentsOf: nameFile, encoding: .utf8), !savedName.isEmpty {
                filename = savedName
            } else {
                let signedURL = try await api.generateDownloadLink(gameID: chosen.gameID, gameLinkID: chosen.gameLinkID)
                var request = URLRequest(url: signedURL, timeoutInterval: 60)
                request.setValue("Madeira", forHTTPHeaderField: "User-Agent")
                JASTLog.event("[jast-download] start id=\(id) kind=\(kind.rawValue) link=\(chosen.gameLinkID)")
                downloads[id]?.progress = JASTDownloadProgress(phase: .downloading)
                let started = Date()
                let transfer = JASTTransfer(
                    destination: archive,
                    resumeFile: Self.resumeURL(id),
                    gameID: id,
                    fallbackLabel: chosen.label
                ) { done, total in
                    Task { @MainActor in
                        guard var item = JASTLibrary.shared.downloads[id] else { return }
                        item.progress.phase = .downloading
                        item.progress.doneBytes = done
                        if total > 0 { item.progress.totalBytes = total }
                        let elapsed = Date().timeIntervalSince(started)
                        if elapsed > 1 { item.progress.bytesPerSecond = Double(done) / elapsed }
                        JASTLibrary.shared.downloads[id] = item
                    }
                }
                let result = try await transfer.run(request)
                filename = ItchLibrary.safeName(result.filename)
                try? Data(filename.utf8).write(to: nameFile, options: .atomic)
            }

            try Task.checkCancellation()
            downloads[id]?.progress = JASTDownloadProgress(phase: .unpacking)
            let title = game.title
            let wasSetup = record?.setup != nil
            let installBytes: Int64 = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let report: (UInt64, UInt64) -> Void = { done, total in
                    Task { @MainActor in
                        JASTLibrary.shared.downloads[id]?.progress = JASTDownloadProgress(phase: .unpacking, totalBytes: total, doneBytes: done)
                    }
                }
                if var bytes = try ItchArchive.unpackAny(archive, to: target, preferShiftJIS: true, progress: report) {
                    try? fm.removeItem(at: archive)
                    try? fm.removeItem(at: nameFile)
                    if ItchProgram.find(in: target, title: title) == nil, DLsiteSetup.installer(in: target) == nil {
                        let inner = try ItchArchive.unpackInner(in: target, preferShiftJIS: true, progress: report)
                        if inner.rar { throw JASTInstallError.rarOnly(folder: folder) }
                        bytes = bytes - min(bytes, inner.removed) + inner.unpacked
                    }
                    return Int64(bytes)
                }
                let lower = filename.lowercased()
                let isExe = lower.hasSuffix(".exe") || lower.hasSuffix(".msi")
                if isExe {
                    let setup = DLsiteSetup.kind(of: archive, fileName: filename) != nil
                    let keepGame = setup && record != nil && !wasSetup
                    if fm.fileExists(atPath: target.path) && !keepGame { try fm.removeItem(at: target) }
                    let place = setup ? target.appendingPathComponent(DLsiteSetup.folderName, isDirectory: true) : target
                    if setup, fm.fileExists(atPath: place.path) { try fm.removeItem(at: place) }
                    try fm.createDirectory(at: place, withIntermediateDirectories: true)
                    let program = place.appendingPathComponent(filename)
                    try? fm.removeItem(at: program)
                    try fm.moveItem(at: archive, to: program)
                    try? fm.removeItem(at: nameFile)
                    return (try? fm.attributesOfItem(atPath: program.path)[.size] as? Int64) ?? 0
                }
                if lower.hasSuffix(".rar") {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    let dest = target.appendingPathComponent(filename)
                    try? fm.removeItem(at: dest)
                    try fm.moveItem(at: archive, to: dest)
                    try? fm.removeItem(at: nameFile)
                    throw JASTInstallError.rarOnly(folder: folder)
                }
                let ext = (filename as NSString).pathExtension
                throw JASTInstallError.unsupportedFile(ext.isEmpty ? "an unknown file" : ".\(ext)")
            }.value

            var finished = JASTInstalledGame(
                gameID: id, productCode: game.productCode, title: title, folder: folder,
                gameLinkID: chosen.gameLinkID, version: chosen.version, launchExe: "", installBytes: installBytes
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
                JASTLog.event("[jast-setup] ready id=\(id) kind=\(setupKind.rawValue)")
            } else {
                throw JASTInstallError.noProgram
            }

            installed[id] = finished
            writeInstalled()
            downloads[id] = nil
            await LibraryModel.shared.upsertJAST(finished, cover: game.cover)
            JASTLog.event("[jast-download] done id=\(id) bytes=\(installBytes)")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if downloads[id] != nil { downloads[id]?.state = .paused }
                JASTLog.event("[jast-download] paused id=\(id)")
            } else {
                downloads[id]?.state = .failed(error.localizedDescription)
                handle(error, context: "download id=\(id)", report: false)
            }
        }
        active = nil
        pump()
    }

    // MARK: Installers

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
                JASTLog.event("[jast-setup] nothing installed id=\(id)")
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
            let cover = game(id)?.cover, finished = done
            Task { await LibraryModel.shared.upsertJAST(finished, cover: cover, setupFinished: true) }
            JASTLog.event("[jast-setup] installed id=\(id) kind=\(record.setup?.rawValue ?? "") own-folder=\(folder == record.folder ? 1 : 0)")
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
        grace = UIApplication.shared.beginBackgroundTask(withName: "JAST USA download") { [weak self] in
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
        JASTLog.event("[jast-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let ids = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for id in ids { enqueue(id, kind: downloads[id]?.kind ?? .install) }
    }
}
