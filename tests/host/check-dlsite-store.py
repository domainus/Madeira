#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for the DLsite store. Never contacts DLsite.

Source checks: licence headers, Xcode project registration, device-only Keychain
storage, no cookies/serials/credentials in log lines, wiring across Library,
LibraryGridPage, SettingsPages, ContentView, SteamGames, GameSetupShare and the
settings catalog.

Swift checks: Play v4 authorize/count/sales/works decoding, scheme-relative image
URLs, PC game work_type filtering, v3 download redirect classification, split-part
HTML parsing, serial-page HTML parsing & redaction, cookie filtering & request
header matching, WinRAR/7z SFX detection, split .001/.002 archive joining, and
Shift-JIS ZIP filename unpacking.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


sources = [app / 'SwiftDLsite/DLsiteAPI.swift', app / 'DLsiteLibrary.swift', app / 'DLsiteGames.swift']
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
for path in sources:
    text = path.read_text()
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), f'{path.name}: licence header')
    require(re.search(r'/\* (SwiftDLsite/)?' + re.escape(path.name) + r' in Sources \*/,', project) is not None,
            f'{path.name}: in the Xcode project sources')
    for line in text.splitlines():
        if 'DLsiteLog.event' in line or 'LogStore' in line:
            compact = line.replace(' ', '')
            bad = [w for w in ('cookie', 'serial', 'token', 'password', 'request', 'url', 'customerID')
                   if '\\(' + w in compact]
            require(not bad, f'{path.name}: no sensitive session data in log line: {line.strip()[:80]}')

api = (app / 'SwiftDLsite/DLsiteAPI.swift').read_text()
require('kSecAttrAccessibleWhenUnlockedThisDeviceOnly' in api and 'kSecAttrSynchronizable as String: false' in api,
        'session cookies: device-only Keychain item, not synchronised')
require('WKWebView' in (app / 'DLsiteGames.swift').read_text() and '.nonPersistent()' in (app / 'DLsiteGames.swift').read_text(),
        'interactive web sign-in uses a private non-persistent WKWebView')
library = (app / 'Library.swift').read_text()
require('var dlsiteWorkID: String?' in library, 'library entries record their DLsite work ID')
require(library.count('$0.dlsiteWorkID == nil') >= 2, 'Other games excludes DLsite entries')
require('DLsiteGamesSection(search: search' in library and 'DLsiteSettingsSection(' in library,
        'Library and Settings wire DLsite')
require('case .dlsite: DLsiteEntrySection(entry: $entry)' in library, 'Game details wires DLsiteEntrySection')
require('func upsertDLsite(' in library and 'func removeDLsite(' in library, 'install/uninstall keep library in step')
require('DLsiteLibrary.shared.installed[work] == nil' in library, 'uninstalled DLsite work does not launch')
require('DLsiteLibrary.shared.sessionChanged(active: true)' in (app / 'ContentView.swift').read_text(),
        'downloads pause for a game session')
require('DLsiteLibrary.shared.refreshLibrary' in (app / 'SteamGames.swift').read_text(),
        'pull to refresh reloads DLsite library')
require('DLsiteGamesSection(' in (app / 'LibraryGridPage.swift').read_text()
        and 'DLsiteSheets(open: open)' in (app / 'LibraryGridPage.swift').read_text(),
        'LibraryGridPage wires DLsite section and sheets')
require('case .dlsite: DLsiteSettingsSection(' in (app / 'SettingsPages.swift').read_text(),
        'SettingsPages wires DLsite settings page')
require('"dlsiteWorkID"' in (app / 'GameSetupShare.swift').read_text(),
        'GameSetupShare strips dlsiteWorkID as a local key')
require('key: "env.MADEIRA_DLSITE"' in (app / 'ConfigCatalog.generated.swift').read_text(),
        'settings catalog lists env.MADEIRA_DLSITE')

