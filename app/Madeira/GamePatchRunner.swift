// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Run a Windows patch installer (.exe, .msi, or .zip containing a patch .exe)—such
// as Kagura Games / 18+ uncensor patches—inside the same Wine prefix (drive_c) and
// install folder as an existing game, without altering the game's library entry.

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
    /// Relative to `drive_c` (e.g. "MadeiraPatches/<id>/Patch.exe" or ".../run-patch.bat" for .msi).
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

    static func safeFolderName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "game" : String(collapsed.prefix(48))
    }

    static func safeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let cleaned = base.map { "/\\:*?\"<>|\0".contains($0) ? Character("-") : $0 }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "patch.exe" : trimmed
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

    /// Generates a minimal batch wrapper for `.msi` patches so Wine runs `msiexec /i`.
    static func msiBatchScript(msiWindowsPath: String, targetWindowsFolder: String) -> String {
        let msi = msiWindowsPath.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "%", with: "%%")
        let target = targetWindowsFolder.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "%", with: "%%")
        return "@echo off\r\ncd /d \"\(target)\"\r\nmsiexec /i \"\(msi)\"\r\n"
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

    /// Stages a standalone `.exe` or `.msi` patch file inside `drive_c/MadeiraPatches/<gameKey>/`.
    static func stageDirectFile(
        from sourceURL: URL,
        gameKey: String,
        targetWindowsFolder: String,
        driveC: URL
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

        let fileName = safeFileName(sourceURL.lastPathComponent)
        let stagedFile = stagingDir.appendingPathComponent(fileName)
        do {
            try fm.copyItem(at: sourceURL, to: stagedFile)
        } catch {
            throw GamePatchError.copyFailed(error.localizedDescription)
        }

        let kind = detectKind(at: stagedFile)
        let launchRel: String
        if kind == .msi {
            let msiRel = "\(stagingRoot)/\(safeKey)/\(fileName)"
            let bat = stagingDir.appendingPathComponent("run-patch.bat")
            let script = msiBatchScript(
                msiWindowsPath: windowsFolderPath(relativeFolder: msiRel),
                targetWindowsFolder: targetWindowsFolder
            )
            try Data(script.utf8).write(to: bat, options: .atomic)
            launchRel = "\(stagingRoot)/\(safeKey)/run-patch.bat"
        } else {
            launchRel = "\(stagingRoot)/\(safeKey)/\(fileName)"
        }

        return StagedGamePatch(
            displayName: fileName,
            launchRelativePath: launchRel,
            stagingDir: stagingDir,
            targetWindowsFolder: targetWindowsFolder,
            kind: kind,
            suggestedArguments: suggestedArguments(kind: kind, targetWindowsFolder: targetWindowsFolder)
        )
    }
}

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Tracks ephemeral patch-installer sessions so they run in the game's prefix without
/// being saved to `madeira-library.json`, and cleans up staged files on exit.
@MainActor enum GamePatchRunner {
    private static var activePatches: [UUID: URL] = [:]

    static func isPatchEntry(_ entry: LibraryEntry) -> Bool {
        activePatches[entry.id] != nil
    }

    static func stage(from pickedURL: URL, for entry: LibraryEntry) throws -> StagedGamePatch {
        let access = pickedURL.startAccessingSecurityScopedResource()
        defer { if access { pickedURL.stopAccessingSecurityScopedResource() } }

        let drive = LibraryModel.drive
        let relFolder = GamePatchCore.gameInstallRelativeFolder(
            relativePath: entry.relativePath,
            isSteamApp: entry.steamAppID != nil
        )
        let targetWin = GamePatchCore.windowsFolderPath(relativeFolder: relFolder)
        let key = entry.id.uuidString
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
            try fm.copyItem(at: pickedURL, to: tempArchive)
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
            let drivePrefix = drive.standardizedFileURL.path + "/"
            let foundPath = found.standardizedFileURL.path
            guard foundPath.hasPrefix(drivePrefix) else {
                try? fm.removeItem(at: stagingDir)
                throw GamePatchError.copyFailed("Staged installer left drive_c.")
            }
            let relFound = String(foundPath.dropFirst(drivePrefix.count))
            let launchRel: String
            if kind == .msi {
                let bat = stagingDir.appendingPathComponent("run-patch.bat")
                let script = GamePatchCore.msiBatchScript(
                    msiWindowsPath: GamePatchCore.windowsFolderPath(relativeFolder: relFound),
                    targetWindowsFolder: targetWin
                )
                try Data(script.utf8).write(to: bat, options: .atomic)
                launchRel = "\(GamePatchCore.stagingRoot)/\(safeKey)/run-patch.bat"
            } else {
                launchRel = relFound
            }
            return StagedGamePatch(
                displayName: found.lastPathComponent,
                launchRelativePath: launchRel,
                stagingDir: stagingDir,
                targetWindowsFolder: targetWin,
                kind: kind,
                suggestedArguments: GamePatchCore.suggestedArguments(kind: kind, targetWindowsFolder: targetWin)
            )
        }

