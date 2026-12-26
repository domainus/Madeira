// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Run a Windows patch installer (.exe, .msi, or .zip/.7z containing a patch installer)
// inside the same Wine prefix (drive_c) and install folder as an existing game,
// without altering the game's library entry.

import Foundation

/// Detected Windows patch installer type for argument pre-fill and launch wrapping.
enum PatchInstallerKind: String, Equatable, Sendable {
    case innoSetup
    case nsis
    case msi
    case selfExtracting
    case executable

    var displayName: String {
        switch self {
        case .innoSetup: return "Inno Setup installer"
        case .nsis: return "NSIS installer"
        case .msi: return "Windows Installer (.msi)"
        case .selfExtracting: return "Self-extracting archive"
        case .executable: return "Windows executable"
        }
    }
}

struct StagedGamePatch: Equatable, Sendable {
    var displayName: String
    /// Relative to `drive_c` pointing to the staged `.exe` or `.msi` installer file.
    var installerRelativePath: String
    /// Relative to `drive_c` pointing to the wrapper `.bat` script launched by Madeira.
    var launchRelativePath: String
    /// Full staging directory inside `drive_c/MadeiraPatches/<id>` (removed after session ends).
    var stagingDir: URL
    /// Target game's install folder formatted as Windows `C:\...` path.
    var targetWindowsFolder: String
    var kind: PatchInstallerKind
    var suggestedArguments: String
}

enum GamePatchError: LocalizedError {
    case unsupportedFile(String)
    case noExecutableInArchive
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFile(let ext):
            return "Choose a Windows patch installer (.exe, .msi, or .zip), not \(ext)."
        case .noExecutableInArchive:
            return "No Windows installer (.exe or .msi) was found inside that archive."
        case .copyFailed(let msg):
            return "Could not prepare the patch file: \(msg)"
        }
    }
}

/// Foundation-only patch detection, path mapping, and staging rules (tested on host).
enum GamePatchCore {
    static let stagingRoot = "MadeiraPatches"
    static let wrapperName = "run-patch.bat"
    static let doneMarkerName = ".patch-done"

    static func isPatchRelativePath(_ relativePath: String) -> Bool {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        let prefix = stagingRoot.lowercased() + "/"
        return normalized.hasPrefix(prefix)
    }

