// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

// Host driver for check-store-resume.py: one Epic, GOG or EA download, described by a JSON file.
// A line on stdin pauses it, as the app does (it cancels the task).

import Foundation

enum EAAPI { static let userAgent = "Madeira host check" }
enum EALog { static func event(_ message: String) {} }
enum GOGInstallScript { static func isScriptName(_ name: String) -> Bool { false } }
enum GOGAPI {
    static let userAgent = "Madeira host check"
    static func isHash(_ text: String) -> Bool { true }
}
struct GOGEndpoint: Sendable {
    var format: String
    var parameters: [String: String]
    func url(for compressedMD5: String) -> URL? { URL(string: format + compressedMD5) }
}

struct Spec: Decodable {
    struct Chunk: Decodable { var sha1: String, md5: String, packedMD5: String, size: Int, packed: Int }
    struct File: Decodable { var name: String, sha1: String, md5: String, parts: [[Int]] }   // a part: chunk, offset, size
    var store: String, base: String, folder: String, journal: String
    var chunks: [Chunk]?, files: [File]?, previous: [File]?
    var verify: Bool?, fileSizeLimit: UInt64?, retryDelay: Double?
}

func hex(_ text: String) -> Data {
    Data(stride(from: 0, to: text.count, by: 2).map { UInt8(text.dropFirst($0).prefix(2), radix: 16)! })
}

func install(_ spec: Spec) async throws -> [String: Int] {
    let folder = URL(fileURLWithPath: spec.folder), journal = URL(fileURLWithPath: spec.journal), verify = spec.verify ?? false
    let chunks = spec.chunks ?? []
    if spec.store == "epic" {
        func guid(_ i: Int) -> EpicGUID { let id = hex(chunks[i].sha1).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }; return EpicGUID(a: id, b: 2, c: 3, d: 4) }
        func manifest(_ files: [Spec.File]) -> EpicManifest {
            var list: [EpicGUID: EpicChunkInfo] = [:]
            for (i, c) in chunks.enumerated() {
                list[guid(i)] = EpicChunkInfo(guid: guid(i), hash: 0, sha1: hex(c.sha1), group: 0, windowSize: UInt32(c.size), fileSize: Int64(c.packed), path: c.sha1)
            }
            return EpicManifest(featureLevel: 18, appName: "Game", buildVersion: "1", launchExe: "", launchCommand: "", prerequisiteName: "", prerequisitePath: "",
                                prerequisiteArgs: "", chunks: list, files: files.map { file in
                EpicFileEntry(name: file.name, symlinkTarget: "", sha1: hex(file.sha1), flags: 0,
                              parts: file.parts.map { EpicChunkPart(guid: guid($0[0]), offset: UInt32($0[1]), size: UInt32($0[2])) })
            })
        }
        let downloader = EpicDownloader()
        downloader.retryDelay = spec.retryDelay ?? 0
        let r = try await downloader.install(manifest: manifest(spec.files ?? []), baseURLs: [URL(string: spec.base)!], secrets: [:], folder: folder,
                                             previous: spec.previous.map(manifest), verifyAll: verify, journal: journal, progress: { _ in })
        return ["written": r.filesWritten, "kept": r.filesKept, "fetched": Int(r.bytesFetched)]
    }
    if spec.store == "gog" {
        func list(_ files: [Spec.File]) -> [GOGFile] {
            files.map { file in
                GOGFile(path: file.name, product: "1", chunks: file.parts.map { part in
                    let c = chunks[part[0]]
                    return GOGChunk(md5: c.md5, size: c.size, compressedMD5: c.packedMD5, compressedSize: c.packed)
                }, md5: file.md5, sha256: nil)
            }
        }
        // The first signed address has expired when the server says so; the next one works.
        let addresses = Addresses(base: spec.base)
        let downloader = GOGDownloader()
        downloader.retryDelay = spec.retryDelay ?? 0
        let r = try await downloader.install(files: list(spec.files ?? []), build: "1", links: GOGLinks { _ in await addresses.next() }, folder: folder,
                                             previous: spec.previous.map(list), verifyAll: verify, journal: journal, progress: { _ in })
        return ["written": r.filesWritten, "kept": r.filesKept, "fetched": Int(r.bytesFetched)]
    }
    let downloader = EADownloader()
    downloader.retryDelay = spec.retryDelay ?? 0
    let r = try await downloader.install(archive: try await downloader.archive(URL(string: spec.base)!), folder: folder, previous: nil, verifyAll: verify,
                                         journal: journal, progress: { _ in })
    return ["written": r.filesWritten, "kept": r.filesKept, "fetched": Int(r.bytesFetched)]
}

actor Addresses {
    private let base: String
    private var given = 0
    init(base: String) { self.base = base }
    func next() -> [GOGEndpoint] {
        given += 1
        return [GOGEndpoint(format: base + "signed\(given)/", parameters: [:])]
    }
}

let spec = try JSONDecoder().decode(Spec.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
if let limit = spec.fileSizeLimit {   // a write past it fails, as on a full disk
    signal(SIGXFSZ, SIG_IGN)
    var value = rlimit(rlim_cur: rlim_t(limit), rlim_max: rlim_t(limit))
    setrlimit(RLIMIT_FSIZE, &value)
}
let task = Task { try await install(spec) }
Thread.detachNewThread { if readLine() != nil { task.cancel() } }
var answer: [String: Any] = ["ok": false]
do {
    answer = try await task.value
    answer["ok"] = true
} catch is CancellationError {
    answer["paused"] = true
} catch {
    answer["error"] = error.localizedDescription
}
print(String(data: try JSONSerialization.data(withJSONObject: answer), encoding: .utf8)!)
exit(0)