# ------------------------------------------------------------------ compiled Swift
dlsite_lib = (app / 'DLsiteLibrary.swift').read_text()
setup_code = dlsite_lib[dlsite_lib.index('/// Self-extracting archives'):dlsite_lib.index('/// One authenticated DLsite file download')]
api_core = api.replace('import Security\n', '#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n')
api_core = api_core[:api_core.index('/// Keychain storage for DLsite')] + r'''
enum DLsiteSessionStore {
    static func load() -> DLsiteSession? { nil }
    @discardableResult static func save(_ session: DLsiteSession) -> Bool { true }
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

        // Authorize parsing
        require((try? DLsiteFormat.parseAuthorize(Data("[]".utf8))) == nil, "anonymous [] authorize is nil")
        require((try? DLsiteFormat.parseAuthorize(Data("{}".utf8))) == nil, "anonymous {} authorize is nil")
        require((try? DLsiteFormat.parseAuthorize(Data(#"{"customer_id":"987654"}"#.utf8))) == "987654", "string customer_id parsed")
        require((try? DLsiteFormat.parseAuthorize(Data(#"{"customer_id":12345}"#.utf8))) == "12345", "numeric customer_id parsed")
        var badAuth = false
        do { _ = try DLsiteFormat.parseAuthorize(Data(#"{"customer_id":0}"#.utf8)) } catch { badAuth = true }
        require(badAuth, "zero customer_id rejected")

        // Content count and batch limit detection
        let count = try DLsiteFormat.parseContentCount(Data(#"{"user":1223,"production":0,"page_limit":1000,"concurrency":6}"#.utf8))
        require(count.user == 1223 && count.pageLimit == 1000, "v4 content/count parses user count and page_limit")
        require(DLsiteFormat.detectBatchLimit(headers: ["X-Batch-Limit": "50"], body: Data()) == 50, "batch limit header detected")
        require(DLsiteFormat.detectBatchLimit(headers: [:], body: Data(#"{"error":{"maxBatchSize":25}}"#.utf8)) == 25, "batch limit JSON detected")

        // Sales parsing & dedup
        let sales = try DLsiteFormat.parseSales(Data("""
        [
          {"workno":"RJ01234567","sales_date":"2026-01-10T12:00:00Z"},
          {"workno":"rj01234567","sales_date":"2026-01-11T12:00:00Z"},
          {"workno":"VJ01001165","sales_date":"2025-12-01 09:30:00"},
          {"workno":"BJ999999","sales_date":""},
          {"workno":"INVALID"}
        ]
        """.utf8))
        require(sales.map(\.workID) == ["RJ01234567", "VJ01001165", "BJ999999"], "sales parses RJ/VJ/BJ, uppercases, deduplicates, drops invalid")

        // Play v4 works parsing + PC game filtering
        let worksJSON = """
        {
          "works": [
            {
              "workno": "RJ01234567",
              "name": {"ja_JP": "日本語タイトル", "en_US": "English RPG"},
              "maker": {"id": "RG00002", "name": {"ja_JP": "Translator"}},
              "original_maker": {"id": "RG00001", "name": {"en_US": "Original Circle", "ja_JP": "元サークル"}},
              "work_type": "RPG",
              "age": "r18",
              "images": {"main": "//img.dlsite.jp/modpub/images2/work/doujin/RJ01235000/RJ01234567_img_main.jpg", "thumb": "//img.dlsite.jp/thumb.jpg"},
              "release_date": "2024-01-02T03:04:05Z",
              "last_release_date": "2024-05-06T07:08:09Z",
              "pc_file_size": 1073741824,
              "downloadable": true
            },
            {
              "workno": "RJ00000002",
              "name": {"ja_JP": "ボイス作品"},
              "maker": {"id": "RG00003", "name": {"ja_JP": "Voice Circle"}},
              "work_type": "SOU",
              "age": "all",
              "images": {"main": "https://img.dlsite.jp/voice.jpg", "thumb": "https://img.dlsite.jp/voice_t.jpg"},
              "pc_file_size": 50000
            },
            {
              "workno": "VJ01001165",
              "name": {"ja_JP": "ビジュアルノベル"},
              "maker": {"id": "RG00004", "name": {"ja_JP": "Brand"}},
              "original_maker": null,
              "work_type": "ADV",
              "age": "all",
              "images": {"main": "https://img.dlsite.jp/adv.jpg", "thumb": "https://img.dlsite.jp/adv_t.jpg"},
              "release_date": "2023-03-04T00:00:00Z",
              "pc_file_size": 2048
            },
            {
              "workno": "RJ00000003",
              "name": {"en_US": "Not Downloadable"},
              "maker": {"id": "RG00005", "name": {"en_US": "Maker"}},
              "work_type": "ACN",
              "images": {"main": "https://img.dlsite.jp/no.jpg"},
              "downloadable": false
            }
          ]
        }
        """
        let works = try DLsiteFormat.parseWorks(Data(worksJSON.utf8), salesDates: ["RJ01234567": "2026-01-10T12:00:00Z"])
        require(works.map(\.id) == ["RJ01234567", "VJ01001165"], "works keeps PC games (RPG/ADV) and skips SOU audio & non-downloadable")
        require(works[0].title == "English RPG" && works[0].maker == "Original Circle", "prefers en_US title and original_maker")
        require(works[0].cover?.absoluteString == "https://img.dlsite.jp/modpub/images2/work/doujin/RJ01235000/RJ01234567_img_main.jpg", "normalizes scheme-relative image URLs to https")
        require(works[0].pcFileSize == 1073741824 && works[0].updatedAt == "2024-05-06T07:08:09Z" && works[0].purchasedAt == "2026-01-10T12:00:00Z", "size, version timestamp and sales date preserved")
        require(works[0].storeURL?.absoluteString == "https://www.dlsite.com/maniax/work/=/product_id/RJ01234567.html", "R18 store URL uses maniax section")
        require(works[1].title == "ビジュアルノベル" && works[1].storeURL?.absoluteString == "https://www.dlsite.com/home/work/=/product_id/VJ01001165.html", "all-ages fallback to Japanese title & home store URL")

        // Download redirect classification
        let directURL = URL(string: "https://www.dlsite.com/home/download/=/product_id/RJ01234567.html")!
        let splitURL = URL(string: "https://www.dlsite.com/home/download/split/=/product_id/RJ01234567.html")!
        let serialURL = URL(string: "https://www.dlsite.com/home/serial/=/product_id/VJ01001165.html")!
        let otherURL = URL(string: "https://example.org/login")!
        require(DLsiteFormat.classifyDownloadRedirect(directURL) == .direct(directURL), "direct redirect classified")
        require(DLsiteFormat.classifyDownloadRedirect(splitURL) == .split(splitURL), "split redirect classified")
        require(DLsiteFormat.classifyDownloadRedirect(serialURL) == .serial(serialURL), "serial redirect classified")
        require(DLsiteFormat.classifyDownloadRedirect(otherURL) == .unknown(otherURL), "unknown redirect classified")

        // Split page HTML parsing
        let splitHTML = """
        <a href="https://www.dlsite.com/home/download/=/number/3/product_id/RJ01234567.html">Part 3</a>
        <a href="/home/download/=/number/1/product_id/RJ01234567.html">Part 1</a>
        <a href="https://www.dlsite.com/home/download/=/number/2/product_id/RJ01234567.html">Part 2</a>
        <a href="/home/download/split/=/product_id/RJ01234567.html">Self</a>
        """
        let parts = DLsiteFormat.parseSplitDownloadParts(pageURL: splitURL, html: splitHTML)
        require(parts.map(\.partNumber) == [1, 2, 3], "split parts ordered 1, 2, 3 without self-link")

        // Serial page HTML parsing & redaction
        let serialHTML = """
        <h2>シリアル番号</h2>
        <table>
          <tr><th>シリアル番号</th><td><strong>ABCD-1234-EFGH</strong></td></tr>
        </table>
        <a href="https://www.dlsite.com/home/download/=/product_id/VJ01001165.html">Download</a>
        """
        let parsedSerial = DLsiteFormat.parseSerialDownloadPage(pageURL: serialURL, html: serialHTML)
        require(parsedSerial?.url.absoluteString == "https://www.dlsite.com/home/download/=/product_id/VJ01001165.html"
                && parsedSerial?.serials.count == 1 && parsedSerial?.serials[0].value == "ABCD-1234-EFGH",
                "serial page extracts direct download link and serial number")
        let desc = String(describing: parsedSerial!.serials[0])
        require(!desc.contains("ABCD-1234-EFGH") && desc.contains("redacted"), "serial number redacts value in description")

        // Cookie filtering and header matching
        let future = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-3600)
        let rawCookies = [
            DLsiteSessionCookie(name: "login_id", value: "abc", domain: ".dlsite.com", path: "/", expires: future, secure: false, httpOnly: true),
            DLsiteSessionCookie(name: "play_sid", value: "xyz", domain: "play.dlsite.com", path: "/api", expires: future, secure: true, httpOnly: true),
            DLsiteSessionCookie(name: "cf_clearance", value: "skip", domain: ".dlsite.com", path: "/", expires: future, secure: true, httpOnly: false),
            DLsiteSessionCookie(name: "__cf_bm", value: "skip2", domain: "www.dlsite.com", path: "/", expires: future, secure: true, httpOnly: false),
            DLsiteSessionCookie(name: "expired", value: "old", domain: ".dlsite.com", path: "/", expires: past, secure: true, httpOnly: false),
            DLsiteSessionCookie(name: "foreign", value: "no", domain: "evil.example", path: "/", expires: future, secure: true, httpOnly: false),
        ]
        let filtered = DLsiteFormat.filterCookies(rawCookies)
        require(filtered.map(\.name) == ["login_id", "play_sid"] && filtered.allSatisfy(\.secure),
                "filters out Cloudflare, expired, and foreign cookies; enforces secure")
        let playHeader = DLsiteFormat.cookieHeader(for: URL(string: "https://play.dlsite.com/api/v4/content/count")!, cookies: filtered)
        let wwwHeader = DLsiteFormat.cookieHeader(for: URL(string: "https://www.dlsite.com/home/download")!, cookies: filtered)
        let httpHeader = DLsiteFormat.cookieHeader(for: URL(string: "http://play.dlsite.com/api/v4/content/count")!, cookies: filtered)
        let foreignHeader = DLsiteFormat.cookieHeader(for: URL(string: "https://cdn.other.example/file.zip")!, cookies: filtered)
        require(playHeader == "login_id=abc; play_sid=xyz", "play API gets parent + host-scoped cookies")
        require(wwwHeader == "login_id=abc", "www gets parent cookie only (not play host cookie)")
        require(httpHeader == nil && foreignHeader == nil, "never sends cookies over http or to foreign hosts")

        // Return URL detection
        require(DLsiteFormat.isSignInReturnURL(URL(string: "https://www.dlsite.com/home/")!)
                && DLsiteFormat.isSignInReturnURL(URL(string: "https://play.dlsite.com/")!)
                && !DLsiteFormat.isSignInReturnURL(DLsiteAPI.signInURL)
                && !DLsiteFormat.isSignInReturnURL(URL(string: "https://login.dlsite.com/login/two-factor")!),
                "return URL detection recognizes post-login DLsite pages only")

        // Filename parsing
        require(DLsiteFormat.suggestedFilename(contentDisposition: "attachment; filename*=UTF-8''RJ01234567.part1.exe", responseURL: nil, fallbackWorkID: "RJ01234567") == "RJ01234567.part1.exe",
                "RFC 5987 filename* parsed")
        require(DLsiteFormat.suggestedFilename(contentDisposition: "attachment; filename=\"RJ01234567.zip\"", responseURL: nil, fallbackWorkID: "RJ01234567") == "RJ01234567.zip",
                "Content-Disposition filename parsed")

        // SFX & installer detection + script generation
        let rarSFX = Data("MZ".utf8) + Data(count: 1024) + Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])
        let szSFX = Data("MZ".utf8) + Data(count: 1024) + Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
        require(DLsiteSetup.kind(fileName: "RJ01234567.part1.exe", head: rarSFX) == .winrarSFX, "WinRAR SFX detected")
        require(DLsiteSetup.kind(fileName: "RJ01234567.exe", head: szSFX) == .sevenZipSFX, "7-Zip SFX detected")
        let rarScript = DLsiteSetup.script(kind: .winrarSFX, installer: "C:\\DLsite\\RJ01234567\\.madeira-setup\\RJ01234567.part1.exe",
                                           target: "C:\\DLsite\\RJ01234567", title: "Test")
        require(rarScript.contains("-y \"-dC:\\DLsite\\RJ01234567\"") && rarScript.hasSuffix("echo ran>\"%~dp0ran\"\r\n"),
                "WinRAR SFX script extracts unattended to target folder")

        // Shift-JIS Japanese ZIP filename extraction + split .001/.002 joining
        let sjisOut = work.appendingPathComponent("out-sjis", isDirectory: true)
        _ = try ItchArchive.unpack(work.appendingPathComponent("sjis.zip"), to: sjisOut, preferShiftJIS: true)
        require(FileManager.default.fileExists(atPath: sjisOut.appendingPathComponent("ゲーム/Game.exe").path),
                "Shift-JIS Japanese ZIP filenames extract cleanly without mojibake")

        let combined = work.appendingPathComponent("combined.zip")
        try DLsiteSetup.joinSplitParts([work.appendingPathComponent("split.zip.001"), work.appendingPathComponent("split.zip.002")], to: combined)
        let splitOut = work.appendingPathComponent("out-split", isDirectory: true)
        _ = try ItchArchive.unpack(combined, to: splitOut, preferShiftJIS: true)
        require(FileManager.default.fileExists(atPath: splitOut.appendingPathComponent("ゲーム/Game.exe").path),
                "multi-part .001/.002 archive joins and unpacks cleanly")

        // Regional access notice and HTTP 200 HTML rejection
        let noticeFile = work.appendingPathComponent("notice.html")
        try Data("<!DOCTYPE html><html><title>Notice | DLsite</title></html>".utf8).write(to: noticeFile)
        var gotRegion = false
        do {
            try DLsiteFormat.validateDownloadedFile(
                at: noticeFile,
                filename: "restricted-access-notice",
                responseURL: URL(string: "https://www.dlsite.com/home/restricted-access-notice"),
                contentType: "text/html"
            )
        } catch DLsiteAPIError.regionRestricted { gotRegion = true }
        require(gotRegion, "restricted-access-notice rejected as regionRestricted")
        var gotHtml = false
        do {
            try DLsiteFormat.validateDownloadedFile(
                at: noticeFile,
                filename: "RJ123456.zip",
                responseURL: URL(string: "https://www.dlsite.com/home/download"),
                contentType: "application/octet-stream"
            )
        } catch DLsiteAPIError.htmlDownloadResponse { gotHtml = true }
        require(gotHtml, "HTML body masquerading as zip rejected as htmlDownloadResponse")
        try DLsiteFormat.validateDownloadedFile(
            at: work.appendingPathComponent("sjis.zip"),
            filename: "RJ123456.zip",
            responseURL: URL(string: "https://dl.dlsite.com/RJ123456.zip"),
            contentType: "application/zip"
        )
        require(true, "real zip passes download validation")

        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all DLsite Swift checks")
    }
}
'''