    static func safeFolderName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "game" : String(collapsed.prefix(48))
    }

    /// Produces an ASCII-safe filename for staging so `cmd.exe` batch scripts never choke
    /// on non-ASCII characters (the original Unicode name stays in `displayName`).
    static func safeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let ext = (base as NSString).pathExtension.lowercased()
        let stemRaw = ext.isEmpty ? base : (base as NSString).deletingPathExtension
        let cleanedScalars = stemRaw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isASCIIWord = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isSafePunct = v == 0x2D || v == 0x5F || v == 0x2E || v == 0x20
            return (isASCIIWord || isSafePunct) ? Character(scalar) : "-"
        }
        let stem = String(cleanedScalars)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        let finalStem = stem.isEmpty ? "patch" : String(stem.prefix(80))
        let safeExt = ext.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return safeExt.isEmpty ? "\(finalStem).exe" : "\(finalStem).\(safeExt)"
    }

    /// Computes the game's install folder relative to `drive_c`.
    /// Steam entries store the install folder directly in `relativePath`; all other stores
    /// store the executable path, whose parent is the install folder.
    static func gameInstallRelativeFolder(relativePath: String, isSteamApp: Bool) -> String {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if isSteamApp { return normalized }
        guard let slash = normalized.lastIndex(of: "/") else { return normalized }
        return String(normalized[..<slash])
    }

    static func windowsFolderPath(relativeFolder: String) -> String {
        let trimmed = relativeFolder
            .replacingOccurrences(of: "/", with: "\\")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
        return trimmed.isEmpty ? "C:\\" : "C:\\" + trimmed
    }

    static func detectKind(at url: URL) -> PatchInstallerKind {
        if url.pathExtension.lowercased() == "msi" { return .msi }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .executable }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 512 * 1024)) ?? Data()
        if sample.range(of: Data("Inno Setup Setup Data".utf8)) != nil
            || sample.range(of: Data("Inno Setup Messages".utf8)) != nil {
            return .innoSetup
        }
        if sample.range(of: Data("NullsoftInst".utf8)) != nil
            || sample.range(of: Data("Nullsoft.NSIS".utf8)) != nil {
            return .nsis
        }
        if sample.range(of: Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])) != nil
            || sample.range(of: Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) != nil {
            return .selfExtracting
        }
        return .executable
    }

    static func suggestedArguments(kind: PatchInstallerKind, targetWindowsFolder: String) -> String {
        switch kind {
        case .innoSetup:
            let escaped = targetWindowsFolder.replacingOccurrences(of: "\"", with: "")
            return "/DIR=\"\(escaped)\""
        case .nsis, .msi, .selfExtracting, .executable:
            return ""
        }
    }

    /// Generates a wrapper batch script that runs the installer synchronously (`start "" /wait`),
    /// then writes `.patch-done` so Madeira detects exit and closes the session automatically.
    static func wrapperScript(
        installerWindowsPath: String,
        isMSI: Bool,
        targetWindowsFolder: String,
        doneMarkerWindowsPath: String,
        arguments: String
    ) -> String {
        func cleanPath(_ s: String) -> String {
            s.replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "%", with: "%%")
        }
        let installer = cleanPath(installerWindowsPath)
        let target = cleanPath(targetWindowsFolder)
        let marker = cleanPath(doneMarkerWindowsPath)
        let args = arguments
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "%", with: "%%")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let launchLine: String
        if isMSI {
            launchLine = args.isEmpty
                ? "start \"\" /wait msiexec /i \"\(installer)\""
                : "start \"\" /wait msiexec /i \"\(installer)\" \(args)"
        } else {
            launchLine = args.isEmpty
                ? "start \"\" /wait \"\(installer)\""
                : "start \"\" /wait \"\(installer)\" \(args)"
        }

        return [
            "@echo off",
            "if exist \"\(target)\" cd /d \"\(target)\"",
            launchLine,
            "echo done>\"\(marker)\"",
        ].joined(separator: "\r\n") + "\r\n"
    }

    /// Picks the best patch installer executable inside an unpacked directory (e.g. from a patch .zip).
    static func findInstaller(in dir: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
        var candidates: [URL] = []
        for case let file as URL in enumerator {
            let ext = file.pathExtension.lowercased()
            guard ext == "exe" || ext == "msi" else { continue }
            let lower = file.lastPathComponent.lowercased()
            if lower.contains("unins") || lower.contains("vcredist") || lower.contains("dxsetup") { continue }
            candidates.append(file)
        }
        return candidates.min { a, b in
            let score: (URL) -> (Int, Int, String) = { url in
                let name = url.lastPathComponent.lowercased()
                let isPatchName = (name.contains("patch") || name.contains("setup") || name.contains("install") || name.contains("update")) ? 0 : 1
                let depth = url.pathComponents.count
                return (isPatchName, depth, name)
            }
            return score(a) < score(b)
        }
    }

    /// Places a source file at `destination`. Uses `moveItem` when `consumeSource` is true
    /// (e.g. an app-owned `asCopy: true` inbox copy, which is near-instant on APFS even for
    /// 400+ MB installers), falling back to an `NSFileCoordinator` copy otherwise.
    static func placeFile(from sourceURL: URL, to destination: URL, consumeSource: Bool = false) throws {
        let fm = FileManager.default
        if consumeSource {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            if (try? fm.moveItem(at: sourceURL, to: destination)) != nil {
                return
            }
        }
        var coordError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readableURL in
            do {
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(at: readableURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordError { throw coordError }
        if consumeSource {
            try? fm.removeItem(at: sourceURL)
        }
    }

    /// Writes `run-patch.bat` inside `staged.stagingDir` with the user's final arguments.
    static func writeWrapper(for staged: StagedGamePatch, arguments: String) throws {
        let stagingRel = (staged.launchRelativePath as NSString).deletingLastPathComponent
        let markerRel = stagingRel.isEmpty ? doneMarkerName : "\(stagingRel)/\(doneMarkerName)"
        let script = wrapperScript(
            installerWindowsPath: windowsFolderPath(relativeFolder: staged.installerRelativePath),
            isMSI: staged.kind == .msi,
            targetWindowsFolder: staged.targetWindowsFolder,
            doneMarkerWindowsPath: windowsFolderPath(relativeFolder: markerRel),
            arguments: arguments
        )
        let markerURL = staged.stagingDir.appendingPathComponent(doneMarkerName)
        if FileManager.default.fileExists(atPath: markerURL.path) {
            try? FileManager.default.removeItem(at: markerURL)
        }
        let batURL = staged.stagingDir.appendingPathComponent(wrapperName)
        try Data(script.utf8).write(to: batURL, options: .atomic)
    }

    /// Stages a standalone `.exe` or `.msi` patch file inside `drive_c/MadeiraPatches/<gameKey>/`.
    static func stageDirectFile(
        from sourceURL: URL,
        gameKey: String,
        targetWindowsFolder: String,
        driveC: URL,
        consumeSource: Bool = false
    ) throws -> StagedGamePatch {
        let ext = sourceURL.pathExtension.lowercased()
        guard ext == "exe" || ext == "msi" else {
            throw GamePatchError.unsupportedFile(ext.isEmpty ? "an unknown file" : ".\(ext)")
        }
        let fm = FileManager.default
        let safeKey = safeFolderName(gameKey)
        let stagingDir = driveC
            .appendingPathComponent(stagingRoot, isDirectory: true)
            .appendingPathComponent(safeKey, isDirectory: true)
        if fm.fileExists(atPath: stagingDir.path) {
            try? fm.removeItem(at: stagingDir)
        }
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let displayName = sourceURL.lastPathComponent
        let fileName = safeFileName(displayName)
        let stagedFile = stagingDir.appendingPathComponent(fileName)
        do {
            try placeFile(from: sourceURL, to: stagedFile, consumeSource: consumeSource)
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw GamePatchError.copyFailed(error.localizedDescription)
        }

        let kind = detectKind(at: stagedFile)
        let installerRel = "\(stagingRoot)/\(safeKey)/\(fileName)"
        let launchRel = "\(stagingRoot)/\(safeKey)/\(wrapperName)"
        let suggested = suggestedArguments(kind: kind, targetWindowsFolder: targetWindowsFolder)

        let staged = StagedGamePatch(
            displayName: displayName,
            installerRelativePath: installerRel,
            launchRelativePath: launchRel,
            stagingDir: stagingDir,
            targetWindowsFolder: targetWindowsFolder,
            kind: kind,
            suggestedArguments: suggested
        )
        try writeWrapper(for: staged, arguments: suggested)
        return staged
    }
}

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Presents `UIDocumentPickerViewController(..., asCopy: true)` directly on the top
/// view controller (matching `ModFilePicker` in `ModsView.swift`). Using `asCopy: true`
/// lets iOS copy `.exe`/`.msi`/`.zip`/`.7z` files from Downloads / iCloud Drive into the
/// app's inbox without requiring open-in-place support, and waiting until the picker is
/// dismissed avoids SwiftUI sheet presentation races on iOS.
@MainActor final class PatchFilePicker: NSObject, UIDocumentPickerDelegate {
    private static var current: PatchFilePicker?
    private var picker: UIDocumentPickerViewController?
    private var onDone: ((URL?) -> Void)?
    private var answered = false

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.data, .exe, .zip, .archive]
        if let msi = UTType(filenameExtension: "msi") { types.append(msi) }
        if let sevenZip = UTType(filenameExtension: "7z") { types.append(sevenZip) }
        return types
    }

    static func show(done: @escaping (URL?) -> Void) {
        if let open = current, open.answered || open.picker?.presentingViewController != nil { return }
        guard var top = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow })?.rootViewController else {
            done(nil)
            return
        }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }

        let helper = PatchFilePicker()
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: allowedContentTypes, asCopy: true)
        controller.allowsMultipleSelection = false
        controller.delegate = helper
        helper.picker = controller
        helper.onDone = done
        current = helper
        LogStore.shared.log("[game-patch] file picker opened (asCopy=true)")
        top.present(controller, animated: true)
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = urls.first
        Task { @MainActor in self.finish(picked) }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in self.finish(nil) }
    }

    private func finish(_ url: URL?) {
        guard !answered else { return }
        answered = true
        let done = onDone
        onDone = nil
        LogStore.shared.log("[game-patch] file picker returned \(url == nil ? "cancelled" : "file")")
        Task { @MainActor in
            for _ in 0..<40 where picker?.presentingViewController != nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let picker, picker.presentingViewController != nil {
                await withCheckedContinuation { cont in
                    picker.dismiss(animated: true) { cont.resume() }
                }
            }
            picker = nil
            if Self.current === self { Self.current = nil }
            done?(url)
        }
    }
}

