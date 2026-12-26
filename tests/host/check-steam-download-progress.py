#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Steam download progress (SteamOwnedLibrary.swift, SteamGames.swift, LibraryGridPage.swift and LibraryGridHost.swift), on the host.

Runs the production download queue (install, pause, resume, cancel, sessions, background) with a scripted downloader and the
production cards, list rows and status rows in a SwiftUI window that is never shown:

- a progress tick does not publish the account's library, which the whole library page observes; a state change does;
- after every step what is on screen is what a new view would show (compared as images), so each reader followed it;
- the zoomable grid's card follows both;
- the page's list is sorted once per change of the games, and a search finds the same games in the same order.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
if sys.platform != 'darwin':
    print('check-steam-download-progress: SKIP (needs SwiftUI)')
    sys.exit(0)
library, games, newlook, dock, depot = ((app / name).read_text() for name in (
    'SteamOwnedLibrary.swift', 'SteamGames.swift', 'NewLook.swift', 'MadeiraDock.swift',
    'SwiftSteam/Content/DepotDownloader.swift'))


def between(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


def block(text, header):
    start = text.index(header)
    end = text.index('{', start) + 1
    depth = 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end] + '\n'


if 'SteamProgressReader(meter: download.meter)' not in newlook:
    sys.exit('FAIL: NewLook SteamProgress observes download.meter')

queue = between(library, '    struct Download: Equatable {', '    private let session = SteamSession()')
queue += ''.join(block(library, f'    {head}') for head in (
    'func sessionChanged(active running: Bool)', 'func pauseForBackground()', 'func resumeAfterBackground()',
    'func updateAvailable(appID: Int', 'func install(_ appID: Int', 'func pause(_ appID: Int)', 'func cancelInstall(_ appID: Int',
    'private func pump()', 'private func run(_ appID: Int) async'))
rules = between(games, 'enum SteamGamesRules {', '/// "Start with').replace(
    'static func items(installed: [DockGame], owned: [SteamOwnedGame], search: String) -> [Item] {',
    'nonisolated(unsafe) static var sorts = 0\n    static func items(installed: [DockGame], owned: [SteamOwnedGame], search: String) -> [Item] {\n        sorts += 1', 1)

production = '\n'.join([
    block(depot, 'struct SteamDownloadProgress: Equatable'), block(dock, 'struct DockGame: Identifiable'), rules,
    between(library, '// MARK: - Model', '@MainActor\nfinal class SteamOwnedLibrary'),
    '@MainActor final class SteamOwnedLibrary: ObservableObject {\n    static let shared = SteamOwnedLibrary()\n' + queue + '''
    static let enabled = true, dlcEnabled = true, installLibrary = "Steam/steamapps"
    static let drive = FileManager.default.temporaryDirectory
    nonisolated static let dlcOwnDepots = true
    static var restartHintShown = false
    @Published var signedIn = true
    @Published var owned: [SteamOwnedGame] = []
    var listed: [SteamOwnedGame] { owned }
    @Published var error: String?
    var playtime: [Int: Playtime] = [:]
    enum CloudQuit { case working, done }
    var targets: [Int: String] = [:], deleting = Set<Int>(), retargeting = Set<Int>(), cloudBusy = Set<Int>(), cloud: [Int: Cloud] = [:], cloudTakeover = false, cloudQuit: CloudQuit?
    let gate = Gate(), fetcher = Fetcher(), downloader = DepotDownloader()
    func setTarget(_ id: Int, _ library: String?) { targets[id] = library }
    func library(for id: Int) -> String { targets[id] ?? Self.installLibrary }
    func steamApps(for id: Int) -> URL { Self.drive.appendingPathComponent(library(for: id), isDirectory: true) }
    func game(_ id: Int) -> SteamOwnedGame? { owned.first { $0.id == id } }
    func useOwner(of appID: Int) -> String? { nil }
    func refusedForRecord(_ appID: Int) -> Bool { false }
    func hadFiles(_ appID: Int) -> Bool { false }
    func setHadFiles(_ appID: Int, _ on: Bool) {}
    func startTimer() {}
    func refreshPlaytime() async {}
    func handleSessionError(_ error: Error, context: String, report: Bool = true) {}
    static func recordLibraries() -> [URL] { [] }
    static func reason(_ error: Error) -> String { "test" }
}
''',
    between(games, 'private func formatBytes(', '// MARK: - Game language'),
    block(games, '@MainActor enum LibraryGridSteamItems {'),
])

