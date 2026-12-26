#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Host tests for running Windows patch installers (.exe / .msi / .zip) in a game's prefix."""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app' / 'Madeira'
PBX = ROOT / 'app' / 'Madeira.xcodeproj' / 'project.pbxproj'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or '/usr/bin/swiftc'

failures = 0


def require(cond: bool, msg: str) -> None:
    global failures
    if cond:
        print(f'PASS: {msg}')
    else:
        print(f'FAIL: {msg}')
        failures += 1


src = (APP / 'GamePatchRunner.swift').read_text()
pbx = PBX.read_text()
library = (APP / 'Library.swift').read_text()
content = (APP / 'ContentView.swift').read_text()

require('SPDX-License-Identifier: GPL-3.0-or-later' in src, 'GamePatchRunner.swift: licence header')
require('GamePatchRunner.swift in Sources' in pbx, 'GamePatchRunner.swift: in Xcode project sources')
require('GamePatchSection(entry: entry)' in library and 'GamePatchSheet(entry: entry, initialFile:' in library, 'Game details wires GamePatchSection and GamePatchSheet')
require('GamePatchRunner.sessionFinished(entryID:' in library, 'Session finish cleans up staged patch files')
require('GamePatchRunner.isPatchEntry(entry)' in content, 'ContentView recognizes ephemeral patch sessions')
require('library.begin(entry, remember: !isPatch)' in content, 'Patch sessions do not add bogus library entries')
require('kagura' not in src.lower() and '18+' not in src, 'GamePatchRunner description stays generic without publisher or age-rating mentions')
require('UIDocumentPickerViewController(forOpeningContentTypes: allowedContentTypes, asCopy: true)' in src and 'NSFileCoordinator' in src, 'PatchFilePicker uses direct UIKit UIDocumentPickerViewController(asCopy: true)')

# Extract the Foundation-only core before `#if canImport(SwiftUI)`
core_src = src.split('#if canImport(SwiftUI)')[0]

checks = r'''
import Foundation

var failures = 0
func require(_ cond: Bool, _ msg: String) {
    if cond { print("PASS: \(msg)") }
    else { print("FAIL: \(msg)"); failures += 1 }
}

@main struct Check {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let driveC = root.appendingPathComponent("drive_c", isDirectory: true)
        try fm.createDirectory(at: driveC, withIntermediateDirectories: true)

        // 1. Install folder resolution: Steam vs non-Steam
        let steamFolder = GamePatchCore.gameInstallRelativeFolder(
            relativePath: "Program Files (x86)/Steam/steamapps/common/SampleGame",
            isSteamApp: true
        )
        require(steamFolder == "Program Files (x86)/Steam/steamapps/common/SampleGame",
                "Steam entry keeps install folder verbatim")
        require(GamePatchCore.windowsFolderPath(relativeFolder: steamFolder) == "C:\\Program Files (x86)\\Steam\\steamapps\\common\\SampleGame",
                "Steam folder formats to Windows C:\\ path")

        let dlsiteFolder = GamePatchCore.gameInstallRelativeFolder(
            relativePath: "DLsite/RJ01554607/Game.exe",
            isSteamApp: false
        )
        require(dlsiteFolder == "DLsite/RJ01554607", "Non-Steam entry uses executable parent folder")

        // 2. Inno Setup detection + /DIR pre-fill
        let innoExe = root.appendingPathComponent("SampleGame_Patch.exe")
        try Data("MZ...Inno Setup Setup Data (6.2.0)...".utf8).write(to: innoExe)
        let stagedInno = try GamePatchCore.stageDirectFile(
            from: innoExe,
            gameKey: "game-1",
            targetWindowsFolder: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\SampleGame",
            driveC: driveC
        )
        require(stagedInno.kind == .innoSetup, "Inno Setup patch detected")
        require(stagedInno.suggestedArguments == "/DIR=\"C:\\Program Files (x86)\\Steam\\steamapps\\common\\SampleGame\"",
                "Inno Setup pre-fills /DIR with exact target game folder")
        require(stagedInno.launchRelativePath == "MadeiraPatches/game-1/SampleGame_Patch.exe",
                "Inno patch staged under drive_c/MadeiraPatches")
        require(fm.fileExists(atPath: driveC.appendingPathComponent(stagedInno.launchRelativePath).path),
                "Staged Inno patch exists on disk")

        // 3. NSIS detection
        let nsisExe = root.appendingPathComponent("PatchNSIS.exe")
        try Data("MZ...NullsoftInst...".utf8).write(to: nsisExe)
        require(GamePatchCore.detectKind(at: nsisExe) == .nsis, "NSIS patch detected")

        // 4. MSI wrapper batch generation
        let msi = root.appendingPathComponent("Update.msi")
        try Data("MSI".utf8).write(to: msi)
        let stagedMsi = try GamePatchCore.stageDirectFile(
            from: msi,
            gameKey: "game-2",
            targetWindowsFolder: "C:\\JAST\\MyGame",
            driveC: driveC
        )
        require(stagedMsi.kind == .msi && stagedMsi.launchRelativePath.hasSuffix("run-patch.bat"),
                "MSI patch wrapped in msiexec .bat")
        let batContent = try String(contentsOf: driveC.appendingPathComponent(stagedMsi.launchRelativePath), encoding: .utf8)
        require(batContent.contains("msiexec /i \"C:\\MadeiraPatches\\game-2\\Update.msi\""),
                "MSI batch invokes msiexec with staged C:\\ path")

        // 5. Rejects unsupported file extensions
        let bad = root.appendingPathComponent("readme.txt")
        try Data("hi".utf8).write(to: bad)
        var rejected = false
        do {
            _ = try GamePatchCore.stageDirectFile(from: bad, gameKey: "g3", targetWindowsFolder: "C:\\G", driveC: driveC)
        } catch GamePatchError.unsupportedFile { rejected = true }
        require(rejected, "Unsupported extension (.txt) rejected")

        // 6. Archive installer picker prefers patch/setup over uninstaller/vcredist
        let unpacked = root.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: unpacked.appendingPathComponent("unins000.exe"))
        try Data("x".utf8).write(to: unpacked.appendingPathComponent("vcredist_x64.exe"))
        try Data("x".utf8).write(to: unpacked.appendingPathComponent("Game_Patch.exe"))
        require(GamePatchCore.findInstaller(in: unpacked)?.lastPathComponent == "Game_Patch.exe",
                "findInstaller picks patch .exe and skips uninstaller/vcredist")

        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all GamePatch Swift checks")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-patch-') as tmp:
    tmp_path = Path(tmp)
    work = tmp_path / 'work'
    work.mkdir()
    (tmp_path / 'core.swift').write_text(core_src)
    (tmp_path / 'checks.swift').write_text(checks)
    exe = tmp_path / 'check'
    build = subprocess.run([
        SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe),
        str(tmp_path / 'core.swift'), str(tmp_path / 'checks.swift')
    ])
    require(build.returncode == 0, 'GamePatchCore compiles on host')
    if build.returncode == 0:
        run = subprocess.run([str(exe), str(work)])
        require(run.returncode == 0, 'GamePatch Swift checks pass')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: game patch runner')