struct PickedPatchRequest: Identifiable, Equatable {
    let id = UUID()
    let sourceURL: URL
}

/// Tracks ephemeral patch-installer sessions so they run in the game's prefix without
/// being saved to `madeira-library.json`, auto-quit when the installer exits, and
/// clean up staged files on exit.
@MainActor enum GamePatchRunner {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var activePatches: [UUID: URL] = [:]

    nonisolated static func isPatchEntry(_ entry: LibraryEntry) -> Bool {
        lock.lock()
        let tracked = activePatches[entry.id] != nil
        lock.unlock()
        return tracked || GamePatchCore.isPatchRelativePath(entry.relativePath)
    }

    nonisolated static func hasFinishedMarker(entryID: UUID) -> Bool {
        lock.lock()
        let dir = activePatches[entryID]
        lock.unlock()
        guard let dir else { return false }
        let marker = dir.appendingPathComponent(GamePatchCore.doneMarkerName)
        return FileManager.default.fileExists(atPath: marker.path)
    }

    /// Stages a picked patch file (`.exe`, `.msi`, `.zip`, or `.7z`) off the main thread.
    nonisolated static func stageFile(
        from pickedURL: URL,
        entryID: UUID,
        relativePath: String,
        isSteamApp: Bool,
        drive: URL,
        consumeSource: Bool = true
    ) throws -> StagedGamePatch {
        let access = pickedURL.startAccessingSecurityScopedResource()
        defer { if access { pickedURL.stopAccessingSecurityScopedResource() } }

        let relFolder = GamePatchCore.gameInstallRelativeFolder(
            relativePath: relativePath,
            isSteamApp: isSteamApp
        )
        let targetWin = GamePatchCore.windowsFolderPath(relativeFolder: relFolder)
        let key = entryID.uuidString
        let ext = pickedURL.pathExtension.lowercased()

        if ext == "zip" || ext == "7z" {
            let fm = FileManager.default
            let safeKey = GamePatchCore.safeFolderName(key)
            let stagingDir = drive
                .appendingPathComponent(GamePatchCore.stagingRoot, isDirectory: true)
                .appendingPathComponent(safeKey, isDirectory: true)
            if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let tempArchive = stagingDir.appendingPathComponent(GamePatchCore.safeFileName(pickedURL.lastPathComponent))
            do {
                try GamePatchCore.placeFile(from: pickedURL, to: tempArchive, consumeSource: consumeSource)
            } catch {
                try? fm.removeItem(at: stagingDir)
                throw GamePatchError.copyFailed(error.localizedDescription)
            }
            let unpackDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
            guard (try ItchArchive.unpackAny(tempArchive, to: unpackDir, preferShiftJIS: true)) != nil else {
                try? fm.removeItem(at: stagingDir)
                throw GamePatchError.unsupportedFile(".\(ext)")
            }
            try? fm.removeItem(at: tempArchive)
            guard let found = GamePatchCore.findInstaller(in: unpackDir) else {
                try? fm.removeItem(at: stagingDir)
                throw GamePatchError.noExecutableInArchive
            }
            let kind = GamePatchCore.detectKind(at: found)
            let drivePrefix = drive.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            let foundPath = found.resolvingSymlinksInPath().standardizedFileURL.path
            guard foundPath.hasPrefix(drivePrefix) else {
                try? fm.removeItem(at: stagingDir)
                throw GamePatchError.copyFailed("Staged installer left drive_c.")
            }
            let relFound = String(foundPath.dropFirst(drivePrefix.count))
            let launchRel = "\(GamePatchCore.stagingRoot)/\(safeKey)/\(GamePatchCore.wrapperName)"
            let suggested = GamePatchCore.suggestedArguments(kind: kind, targetWindowsFolder: targetWin)
            let staged = StagedGamePatch(
                displayName: found.lastPathComponent,
                installerRelativePath: relFound,
                launchRelativePath: launchRel,
                stagingDir: stagingDir,
                targetWindowsFolder: targetWin,
                kind: kind,
                suggestedArguments: suggested
            )
            try GamePatchCore.writeWrapper(for: staged, arguments: suggested)
            return staged
        }

        return try GamePatchCore.stageDirectFile(
            from: pickedURL,
            gameKey: key,
            targetWindowsFolder: targetWin,
            driveC: drive,
            consumeSource: consumeSource
        )
    }

