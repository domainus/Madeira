#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for the JAST USA store. Never contacts JAST USA.

Source checks: licence headers, Xcode project registration, device-only Keychain
storage (never persisting passwords), no secrets/tokens/emails in log lines, wiring
across Library, LibraryGridPage, SettingsPages, ContentView, SteamGames,
GameSetupShare and the settings catalog.

Swift checks: auth token & refresh token parsing, user-games catalog decoding,
Windows platform filtering, cover art URL resolution from productImages/imageCdnUrl,
game-translations Windows download filtering, primary download choice heuristics,
generate-link URL validation, and suggested filename parsing.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


sources = [app / 'SwiftJAST/JASTAPI.swift', app / 'JASTLibrary.swift', app / 'JASTGames.swift']
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
for path in sources:
    text = path.read_text()
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), f'{path.name}: licence header')
    require(re.search(r'/\* (SwiftJAST/)?' + re.escape(path.name) + r' in Sources \*/,', project) is not None,
            f'{path.name}: in the Xcode project sources')
    for line in text.splitlines():
        if 'JASTLog.event' in line or 'LogStore' in line:
            compact = line.replace(' ', '')
            bad = [w for w in ('password', 'token', 'refresh', 'email', 'signedURL', 'request', 'url')
                   if '\\(' + w in compact]
            require(not bad, f'{path.name}: no credentials/tokens/URLs in log line: {line.strip()[:80]}')

api = (app / 'SwiftJAST/JASTAPI.swift').read_text()
require('kSecAttrAccessibleWhenUnlockedThisDeviceOnly' in api and 'kSecAttrSynchronizable as String: false' in api,
        'tokens: device-only Keychain item, not synchronised')
session_struct = api[api.index('struct JASTSession:'):api.index('enum JASTFormat')]
require('password' not in session_struct.lower(), 'JASTSession never persists the user password')
require('https://app.jaststore.com/api/v2' in api, 'uses canonical JAST USA v2 API host')
library = (app / 'Library.swift').read_text()
require('var jastGameID: Int?' in library, 'library entries record their JAST USA game ID')
require(library.count('$0.jastGameID == nil') >= 2, 'Other games excludes JAST USA entries')
require('JASTGamesSection(search: search' in library and 'JASTSettingsSection(' in library,
        'Library and Settings wire JAST USA')
require('case .jast: JASTEntrySection(entry: $entry)' in library, 'Game details wires JASTEntrySection')
require('func upsertJAST(' in library and 'func removeJAST(' in library, 'install/uninstall keep library in step')
require('JASTLibrary.shared.installed[game] == nil' in library, 'uninstalled JAST USA game does not launch')
require('JASTLibrary.shared.sessionChanged(active: true)' in (app / 'ContentView.swift').read_text(),
        'downloads pause for a game session')
require('JASTLibrary.shared.refreshLibrary' in (app / 'SteamGames.swift').read_text(),
        'pull to refresh reloads JAST USA library')
require('JASTGamesSection(' in (app / 'LibraryGridPage.swift').read_text()
        and 'JASTSheets(open: open)' in (app / 'LibraryGridPage.swift').read_text(),
        'LibraryGridPage wires JAST USA section and sheets')
require('case .jast: JASTSettingsSection(' in (app / 'SettingsPages.swift').read_text(),
        'SettingsPages wires JAST USA settings page')
require('"jastGameID"' in (app / 'GameSetupShare.swift').read_text(),
        'GameSetupShare strips jastGameID as a local key')
require('key: "env.MADEIRA_JAST"' in (app / 'ConfigCatalog.generated.swift').read_text(),
        'settings catalog lists env.MADEIRA_JAST')

# ------------------------------------------------------------------ compiled Swift
api_core = api.replace('import Security\n', '#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n')
api_core = api_core[:api_core.index('/// Keychain storage for JAST USA')] + r'''
enum JASTSessionStore {
    static func load() -> JASTSession? { nil }
    @discardableResult static func save(_ session: JASTSession) -> Bool { true }
    static func delete() {}
}
''' + api_core[api_core.index('actor JASTAPI {'):]