stubs = r'''
import SwiftUI
import AppKit
import Combine

struct SteamOwnedGame: Equatable {
    var id: Int, name: String, buildID = 1
    var dlc: [DLC]? = nil, launches: [Int]? = nil, libraryCapsule: String? = nil, headerImage: String? = nil, parentID: Int? = nil
    struct DLC: Equatable { var id: Int }
    var folderName: String { name }
    func buildID(branch: String?) -> Int? { buildID }
}
struct Playtime { var played: String?; var summary: String? }
struct Cloud { enum Phase { case idle, checking }; var phase = Phase.idle }
struct AppInfo { var appID: UInt32 = 0, name = "Game", installDir = "Game", dlcOff = Set<UInt32>(), knownDLC: [UInt32] = [], depots: [Depot] = [], hasDepotsInDLC = false; struct Depot { var depotID: UInt32, dlcAppID: UInt32? }; mutating func addDepotsInDLC(_ other: AppInfo) -> Int { 0 } }
final class Gate { var open = true, heldForDock = false; func close() {}; func reopen(sessionRunning: Bool) -> Bool { true } }
enum MadeiraConfig { static func flag(_ key: String, fallback: Bool = true) -> Bool { false } }
enum ManifestKeep { static func isBroken(_ id: Int) -> Bool { false } }
func L(_ key: String) -> String { key }
@MainActor final class Fetcher {
    func fetchInstallInfo(appID: UInt32) async throws -> AppInfo? { AppInfo() }
    func applyBranch(_ info: inout AppInfo, branch: String, code: String?) async throws {}
    func ownedDepotIDs() async throws -> Set<UInt32> { [] }
    func addDepotsInDLC(to info: inout AppInfo, owned: [UInt32: AppInfo]) async throws {}
    func fetchAppInfos(appIDs: [UInt32]) async throws -> [AppInfo] { [] }
}
/// The scripted download: the test reports its progress and ends it.
@MainActor final class DepotDownloader {
    var report: ((SteamDownloadProgress) -> Void)?
    var end: CheckedContinuation<URL, Error>?
    func forgetAuthorization() {}
    func install(_ info: AppInfo, steamApps: URL, ownedDepots: () async -> Set<UInt32>?, report: @escaping (SteamDownloadProgress) -> Void) async throws -> URL {
        self.report = report
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { end = $0 }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }
    func finish(_ result: Result<URL, Error>) { let e = end; end = nil; report = nil; e?.resume(with: result) }
}
enum SteamError: Error { case appInfoNotFound(UInt32), logonDenied(Int), contentHTTP(Int), contentRefused(Int) }
struct SteamDriveMissing: Error { let name: String }
enum SteamSignIn { static func message(_ error: Error) -> String { "Steam did not answer." }; static func flag(_ key: String, default fallback: Bool = true) -> Bool { fallback } }
enum SteamLog { static func event(_ text: String) {} }
enum SteamDLC { static func offApps(_ id: Int) -> Set<UInt32> { [] } }
enum SteamBranch { static func chosen(_ id: Int) -> String { "public" }; static func code(_ id: Int) -> String? { nil }; static func defaultBranch(_ id: Int) -> String? { nil } }
enum SteamInstallFiles { static let downloadSafe = false; static func safeFolderName(_ s: String) -> String { s }; static func delete(appID: Int, folderName: String, steamApps: URL, keepShared: Bool = false, libraries: [URL] = []) throws {} }
enum SteamInstallPaths { static func isManaged(library: String) -> Bool { true } }
enum ExternalInstallTarget { static func select(existing: String?, installed: String?, requested: String?, fallback: String) -> String { existing ?? fallback } }
@MainActor final class ExternalDrives {
    static let shared = ExternalDrives(), steamInstallMissing: String? = nil, lateDrives = false, thisDevice = "This iPad"
    func refreshSteam() {}
    static func driveName(library: String) -> String? { nil }
    static func isConnected(_ name: String) -> Bool { true }
    static func nativeURL(_ path: String, write: Bool) throws -> URL { FileManager.default.temporaryDirectory }
    static func openNow(_ path: String, why: String) async -> Bool { true }
}
@MainActor final class GameMover { static let shared = GameMover(); var moving: Int? }
@MainActor final class SteamWorkshopModel { static let shared = SteamWorkshopModel(); func stopForSession() {} }
@MainActor final class SteamDownloadBackground {
    static let shared = SteamDownloadBackground()
    enum Outcome { case completed, failed(String), paused }
    var last = SteamDownloadProgress(), outcomes: [String] = []
    func downloadStarted(appID: Int, name: String) {}
    func progress(_ progress: SteamDownloadProgress) { last = progress }
    func downloadEnded(appID: Int, name: String, outcome: Outcome, queueEmpty: Bool) { outcomes.append("\(outcome)") }
}
struct LibraryEntry { var id: Int, steamAppID: Int?, steamProgram: String? = nil }
@MainActor final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()
    static var sessionsThisRun = 0
    @Published var entries: [LibraryEntry] = []
    var restartEntry: LibraryEntry?, restartNotice: String?
    func upsertSteam(_ game: DockGame, title: String) {
        SteamGamesModel.shared.games.append(game); entries.append(LibraryEntry(id: game.id, steamAppID: game.id))
    }
    func refreshSteamMetadata(_ game: DockGame, title: String) async {}
}
@MainActor final class SteamGamesModel: ObservableObject {
    static let shared = SteamGamesModel()
    @Published var games: [DockGame] = []
    var builds: [Int: Int] = [:], branches: [Int: String] = [:]
    func refresh() {}
}
enum MadeiraDock { static let enabled = true }
struct AmbientGlowItem { enum Art { case steam(Int) }; init(id: String, seed: Int, art: Art, dimmed: Bool, pressed: Bool, bounds: Int) {} }
struct LibraryCardArtworkPress: ViewModifier { func body(content: Content) -> some View { content } }
struct LibraryBadges: View { let entry: LibraryEntry, note: String?; var body: some View { Text("Installed \(note ?? "")") } }
struct SteamGameArtwork: View { let appID: Int; var notDownloaded = false; var body: some View { Color.gray } }
/// SwiftUI's own animates to its value: this one is drawn at once, so two images can be compared.
struct ProgressView: View { var value = 0.0; var body: some View { Color.green.frame(width: 4 + 90 * value, height: 6) } }
extension NSColor { static var secondarySystemGroupedBackground: NSColor { .darkGray } }
extension Color { init(uiColor: NSColor) { self.init(nsColor: uiColor) } }

/// What LibraryGridHostController.downloadProgressed uses of the zoomable grid.
enum LibraryGridCard: Hashable { case steam(Int) }
enum LibraryGridItem: Hashable { case card(LibraryGridCard) }
struct GridLabel { var status: String? }
struct GridContent: Equatable { var status: String?; var fraction: Double }
@MainActor final class LibraryGridCardCell {
    var content: GridContent?
    func configure(card: LibraryGridCard, content: GridContent, work: Int?) { self.content = content }
}
@MainActor class GridStubs {
    struct Page {
        @MainActor func content(for card: LibraryGridCard, label: GridLabel?, focused: Int?) -> GridContent {
            guard case .steam(let id) = card else { fatalError() }
            return GridContent(status: label?.status, fraction: SteamOwnedLibrary.shared.downloads[id]?.progress.fraction ?? -1)
        }
        func work(for card: LibraryGridCard) -> Int? { nil }
    }
    struct Props { var focused: Int? }
    struct Start { var bridge: Int? }
    @MainActor final class Cells { var cell = LibraryGridCardCell(); func cellForItem(at path: IndexPath) -> AnyObject? { path.item == 5 ? cell : nil } }
    var labels: [LibraryGridCard: GridLabel] = [.steam(1): GridLabel(status: "Waiting"), .steam(3): GridLabel(status: nil)]
    var indexOf: [LibraryGridItem: Int] = [.card(.steam(1)): 5, .card(.steam(3)): 6]
    var page = Page(), props: Props? = Props(), zoomStart = Start(), collectionView = Cells()
    var zoom: Int?, appliedOther = 7, pending = false, changes = 0
    func modelDidChange() { changes += 1 }
    func schedulePrefetch() {}
}
extension IndexPath { init(item: Int, section: Int) { self.init(indexes: [section, item]) }; var item: Int { self[1] } }
'''

