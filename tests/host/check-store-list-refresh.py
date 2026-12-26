#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""How the GOG and Epic library lists refresh (docs/GOG.md, docs/EPIC.md).

Never contacts a store. Compiles the production GOGAPI.swift and EpicAPI.swift
(hosts replaced, tokens in memory) with the account, cache and refresh code of
GOGLibrary.swift and EpicLibrary.swift, and runs it against a local server.

GOG: the list shows before any cover lookup is answered, shows again only a few
times, and ends and is saved as the server's data says; a lookup that got no
answer, or an app stopped before the end, is tried again next time.
Epic: an asset the catalog calls no game is not looked up again until its
build, its catalog item, Madeira's build or the account changes or a week has
passed; a failed lookup is never remembered.
Both: nothing of an account that signed out during a refresh is shown or saved,
and two refreshes at once are one.
"""
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
WEEK = 7 * 24 * 3600


class Store(ThreadingHTTPServer):
    """GOG and Epic for accounts "A" and "B" (an account's token is its name)."""
    daemon_threads = True
    request_queue_size = 128

    def __init__(self):
        super().__init__(('127.0.0.1', 0), Handler)
        self.rtt, self.rate, self.games, self.wire = 0, 0, 0, threading.Lock()
        self.fail = lambda path: None    # an HTTP status, 'drop', or None
        self.hold = None                 # an Event cover and catalog lookups wait for
        self.asset = lambda i: {}        # changes to Epic asset i
        self.dlc = lambda i: i % 2 == 1
        self.counts = Counter()
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def handle_error(self, request, address):
        pass

    def answer(self, path, account):
        url = urlparse(path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == '/token':
            return 'token', dict(access_token=query['code'], refresh_token='r', user_id=query['code'], expires_in=3600)
        if url.path == '/userData.json':
            return 'user', dict(username=account)
        if url.path == '/account/getFilteredProducts':
            first = (int(query['page']) - 1) * 100
            return 'page', dict(totalPages=(self.games + 99) // 100, products=[
                dict(id=i, title=f'{account} Game {i * 7919 % 10007}', isGame=True, worksOn=dict(Windows=i % 50 != 49),
                     image=f'//img.invalid/{i}') for i in range(first, min(first + 100, self.games))])
        if '/external_releases/' in url.path:
            i = int(url.path.rsplit('/', 1)[1])
            tall = dict(vertical_cover=dict(url_format=f'https://img.invalid/{i}_tall{{formatter}}.{{ext}}'))
            return 'cover', dict(game=tall if i % 10 else {})
        if url.path.endswith('/assets/Windows'):
            return 'assets', [dict(dict(appName=f'{account}{i}', labelName='Live', buildVersion='1', catalogItemId=f'c{i}',
                                        namespace=f'n{i}'), **self.asset(i)) for i in range(self.games)]
        if url.path.endswith('/bulk/items'):
            i = int(re.sub(r'\D', '', query['id']))
            item = dict(title=f'{account} Game {i * 7919 % 10007}', categories=[dict(path='addons' if self.dlc(i) else 'games')],
                        keyImages=[dict(type='DieselGameBoxTall', url=f'https://img.invalid/{i}')], customAttributes={})
            return 'catalog', {query['id']: item}
        raise ValueError(path)


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    disable_nagle_algorithm = True

    def log_message(self, *a):
        pass

    def do_POST(self):
        form = parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode())
        self.send(200, dict(access_token=form['code'][0], refresh_token='r', account_id=form['code'][0], displayName='x',
                            expires_in=9999, refresh_expires=9999))

    def do_GET(self):
        store = self.server
        kind, body = store.answer(self.path, (self.headers.get('Authorization') or ' ').split(' ')[1])
        store.counts[kind] += 1
        if store.hold and kind in ('cover', 'catalog'):
            store.hold.wait(30)
        time.sleep(store.rtt)
        failure = store.fail(self.path)
        if failure == 'drop':
            self.close_connection = True
            return self.connection.close()
        self.send(failure or 200, dict(error='x') if failure else body)

    def send(self, status, body):
        data = json.dumps(body).encode()
        if self.server.rate:
            with self.server.wire:
                time.sleep(len(data) / self.server.rate)
        self.send_response(status)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def block(text, head):
    start = text.index(head)
    end, depth = text.index('{', start) + 1, 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end] + '\n'