        return try GamePatchCore.stageDirectFile(
            from: pickedURL,
            gameKey: key,
            targetWindowsFolder: targetWin,
            driveC: drive
        )
    }

    /// Builds an ephemeral Wine-desktop launch profile inheriting the game's prefix settings.
    static func makeLaunchEntry(for base: LibraryEntry, staged: StagedGamePatch, arguments: String) -> LibraryEntry {
        var patch = LibraryEntry(
            title: "Patch: \(base.title)",
            relativePath: staged.launchRelativePath,
            bits: 0
        )
        patch.launchMode = "desktop"
        patch.startServices = true
        patch.workingDirectory = staged.targetWindowsFolder
        patch.arguments = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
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
        activePatches[patch.id] = staged.stagingDir
        LogStore.shared.log("[game-patch] prepared exe=\(staged.launchRelativePath) target=\(staged.targetWindowsFolder) kind=\(staged.kind.rawValue)")
        return patch
    }

    @discardableResult
    static func sessionFinished(entryID: UUID) -> Bool {
        guard let dir = activePatches.removeValue(forKey: entryID) else { return false }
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

/// Game details section: pick and run a Windows patch installer (.exe / .msi / .zip)
/// in the same Wine prefix and folder as the selected game.
struct GamePatchSection: View {
    let entry: LibraryEntry
    let runPatch: (LibraryEntry) -> Void

    @State private var picking = false
    @State private var staged: StagedGamePatch?
    @State private var error: String?

    private static var allowedPatchTypes: [UTType] {
        var types: [UTType] = [.exe, .zip, .data]
        if let msi = UTType(filenameExtension: "msi") { types.append(msi) }
        if let sevenZip = UTType(filenameExtension: "7z") { types.append(sevenZip) }
        return types
    }

    var body: some View {
        if entry.desktop != true {
            Section {
                Button {
                    error = nil
                    picking = true
                } label: {
                    Label("Run patch installer (.exe)", systemImage: "wrench.and.screwdriver")
                }
                .padRow("game-patch-run") { error = nil; picking = true }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("Game patches")
            } footer: {
                Text("Run a Windows patch installer (.exe, .msi, or .zip) such as a Kagura Games or 18+ patch in this game's Wine prefix and folder. Your game's Play target stays intact.")
            }
            .fileImporter(
                isPresented: $picking,
                allowedContentTypes: Self.allowedPatchTypes
            ) { result in
                do {
                    let url = try result.get()
                    staged = try GamePatchRunner.stage(from: url, for: entry)
                } catch {
                    if (error as NSError).code != NSUserCancelledError {
                        self.error = error.localizedDescription
                    }
                }
            }
            .sheet(item: Binding(
                get: { staged.map(IdentifiablePatch.init) },
                set: { newValue in
                    if newValue == nil, let abandoned = staged {
                        try? FileManager.default.removeItem(at: abandoned.stagingDir)
                        staged = nil
                    }
                }
            )) { wrapper in
                GamePatchSheet(entry: entry, staged: wrapper.patch) { launchEntry in
                    staged = nil
                    runPatch(launchEntry)
                } onCancel: {
                    try? FileManager.default.removeItem(at: wrapper.patch.stagingDir)
                    staged = nil
                }
                .padSheet()
            }
        }
    }
}

private struct IdentifiablePatch: Identifiable {
    let patch: StagedGamePatch
    var id: String { patch.launchRelativePath }
}

private struct GamePatchSheet: View {
    let entry: LibraryEntry
    let staged: StagedGamePatch
    let onRun: (LibraryEntry) -> Void
    let onCancel: () -> Void

    @State private var arguments: String
    @State private var copied = false

    init(entry: LibraryEntry, staged: StagedGamePatch, onRun: @escaping (LibraryEntry) -> Void, onCancel: @escaping () -> Void) {
        self.entry = entry
        self.staged = staged
        self.onRun = onRun
        self.onCancel = onCancel
        self._arguments = State(initialValue: staged.suggestedArguments)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Patch installer") {
                    LabeledContent("File", value: staged.displayName)
                    LabeledContent("Type", value: staged.kind.displayName)
                }

                Section {
                    Button {
                        UIPasteboard.general.string = staged.targetWindowsFolder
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
                            Text(staged.targetWindowsFolder)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy game install folder")
                    .accessibilityValue(staged.targetWindowsFolder)
                } header: {
                    Text("Target folder")
                } footer: {
                    Text("Madeira copies this folder path to your clipboard before launching so you can paste it if the installer asks where the game is installed.")
                }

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
                        onRun(launchEntry)
                    } label: {
                        Label("Run patch installer", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } footer: {
                    Text("Runs inside the Wine desktop using this game's prefix and configuration. Close or leave the session once the patch finishes installing.")
                }
            }
            .navigationTitle("Run Patch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                }
            }
        }
    }
}
#endif
