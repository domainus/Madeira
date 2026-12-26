#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for the FANZA / DMM Games store. Never contacts DMM or FANZA.

Source checks: licence headers, Xcode project registration, device-only Keychain
storage (`madeira.dmm.session`), private `.nonPersistent()` WKWebView sign-in,
no cookies/session IDs/tokens/serials in log lines, wiring across Library,
NewLook, FluxScreens, SettingsPages, ContentView, SteamGames, StorageManager,
GameSetupShare, IrohSavePaths, and the settings catalog.

Swift checks: cookie filtering & strict HTTPS / .dmm.co.jp vs .dmm.com domain
scoping, sign-in return URL detection, FANZA/DMM HTML + __NEXT_DATA__ + JSON-LD
+ inline state library parsing, floor filtering (dlsoft/doujin/gameplayer vs
non-game media), geo-block (HTTP 403 / code 801) classification, download +
multi-part + serial extraction & redaction, SoftDenchi / Game Player / browser
handoff detection, WinRAR/7z SFX detection, Shift-JIS ZIP extraction, and
split-part joining.
"""
from pathlib import Path
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


sources = [app / 'SwiftDMM/DMMAPI.swift', app / 'DMMLibrary.swift', app / 'DMMGames.swift']
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
for path in sources:
    text = path.read_text()
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), f'{path.name}: licence header')
    require(re.search(r'/\* (SwiftDMM/)?' + re.escape(path.name) + r' in Sources \*/,', project) is not None,
            f'{path.name}: in the Xcode project sources')
    for line in text.splitlines():
        if 'DMMLog.event' in line or 'LogStore' in line:
            compact = line.replace(' ', '')
            bad = [w for w in ('cookie', 'serial', 'token', 'password', 'request', 'url', 'session')
                   if '\\(' + w in compact.lower()]
            require(not bad, f'{path.name}: no sensitive session data in log line: {line.strip()[:80]}')

api = (app / 'SwiftDMM/DMMAPI.swift').read_text()
dmm_lib = (app / 'DMMLibrary.swift').read_text()
dmm_games = (app / 'DMMGames.swift').read_text()
require('kSecAttrAccessibleWhenUnlockedThisDeviceOnly' in api
        and 'kSecAttrSynchronizable as String: false' in api
        and '"madeira.dmm.session"' in api,
        'session cookies: device-only Keychain item (madeira.dmm.session), not synchronised')
require('WKWebView' in dmm_games and '.nonPersistent()' in dmm_games,
        'interactive web sign-in uses a private non-persistent WKWebView')
require('autoreleasepool' in dmm_lib and 'func joinSplitParts(' in dmm_lib,
        'split-part joining uses low-memory autoreleasepool')
require('SteamSignIn.flag("MADEIRA_DMM", default: true)' in dmm_lib,
        'kill switch env.MADEIRA_DMM wired in DMMLibrary')

library = (app / 'Library.swift').read_text()
newlook = (app / 'NewLook.swift').read_text()
flux = (app / 'FluxScreens.swift').read_text()
settings = (app / 'SettingsPages.swift').read_text()
content = (app / 'ContentView.swift').read_text()
steam_games = (app / 'SteamGames.swift').read_text()
storage = (app / 'StorageManager.swift').read_text()
share = (app / 'GameSetupShare.swift').read_text()
iroh_paths = (app / 'IrohSavePaths.swift').read_text()
catalog = (app / 'ConfigCatalog.generated.swift').read_text()
xcstrings_raw = (app / 'Localizable.xcstrings').read_text()

require('var dmmProductID: String?' in library, 'library entries record their FANZA / DMM product ID')
require('entry.dmmProductID == nil' in newlook and 'dmmProductID == nil' in library, 'Other games excludes FANZA / DMM entries')
require('DMMGamesSection(' in newlook and 'DMMGameSheet(' in newlook, 'NewLook wires FANZA / DMM section and sheets')
require('DMMLibrary.shared' in flux, 'FluxScreens observes DMMLibrary')
require('case .dmm: DMMEntrySection(entry: $entry)' in library, 'Game details wires DMMEntrySection')
require('func upsertDMM(' in library and 'func removeDMM(' in library, 'install/uninstall keep library in step')
require('DMMLibrary.shared.installed[product] == nil' in library, 'uninstalled FANZA / DMM game does not launch')
require('DMMLibrary.shared.sessionChanged(active: true)' in content, 'downloads pause for a game session')
require('DMMLibrary.shared.refreshLibrary' in steam_games, 'pull to refresh reloads FANZA / DMM library')
require('case .dmm: DMMSettingsPage(' in settings and 'case .dmmSignIn: DMMSignInView()' in settings,
        'SettingsPages wires FANZA / DMM settings page and sign-in sheet')
require('case dmm(String)' in storage and 'DMMLibrary.shared.installed' in storage,
        'StorageManager tracks FANZA / DMM installs and uninstall')
require('"dmmProductID"' in share, 'GameSetupShare strips dmmProductID as a local key')
require('dmmProductID: String? = nil' in iroh_paths, 'IrohSavePaths supports dmmProductID')
require('key: "env.MADEIRA_DMM"' in catalog, 'settings catalog lists env.MADEIRA_DMM')
xcstrings = json.loads(xcstrings_raw)
require('FANZA / DMM' in xcstrings.get('strings', {}), 'Localizable.xcstrings includes FANZA / DMM entries')

# ------------------------------------------------------------------ compiled Swift
setup_code = dmm_lib[dmm_lib.index('/// Self-extracting archives'):dmm_lib.index('/// One authenticated FANZA / DMM file download')]
api_core = api.replace('import Security\n', '#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n')
api_core = api_core[:api_core.index('/// Keychain storage for FANZA / DMM')] + r'''
enum DMMSessionStore {
    static func load() -> DMMSession? { nil }
    @discardableResult static func save(_ session: DMMSession) -> Bool { true }
    static func delete() {}
}
''' + api_core[api_core.index('/// URLSession delegate'):]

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
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

        // 1. Cookie filtering + strict HTTPS & domain isolation (.dmm.co.jp vs .dmm.com)
        let future = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-3600)
        let rawCookies = [
            DMMSessionCookie(name: "login_secure_id", value: "fanza_secret", domain: ".dmm.co.jp", path: "/", expires: future, secure: false, httpOnly: true),
            DMMSessionCookie(name: "dlsoft_sid", value: "host_only", domain: "dlsoft.dmm.co.jp", path: "/mylibrary", expires: future, secure: true, httpOnly: true),
            DMMSessionCookie(name: "INT_SESID", value: "dmm_secret", domain: ".dmm.com", path: "/", expires: future, secure: false, httpOnly: true),
            DMMSessionCookie(name: "_ga", value: "GA1.2.123", domain: ".dmm.co.jp", path: "/", expires: future, secure: true, httpOnly: false),
            DMMSessionCookie(name: "cf_clearance", value: "cf", domain: ".dmm.com", path: "/", expires: future, secure: true, httpOnly: false),
            DMMSessionCookie(name: "expired_sid", value: "old", domain: ".dmm.co.jp", path: "/", expires: past, secure: true, httpOnly: false),
            DMMSessionCookie(name: "foreign_sid", value: "bad", domain: ".evil.example", path: "/", expires: future, secure: true, httpOnly: false),
        ]
        let filtered = DMMFormat.filterCookies(rawCookies)
        require(filtered.map(\.name) == ["login_secure_id", "dlsoft_sid", "INT_SESID"] && filtered.allSatisfy(\.secure),
                "filters out tracking, Cloudflare, expired, and foreign cookies; enforces secure")
        require(!String(describing: filtered[0]).contains("fanza_secret") && String(describing: filtered[0]).contains("redacted"),
                "session cookie redacts value in description")

        let fanzaDL = DMMFormat.cookieHeader(for: URL(string: "https://dlsoft.dmm.co.jp/mylibrary/detail")!, cookies: filtered)
        let fanzaWWW = DMMFormat.cookieHeader(for: URL(string: "https://www.dmm.co.jp/mylibrary/")!, cookies: filtered)
        let dmmWWW = DMMFormat.cookieHeader(for: URL(string: "https://www.dmm.com/mylibrary/")!, cookies: filtered)
        let httpFanza = DMMFormat.cookieHeader(for: URL(string: "http://www.dmm.co.jp/mylibrary/")!, cookies: filtered)
        let foreignHost = DMMFormat.cookieHeader(for: URL(string: "https://cdn.other.example/game.zip")!, cookies: filtered)
        require(fanzaDL == "login_secure_id=fanza_secret; dlsoft_sid=host_only", "dlsoft.dmm.co.jp receives FANZA parent + host cookie only")
        require(fanzaWWW == "login_secure_id=fanza_secret", "www.dmm.co.jp receives .dmm.co.jp cookie only (no .dmm.com or host-only leak)")
        require(dmmWWW == "INT_SESID=dmm_secret", "www.dmm.com receives .dmm.com cookie only (no .dmm.co.jp leak)")
        require(httpFanza == nil && foreignHost == nil, "never sends cookies over HTTP or to foreign hosts")

        // 2. Sign-in return URL detection
        require(DMMFormat.isSignInReturnURL(URL(string: "https://www.dmm.co.jp/mylibrary/")!)
                && DMMFormat.isSignInReturnURL(URL(string: "https://dlsoft.dmm.com/mylibrary/")!)
                && !DMMFormat.isSignInReturnURL(DMMAPI.fanzaLoginURL)
                && !DMMFormat.isSignInReturnURL(DMMAPI.dmmLoginURL)
                && !DMMFormat.isSignInReturnURL(URL(string: "https://www.dmm.co.jp/age_check/=/declared=yes/")!)
                && !DMMFormat.isSignInReturnURL(URL(string: "https://example.com/")!),
                "return URL detection recognizes post-login FANZA/DMM pages only")

        // 3. Embedded __NEXT_DATA__ + HTML + JSON-LD library parsing & floor filtering
        let nextDataHTML = """
        <!DOCTYPE html><html><head>
        <script id="__NEXT_DATA__" type="application/json">
        {
          "props": {
            "pageProps": {
              "library": {
                "items": [
                  {
                    "cid": "hobc_0123",
                    "title": "Sample Visual Novel",
                    "maker": {"name": "Sample Brand"},
                    "floor": "dlsoft",
                    "imageURL": {"large": "//pics.dmm.co.jp/digital/pcgame/hobc_0123/hobc_0123pl.jpg"},
                    "file_size": 2147483648,
                    "release_date": "2026-02-14",
                    "purchase_date": "2026-03-01",
                    "detail_url": "https://dlsoft.dmm.co.jp/detail/hobc_0123/",
                    "download_url": "https://dl-soft.dmm.co.jp/download/hobc_0123.zip"
                  },
                  {
                    "cid": "d_555001",
                    "title": "Doujin Action RPG",
                    "circle": "Indie Circle",
                    "floor": "doujin",
                    "category": "game",
                    "image_url": "http://pics.dmm.co.jp/digital/doujin/d_555001/d_555001pr.jpg",
                    "detail_url": "https://www.dmm.co.jp/dc/doujin/-/detail/=/cid=d_555001/"
                  },
                  {
                    "cid": "d_555002",
                    "title": "Doujin Comic Volume 1",
                    "circle": "Comic Circle",
                    "floor": "doujin",
                    "category": "comic",
                    "image_url": "https://pics.dmm.co.jp/comic.jpg"
                  },
                  {
                    "cid": "abc_00099",
                    "title": "Streaming Video Item",
                    "floor": "videoa",
                    "category": "video",
                    "image_url": "https://pics.dmm.co.jp/video.jpg"
                  }
                ]
              }
            }
          }
        }
        </script>
        </head><body>
        <li data-cid="vs_0042" data-floor="dlsoft">
          <a href="/detail/vs_0042/"><img data-src="//pics.dmm.co.jp/digital/pcgame/vs_0042/vs_0042pl.jpg" alt="Classic HTML Card Game" /></a>
          <span class="maker">HTML Studio</span>
          <span class="date">2025-11-20</span>
        </li>
        </body></html>
        """
        let parsedLib = DMMFormat.parseLibraryPage(
            html: nextDataHTML,
            pageURL: URL(string: "https://dlsoft.dmm.co.jp/mylibrary/")!,
            site: .fanza,
            defaultFloor: .dlsoft
        )
        require(parsedLib.map(\.id).sorted() == ["d_555001", "hobc_0123", "vs_0042"],
                "library parser extracts __NEXT_DATA__ + HTML cards, keeps dlsoft/doujin games, skips comic & video")
        let vn = parsedLib.first { $0.id == "hobc_0123" }!
        require(vn.title == "Sample Visual Novel" && vn.maker == "Sample Brand" && vn.floor == .dlsoft && vn.site == .fanza,
                "__NEXT_DATA__ metadata parsed accurately")
        require(vn.cover?.absoluteString == "https://pics.dmm.co.jp/digital/pcgame/hobc_0123/hobc_0123pl.jpg",
                "normalizes scheme-relative cover URL to https")
        let doujin = parsedLib.first { $0.id == "d_555001" }!
        require(doujin.floor == .doujin && doujin.cover?.absoluteString == "https://pics.dmm.co.jp/digital/doujin/d_555001/d_555001pr.jpg",
                "upgrades http cover URL to https and preserves doujin floor")
        let htmlCard = parsedLib.first { $0.id == "vs_0042" }!
        require(htmlCard.title == "Classic HTML Card Game" && htmlCard.maker == "HTML Studio" && htmlCard.updatedAt == "2025-11-20",
                "HTML card fallback parses title, maker, cover, and date")

        // 4. DMM Game Player v5 parsing + geo-block (HTTP 403 / code 801)
        let gpSuccess = Data("""
        {
          "result_code": 100,
          "data": []
        }
        """.utf8)
        var gpAuthFailed = false
        do { _ = try DMMFormat.parseGamePlayerLibrary(gpSuccess, site: .dmm) } catch DMMAPIError.sessionExpired { gpAuthFailed = true }
        require(gpAuthFailed, "Game Player auth error code 100 maps to sessionExpired")

        let gp801 = Data(#"{"result_code":801,"error_message":"country not allowed"}"#.utf8)
        var gpRegionBlocked = false
        do { _ = try DMMFormat.parseGamePlayerLibrary(gp801, site: .dmm) } catch DMMAPIError.regionRestricted { gpRegionBlocked = true }
        require(gpRegionBlocked, "Game Player error code 801 maps to regionRestricted")
        require(DMMFormat.isRegionBlocked(status: 403, body: Data("403 Forbidden".utf8), finalURL: DMMAPI.gamePlayerMyGameURL),
                "HTTP 403 on apidgp-gameplayer classified as regionRestricted")
        require(DMMFormat.isRegionBlocked(status: 200, body: Data("<html>このサービスはお住まいの地域からはご利用いただけません</html>".utf8),
                                          finalURL: URL(string: "https://www.dmm.co.jp/mylibrary/")!),
                "Japanese regional notice page classified as regionRestricted")

        let gpOK = Data("""
        {
          "result_code": 0,
          "data": {
            "list": [
              {
                "product_id": "gp_title_01",
                "title": "DMM GP Strategy",
                "developer": "GP Dev",
                "package_image_url": "https://pics.dmm.com/gp_title_01.jpg",
                "file_size": 536870912,
                "release_date": "2026-01-05"
              }
            ]
          }
        }
        """.utf8)
        let gpGames = try DMMFormat.parseGamePlayerLibrary(gpOK, site: .dmm)
        require(gpGames.count == 1 && gpGames[0].id == "gp_title_01" && gpGames[0].floor == .gameplayer && gpGames[0].site == .dmm,
                "Game Player v5 valid payload parses titles with gameplayer floor")

        // 5. Download resolution: multi-part, serial redaction, SoftDenchi, Game Player, browser confirmation
        let multiHTML = """
        <h2>シリアル番号</h2>
        <table><tr><th>シリアルキー</th><td><strong>DMMK-9988-ABCD-7766</strong></td></tr></table>
        <a href="https://dl-soft.dmm.co.jp/download/hobc_0123.part2.rar">Part 2</a>
        <a href="https://dl-soft.dmm.co.jp/download/hobc_0123.part1.exe">Part 1</a>
        """
        let multiPlan = DMMFormat.parseDownloadPage(
            html: multiHTML,
            pageURL: URL(string: "https://dlsoft.dmm.co.jp/detail/hobc_0123/")!,
            productID: "hobc_0123",
            floor: .dlsoft
        )
        require(multiPlan.protection == .direct && multiPlan.files.map(\.partNumber) == [1, 2],
                "multi-part download ordered part 1 -> part 2")
        require(multiPlan.serialNumbers.count == 1 && multiPlan.serialNumbers[0].value == "DMMK-9988-ABCD-7766",
                "serial key extracted from download page")
        let serialDesc = String(describing: multiPlan.serialNumbers[0])
        require(!serialDesc.contains("DMMK-9988-ABCD-7766") && serialDesc.contains("redacted"),
                "serial key redacted in CustomStringConvertible")

        let sdHTML = """
        <p>この製品はソフト電池 (SoftDenchi) 認証が必要です。</p>
        <dl><dt>認証キー</dt><dd>SOFT-1122-3344</dd></dl>
        <a href="https://dl-soft.dmm.co.jp/download/sd_game_setup.exe">Download Installer</a>
        """
        let sdPlan = DMMFormat.parseDownloadPage(
            html: sdHTML,
            pageURL: URL(string: "https://dlsoft.dmm.co.jp/detail/sd_01/")!,
            productID: "sd_01",
            floor: .dlsoft
        )
        require(sdPlan.protection == .softDenchi && sdPlan.files.count == 1 && sdPlan.serialNumbers.count == 1 && sdPlan.note != nil,
                "SoftDenchi title detected with installer, serial key, and clear DRM note")

        let gpPagePlan = DMMFormat.parseDownloadPage(
            html: "<a href=\"dmmgameplayer://install/gp_title_01\">Launch DMM GAME PLAYER</a>",
            pageURL: URL(string: "https://dlsoft.dmm.com/detail/gp_title_01/")!,
            productID: "gp_title_01",
            floor: .gameplayer
        )
        require(gpPagePlan.protection == .gamePlayer && gpPagePlan.files.isEmpty && gpPagePlan.note != nil,
                "DMM Game Player title detected with clear note")

        let browserPlan = DMMFormat.parseDownloadPage(
            html: "<html><body><button onclick=\"startDownload()\">Download</button></body></html>",
            pageURL: URL(string: "https://www.dmm.co.jp/mylibrary/detail/d_555001/")!,
            productID: "d_555001",
            floor: .doujin
        )
        require(browserPlan.protection == .browserConfirmation && browserPlan.interactiveURL != nil,
                "browser-gated download falls back to interactive WKWebView handoff")

        // 6. Download validation
        let htmlNotice = work.appendingPathComponent("region.html")
        try Data("<!DOCTYPE html><html><title>Not available in your region</title></html>".utf8).write(to: htmlNotice)
        var gotRegionErr = false
        do {
            try DMMFormat.validateDownloadedFile(at: htmlNotice, filename: "hobc_0123.zip",
                                                 responseURL: URL(string: "https://dl-soft.dmm.co.jp/download/hobc_0123.zip"),
                                                 contentType: "application/octet-stream")
        } catch DMMAPIError.regionRestricted { gotRegionErr = true }
        require(gotRegionErr, "HTML region notice masquerading as zip rejected as regionRestricted")

        let plainHtml = work.appendingPathComponent("error.html")
        try Data("<!DOCTYPE html><html><body>Error</body></html>".utf8).write(to: plainHtml)
        var gotHtmlErr = false
        do {
            try DMMFormat.validateDownloadedFile(at: plainHtml, filename: "hobc_0123.zip",
                                                 responseURL: URL(string: "https://dl-soft.dmm.co.jp/download/hobc_0123.zip"),
                                                 contentType: "application/octet-stream")
        } catch DMMAPIError.htmlDownloadResponse { gotHtmlErr = true }
        require(gotHtmlErr, "HTML error page masquerading as zip rejected as htmlDownloadResponse")

        try DMMFormat.validateDownloadedFile(at: work.appendingPathComponent("sjis.zip"), filename: "hobc_0123.zip",
                                             responseURL: URL(string: "https://dl-soft.dmm.co.jp/download/hobc_0123.zip"),
                                             contentType: "application/zip")
        require(true, "valid ZIP passes download validation")

        // 7. SFX / installer detection + Shift-JIS ZIP + split-part joining
        let rarSFX = Data("MZ".utf8) + Data(count: 1024) + Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])
        let szSFX = Data("MZ".utf8) + Data(count: 1024) + Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
        require(DMMSetup.kind(fileName: "hobc_0123.part1.exe", head: rarSFX) == .winrarSFX, "WinRAR SFX detected")
        require(DMMSetup.kind(fileName: "hobc_0123.exe", head: szSFX) == .sevenZipSFX, "7-Zip SFX detected")
        let rarScript = DMMSetup.script(kind: .winrarSFX,
                                        installer: "C:\\DMM\\hobc_0123\\.madeira-setup\\hobc_0123.part1.exe",
                                        target: "C:\\DMM\\hobc_0123",
                                        title: "Test")
        require(rarScript.contains("-y \"-dC:\\DMM\\hobc_0123\"") && rarScript.hasSuffix("echo ran>\"%~dp0ran\"\r\n"),
                "WinRAR SFX script extracts unattended into C:\\DMM\\<productID>")

        let sjisOut = work.appendingPathComponent("out-sjis", isDirectory: true)
        _ = try ItchArchive.unpack(work.appendingPathComponent("sjis.zip"), to: sjisOut, preferShiftJIS: true)
        require(FileManager.default.fileExists(atPath: sjisOut.appendingPathComponent("ゲーム/Game.exe").path),
                "Shift-JIS Japanese ZIP filenames extract cleanly without mojibake")

        let combined = work.appendingPathComponent("combined.zip")
        try DMMSetup.joinSplitParts([work.appendingPathComponent("split.zip.001"), work.appendingPathComponent("split.zip.002")], to: combined)
        let splitOut = work.appendingPathComponent("out-split", isDirectory: true)
        _ = try ItchArchive.unpack(combined, to: splitOut, preferShiftJIS: true)
        require(FileManager.default.fileExists(atPath: splitOut.appendingPathComponent("ゲーム/Game.exe").path),
                "multi-part .001/.002 archive joins and unpacks cleanly")

        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all FANZA / DMM Swift checks")
    }
}
'''


def make_fixtures(work):
    jp_bytes = 'ゲーム'.encode('cp932')
    name = jp_bytes + b'/Game.exe'
    payload = b'MZ game'
    comp = zlib.compressobj(wbits=-15)
    cdata = comp.compress(payload) + comp.flush()
    crc = zlib.crc32(payload) & 0xffffffff
    local = struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, 0, 8, 0, 0, crc, len(cdata), len(payload), len(name), 0) + name + cdata
    cd = struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 20, 20, 0, 8, 0, 0, crc, len(cdata), len(payload), len(name), 0, 0, 0, 0, 0, 0) + name
    eocd = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 1, 1, len(cd), len(local), 0)
    archive_bytes = local + cd + eocd
    (work / 'sjis.zip').write_bytes(archive_bytes)
    mid = len(archive_bytes) // 2
    (work / 'split.zip.001').write_bytes(archive_bytes[:mid])
    (work / 'split.zip.002').write_bytes(archive_bytes[mid:])


with tempfile.TemporaryDirectory(prefix='madeira-dmm-') as tmp:
    tmp = Path(tmp)
    work = tmp / 'work'; work.mkdir()
    make_fixtures(work)
    (tmp / 'stubs.swift').write_text(stubs)
    (tmp / 'api.swift').write_text(api_core)
    (tmp / 'setup.swift').write_text('import Foundation\n' + setup_code)
    (tmp / 'checks.swift').write_text(checks)
    (tmp / 'zlib').mkdir()
    (tmp / 'zlib/module.modulemap').write_text('module zlib [system] {\n  header "shim.h"\n  link "z"\n  export *\n}\n')
    (tmp / 'zlib/shim.h').write_text('#include <zlib.h>\n')
    exe = tmp / 'check'
    if not Path(SWIFTC).exists() and not shutil.which(SWIFTC):
        if '--require-swift' in sys.argv:
            require(False, 'Swift compiler available (--require-swift)')
        else:
            print('SKIP: Swift compiler unavailable')
    else:
        extra = [] if sys.platform == 'darwin' else ['-I', str(tmp / 'zlib')]
        cc = os.environ.get('CC') or shutil.which('cc') or shutil.which('clang') or shutil.which('gcc')
        reader = tmp / 'itch_7z.o'
        built_c = bool(cc) and subprocess.run([cc, '-c', '-O1', '-I', str(app / 'SwiftItch'),
                                               str(app / 'SwiftItch/itch_7z.c'), '-o', str(reader)]).returncode == 0
        require(built_c, 'itch_7z.c compiles on host')
        build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', *extra,
                                '-import-objc-header', str(app / 'SwiftItch/itch_7z.h'), '-o', str(exe),
                                str(tmp / 'stubs.swift'), str(tmp / 'api.swift'), str(app / 'SwiftItch/ItchArchive.swift'),
                                str(tmp / 'setup.swift'), str(tmp / 'checks.swift'), str(reader), '-llzma', '-lz'])
        require(build.returncode == 0, 'FANZA / DMM sources compile on the host')
        if build.returncode == 0:
            run = subprocess.run([str(exe), str(work)])
            require(run.returncode == 0, 'FANZA / DMM Swift checks pass')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: FANZA / DMM store')
