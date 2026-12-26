#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Host checks for Unifideck-compatible iroh P2P save sync in Madeira.

Verifies:
1. Xcode project registration, bridging header import, Settings/Game Details/launch/exit wiring.
2. Swift host compilation and unit tests for IrohSavePaths.swift (Unifideck store-key mapping
   including `jastusa` and `dlsite`, RGSS/Ren'Py/subdir/prefix/manual save-folder detection,
   path-traversal rejection, 3-way sync verdicts, and wire JSON compatibility).
3. Rust unit and multi-node P2P integration tests in build/iroh-sync-ios (`cargo test`).
"""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app' / 'Madeira'
PBX = ROOT / 'app' / 'Madeira.xcodeproj' / 'project.pbxproj'
CRATE = ROOT / 'build' / 'iroh-sync-ios'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or '/usr/bin/swiftc'

failures = 0


def require(cond: bool, msg: str) -> None:
    global failures
    if cond:
        print(f'PASS: {msg}')
    else:
        print(f'FAIL: {msg}')
        failures += 1


pbx = PBX.read_text()
bridging = (APP / 'Madeira-Bridging-Header.h').read_text()
library = (APP / 'Library.swift').read_text()
settings = (APP / 'SettingsPages.swift').read_text()
content = (APP / 'ContentView.swift').read_text()
catalog = (APP / 'ConfigCatalog.generated.swift').read_text()
gitignore = (ROOT / '.gitignore').read_text()
header = (APP / 'MadeiraIroh.h').read_text()

for name in ('IrohSavePaths.swift', 'IrohSync.swift', 'IrohSyncViews.swift'):
    src = (APP / name).read_text()
    require('SPDX-License-Identifier: GPL-3.0-or-later' in src, f'{name}: licence header')
    require(f'{name} in Sources' in pbx, f'{name}: in Xcode project sources')

require('libmadeira_iroh.a in Frameworks' in pbx, 'libmadeira_iroh.a linked in Xcode Frameworks')
require('MadeiraIroh.h' in pbx, 'MadeiraIroh.h registered in Xcode project')
require('#import "MadeiraIroh.h"' in bridging, 'MadeiraIroh.h imported in bridging header')
require('madeira_iroh_start' in header and 'madeira_iroh_join_pin' in header, 'MadeiraIroh.h declares core & PIN FFI')
require('IrohSyncSettingsSection()' in settings, 'SettingsPages wires IrohSyncSettingsSection')
require('IrohGameSyncSection(entry: entry)' in library, 'Game details wires IrohGameSyncSection')
require('IrohSync.shared.start()' in library, 'Library startup starts IrohSync')
newlook = (APP / 'NewLook.swift').read_text()
flux = (APP / 'FluxScreens.swift').read_text()
require('IrohSync.shared.start()' in newlook, 'NewLookLibraryPage startup starts IrohSync')
require('IrohSync.shared' in flux, 'FluxScreens observes IrohSync status')
views = (APP / 'IrohSyncViews.swift').read_text()
require('Replace local saves?' in views, 'IrohGameSyncSection confirms overwrite before pulling newer/conflicted local saves')
require('Restore snapshot?' in views, 'IrohHistorySheet confirms before restoring snapshot')
require('Copy Node ID' in views, 'IrohSyncSettingsSection exposes accessible Node ID copy button')
require('qrCodeGenerator' in views and 'IrohInviteDeviceSheet' in views and 'IrohJoinGroupSheet' in views,
        'IrohSyncViews provides NewLook invite (QR/ticket/PIN) and join sheets')
require('IrohSync.shared.sessionEnded(for:' in library, 'Library session end notifies IrohSync')
require('IrohSync.shared.prepareLaunch(for: entry)' in content, 'ContentView pre-launch hooks IrohSync auto-pull')
require('!IrohSync.shared.isBusy' in content, 'ContentView guards launch while iroh sync is busy')
require('env.MADEIRA_IROH_SYNC' in catalog, 'Config catalog lists env.MADEIRA_IROH_SYNC')
require('env.MADEIRA_IROH_AUTO_PULL' in catalog, 'Config catalog lists env.MADEIRA_IROH_AUTO_PULL')
require('env.MADEIRA_IROH_AUTO_PUSH' in catalog, 'Config catalog lists env.MADEIRA_IROH_AUTO_PUSH')
require('app/Madeira/libmadeira_iroh.a' in gitignore, '.gitignore ignores built libmadeira_iroh.a')

swift_checks = r'''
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

        // 1. Unifideck-compatible store key mapping
        require(IrohGameKey.resolve(steamAppID: 282800, title: "A").compositeKey == "steam:282800", "Steam maps to steam:<appID>")
        require(IrohGameKey.resolve(gogProductID: "1207658924", title: "A").compositeKey == "gog:1207658924", "GOG maps to gog:<productID>")
        require(IrohGameKey.resolve(epicAppName: "Sugar", title: "A").compositeKey == "epic:Sugar", "Epic maps to epic:<appName>")
        require(IrohGameKey.resolve(eaOfferID: "Origin.OFR.1", title: "A").compositeKey == "ea:Origin.OFR.1", "EA maps to ea:<offerID>")
        require(IrohGameKey.resolve(itchGameID: 991, title: "A").compositeKey == "itch:991", "itch.io maps to itch:<gameID>")
        require(IrohGameKey.resolve(dlsiteWorkID: "rj01554607", title: "A").compositeKey == "dlsite:RJ01554607", "DLsite uppercases to dlsite:<workID>")
        require(IrohGameKey.resolve(jastGameID: 79, title: "Steins;Gate").compositeKey == "jastusa:79", "JAST USA maps to Unifideck canonical store name jastusa:<gameID>")
        require(IrohGameKey.resolve(title: "My Custom Game!").compositeKey == "local:my-custom-game", "Manual game falls back to local:<slug>")

        // 2. Manual path resolution & traversal safety
        require(IrohSaveResolver.resolveManualPath("../escape", driveC: driveC) == nil, "manual path rejects parent traversal")
        require(IrohSaveResolver.resolveManualPath("", driveC: driveC) == nil, "manual path rejects empty string")
        require(IrohSaveResolver.resolveManualPath("C:\\", driveC: driveC) == nil, "manual path rejects drive_c root")
        let manual = IrohSaveResolver.resolveManualPath("C:\\users\\steamuser\\Documents\\Saves", driveC: driveC)
        require(manual?.path.hasSuffix("/drive_c/users/steamuser/Documents/Saves") == true, "manual Windows C:\\ path normalizes inside drive_c")

        // 3. RGSS / RPG Maker root-save detection (mirrors Unifideck)
        let rgssDir = driveC.appendingPathComponent("DLsite/RJ01554607", isDirectory: true)
        try fm.createDirectory(at: rgssDir, withIntermediateDirectories: true)
        try Data("rgss".utf8).write(to: rgssDir.appendingPathComponent("Game.rgss3a"))
        let rgssTarget = IrohSaveResolver.resolve(installDir: rgssDir, driveC: driveC, title: "King Exit")
        require(rgssTarget?.source == .rgssRoot && rgssTarget?.includeGlobs == IrohSaveResolver.rgssSaveGlobs,
                "RGSS game resolves to root with Unifideck RGSS save globs")

        // 4. Dedicated install subdir detection (RPG Maker MV www/save)
        let mvDir = driveC.appendingPathComponent("DLsite/RJ999999", isDirectory: true)
        let mvSave = mvDir.appendingPathComponent("www/save", isDirectory: true)
        try fm.createDirectory(at: mvSave, withIntermediateDirectories: true)
        let mvTarget = IrohSaveResolver.resolve(installDir: mvDir, driveC: driveC, title: "MV Game")
        require(mvTarget?.source == .installSubdir && mvTarget?.saveDir.standardizedFileURL == mvSave.standardizedFileURL,
                "RPG Maker MV resolves to www/save")

        // 5. Ren'Py save detection
        let renpySave = driveC.appendingPathComponent("users/steamuser/AppData/Roaming/RenPy/SummerClover-12345", isDirectory: true)
        try fm.createDirectory(at: renpySave, withIntermediateDirectories: true)
        let renpyTarget = IrohSaveResolver.resolve(installDir: nil, driveC: driveC, title: "Summer Clover")
        require(renpyTarget?.source == .renpy && renpyTarget?.saveDir.standardizedFileURL == renpySave.standardizedFileURL,
                "Ren'Py resolves under AppData/Roaming/RenPy")

        // 6. Prefix title match (Company/Game under AppData/LocalLow)
        let unitySave = driveC.appendingPathComponent("users/steamuser/AppData/LocalLow/TeamCherry/Hollow Knight", isDirectory: true)
        try fm.createDirectory(at: unitySave, withIntermediateDirectories: true)
        let unityTarget = IrohSaveResolver.resolve(installDir: nil, driveC: driveC, title: "Hollow Knight")
        require(unityTarget?.source == .prefixTitle && unityTarget?.saveDir.standardizedFileURL == unitySave.standardizedFileURL,
                "Prefix title match finds nested Company/Game folder")

        // 7. 3-way verdict logic
        require(IrohSyncVerdict.decide(localHash: nil, remoteHash: nil, baselineHash: nil) == .empty, "verdict: empty")
        require(IrohSyncVerdict.decide(localHash: "aaa", remoteHash: nil, baselineHash: nil) == .localOnly, "verdict: localOnly")
        require(IrohSyncVerdict.decide(localHash: nil, remoteHash: "bbb", baselineHash: nil) == .remoteOnly, "verdict: remoteOnly")
        require(IrohSyncVerdict.decide(localHash: "aaa", remoteHash: "aaa", baselineHash: "old") == .inSync, "verdict: inSync")
        require(IrohSyncVerdict.decide(localHash: "base", remoteHash: "new", baselineHash: "base") == .remoteNewer, "verdict: remoteNewer")
        require(IrohSyncVerdict.decide(localHash: "new", remoteHash: "base", baselineHash: "base") == .localNewer, "verdict: localNewer")
        require(IrohSyncVerdict.decide(localHash: "l2", remoteHash: "r2", baselineHash: "base") == .conflict, "verdict: conflict")

        // 8. Wire JSON decoding matching Unifideck's SaveManifest and DiscoveredPeer
        let manifestJSON = """
        {"version":1,"store":"jastusa","game_id":"79","device_id":"steamdeck","updated_at":1735000000.5,"file_count":3,"total_bytes":4096,"archive_hash":"abc123","archive_size":1024,"content_sha256":"deadbeef"}
        """
        let decoded = try JSONDecoder().decode(IrohSaveManifest.self, from: Data(manifestJSON.utf8))
        require(decoded.store == "jastusa" && decoded.gameID == "79" && decoded.contentSHA256 == "deadbeef",
                "IrohSaveManifest decodes Unifideck JSON wire schema")

        let peerJSON = """
        {"name":"SteamDeck","host":"192.168.1.50","pair_port":9877,"mode":"daemon","node_id":"node123","pin_active":true}
        """
        let peer = try JSONDecoder().decode(IrohDiscoveredPeer.self, from: Data(peerJSON.utf8))
        require(peer.name == "SteamDeck" && peer.pairPort == 9877 && peer.pinActive,
                "IrohDiscoveredPeer decodes Unifideck LAN beacon schema")

        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all iroh Swift checks")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-iroh-') as tmp:
    tmp_path = Path(tmp)
    work = tmp_path / 'work'
    work.mkdir()
    (tmp_path / 'checks.swift').write_text(swift_checks)
    exe = tmp_path / 'check'
    if not Path(SWIFTC).exists() and not shutil.which(SWIFTC):
        if '--require-swift' in sys.argv:
            require(False, 'Swift compiler available (--require-swift)')
        else:
            print('SKIP: Swift compiler unavailable')
    else:
        build = subprocess.run([
            SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe),
            str(APP / 'IrohSavePaths.swift'), str(tmp_path / 'checks.swift')
        ])
        require(build.returncode == 0, 'IrohSavePaths.swift compiles on host')
        if build.returncode == 0:
            run = subprocess.run([str(exe), str(work)])
            require(run.returncode == 0, 'iroh Swift checks pass')

if '--skip-cargo' not in sys.argv:
    cargo = shutil.which('cargo')
    if cargo:
        res = subprocess.run([cargo, 'test'], cwd=CRATE)
        require(res.returncode == 0, 'build/iroh-sync-ios cargo test passes')
    elif '--require-cargo' in sys.argv:
        require(False, 'cargo available (--require-cargo)')
    else:
        print('SKIP: cargo unavailable')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: iroh P2P save sync')
