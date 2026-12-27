#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for built-in SteamGridDB artwork support. Never contacts SteamGridDB.

Source checks: GPL licence headers, Xcode project registration, device-only
Keychain storage (kSecAttrAccessibleWhenUnlockedThisDeviceOnly, non-sync),
no hardcoded API key or key in logs, LibraryEntry heroFile/logoFile fields,
GameSetupShare & ClaudeHelp stripping, and wiring across Library, NewLook,
FluxLook, FluxScreens, RunStatus, SettingsPages, and ConfigCatalog.

Swift host unit tests (--require-swift fails if swiftc is missing):
  - API key trimming & validation
  - Bearer Authorization header & URL construction
  - Path-segment percent-encoding (slashes, ?, #, %, spaces)
  - JSON decoding for autocomplete, Steam App ID lookup, grids, heroes, logos
    (including empty data, NSFW filtering, and success:false error responses)
  - HTTPS & SteamGridDB host allowlist validation
  - 25 MB download size cap and empty-image rejection
  - Human-readable error descriptions without leaking keys
  - LibraryEntry heroFile/logoFile Codable backwards-compatibility (decoding
    legacy JSON without heroFile/logoFile, plus round-trip with them set)
"""
from pathlib import Path
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def extract_block(text, header):
    p = text.index(header)
    a = text.index('{', p)
    n, b = 1, a + 1
    while n:
        n += (text[b] == '{') - (text[b] == '}')
        b += 1
    return text[p:b]


# ------------------------------------------------------------------ Source checks

api_path = app / 'SteamGridDBAPI.swift'
views_path = app / 'SteamGridDBViews.swift'
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')

for path in (api_path, views_path):
    require(path.exists(), f'{path.name}: file exists')
    text = path.read_text(encoding='utf-8')
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), f'{path.name}: GPL licence header')
    for line in text.splitlines():
        if 'LogStore' in line or 'print(' in line or 'NSLog(' in line:
            compact = line.replace(' ', '')
            bad = [w for w in ('apiKey', 'keyInput', 'setupKeyInput', 'candidate', 'trimmedKey', 'Authorization', 'Bearer')
                   if '\\(' + w in compact]
            require(not bad, f'{path.name}: no API key in log/print line: {line.strip()[:80]}')
    # Guard against accidental hardcoded 32-hex SteamGridDB API keys
    hardcoded = re.findall(r'"[0-9a-fA-F]{32}"', text)
    require(not hardcoded, f'{path.name}: no hardcoded 32-hex API key')

require(project.count('A100B901 /* SteamGridDBAPI.swift in Sources */') == 2 and
        project.count('A200B901 /* SteamGridDBAPI.swift */') == 3,
        'SteamGridDBAPI.swift registered in Xcode project with A100B901/A200B901')
require(project.count('A100B902 /* SteamGridDBViews.swift in Sources */') == 2 and
        project.count('A200B902 /* SteamGridDBViews.swift */') == 3,
        'SteamGridDBViews.swift registered in Xcode project with A100B902/A200B902')

api_src = api_path.read_text(encoding='utf-8')
views_src = views_path.read_text(encoding='utf-8')
library_src = (app / 'Library.swift').read_text(encoding='utf-8')
newlook_src = (app / 'NewLook.swift').read_text(encoding='utf-8')
flux_look_src = (app / 'FluxLook.swift').read_text(encoding='utf-8')
flux_screens_src = (app / 'FluxScreens.swift').read_text(encoding='utf-8')
settings_src = (app / 'SettingsPages.swift').read_text(encoding='utf-8')
share_src = (app / 'GameSetupShare.swift').read_text(encoding='utf-8')
claude_src = (app / 'ClaudeHelp.swift').read_text(encoding='utf-8')
catalog_src = (app / 'ConfigCatalog.generated.swift').read_text(encoding='utf-8')
gen_catalog_src = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')

require('kSecAttrAccessibleWhenUnlockedThisDeviceOnly' in api_src
        and 'kSecAttrSynchronizable as String: false' in api_src
        and '"madeira.steamgriddb.apikey"' in api_src,
        'SteamGridDBKeychain uses device-only non-sync Keychain with madeira.steamgriddb.apikey')
require('MadeiraConfig.flag("MADEIRA_STEAMGRIDDB")' in api_src,
        'SteamGridDBSettings honors env.MADEIRA_STEAMGRIDDB kill switch')
require('https://www.steamgriddb.com/api/v2' in api_src
        and 'https://www.steamgriddb.com/preferences/api' in api_src,
        'API v2 base URL and user API preferences link configured')
require('dimensions=600x900,342x482' in api_src or 'value: "600x900,342x482"' in api_src,
        'grid fetch queries 600x900,342x482 first with fallback without dimensions')

require('var heroFile: String?' in library_src and 'var logoFile: String?' in library_src,
        'LibraryEntry declares optional heroFile and logoFile')
require('"heroFile"' in share_src and '"logoFile"' in share_src,
        'GameSetupShare strips heroFile and logoFile from shared setups')
require('"heroFile"' in claude_src and '"logoFile"' in claude_src,
        'ClaudeHelp skips heroFile and logoFile')
require('entry.heroFile' in library_src and 'LibraryArtwork' in library_src,
        'LibraryArtwork renders custom heroFile for backdrop')
require('SteamGridDBPickerSheet(' in library_src and 'SteamGridDBGameSection(' in library_src
        and '"SteamGridDB Artwork"' in library_src and '"Reset Custom Artwork"' in library_src,
        'LibraryDetail wires SteamGridDBPickerSheet, SteamGridDBGameSection, and Reset Custom Artwork')
require('case .steamGridDB: SteamGridDBSettingsPage()' in settings_src
        and 'case .steamGridDB: return SteamGridDBSettings.enabled' in settings_src,
        'SettingsPages wires SteamGridDBSettingsPage with kill switch')
require('SteamGridDBSettings.shared' in newlook_src and 'page == .steamGridDB' in newlook_src
        and 'FluxLook.hasHero(game.entry)' in newlook_src
        and 'games.map(\\.entry.heroFile)' in newlook_src
        and 'games.map(\\.entry.logoFile)' in newlook_src,
        'NewLook wires Settings status badge, hero banner detection, logo display, and art refresh')
require('SteamGridDBSettings.shared' in flux_screens_src and 'entry.heroFile' in flux_screens_src,
        'FluxScreens wires Settings status badge and custom heroFile backdrop')
require('entry.heroFile' in flux_look_src and 'LibraryLogoView(' in flux_look_src,
        'FluxLook detects custom heroFile and renders custom logoFile')
require('struct SteamGridDBSettingsPage' in views_src and 'struct SteamGridDBPickerSheet' in views_src
        and 'SecureField(' in views_src and 'Paste from Clipboard' in views_src
        and 'Save & Verify Key' in views_src and 'Include NSFW Artwork' in views_src,
        'SteamGridDBViews provides settings page, inline setup, and picker sheet')
require('key: "env.MADEIRA_STEAMGRIDDB"' in catalog_src and '"env.MADEIRA_STEAMGRIDDB"' in gen_catalog_src,
        'ConfigCatalog and gen-config-catalog.py list env.MADEIRA_STEAMGRIDDB')

# ------------------------------------------------------------------ Swift host unit tests

compiler = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not compiler:
    print('SKIP: Swift compiler unavailable locally; macOS CI must run this check with --require-swift')
    if args.require_swift:
        failures += 1
else:
    # Build minimal stubs for compiling production SteamGridDBAPI.swift + real LibraryEntry on host
    stubs_swift = r'''
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

func L(_ text: String) -> String { text }

enum MadeiraConfig {
    static func flag(_ name: String, fallback: Bool = true) -> Bool { fallback }
    static func get(_ key: String) -> String? { nil }
    static func bool(_ key: String, default dflt: Bool = false) -> Bool { dflt }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { true }
    @discardableResult static func applyGame(_ text: String?) throws -> [String: String] { [:] }
    static func parse(_ text: String) -> [String: String] { [:] }
}

enum LogLevel { case info, error }
final class LogStore {
    nonisolated(unsafe) static let shared = LogStore()
    func log(_ message: String, level: LogLevel = .info) {}
}

struct GameProfile { let windowsPath: String; var text: String { "" } }
enum TestDefaults {
    static func autoOn(name: String, value: String, exe: String, steamAppID: Int?) -> Bool { false }
    static func applyForGame(exe: String, steamAppID: Int?) {}
    static func logFixesForGame(_ lines: [String: String]) {}
}
enum ObeliskLinuxSession { static let bundledInThisBuild = false; static let bundled = false }
enum GameEngines { static let any = false }
func jit_task_map_range(_ low: UnsafeMutablePointer<UInt64>, _ high: UnsafeMutablePointer<UInt64>) -> Bool { false }
enum GameRecommendations { static func isRobloxStudio(_ path: String) -> Bool { false } }
enum MadeiraDock {
    static var drive: URL { URL(fileURLWithPath: "/tmp") }
    static func steamLibraries(drive: URL) -> [String] { [] }
}
enum SteamRuntimeFiles { static let relativeRoot = "Program Files (x86)/Steam" }
enum ExternalDrives { static var steamLibraries: [String] { [] } }
enum AmazonInstall { static func tag(_ id: String) -> String { id } }
enum ExternalSteamLibraries { static func add(paths: [String], to existing: Data?) throws -> Data { Data() } }
enum GodotStart { static func arguments(_ own: String, folder: URL, program: String, line: (String) -> String?) -> String? { nil } }
func winios_display_mode_changed(_ w: Int32, _ h: Int32) {}
func madeira_set_vsync_locked(_ mode: Int32) {}
enum ProMotionIntent {
    static let panelMaxFPS = 120
    static func maxHz(for mode: Int32) -> Int { 60 }
    static func supportedMode(_ mode: Int) -> Int32 { Int32(mode) }
}
enum DisplayMode: String, Codable, CaseIterable { case fit, fill, stretch, native }
enum ResolutionChoices {
    static let newEntryValue = "1280x720"
    static let screenToken = "screen"
    static let defaultValue = "1280x720"
    static var globalValue: String? { nil }
    static func effective(_ value: String) -> String { value }
    static func atLeastWidescreen(_ value: String, minLines: Int = 0) -> String { value }
    static func resolve(_ value: String, view: CGSize = .zero) -> String { value }
    static func parse(_ value: String) -> (Int, Int)? { (1280, 720) }
    static func isValid(_ value: String) -> Bool { true }
    static func wideMinimum(_ value: String) -> String { value }
}
enum GuestDisplay {
    static func configureSessionDefault(view: CGSize, knob: String) {}
}
enum SyncEngine: String, Codable, CaseIterable, Identifiable {
    case fastsync, winesync, madsync
    var id: String { rawValue }
    static var current: SyncEngine { .fastsync }
}
enum LaunchArgumentText { static func plain(_ text: String) -> String { text }; static func split(_ text: String) -> [String] { [] }; static func valid(_ text: String) -> Bool { true } }
enum LibraryError: LocalizedError { case message(String) }
struct TouchControl: Codable, Equatable {}
struct GestureZone: Codable, Equatable {}
struct ControlAction: Codable, Equatable {}
enum GamepadInput { static let keyboardMouseAvailable = true }
struct PadAssistSettings: Codable, Equatable {}
enum ScreenEffects { static func atLaunch(_ gameLines: [String: String]) {} }
enum LosslessScaling { static func atLaunch(_ gameLines: [String: String], linux: Bool) {} }
enum VideoFrames { static func atLaunch(_ gameLines: [String: String]) {} }
enum GraphicsPresets { static func atLaunch(entry: LibraryEntry) {} }
'''

    library_entry_block = extract_block(library_src, 'struct LibraryEntry: Codable, Identifiable')

    # Strip Security/UIKit imports only if needed; on macOS Security works, but we avoid touching real Keychain in unit tests.
    api_host = api_src.replace('import UIKit\n', '')

    test_main_swift = r'''
import Foundation

var testFailures = 0
func check(_ cond: @autoclosure () -> Bool, _ label: String) {
    if cond() {
        print("PASS: " + label)
    } else {
        print("FAIL: " + label)
        testFailures += 1
    }
}

@main
struct SteamGridDBHostTests {
    static func main() throws {
        // 1. Key trimming & sanitization
        check(SteamGridDBAPI.sanitizeKey("  abc123def456 \n\t ") == "abc123def456",
              "sanitizeKey trims leading/trailing whitespace and newlines")
        check(SteamGridDBAPI.sanitizeKey("   \n  ").isEmpty,
              "sanitizeKey collapses whitespace-only key to empty")

        // 2. Bearer header & request construction
        var missingThrew = false
        do {
            _ = try SteamGridDBAPI.makeRequest(path: "/search/autocomplete/portal", apiKey: "   ")
        } catch SteamGridDBError.missingAPIKey {
            missingThrew = true
        }
        check(missingThrew, "makeRequest rejects empty/whitespace API key with .missingAPIKey")

        let req = try SteamGridDBAPI.makeRequest(
            path: "/grids/game/42",
            queryItems: [
                URLQueryItem(name: "dimensions", value: "600x900,342x482"),
                URLQueryItem(name: "types", value: "static"),
                URLQueryItem(name: "nsfw", value: "false"),
            ],
            apiKey: "  my-personal-key-001 \n"
        )
        check(req.value(forHTTPHeaderField: "Authorization") == "Bearer my-personal-key-001",
              "makeRequest sets trimmed Bearer Authorization header")
        check(req.value(forHTTPHeaderField: "Accept") == "application/json",
              "makeRequest sets Accept: application/json")
        check(req.url?.absoluteString == "https://www.steamgriddb.com/api/v2/grids/game/42?dimensions=600x900,342x482&types=static&nsfw=false",
              "makeRequest builds exact API v2 URL with query items")

        // 3. Path-segment percent-encoding
        check(SteamGridDBAPI.percentEncodePathSegment("Portal 2") == "Portal%202",
              "percentEncodePathSegment encodes spaces")
        let tricky = SteamGridDBAPI.percentEncodePathSegment("Fate/stay night? #1 100%")
        check(!tricky.contains("/") && !tricky.contains("?") && !tricky.contains("#") && tricky.contains("%2F") && tricky.contains("%3F") && tricky.contains("%23") && tricky.contains("%25"),
              "percentEncodePathSegment escapes /, ?, #, and % in game titles")

        // 4. Autocomplete JSON decoding
        let autoJSON = Data("""
        {
          "success": true,
          "data": [
            {"id": 1234, "name": "Portal", "types": ["steam"], "verified": true, "release_date": 1191974400},
            {"id": 5678, "name": "Portal 2", "types": ["steam"], "verified": false, "release_date": 0}
          ]
        }
        """.utf8)
        let games = try SteamGridDBAPI.decodeGames(from: autoJSON)
        check(games.count == 2 && games[0].id == 1234 && games[0].name == "Portal" && games[0].verified == true && games[0].releaseYear == 2007,
              "decodeGames parses autocomplete results and UTC releaseYear")
        check(games[1].releaseYear == nil, "decodeGames treats release_date 0 as nil year")

        let emptyGames = try SteamGridDBAPI.decodeGames(from: Data(#"{"success":true,"data":[]}"#.utf8))
        check(emptyGames.isEmpty, "decodeGames handles empty results array")

        var failedEnvelope = false
        do { _ = try SteamGridDBAPI.decodeGames(from: Data(#"{"success":false,"errors":["Unauthorized"]}"#.utf8)) }
        catch { failedEnvelope = true }
        check(failedEnvelope, "decodeGames throws on success:false envelope")

        // 5. Steam App ID lookup decoding
        let steamJSON = Data("""
        {
          "success": true,
          "data": {"id": 999, "name": "Half-Life 2", "types": ["steam"], "verified": true, "release_date": 1100563200}
        }
        """.utf8)
        let matched = try SteamGridDBAPI.decodeGame(from: steamJSON)
        check(matched?.id == 999 && matched?.name == "Half-Life 2" && matched?.releaseYear == 2004,
              "decodeGame parses /games/steam/{appID} payload")
        let missingGame = try SteamGridDBAPI.decodeGame(from: Data(#"{"success":false,"errors":["Game not found"]}"#.utf8))
        check(missingGame == nil, "decodeGame returns nil when success:false")

        // 6. Grids, Heroes, Logos decoding & NSFW filtering
        let gridsJSON = Data("""
        {
          "success": true,
          "data": [
            {
              "id": 101, "score": 5, "style": "alternate", "width": 600, "height": 900,
              "nsfw": false, "humor": false, "epilepsy": false, "mime": "image/png", "language": "en",
              "url": "https://cdn2.steamgriddb.com/grid/101.png",
              "thumb": "https://cdn2.steamgriddb.com/thumb/101.jpg",
              "author": {"name": "Alice", "steam64": "123", "avatar": "https://cdn2.steamgriddb.com/a.jpg"}
            },
            {
              "id": 102, "score": 2, "style": "blurred", "width": 600, "height": 900,
              "nsfw": true, "humor": false, "epilepsy": false, "mime": "image/jpeg", "language": "en",
              "url": "https://cdn2.steamgriddb.com/grid/102.jpg",
              "thumb": "https://cdn2.steamgriddb.com/thumb/102.jpg",
              "author": {"name": "Bob"}
            }
          ]
        }
        """.utf8)
        let safeGrids = try SteamGridDBAPI.decodeAssets(from: gridsJSON, includeNSFW: false)
        check(safeGrids.count == 1 && safeGrids[0].id == 101 && safeGrids[0].dimensionsText == "600×900"
              && safeGrids[0].styleLabel == "Alternate" && safeGrids[0].author?.name == "Alice",
              "decodeAssets parses grids and filters out nsfw:true when includeNSFW is false")
        let allGrids = try SteamGridDBAPI.decodeAssets(from: gridsJSON, includeNSFW: true)
        check(allGrids.count == 2 && allGrids[1].nsfw == true,
              "decodeAssets keeps nsfw:true items when includeNSFW is true")

        let heroJSON = Data("""
        {
          "success": true,
          "data": [{
            "id": 201, "style": "material", "width": 1920, "height": 620, "nsfw": false,
            "mime": "image/jpeg",
            "url": "https://cdn2.steamgriddb.com/hero/201.jpg",
            "thumb": "https://cdn2.steamgriddb.com/hero_thumb/201.jpg",
            "author": {"name": "HeroMaker"}
          }]
        }
        """.utf8)
        let heroes = try SteamGridDBAPI.decodeAssets(from: heroJSON, includeNSFW: false)
        check(heroes.count == 1 && heroes[0].dimensionsText == "1920×620" && heroes[0].styleLabel == "Material",
              "decodeAssets parses hero payload")

        let logoJSON = Data("""
        {
          "success": true,
          "data": [{
            "id": 301, "style": "white", "width": 800, "height": 310, "nsfw": false,
            "mime": "image/png",
            "url": "https://cdn2.steamgriddb.com/logo/301.png",
            "thumb": "https://cdn2.steamgriddb.com/logo_thumb/301.png",
            "author": {"name": "LogoCraft"}
          }]
        }
        """.utf8)
        let logos = try SteamGridDBAPI.decodeAssets(from: logoJSON, includeNSFW: false)
        check(logos.count == 1 && logos[0].mime == "image/png" && logos[0].dimensionsText == "800×310",
              "decodeAssets parses transparent PNG logo payload")

        // 7. HTTPS + host allowlist validation
        let allowed = [
            "https://cdn2.steamgriddb.com/grid/101.png",
            "https://cdn.steamgriddb.com/hero/201.jpg",
            "https://www.steamgriddb.com/logo/301.png",
            "https://steamgriddb.com/grid/1.jpg",
        ]
        for s in allowed {
            check(SteamGridDBAPI.isAllowedArtworkURL(URL(string: s)!), "allows valid HTTPS SteamGridDB URL: \(s)")
        }
        let rejected = [
            "http://cdn2.steamgriddb.com/grid/101.png",
            "https://evil.example.com/grid/101.png",
            "https://cdn2.steamgriddb.com.evil.com/grid/101.png",
            "https://untrusted.steamgriddb.com/grid/101.png",
            "file:///etc/passwd",
        ]
        for s in rejected {
            check(!SteamGridDBAPI.isAllowedArtworkURL(URL(string: s)!), "rejects disallowed URL: \(s)")
        }

        // 8. 25 MB size cap & empty-image rejection
        var emptyThrew = false
        do { _ = try SteamGridDBAPI.normalizeArtworkData(Data(), kind: .grid) }
        catch SteamGridDBError.invalidImage { emptyThrew = true }
        check(emptyThrew, "normalizeArtworkData rejects empty data with .invalidImage")

        var tooLargeThrew = false
        let oversized = Data(count: SteamGridDBAPI.maxDownloadBytes + 1)
        do { _ = try SteamGridDBAPI.normalizeArtworkData(oversized, kind: .hero) }
        catch SteamGridDBError.imageTooLarge { tooLargeThrew = true }
        check(tooLargeThrew, "normalizeArtworkData rejects >25 MB payload with .imageTooLarge")

        // 9. Error descriptions
        let allErrors: [SteamGridDBError] = [
            .missingAPIKey, .invalidAPIKey, .rateLimited, .http(503),
            .network("offline"), .invalidURL, .imageTooLarge, .invalidImage,
        ]
        check(allErrors.allSatisfy { !($0.errorDescription ?? "").isEmpty },
              "every SteamGridDBError case provides a non-empty human-readable description")

        // 10. LibraryEntry Codable backwards-compatibility (heroFile / logoFile)
        let legacyJSON = Data("""
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "title": "Portal",
          "relativePath": "Games/Portal/hl2.exe",
          "bits": 32,
          "coverFile": "11111111-2222-3333-4444-555555555555.jpg",
          "steamID": 400,
          "arguments": "",
          "resolution": "1280x720",
          "fpsMode": 1,
          "reducedX87": false,
          "liveLogs": false,
          "performance": false,
          "touchControls": false
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(LibraryEntry.self, from: legacyJSON)
        check(legacy.title == "Portal" && legacy.coverFile == "11111111-2222-3333-4444-555555555555.jpg"
              && legacy.heroFile == nil && legacy.logoFile == nil && legacy.hasCustomArtwork,
              "legacy LibraryEntry JSON without heroFile/logoFile decodes cleanly")

        var modern = legacy
        modern.heroFile = "11111111-2222-3333-4444-555555555555-sgdb-hero-201.jpg"
        modern.logoFile = "11111111-2222-3333-4444-555555555555-sgdb-logo-301.png"
        let encoded = try JSONEncoder().encode(modern)
        let decoded = try JSONDecoder().decode(LibraryEntry.self, from: encoded)
        check(decoded.coverFile == modern.coverFile && decoded.heroFile == modern.heroFile
              && decoded.logoFile == modern.logoFile && decoded.hasCustomArtwork,
              "LibraryEntry with coverFile, heroFile, and logoFile round-trips via Codable")

        var cleared = decoded
        cleared.coverFile = nil
        cleared.heroFile = nil
        cleared.logoFile = nil
        check(!cleared.hasCustomArtwork, "hasCustomArtwork becomes false when all slots are cleared")

        if testFailures > 0 {
            fputs("FAILED: \(testFailures) Swift host check(s)\n", stderr)
            exit(1)
        }
    }
}
'''

    with tempfile.TemporaryDirectory(prefix='madeira-sgdb-', dir=os.environ.get('TMPDIR')) as tmp:
        d = Path(tmp)
        (d / 'Stubs.swift').write_text(stubs_swift, encoding='utf-8')
        (d / 'LibraryEntry.swift').write_text('import Foundation\n' + library_entry_block + '\n', encoding='utf-8')
        (d / 'SteamGridDBAPI.swift').write_text(api_host, encoding='utf-8')
        (d / 'main.swift').write_text(test_main_swift, encoding='utf-8')
        binary = d / 'sgdb-tests'
        build = subprocess.run(
            [compiler, '-parse-as-library', '-o', str(binary),
             str(d / 'Stubs.swift'), str(d / 'LibraryEntry.swift'),
             str(d / 'SteamGridDBAPI.swift'), str(d / 'main.swift')],
            capture_output=True, text=True
        )
        require(build.returncode == 0, 'Swift host tests compile cleanly' + ('' if build.returncode == 0 else f': {build.stderr}'))
        if build.returncode == 0:
            run = subprocess.run([str(binary)], capture_output=True, text=True)
            sys.stdout.write(run.stdout)
            if run.stderr:
                sys.stderr.write(run.stderr)
            require(run.returncode == 0, 'Swift host unit tests pass')

print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
