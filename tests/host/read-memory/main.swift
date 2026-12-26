// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

// Host driver for check-read-memory.py: reads a large file the way one store does, in a
// task as the app does, and prints the peak memory of the process in MB.

import Foundation

enum EAAPI { static let userAgent = "Madeira host check" }
enum EALog { static func event(_ message: String) {} }

func peakMB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return Int(info.ledger_phys_footprint_peak >> 20)
}

let args = CommandLine.arguments
let file = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[3])
try await Task.detached {
    switch args[1] {
    case "epic":
        print(try EpicCodec.sha1(of: file).map { String(format: "%02x", $0) }.joined())
    case "ea":
        // The entry of a zip that holds the file: name, method, crc and sizes.
        let entry = try JSONDecoder().decode(EAZipEntry.self, from: Data(args[4].utf8))
        print(try EADownloader.matches(file, entry))
    case "zip":
        print(try ItchArchive.unpack(file, to: out))
    default:
        try Join.joinSplitParts([file, file], to: out)
        print("joined")
    }
}.value
print(peakMB())