    static func stage(from pickedURL: URL, for entry: LibraryEntry) async throws -> StagedGamePatch {
        let drive = LibraryModel.drive
        let entryID = entry.id
        let relPath = entry.relativePath
        let isSteam = entry.steamAppID != nil
        return try await Task.detached(priority: .userInitiated) {
            try stageFile(
                from: pickedURL,
                entryID: entryID,
                relativePath: relPath,
                isSteamApp: isSteam,
                drive: drive,
                consumeSource: true
            )
        }.value
    }

    /// Builds an ephemeral Wine-desktop launch profile inheriting the game's prefix settings.
    /// Writes `run-patch.bat` with the final arguments so `start "" /wait` runs the installer
    /// and writes `.patch-done` as soon as the installer exits.
    static func makeLaunchEntry(for base: LibraryEntry, staged: StagedGamePatch, arguments: String) -> LibraryEntry {
        try? GamePatchCore.writeWrapper(for: staged, arguments: arguments)

        var patch = LibraryEntry(
            title: "Patch: \(base.title)",
            relativePath: staged.launchRelativePath,
            bits: base.bits
        )
        patch.launchMode = "desktop"
        patch.startServices = false
        // Only assign workingDirectory when it resolves to an existing drive_c directory,
        // so LibraryEntry.validate() never rejects games on external drives.
        var isDir: ObjCBool = false
        if !staged.targetWindowsFolder.contains("\""),
           let hostURL = LibraryEntry.hostURL(ofWindowsPath: staged.targetWindowsFolder),
           FileManager.default.fileExists(atPath: hostURL.path, isDirectory: &isDir),
           isDir.boolValue {
            patch.workingDirectory = staged.targetWindowsFolder
        }
        // Final arguments are embedded in run-patch.bat so cmd /c never double-quotes them.
        patch.arguments = ""
        patch.resolution = base.resolution
        patch.config = base.config
        patch.reducedX87 = base.reducedX87
        patch.fullX87 = base.fullX87
        patch.fastSync = base.fastSync
        patch.semaphoreFastPath = base.semaphoreFastPath
        patch.cpuCount = base.cpuCount
        patch.reportNVIDIA = base.reportNVIDIA
        patch.avx = base.avx
        patch.largeReservations = base.largeReservations
        patch.touchControls = false
        lock.lock()
        activePatches[patch.id] = staged.stagingDir
        lock.unlock()
        LogStore.shared.log("[game-patch] prepared wrapper=\(staged.launchRelativePath) installer=\(staged.installerRelativePath) target=\(staged.targetWindowsFolder) kind=\(staged.kind.rawValue)")
        return patch
    }