def program(root, port):
    """The Swift program: production code between the markers, everything it leans on faked."""
    app = Path(root) / 'app/Madeira'

    def api(path, store, session, fields):
        text = (app / path).read_text()
        fake = f'''enum {store} {{ nonisolated(unsafe) static var held: {session}?
            static func load() -> {session}? {{ held ?? ProcessInfo.processInfo.environment["ACCOUNT"].map {{ {session}({fields}) }} }}
            @discardableResult static func save(_ s: {session}) -> Bool {{ held = s; return true }}
            static func delete() {{ held = nil; unsetenv("ACCOUNT") }} }}'''
        text = text.replace(block(text, f'enum {store} {{'), fake + '\n')
        return re.sub(r'"https://[a-z0-9.-]*(gog|epicgames)\.com', f'"http://127.0.0.1:{port}', text).replace(
            'URLSessionConfiguration.ephemeral\n', 'URLSessionConfiguration.ephemeral\n        config.httpMaximumConnectionsPerHost = 16\n')

    def library(path, name, api_name, game, last, extra):
        text = (app / path).read_text()
        body = text[text.index('    // MARK: Account\n'):text.index(last)]
        parts = [block(text, h) for h in ('    private struct Cache: Codable {', '    private static func accountKey(',
                                          '    private func loadCache(', '    private func writeCache(')]
        shell = f'''@MainActor final class {name} {{
    static let shared = {name}(), enabled = true
    static let support = URL(fileURLWithPath: CommandLine.arguments[1])
    static let cacheURL = support.appendingPathComponent("{name}.json")
    var signedIn = false, refreshing = false, accountName: String?, accountID: String?, libraryUpdated: Date?, error: String?
    var publishes = 0, first = 0.0
    var owned: [{game}] = [] {{ didSet {{ publishes += 1; if !owned.isEmpty, first == 0 {{ first = uptime() }} }} }}
    var downloads: [String: Int] = [:]
    func pause(_ id: String) {{}}
    let api = {api_name}.shared
    func start() async {{ if let a = await api.account() {{ signedIn = true; loadCache(account: a.id) }} }}
'''
        return block(text, f'struct {game}:') + shell + extra(text) + ''.join(parts) + body + '}\n'

    epic = (app / 'EpicLibrary.swift').read_text()
    epic_last = '    func updateAvailable('
    return '\n'.join([
        'import CryptoKit',
        'func uptime() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }',
        'final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }',
        'enum EpicDownloader { static let userAgent = "x"; static func fetch(_ a: Any..., retries: Int = 0) async throws -> Data { Data() } }',
        'extension Data { var epicHex: String { "" } }',
        'struct GOGGalaxyClient: Sendable { init?(id: String?, secret: String?) { nil } }',
        'struct GOGDependency: Sendable { static func parse(_ a: Any...) -> [GOGDependency] { [] } }',
        'enum GOGCodec { static func json(_ d: Data, what: String) throws -> [String: Any] { [:] } }',
        'enum GOGDownloadError: Error { case chunk(String) }',
        '@MainActor final class EpicCloud { static let shared = EpicCloud(); func startupCheck() {} }',
        '@MainActor final class GOGCloud { static let shared = GOGCloud(); func startupCheck() {} }',
        'enum BuildStamp { static let text = ProcessInfo.processInfo.environment["BUILD"] ?? "1" }',
        'struct EpicOwnedDLC: Codable, Hashable { var appName: String; var title: String; var namespace: String; var catalogItemID: String; var buildVersion: String; var mainGameID: String }',
        api('SwiftGOG/GOGAPI.swift', 'GOGTokenStore', 'GOGSession',
            'userID: $0, userName: $0, accessToken: $0, accessExpires: .distantFuture, refreshToken: "r"'),
        api('SwiftEpic/EpicAPI.swift', 'EpicTokenStore', 'EpicSession',
            'accountID: $0, displayName: $0, accessToken: $0, accessExpires: .distantFuture, refreshToken: "r", refreshExpires: .distantFuture'),
        library('GOGLibrary.swift', 'GOGLibrary', 'GOGAPI', 'GOGOwnedGame', "    /// Reads a game's sizes", lambda t: ''),
        library('EpicLibrary.swift', 'EpicLibrary', 'EpicAPI', 'EpicOwnedGame', epic_last,
                lambda t: '    static let dlcEnabled = false\n    var dlc: [EpicOwnedDLC] = []\n' + block(t, '    static func safeName(')),
    ]) + '\n' + DRIVER