stubs = r'''
import Foundation
final class LogStore {
    nonisolated(unsafe) static let shared = LogStore()
    func log(_ message: String) {}
}
'''

checks = r'''
import Foundation
var failures = 0
func require(_ condition: @autoclosure () -> Bool, _ label: String) {
    if condition() { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}

@main
struct Checks {
    static func main() throws {
        // Auth token & refresh token parsing
        let auth = try JASTFormat.parseAuthResponse(Data(#"{"token":"jwt-abc","refresh_token":"ref-123","customer":"/api/v2/shop/customers/42"}"#.utf8))
        require(auth.token == "jwt-abc" && auth.refreshToken == "ref-123" && auth.customer == "/api/v2/shop/customers/42",
                "auth token response parsed")
        let refreshed = try JASTFormat.parseRefreshResponse(Data(#"{"token":"jwt-new"}"#.utf8), fallbackRefreshToken: "ref-123")
        require(refreshed.token == "jwt-new" && refreshed.refreshToken == "ref-123",
                "refresh token response preserves fallback refresh token when omitted")
        let refreshedBoth = try JASTFormat.parseRefreshResponse(Data(#"{"token":"jwt-2","refresh_token":"ref-456"}"#.utf8), fallbackRefreshToken: "ref-123")
        require(refreshedBoth.token == "jwt-2" && refreshedBoth.refreshToken == "ref-456",
                "refresh token response updates rotated refresh token")

        // Owned games page parsing
        let pageJSON = """
        {
          "products": [
            {
              "game": {
                "@id": "/api/v2/shop/games/79",
                "translations": {
                  "en_US": {"@id": "/api/v2/shop/account/game-translations/348", "id": 348, "locale": "en_US"},
                  "ja": {"@id": "/api/v2/shop/account/game-translations/349", "id": 349, "locale": "ja"}
                }
              },
              "variant": {
                "productName": "Steins;Gate",
                "productCode": "JAST-SG",
                "gameId": 79,
                "platforms": ["Windows"],
                "imageCdnUrl": "https://cdn.jaststore.com",
                "productImages": {
                  "PRODUCT_BACKGROUND": {"url": "https://cdn.jaststore.com/bg.jpg"},
                  "PRODUCT_LIBRARY_CAPSULE": {
                    "path": "/media/sg-capsule.jpg",
                    "thumbnails": {"main": "https://cdn.jaststore.com/sg-main.jpg"}
                  }
                }
              }
            },
            {
              "game": {
                "@id": "/api/v2/shop/games/80",
                "translations": {
                  "ja": {"id": 400, "locale": "ja"}
                }
              },
              "variant": {
                "productName": "No Platform Listed VN",
                "productCode": "JAST-VN",
                "gameId": 80,
                "imageCdnUrl": "https://cdn.jaststore.com",
                "productImages": {
                  "PRODUCT_MAIN_CAPSULE": {"path": "/media/vn.jpg"}
                }
              }
            },
            {
              "game": {"@id": "/api/v2/shop/games/81", "translations": {}},
              "variant": {
                "productName": "Linux Only",
                "productCode": "JAST-LIN",
                "gameId": 81,
                "platforms": ["Linux", "Mac"]
              }
            }
          ],
          "total": 3,
          "pages": 2
        }
        """
        let page = try JASTFormat.parseGamesPage(Data(pageJSON.utf8))
        require(page.pages == 2 && page.total == 3 && page.games.map(\.id) == [79, 80],
                "user-games keeps Windows and unspecified-platform games, drops Linux/Mac-only")
        require(page.games[0].title == "Steins;Gate" && page.games[0].preferredTranslationID == 348
                && page.games[0].jaTranslationID == 349,
                "preferredTranslationID chooses en_US over ja")
        require(page.games[0].cover?.absoluteString == "https://cdn.jaststore.com/sg-main.jpg",
                "cover prioritizes PRODUCT_LIBRARY_CAPSULE thumbnail")
        require(page.games[1].cover?.absoluteString == "https://cdn.jaststore.com/media/vn.jpg"
                && page.games[1].preferredTranslationID == 400,
                "relative cover path resolves against imageCdnUrl and falls back to ja translation")

        // Game translations & Windows download selection
        let transJSON = """
        {
          "gamePathLinks": [
            {"gameId": 79, "gameLinkId": 1001, "label": "Steins;Gate (Linux)", "platforms": ["Linux"], "version": "1.0"},
            {"gameId": 79, "gameLinkId": 1002, "label": "Steins;Gate Demo (Windows)", "platforms": ["Windows"], "version": "0.1"},
            {"gameId": 79, "gameLinkId": 1003, "label": "Steins;Gate Windows Installer", "platforms": ["Windows"], "version": "1.2"}
          ],
          "gamePatchLinks": [
            {"gameId": 79, "gameLinkId": 2001, "label": "18+ Patch (Windows)", "platforms": ["Windows"], "version": "1.2"}
          ],
          "gameExtraLinks": [
            {"gameId": 79, "gameLinkId": 3001, "label": "OST (Windows)", "platforms": ["Windows"], "version": "1.0"}
          ]
        }
        """
        let entries = try JASTFormat.parseGameTranslations(Data(transJSON.utf8))
        require(entries.map(\.gameLinkID) == [1002, 1003, 2001, 3001], "game-translations filters to Windows entries across game/patch/extra")
        require(JASTFormat.chooseDownload(entries)?.gameLinkID == 1003, "chooseDownload selects full Windows game over demo, patch and extra")

        let versioned = [
            JASTDownloadEntry(gameID: 79, gameLinkID: 4001, label: "Game Windows ZIP", version: "1.2", kind: .game, platforms: ["Windows"]),
            JASTDownloadEntry(gameID: 79, gameLinkID: 4002, label: "Game Windows ZIP", version: "1.10", kind: .game, platforms: ["Windows"]),
        ]
        require(JASTFormat.chooseDownload(versioned)?.gameLinkID == 4002, "chooseDownload prefers newer natural version 1.10 over 1.2")

        // Generate-link URL parsing
        let dlURL = try JASTFormat.parseGenerateLinkResponse(Data(#"{"url":"https://downloads.jaststore.com/signed/sg.zip?sig=abc"}"#.utf8))
        require(dlURL.host == "downloads.jaststore.com" && dlURL.lastPathComponent == "sg.zip", "generate-link parses signed https URL")
        var badLink = false
        do { _ = try JASTFormat.parseGenerateLinkResponse(Data(#"{"url":"not-a-url"}"#.utf8)) } catch { badLink = true }
        require(badLink, "invalid generate-link URL rejected")

        // Filename suggestion
        require(JASTFormat.suggestedFilename(contentDisposition: "attachment; filename=\"SteinsGate_Win.zip\"", responseURL: nil, fallbackLabel: "Game", gameID: 79) == "SteinsGate_Win.zip",
                "suggestedFilename reads Content-Disposition")
        require(JASTFormat.suggestedFilename(contentDisposition: nil, responseURL: dlURL, fallbackLabel: "Game", gameID: 79) == "sg.zip",
                "suggestedFilename falls back to URL filename")

        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all JAST USA Swift checks")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-jast-') as tmp:
    tmp = Path(tmp)
    (tmp / 'stubs.swift').write_text(stubs)
    (tmp / 'api.swift').write_text(api_core)
    (tmp / 'checks.swift').write_text(checks)
    exe = tmp / 'check'
    if not Path(SWIFTC).exists() and not shutil.which(SWIFTC):
        if '--require-swift' in sys.argv:
            require(False, 'Swift compiler available (--require-swift)')
        else:
            print('SKIP: Swift compiler unavailable')
    else:
        build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe),
                                str(tmp / 'stubs.swift'), str(tmp / 'api.swift'), str(tmp / 'checks.swift')])
        require(build.returncode == 0, 'JAST USA sources compile on the host')
        if build.returncode == 0:
            run = subprocess.run([str(exe)])
            require(run.returncode == 0, 'JAST USA Swift checks pass')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: JAST USA store')
