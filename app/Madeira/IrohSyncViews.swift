// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// SwiftUI views for Unifideck-compatible iroh P2P save sync:
// - Settings › Saves and backups › Peer-to-peer save sync (IrohSyncSettingsSection)
// - Game details › Peer-to-peer saves (IrohGameSyncSection)
// - Snapshot history & restore sheet (IrohHistorySheet)

import SwiftUI
import UIKit

/// Settings › Saves and backups: iroh P2P save sync pairing, LAN discovery, and options.
struct IrohSyncSettingsSection: View {
    @ObservedObject private var setting = IrohSyncSetting.shared
    @ObservedObject private var sync = IrohSync.shared

    @State private var ticketInput = ""
    @State private var showTicketSheet = false
    @State private var showPinJoinSheet = false
    @State private var pinHost = ""
    @State private var pinPort = "9877"
    @State private var pinCode = ""
    @State private var confirmLeave = false
    @State private var note: String?

    var body: some View {
        Group {
            Section {
            Toggle("Peer-to-peer save sync (iroh)", isOn: $setting.on)
            if setting.on {
                TextField("Device name", text: $setting.deviceName)
                    .textInputAutocapitalization(.words)
                if let st = sync.status {
                    LabeledContent("Status") {
                        Text(st.paired ? "Paired (\(st.peersConnected) peer\(st.peersConnected == 1 ? "" : "s"))" : "Not paired")
                            .foregroundStyle(st.paired ? .green : .secondary)
                    }
                    if st.paired {
                        LabeledContent("Synced games", value: "\(st.savedGamesCount)")
                    }
                    LabeledContent("Node ID") {
                        Text(String(st.nodeID.prefix(16)) + "…")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } else if sync.busyNode {
                    HStack { ProgressView(); Text("Starting iroh node…").foregroundStyle(.secondary) }
                }
            }
        } header: {
            Text("Peer-to-peer save sync")
        } footer: {
            Text("Sync game saves directly with Unifideck on Steam Deck, a headless iroh seed server, or another Madeira device. Compatible with your Unifideck fork's pairing tickets, LAN discovery, and 6-digit PIN pairing.")
        }

        if setting.on {
            if sync.isPaired {
                Section("Sync group") {
                    if let ticket = sync.status?.ticket, !ticket.isEmpty {
                        Button {
                            UIPasteboard.general.string = ticket
                            note = "Pairing ticket copied. Paste it in Unifideck or another Madeira device."
                        } label: {
                            Label("Copy pairing ticket", systemImage: "doc.on.doc")
                        }
                    }

                    if let pin = sync.pinSession, pin.active {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Pairing PIN")
                                Spacer()
                                Text(pin.pin)
                                    .font(.title3.monospacedDigit().bold())
                            }
                            Text("Host: \(pin.hosts.first ?? "LAN") : \(pin.port) (open for 3 minutes)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button("Close PIN pairing") {
                            Task { await sync.closePinPairing() }
                        }
                    } else {
                        Button {
                            Task { await sync.openPinPairing() }
                        } label: {
                            Label("Share 6-digit PIN on LAN", systemImage: "number.square")
                        }
                        .disabled(sync.busyNode)
                    }

                    Toggle("Auto-pull newer saves on launch", isOn: $setting.autoPull)
                    Toggle("Auto-push newer saves on exit", isOn: $setting.autoPush)

                    Button {
                        Task {
                            if let gc = await sync.runGC() {
                                note = "Cleaned \(gc.prunedHistoryKeys) old snapshot(s), kept \(gc.retainedGames) game(s)."
                            }
                        }
                    } label: {
                        Label("Clean up old snapshots", systemImage: "trash.slash")
                    }
                    .disabled(sync.busyNode)

                    Button(role: .destructive) {
                        confirmLeave = true
                    } label: {
                        Label("Leave sync group", systemImage: "link.badge.minus")
                    }
                    .disabled(sync.busyNode)
                }
            } else {
                Section("Pair with Unifideck or another device") {
                    Button {
                        Task { await sync.discoverLANPeers() }
                    } label: {
                        HStack {
                            Label("Find Unifideck peers on LAN", systemImage: "wifi")
                            Spacer()
                            if sync.discovering { ProgressView() }
                        }
                    }
                    .disabled(sync.discovering || sync.busyNode)

                    ForEach(sync.discoveredPeers) { peer in
                        Button {
                            pinHost = peer.host
                            pinPort = String(peer.pairPort)
                            pinCode = ""
                            showPinJoinSheet = true
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(peer.name).font(.body)
                                    Spacer()
                                    if peer.pinActive {
                                        Text("PIN ready").font(.caption).foregroundStyle(.green)
                                    }
                                }
                                Text("\(peer.host):\(peer.pairPort) · \(peer.mode)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        pinHost = ""
                        pinPort = "9877"
                        pinCode = ""
                        showPinJoinSheet = true
                    } label: {
                        Label("Pair by IP and 6-digit PIN", systemImage: "number")
                    }
                    .disabled(sync.busyNode)

                    Button {
                        ticketInput = ""
                        showTicketSheet = true
                    } label: {
                        Label("Join with pairing ticket", systemImage: "qrcode")
                    }
                    .disabled(sync.busyNode)

                    Button {
                        Task { await sync.createSyncGroup() }
                    } label: {
                        Label("Create new sync group", systemImage: "plus.circle")
                    }
                    .disabled(sync.busyNode)
                }
            }

            if let note {
                Section { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
            if let err = sync.error {
                Section { Text(err).font(.footnote).foregroundStyle(.red) }
            }
        }
        }
        .onAppear {
            if setting.on { Task { await sync.refreshStatus() } }
        }
        .alert("Leave sync group?", isPresented: $confirmLeave) {
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive) { Task { await sync.leaveSyncGroup() } }
        } message: {
            Text("Local game saves on this device stay untouched. You can re-join with a ticket or PIN later.")
        }
        .sheet(isPresented: $showTicketSheet) {
            NavigationStack {
                Form {
                    Section("Pairing ticket (doc…)") {
                        TextField("Paste Unifideck or Madeira ticket", text: $ticketInput, axis: .vertical)
                            .lineLimit(3...6)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                .navigationTitle("Join Sync Group")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showTicketSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Join") {
                            let t = ticketInput
                            showTicketSheet = false
                            Task { await sync.joinSyncGroup(ticket: t) }
                        }
                        .disabled(ticketInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: $showPinJoinSheet) {
            NavigationStack {
                Form {
                    Section("Peer address") {
                        TextField("Host IP (e.g. 192.168.1.50)", text: $pinHost)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Port", text: $pinPort)
                            .keyboardType(.numberPad)
                    }
                    Section("6-digit PIN") {
                        TextField("123456", text: $pinCode)
                            .keyboardType(.numberPad)
                            .font(.title3.monospacedDigit())
                    }
                }
                .navigationTitle("Pair with PIN")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showPinJoinSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Pair") {
                            let host = pinHost
                            let port = UInt16(pinPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 9877
                            let pin = pinCode
                            showPinJoinSheet = false
                            Task { await sync.joinViaPIN(host: host, port: port, pin: pin) }
                        }
                        .disabled(pinHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  pinCode.filter(\.isNumber).count != 6)
                    }
                }
            }
        }
    }
}

/// Game details › Peer-to-peer saves (iroh): per-game Pull/Push/History and save-folder override.
struct IrohGameSyncSection: View {
    let entry: LibraryEntry
    @ObservedObject private var setting = IrohSyncSetting.shared
    @ObservedObject private var sync = IrohSync.shared

    @State private var showHistory = false
    @State private var showFolderEditor = false
    @State private var customFolder = ""

    var body: some View {
        if setting.on && entry.desktop != true {
            let key = IrohSync.gameKey(for: entry)
            let state = sync.state(for: entry)
            Section {
                LabeledContent("Sync ID") {
                    Text(key.compositeKey).font(.caption.monospaced()).foregroundStyle(.secondary)
                }

                if let target = state.target {
                    LabeledContent("Save folder") {
                        Text(IrohSaveResolver.displayPath(target.saveDir, driveC: LibraryModel.drive))
                            .font(.caption.monospaced())
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    if !target.includeGlobs.isEmpty {
                        LabeledContent("Filter") {
                            Text("RPG Maker saves only").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Save folder not detected yet. Launch the game once or set a custom folder.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if !sync.isPaired {
                    Text("Pair with Unifideck in Settings › Saves and backups to sync saves.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    switch state.phase {
                    case .checking:
                        HStack { ProgressView(); Text("Checking peer saves…").foregroundStyle(.secondary) }
                    case .pulling:
                        HStack { ProgressView(); Text("Pulling saves from peer…").foregroundStyle(.secondary) }
                    case .pushing:
                        HStack { ProgressView(); Text("Pushing saves to peer…").foregroundStyle(.secondary) }
                    case .failed(let message):
                        Text(message).font(.footnote).foregroundStyle(.red)
                    case .idle, .ready:
                        if let verdict = state.verdict {
                            LabeledContent("Status") {
                                Text(verdict.label)
                                    .foregroundStyle(verdict == .conflict ? .orange : (verdict == .inSync ? .green : .primary))
                            }
                        }
                        if let remote = state.remote, remote.hasSaves {
                            LabeledContent("Latest peer save") {
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text("\(remote.fileCount) file(s) · \(ByteCountFormatter.string(fromByteCount: Int64(remote.totalBytes), countStyle: .file))")
                                        .font(.caption)
                                    if let dev = remote.deviceID, let date = remote.date {
                                        Text("\(dev) · \(date.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    if let note = state.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }

                    HStack {
                        Button {
                            Task { _ = await sync.pull(entry: entry) }
                        } label: {
                            Label("Pull", systemImage: "arrow.down.circle")
                        }
                        .disabled(state.target == nil || state.phase == .pulling || state.phase == .pushing)

                        Spacer()

                        Button {
                            Task { _ = await sync.push(entry: entry) }
                        } label: {
                            Label("Push", systemImage: "arrow.up.circle")
                        }
                        .disabled(state.target == nil || state.phase == .pulling || state.phase == .pushing)

                        Spacer()

                        Button {
                            Task { await sync.check(entry: entry) }
                        } label: {
                            Label("Check", systemImage: "arrow.clockwise")
                        }
                        .disabled(state.phase == .checking || state.phase == .pulling || state.phase == .pushing)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        showHistory = true
                    } label: {
                        Label("Snapshot history", systemImage: "clock.arrow.circlepath")
                    }
                }

                Button {
                    customFolder = sync.manualPath(for: entry)
                    showFolderEditor = true
                } label: {
                    Label("Set custom save folder", systemImage: "folder.badge.gearshape")
                }
            } header: {
                Text("Peer-to-peer saves (iroh)")
            }
            .onAppear {
                if sync.isPaired { Task { await sync.check(entry: entry) } }
            }
            .sheet(isPresented: $showHistory) {
                IrohHistorySheet(entry: entry)
            }
            .sheet(isPresented: $showFolderEditor) {
                NavigationStack {
                    Form {
                        Section {
                            TextField("users/steamuser/AppData/Roaming/Game", text: $customFolder)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } header: {
                            Text("Folder inside C:\\")
                        } footer: {
                            Text("Leave empty to use automatic detection. Example: users\\steamuser\\Documents\\My Games\\GameName")
                        }
                    }
                    .navigationTitle("Custom Save Folder")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showFolderEditor = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                sync.setManualPath(customFolder, for: entry)
                                showFolderEditor = false
                                if sync.isPaired { Task { await sync.check(entry: entry) } }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Lists up to 10 historical iroh snapshots for a game and lets the player restore one.
struct IrohHistorySheet: View {
    let entry: LibraryEntry
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sync = IrohSync.shared

    @State private var loading = true
    @State private var versions: [IrohSaveManifest] = []
    @State private var error: String?
    @State private var restoringHash: String?
    @State private var restoredNote: String?

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    HStack { ProgressView(); Text("Loading snapshots…").foregroundStyle(.secondary) }
                } else if let error {
                    Text(error).foregroundStyle(.red)
                } else if versions.isEmpty {
                    Text("No snapshots recorded for this game yet.").foregroundStyle(.secondary)
                } else {
                    if let restoredNote {
                        Text(restoredNote).foregroundStyle(.green)
                    }
                    ForEach(versions) { snap in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snap.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.body)
                                Text("\(snap.deviceID) · \(snap.fileCount) file(s) · \(ByteCountFormatter.string(fromByteCount: Int64(snap.totalBytes), countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if restoringHash == snap.archiveHash {
                                ProgressView()
                            } else {
                                Button("Restore") {
                                    restoringHash = snap.archiveHash
                                    Task {
                                        do {
                                            let res = try await sync.restore(entry: entry, archiveHash: snap.archiveHash)
                                            restoredNote = "Restored \(res.extractedFiles) file(s). A local backup was saved first."
                                        } catch {
                                            self.error = error.localizedDescription
                                        }
                                        restoringHash = nil
                                    }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Save History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task {
                do {
                    versions = try await sync.listHistory(for: entry)
                } catch {
                    self.error = error.localizedDescription
                }
                loading = false
            }
        }
    }
}