checks = r'''
struct Readers: View {
    @ObservedObject var steam = SteamOwnedLibrary.shared
    @ObservedObject var games = SteamGamesModel.shared
    let counts: Bool
    nonisolated(unsafe) static var bodies = 0
    var body: some View {
        let _ = (Readers.bodies += counts ? 1 : 0)
        VStack(alignment: .leading) {
            ForEach([1, 2], id: \.self) { id in
                let item = SteamGamesRules.Item(id: id, name: "Game \(id)", installed: games.games.first { $0.id == id }, owned: steam.game(id))
                HStack {
                    SteamGameCell(item: item).frame(width: 130)
                    SteamGameCell(item: item, list: true).frame(width: 420)
                    SteamGameCell(item: item, list: true, dense: true).frame(width: 420)
                    // The game's page, its Steam page and the download sheet.
                    if let download = steam.downloads[id] { SteamDownloadStatus(download: download).frame(width: 300) }
                }
            }
        }.frame(width: 1320, height: 520, alignment: .topLeading).environment(\.colorScheme, .light)
    }
}

@main struct Checks {
    @MainActor static var failures = 0
    @MainActor static func require(_ ok: Bool, _ label: String) {
        print((ok ? "PASS: " : "FAIL: ") + label)
        if !ok { failures += 1 }
    }
    @MainActor static func window(counts: Bool) -> NSWindow {
        let view = NSHostingView(rootView: Readers(counts: counts))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 520), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        return window
    }
    @MainActor static func settle(_ window: NSWindow) async {
        for _ in 0..<4 { try? await Task.sleep(nanoseconds: 2_000_000); window.contentView!.layoutSubtreeIfNeeded() }
    }
    @MainActor static func image(_ window: NSWindow) -> Data {
        let view = window.contentView!, rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return Data(bytes: rep.bitmapData!, count: rep.bytesPerRow * rep.pixelsHigh)
    }

    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let steam = SteamOwnedLibrary.shared, d = steam.downloader, background = SteamDownloadBackground.shared
        steam.owned = [SteamOwnedGame(id: 1, name: "Game 1"), SteamOwnedGame(id: 2, name: "Game 2")]
        var published = 0
        let counter = steam.objectWillChange.sink { published += 1 }
        let live = window(counts: true)
        await settle(live)
        var shown = image(live)
        /// One step: how often the library published, that the views on screen changed, and that they show what new ones do.
        func step(_ label: String, publishes: Bool, _ action: () -> Void) async {
            published = 0; Readers.bodies = 0
            action()
            await settle(live)
            let now = image(live), new = window(counts: false)
            await settle(new)
            require(publishes ? published > 0 : published == 0 && Readers.bodies == 0,
                    "\(label): the library \(publishes ? "publishes" : "does not publish, the page is not drawn again") (\(published))")
            require(now != shown, "\(label): the views on screen changed")
            require(now == image(new), "\(label): they show what new views show")
            shown = now
        }
        func progress(_ percent: UInt64, _ phase: SteamDownloadProgress.Phase = .downloading) -> SteamDownloadProgress {
            var p = SteamDownloadProgress(); p.phase = phase; p.totalBytes = 1_000_000_000; p.doneBytes = percent * 10_000_000
            p.checkTotal = 1000; p.checkDone = percent * 10; p.bytesPerSecond = 1_000_000; return p
        }
        func state(_ id: Int) -> SteamOwnedLibrary.Download.State? { steam.downloads[id]?.state }
        func ended(_ result: Result<URL, Error>) { d.finish(result) }

        await step("start", publishes: true) { steam.install(1) }
        require(state(1) == .active, "the first download runs")
        await step("queue", publishes: true) { steam.install(2) }
        require(state(2) == .queued, "the second one waits")
        await step("checking", publishes: false) { d.report!(progress(20, .checking)) }
        await step("progress", publishes: false) { d.report!(progress(37)) }
        await step("more progress", publishes: false) { d.report!(progress(63)) }
        await step("the PC on this network", publishes: false) { var p = progress(63); p.pcName = "PC"; p.pcBytes = 5_000_000; d.report!(p) }
        await step("finishing", publishes: false) { d.report!(progress(100, .finishing)) }
        require(background.last == progress(100, .finishing), "iOS's download activity gets every progress")
        await step("pause", publishes: true) { d.report!(progress(63)); steam.pause(1) }
        require(state(1) == .paused && steam.downloads[1]?.progress.fraction == 0.63 && state(2) == .active, "paused at 63%, the next one runs")
        await step("the next one's progress", publishes: false) { d.report!(progress(12)) }
        require(steam.downloads[1]?.progress.fraction == 0.63 && steam.downloads[2]?.progress.fraction == 0.12, "each download has its own progress")
        await step("resume", publishes: true) { steam.install(1) }
        require(state(1) == .queued, "resumed: it waits for the running one")
        await step("failure", publishes: true) { d.report!(progress(15)); ended(.failure(SteamError.contentHTTP(500))) }
        require(steam.downloads[2]?.progress.fraction == 0.15, "the last progress before the failure is kept")
        require(state(2) == .failed("Steam did not answer.") && state(1) == .active, "failed with its reason, the resumed one runs")
        await step("progress after a resume", publishes: false) { d.report!(progress(70)) }
        await step("a game session", publishes: true) { steam.sessionChanged(active: true) }
        require(state(1) == .paused, "a game session pauses it")
        await step("the session's end", publishes: true) { steam.sessionChanged(active: false) }
        require(state(1) == .active, "and continues it")
        await step("progress after the session", publishes: false) { d.report!(progress(80)) }
        await step("the background's end", publishes: true) { steam.pauseForBackground() }
        await step("back in Madeira", publishes: true) { steam.resumeAfterBackground() }
        await step("progress after the background", publishes: false) { d.report!(progress(90)) }
        await step("finish", publishes: true) { d.report!(progress(100, .finishing)); ended(.success(URL(fileURLWithPath: "/Game"))) }
        require(background.last == progress(100, .finishing), "iOS's download activity gets the last progress")
        require(state(1) == nil && SteamGamesModel.shared.games.map(\.id) == [1], "finished: installed, no download left")
        await step("an update", publishes: true) { steam.install(1) }
        await step("an update's progress", publishes: false) { d.report!(progress(5)) }
        await step("cancel", publishes: true) { steam.cancelInstall(1, installed: true) }
        require(steam.downloads[1] == nil, "cancelled: no download left")
        await step("cancel a failed one", publishes: true) { steam.cancelInstall(2, installed: false) }
        await step("start again", publishes: true) { steam.install(2) }
        require(steam.downloads[2]?.progress == SteamDownloadProgress(), "a new download starts from nothing")
        await step("progress of the new download", publishes: false) { d.report!(progress(44)) }
        require(background.outcomes == ["paused", "failed(\"Steam did not answer.\")", "paused", "paused", "completed", "paused"],
                "iOS's download activity gets every outcome: \(background.outcomes)")

        // progressMoved delivers each tick without publishing SteamOwnedLibrary.
        var moved: [Int] = []
        steam.cancelInstall(2, installed: false); await settle(live)
        steam.install(1); await settle(live)
        let updates = steam.progressMoved.sink { moved.append($0) }
        d.report!(progress(37))
        d.report!(progress(50))
        require(moved == [1, 1], "progressMoved emits the downloading appID on each tick: \(moved)")

        // The list.
        let names = ["Dark Souls", "dark star", "Éclair", "eclair", "Game 10", "Game 9", "Game 9", "ＦＦ", "İstanbul", "ß", "SS", "", " a", "the  dark", "日本", "™ Dark"]
        for count in [0, 1, 16, 300] {
            steam.owned = (0..<count).map { SteamOwnedGame(id: 100 + ($0 * 7919) % 1009, name: names[$0 % names.count] + ($0 > 40 ? " \($0 / 5)" : "")) }
            SteamGamesModel.shared.games = steam.owned.enumerated().filter { $0.offset % 5 == 0 }.map {
                DockGame(id: $0.element.id, name: $0.element.name, installDir: "a", library: "b", installed: true, customExecutables: false) }
                + [DockGame(id: 5, name: "dark only installed", installDir: "a", library: "b", installed: true, customExecutables: false)]
            let installed = SteamGamesModel.shared.games
            SteamGamesRules.sorts = 0
            _ = LibraryGridSteamItems.shown; _ = LibraryGridSteamItems.hasInstalled
            let searches = ["", "dark", "  ", "d", "DARK", " dark ", "e", "ss", "9", "none", "", "dark"]
            let got = searches.map { LibraryGridSteamItems.items(installed: installed, owned: steam.owned, search: $0) }
            require(SteamGamesRules.sorts == 1, "\(count) games: one sort for the page and every search (\(SteamGamesRules.sorts))")
            require(got == searches.map { SteamGamesRules.items(installed: installed, owned: steam.owned, search: $0) }, "\(count) games: the rules' games and order")
        }
        _ = (counter, updates)
        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
for name, text in (('SteamGames.swift', games),):
    for use in ('LibraryGridSteamItems.items(installed: model.games, owned: owned, search: ',):
        if use not in text:
            sys.exit(f'FAIL: {name}: the section reads the list sorted once ({use})')
if not all(f'static var {name}: Bool {{ LibraryGridSteamItems.{name} }}' in games for name in ('shown', 'hasInstalled')):
    sys.exit("FAIL: SteamGames.swift: the page's questions about the list use the list sorted once")

with tempfile.TemporaryDirectory(prefix='madeira-steam-progress-') as tmp:
    parts = []
    for name, text in (('stubs', stubs), ('production', 'import SwiftUI\nimport Combine\n' + production), ('checks', 'import SwiftUI\nimport AppKit\nimport Combine\n' + checks)):
        parts.append(Path(tmp) / f'{name}.swift')
        parts[-1].write_text(text)
    exe = Path(tmp) / 'checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-j', '2', '-o', str(exe), *map(str, parts)], capture_output=True, text=True)
    if build.returncode:
        print(build.stdout, build.stderr)
        sys.exit('FAIL: the production code compiles on its own')
    code = subprocess.run([str(exe)]).returncode
print('check-steam-download-progress: ' + ('PASS' if code == 0 else 'FAILED'))
sys.exit(code)