def make_fixtures(work):
    # Create a real ZIP with CP932 (Shift-JIS) encoded Japanese folder name and UTF-8 flag cleared.
    sjis_zip = work / 'sjis.zip'
    with zipfile.ZipFile(sjis_zip, 'w') as z:
        z.writestr('PLACEHOLDER/Game.exe', b'MZ game', compress_type=zipfile.ZIP_DEFLATED)
    raw = bytearray(sjis_zip.read_bytes())
    jp_bytes = 'ゲーム'.encode('cp932')
    placeholder = b'PLACEHOLDER'
    # Build a clean Shift-JIS zip from scratch with exact lengths.
    import struct, zlib
    name = jp_bytes + b'/Game.exe'
    payload = b'MZ game'
    comp = zlib.compressobj(wbits=-15)
    cdata = comp.compress(payload) + comp.flush()
    crc = zlib.crc32(payload) & 0xffffffff
    local = struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, 0, 8, 0, 0, crc, len(cdata), len(payload), len(name), 0) + name + cdata
    cd = struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 20, 20, 0, 8, 0, 0, crc, len(cdata), len(payload), len(name), 0, 0, 0, 0, 0, 0) + name
    eocd = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 1, 1, len(cd), len(local), 0)
    archive_bytes = local + cd + eocd
    sjis_zip.write_bytes(archive_bytes)
    mid = len(archive_bytes) // 2
    (work / 'split.zip.001').write_bytes(archive_bytes[:mid])
    (work / 'split.zip.002').write_bytes(archive_bytes[mid:])


with tempfile.TemporaryDirectory(prefix='madeira-dlsite-') as tmp:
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
        require(build.returncode == 0, 'DLsite sources compile on the host')
        if build.returncode == 0:
            run = subprocess.run([str(exe), str(work)])
            require(run.returncode == 0, 'DLsite Swift checks pass')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: DLsite store')