# One command per line on stdin, one JSON answer per line on stdout.
DRIVER = r'''
@MainActor func answer(_ o: [String: Any]) {
    print(String(decoding: try! JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self)); fflush(stdout)
}
func cpu() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1e3 + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e3 }
@MainActor var running: [Task<Void, Never>] = []
@MainActor func state<G: Encodable>(_ owned: [G], _ more: [String: Any]) {
    let list = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(owned))
    answer(more.merging(["owned": list]) { a, _ in a })
}
@MainActor func run(_ line: String) async {
    let w = line.split(separator: " ").map(String.init), gog = GOGLibrary.shared, epic = EpicLibrary.shared, isGOG = w[0] == "gog"
    func refresh() async { if isGOG { await gog.refreshLibrary() } else { await epic.refreshLibrary() } }
    switch w[1] {
    case "start": if isGOG { await gog.start() } else { await epic.start() }; answer([:])
    case "signin": do { if isGOG { try await gog.signIn(code: w[2]) } else { try await epic.signIn(code: w[2]) } } catch { answer(["error": "\(error)"]); return }; answer([:])
    case "signout": if isGOG { gog.signOut() } else { epic.signOut() }; answer([:])
    case "refresh":
        let t = uptime(), c = cpu(); if isGOG { gog.first = 0; gog.publishes = 0 } else { epic.first = 0; epic.publishes = 0 }
        await refresh()
        let first = isGOG ? gog.first : epic.first
        answer(["ms": uptime() - t, "cpu": cpu() - c, "first": first > 0 ? first - t : -1, "publishes": isGOG ? gog.publishes : epic.publishes])
    case "begin": running.append(Task { await refresh() }); answer([:])
    case "cancel": running.forEach { $0.cancel() }; answer([:])
    case "wait": for t in running { await t.value }; running = []; answer([:])
    default: if isGOG { state(gog.owned, ["publishes": gog.publishes, "refreshing": gog.refreshing]) }
             else { state(epic.owned, ["publishes": epic.publishes, "refreshing": epic.refreshing]) }
    }
}
Thread.detachNewThread {
    while let line = readLine() {
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in await run(line); done.signal() }
        done.wait()
    }
    exit(0)
}
RunLoop.main.run()
'''


def build(root, port, folder):
    source, out = Path(folder) / 'main.swift', Path(folder) / 'lists'
    source.write_text(program(root, port))
    subprocess.run([os.environ.get('SWIFTC') or 'swiftc', '-Onone', '-swift-version', '5', '-suppress-warnings',
                    str(source), '-o', str(out)], check=True)
    return out


class App:
    """One run of the app: `account` is the one in its Keychain, `folder` its files."""

    def __init__(self, exe, folder, account='A', madeira='1'):
        self.p = subprocess.Popen([str(exe), str(folder)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                  env=dict(os.environ, BUILD=madeira, **({'ACCOUNT': account} if account else {})))

    def __call__(self, line):
        self.p.stdin.write(line + '\n')
        self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())

    def until(self, line, test):
        for _ in range(600):
            state = self(line)
            if test(state):
                return state
            time.sleep(0.01)
        return state

    def kill(self):
        self.p.kill()
        self.p.wait()
        self.p.stdin.close()
        self.p.stdout.close()


failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label, flush=True)
    failures += not condition


def cache(folder, store):
    path = Path(folder) / f'{store}.json'
    return json.loads(path.read_text()) if path.exists() else None


def main():
    if not shutil.which(os.environ.get('SWIFTC') or 'swiftc') or os.uname().sysname != 'Darwin':
        print('SKIP: needs swiftc on macOS')
        return
    s = Store()
    with tempfile.TemporaryDirectory() as t:
        exe = build(ROOT, s.server_address[1], t)
        apps = []

        def fresh(name, **k):
            folder = Path(t) / name
            folder.mkdir(exist_ok=True)
            apps.append(App(exe, folder, **k))
            return apps[-1], folder

        def requests():
            counts, s.counts = s.counts, Counter()
            return counts

        def tall(games):
            return {g['id'] for g in games if '_tall' in g.get('cover', '')}

        # ---- GOG
        s.games = 300
        windows = {str(i) for i in range(300) if i % 50 != 49}
        with_tall = {i for i in windows if int(i) % 10}
        s.hold = threading.Event()
        app, folder = fresh('gog')
        app('gog start')
        app('gog begin')
        app('gog begin')
        early = app.until('gog state', lambda x: x['owned'])
        require({g['id'] for g in early['owned']} == windows and not tall(early['owned']),
                'GOG: the whole list shows before any cover lookup is answered')
        require(all(g['cover'].endswith('_392.jpg') for g in early['owned']), 'GOG: with the wide picture meanwhile')
        require(cache(folder, 'GOGLibrary') is None, 'GOG: an unfinished list is not saved')
        app.kill()
        s.hold.set()
        s.hold = None
        time.sleep(0.1)
        requests()
        app, folder = fresh('gog')
        app('gog start')
        app('gog begin')
        app('gog begin')
        app('gog wait')
        done, saved, n = app('gog state'), cache(folder, 'GOGLibrary'), requests()
        require(tall(done['owned']) == with_tall, 'GOG: an app stopped before the covers were in gets them next time')
        require(n['cover'] == len(windows) and n['page'] == 3, f'GOG: two refreshes at once are one {dict(n)}')
        require([g['id'] for g in done['owned']] == [g['id'] for g in early['owned']], 'GOG: covers do not move the games')
        require(saved['games'] == done['owned'] and 'coverless' not in saved, 'GOG: the finished list is what is saved')
        require(done['publishes'] <= 8, f"GOG: {len(windows)} covers show in few updates ({done['publishes']})")
        app('gog refresh')
        require(requests()['cover'] == 0, 'GOG: a second refresh looks no cover up')

        for number, failure in enumerate((429, 500, 'drop')):
            app, folder = fresh(f'gog-fail{number}')
            s.fail = lambda path, f=failure: f if path.endswith('7') and 'external' in path else None
            app('gog start')
            app('gog refresh')
            lost = {i for i in windows if i.endswith('7')}
            first = tall(app('gog state')['owned'])
            s.fail = lambda path: None
            app.kill()
            app, folder = fresh(f'gog-fail{number}')
            requests()
            app('gog start')
            app('gog refresh')
            require(first == with_tall - lost and tall(app('gog state')['owned']) == with_tall and requests()['cover'] == len(lost),
                    f'GOG: a cover lookup that failed ({failure}) is made again next time, and only that one')
        s.fail = lambda path: 404 if 'external' in path else None
        app, folder = fresh('gog-404')
        app('gog start')
        app('gog refresh')
        requests()
        app('gog refresh')
        require(requests()['cover'] == 0, 'GOG: "no such game" is an answer')
        s.fail = lambda path: None

        s.rtt = 0.01
        app, folder = fresh('gog-cancel')
        app('gog start')
        app('gog begin')
        app.until('gog state', lambda x: x['owned'])
        app('gog cancel')
        app('gog wait')
        require(tall(app('gog state')['owned']) == with_tall, 'GOG: a cancelled pull to refresh keeps its cover lookups')
        s.rtt = 0

        # ---- Epic
        s.games = 40
        app, folder = fresh('epic')
        app('epic start')
        app('epic refresh')
        games, saved = app('epic state')['owned'], cache(folder, 'EpicLibrary')
        require({g['appName'] for g in games} == {f'A{i}' for i in range(0, 40, 2)} and saved['games'] == games,
                'Epic: DLC is left out, the list is what is saved')
        requests()
        app('epic refresh')
        require(requests() == {'assets': 1} and app('epic state')['owned'] == games, 'Epic: a refresh looks no DLC up again')
        app.kill()

        def relaunch(label, looked_up, **k):
            app, _ = fresh('epic', **k)
            requests()
            app('epic start')
            app('epic refresh')
            n = requests()['catalog']
            require(n == looked_up, f'Epic: {label}: {n} lookups')
            state = app('epic state')['owned']
            app.kill()
            return state

        relaunch('next app start', 0)
        s.asset = lambda i: dict(buildVersion='2') if i == 1 else dict(catalogItemId='c1003') if i == 3 else {}
        s.dlc = lambda i: i % 2 == 1 and i not in (1, 1003)
        now = relaunch('a new build and a new catalog item', 2)
        require({'A1', 'A3'} <= {g['appName'] for g in now}, 'Epic: an asset that became a game is listed')
        relaunch('another Madeira build', 18, madeira='2')
        path = folder / 'EpicLibrary.json'

        def age(seconds):
            saved = json.loads(path.read_text())
            saved['notGames'] = [x if isinstance(x, dict) else x - seconds for x in saved['notGames']]
            path.write_text(json.dumps(saved))
        age(WEEK - 3600)
        relaunch('six days later', 0, madeira='2')
        age(7200)
        relaunch('a week later', 18, madeira='2')
        age(-7200)
        relaunch('a clock set back', 18, madeira='2')
        saved = json.loads(path.read_text())
        del saved['notGames'], saved['build']
        path.write_text(json.dumps(saved))
        relaunch('a cache from an older Madeira', 18, madeira='2')
        for number, failure in enumerate((401, 404, 429, 503, 'drop')):
            app, folder = fresh(f'epic-fail{number}')
            s.fail = lambda path, f=failure: f if 'bulk' in path else None
            app('epic start')
            app('epic refresh')
            s.fail = lambda path: None
            requests()
            app('epic refresh')
            require(requests()['catalog'] == 40 and len(app('epic state')['owned']) == 22,
                    f'Epic: a failed lookup ({failure}) is not remembered')

        # ---- Accounts
        for store, name in (('gog', 'GOGLibrary'), ('epic', 'EpicLibrary')):
            for then in ('signout', 'switch'):
                s.hold = threading.Event()
                app, folder = fresh(f'{store}-{then}')
                app(f'{store} start')
                app(f'{store} begin')
                while not requests()[{'gog': 'cover', 'epic': 'catalog'}[store]]:
                    time.sleep(0.01)
                app(f'{store} signout')
                hold, s.hold = s.hold, None
                if then == 'switch':
                    app(f'{store} signin B')
                hold.set()
                app(f'{store} wait')
                state, saved = app(f'{store} state'), cache(folder, name)
                if then == 'signout':
                    good = not state['owned'] and saved is None
                else:
                    good = state['owned'] and all(g['title'].startswith('B ') for g in state['owned']) and saved['games'] == state['owned']
                require(good and not state['refreshing'], f'{store}: {then} during a refresh leaves nothing of the old account')
        for app in apps:
            if app.p.poll() is None:
                app.kill()


if __name__ == '__main__':
    main()
    raise SystemExit(failures != 0)