    @discardableResult
    static func sessionFinished(entryID: UUID) -> Bool {
        lock.lock()
        let dir = activePatches.removeValue(forKey: entryID)
        lock.unlock()
        guard let dir else { return false }
        let servicesBat = LibraryModel.drive
            .appendingPathComponent("madeira-games", isDirectory: true)
            .appendingPathComponent("\(entryID.uuidString).bat")
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: servicesBat)
        }
        LogStore.shared.log("[game-patch] finished and cleaned up staging")
        return true
    }
}

/// Game details section: launches the direct UIKit `asCopy` Files picker and forwards
/// the chosen installer URL to `LibraryDetail` to open `GamePatchSheet`.
struct GamePatchSection: View {
    let entry: LibraryEntry
    let onPickFile: (URL) -> Void

    var body: some View {
        if entry.desktop != true {
            Section {
                Button {
                    PatchFilePicker.show { url in
                        if let url { onPickFile(url) }
                    }
                } label: {
                    Label("Run patch installer (.exe)", systemImage: "wrench.and.screwdriver")
                }
                .padRow("game-patch-run") {
                    PatchFilePicker.show { url in
                        if let url { onPickFile(url) }
                    }
                }
            } header: {
                Text("Game patches")
            } footer: {
                Text("Run a Windows patch installer (.exe, .msi, or .zip) in this game's Wine prefix and folder. Your game's Play target stays intact.")
            }
        }
    }
}

