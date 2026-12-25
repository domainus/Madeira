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

private extension IrohSyncVerdict {
    var symbol: String {
        switch self {
        case .empty: return "circle.dashed"
        case .inSync: return "checkmark.circle.fill"
        case .localOnly, .localNewer: return "arrow.up.circle.fill"
        case .remoteOnly, .remoteNewer: return "arrow.down.circle.fill"
        case .conflict: return "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .empty: return .secondary
        case .inSync: return .green
        case .localOnly, .localNewer, .remoteOnly, .remoteNewer: return .accentColor
        case .conflict: return .orange
        }
    }
}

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
                            Label(
                                st.paired ? "Paired (\(st.peersConnected) peer\(st.peersConnected == 1 ? "" : "s"))" : "Not paired",
                                systemImage: st.paired ? "checkmark.circle.fill" : "circle.dashed"
                            )
                            .foregroundStyle(st.paired ? .green : .secondary)
                        }
                        if st.paired {
                            LabeledContent("Synced games", value: "\(st.savedGamesCount)")
                        }
                        Button {
                            UIPasteboard.general.string = st.nodeID
                            note = "Full Node ID copied to clipboard."
                        } label: {
                            LabeledContent("Node ID") {
                                HStack(spacing: 4) {
                                    Text(String(st.nodeID.prefix(16)) + "…")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Copy Node ID")
                        .accessibilityValue(st.nodeID)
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
                                    Button {
                                        UIPasteboard.general.string = pin.pin
                                        note = "6-digit PIN copied to clipboard."
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(pin.pin).font(.title3.monospacedDigit().bold())
                                            Image(systemName: "doc.on.doc").font(.caption)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Copy pairing PIN \(pin.pin)")
                                }
                                HStack(spacing: 4) {
                                    Text("Host: \(pin.hosts.first ?? "LAN"):\(pin.port)")
                                    if let exp = sync.pinExpiresAt {
                                        Text("· expires in")
                                        Text(exp, style: .timer)
                                    }
                                }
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
                                            Label("PIN ready", systemImage: "checkmark.circle.fill")
                                                .font(.caption)
                                                .foregroundStyle(.green)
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
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                            HStack(spacing: 16) {
                                Button("Retry") { Task { await sync.refreshStatus() } }
                                Button("Dismiss") { sync.error = nil }
                            }
                            .font(.footnote.weight(.medium))
                            .buttonStyle(.borderless)
                        }
                    }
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
    @State private var confirmOverwritePull = false
    @State private var copiedFolder = false

    var body: some View {
        if setting.on && entry.desktop != true {
            let key = IrohSync.gameKey(for: entry)
            let state = sync.state(for: entry)
            let isTransferring = state.phase == .pulling || state.phase == .pushing
            Section {
                LabeledContent("Sync ID") {
                    Text(key.compositeKey).font(.caption.monospaced()).foregroundStyle(.secondary)
                }

                if let target = state.target {
                    let pathText = IrohSaveResolver.displayPath(target.saveDir, driveC: LibraryModel.drive)
                    Button {
                        UIPasteboard.general.string = pathText
                        copiedFolder = true
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Save folder")
                                Spacer()
                                Image(systemName: copiedFolder ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            Text(pathText)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy save folder path")
                    .accessibilityValue(pathText)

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
                        VStack(alignment: .leading, spacing: 6) {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                            Button("Retry check") {
                                Task { await sync.check(entry: entry) }
                            }
                            .font(.footnote.weight(.medium))
                            .buttonStyle(.borderless)
                        }
                    case .idle, .ready:
                        if let verdict = state.verdict {
                            LabeledContent("Status") {
                                Label(verdict.label, systemImage: verdict.symbol)
                                    .foregroundStyle(verdict.tint)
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

                    ViewThatFits(in: .horizontal) {
                        HStack {
                            pullButton(state: state, disabled: state.target == nil || isTransferring)
                            Spacer()
                            pushButton(disabled: state.target == nil || isTransferring)
                            Spacer()
                            checkButton(disabled: state.phase == .checking || isTransferring)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            pullButton(state: state, disabled: state.target == nil || isTransferring)
                            pushButton(disabled: state.target == nil || isTransferring)
                            checkButton(disabled: state.phase == .checking || isTransferring)
                        }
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
            .alert("Replace local saves?", isPresented: $confirmOverwritePull) {
                Button("Cancel", role: .cancel) {}
                Button("Backup & Pull", role: .destructive) {
                    Task { _ = await sync.pull(entry: entry) }
                }
            } message: {
                Text("This device has newer or conflicting local saves. Madeira will back them up to Files › Madeira › Iroh Save Backups before pulling from your peer.")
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

    private func pullButton(state: IrohSync.GameState, disabled: Bool) -> some View {
        Button {
            if state.verdict == .conflict || state.verdict == .localNewer {
                confirmOverwritePull = true
            } else {
                Task { _ = await sync.pull(entry: entry) }
            }
        } label: {
            Label("Pull", systemImage: "arrow.down.circle")
        }
        .disabled(disabled)
    }

    private func pushButton(disabled: Bool) -> some View {
        Button {
            Task { _ = await sync.push(entry: entry) }
        } label: {
            Label("Push", systemImage: "arrow.up.circle")
        }
        .disabled(disabled)
    }

    private func checkButton(disabled: Bool) -> some View {
        Button {
            Task { await sync.check(entry: entry) }
        } label: {
            Label("Check", systemImage: "arrow.clockwise")
        }
        .disabled(disabled)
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
    @State private var pendingRestore: IrohSaveManifest?
    @State private var restoredNote: String?

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    HStack { ProgressView(); Text("Loading snapshots…").foregroundStyle(.secondary) }
                } else if let error {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                } else if versions.isEmpty {
                    Text("No snapshots recorded for this game yet.").foregroundStyle(.secondary)
                } else {
                    if let restoredNote {
                        Label(restoredNote, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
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
                                    pendingRestore = snap
                                }
                                .buttonStyle(.bordered)
                                .disabled(restoringHash != nil)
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
            .alert(
                "Restore snapshot?",
                isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                presenting: pendingRestore
            ) { snap in
                Button("Cancel", role: .cancel) { pendingRestore = nil }
                Button("Backup & Restore", role: .destructive) {
                    pendingRestore = nil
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
            } message: { snap in
                Text("Replace local saves with the snapshot from \(snap.deviceID) (\(snap.date.formatted(date: .abbreviated, time: .shortened)))? Madeira saves a local backup first.")
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            versions = try await sync.listHistory(for: entry)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