/// Sheet presented from `LibraryDetail` after `PatchFilePicker` finishes dismissing.
struct GamePatchSheet: View {
    let entry: LibraryEntry
    let initialFile: URL
    let onRun: (LibraryEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var preparing = true
    @State private var staged: StagedGamePatch?
    @State private var arguments = ""
    @State private var error: String?
    @State private var copied = false
    @State private var didStartInitial = false
    @State private var didLaunch = false

    private var targetWindowsFolder: String {
        staged?.targetWindowsFolder ?? GamePatchCore.windowsFolderPath(
            relativeFolder: GamePatchCore.gameInstallRelativeFolder(
                relativePath: entry.relativePath,
                isSteamApp: entry.steamAppID != nil
            )
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if preparing {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Preparing patch installer…")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                } else if let staged {
                    Section("Patch installer") {
                        LabeledContent("File", value: staged.displayName)
                        LabeledContent("Type", value: staged.kind.displayName)
                        Button {
                            PatchFilePicker.show { url in
                                if let url { stagePickedFile(url) }
                            }
                        } label: {
                            Label("Choose a different file", systemImage: "folder")
                        }
                    }

                    targetFolderSection

                    Section {
                        TextField("Optional installer arguments", text: $arguments)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("Arguments")
                    } footer: {
                        Text(staged.kind == .innoSetup
                             ? "Inno Setup detected: /DIR is pre-filled with this game's folder."
                             : "Leave blank for the standard interactive installer wizard.")
                    }

                    Section {
                        Button {
                            UIPasteboard.general.string = staged.targetWindowsFolder
                            let launchEntry = GamePatchRunner.makeLaunchEntry(for: entry, staged: staged, arguments: arguments)
                            didLaunch = true
                            dismiss()
                            onRun(launchEntry)
                        } label: {
                            Label("Run patch installer", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    } footer: {
                        Text("Runs inside the Wine desktop using this game's prefix and configuration, then closes the session automatically once the patch installer exits.")
                    }
                } else {
                    Section {
                        Button {
                            PatchFilePicker.show { url in
                                if let url { stagePickedFile(url) }
                            }
                        } label: {
                            Label("Choose patch file (.exe, .msi, .zip)", systemImage: "doc.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    targetFolderSection
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Run Patch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cleanupAbandonedStaging()
                        dismiss()
                    }
                }
            }
            .task {
                guard !didStartInitial else { return }
                didStartInitial = true
                stagePickedFile(initialFile)
            }
            .onDisappear {
                if !didLaunch {
                    cleanupAbandonedStaging()
                }
            }
        }
    }

    private var targetFolderSection: some View {
        Section {
            Button {
                UIPasteboard.general.string = targetWindowsFolder
                copied = true
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Game install folder")
                        Spacer()
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(targetWindowsFolder)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy game install folder")
            .accessibilityValue(targetWindowsFolder)
        } header: {
            Text("Target folder")
        } footer: {
            Text("Madeira copies this folder path to your clipboard before launching so you can paste it if the installer asks where the game is installed.")
        }
    }

    private func stagePickedFile(_ url: URL) {
        cleanupAbandonedStaging()
        error = nil
        preparing = true
        Task {
            do {
                let prepared = try await GamePatchRunner.stage(from: url, for: entry)
                staged = prepared
                arguments = prepared.suggestedArguments
                preparing = false
            } catch {
                preparing = false
                self.error = error.localizedDescription
            }
        }
    }

    private func cleanupAbandonedStaging() {
        guard let abandoned = staged else { return }
        staged = nil
        let dir = abandoned.stagingDir
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
#endif
