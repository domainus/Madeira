// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// SwiftUI views for Unifideck-compatible iroh P2P save sync, styled to match
// Madeira's NewLook / FluxLook design language:
// - Settings › Saves and backups › Peer-to-peer save sync (IrohSyncSettingsSection)
// - Guided Invite Device sheet with QR code, Copy, Share Sheet, and 6-digit LAN PIN
// - Guided Join Sync Group sheet with LAN discovery, one-tap Clipboard Paste, and IP/PIN
// - Game details › Peer-to-peer saves (IrohGameSyncSection)
// - Snapshot history & restore sheet (IrohHistorySheet)

import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// MARK: - Shared visual helpers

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

private enum IrohVisuals {
    static let brandGreen = Color(red: 0.25, green: 0.58, blue: 0.44)
    static let brandBlue = Color(red: 0.20, green: 0.48, blue: 0.85)
    static let brandPurple = Color(red: 0.48, green: 0.36, blue: 0.82)
    static let brandOrange = Color(red: 0.86, green: 0.50, blue: 0.16)

    private static let ciContext = CIContext()

    /// Generates a crisp, scannable QR code UIImage for pairing tickets.
    static func qrImage(for text: String) -> UIImage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Formats a 6-digit PIN as "123 456" for effortless reading across the room.
    static func formattedPIN(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        guard digits.count == 6 else { return raw }
        let idx = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<idx]) \(digits[idx...])"
    }

    /// Basic sanity check for Unifideck / Madeira iroh doc tickets.
    static func looksLikeTicket(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 24 && !t.contains(where: \.isWhitespace)
    }
}

private struct IrohStatusPill: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

// MARK: - Settings › Saves and backups section

/// Settings › Saves and backups: iroh P2P save sync group setup, invite/join sheets,
/// live group status, Sync Now, recent activity, and options.
struct IrohSyncSettingsSection: View {
    @ObservedObject private var setting = IrohSyncSetting.shared
    @ObservedObject private var sync = IrohSync.shared

    @State private var showInviteSheet = false
    @State private var showJoinSheet = false
    @State private var joinInitialTab: IrohJoinGroupSheet.Tab = .nearby
    @State private var joinInitialHost = ""
    @State private var joinInitialPort = "9877"
    @State private var confirmLeave = false
    @State private var note: String?
    @State private var copiedNodeID = false

    var body: some View {
        Group {
            headerSection
            if setting.on {
                if sync.isPaired {
                    pairedGroupSection
                    syncOptionsSection
                    if !sync.recentActivity.isEmpty {
                        recentActivitySection
                    }
                    maintenanceSection
                } else {
                    setupGroupSection
                }
                feedbackSections
            }
        }
        .onAppear {
            if setting.on { Task { await sync.refreshStatus() } }
        }
        .alert("Leave sync group?", isPresented: $confirmLeave) {
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive) { Task { await sync.leaveSyncGroup() } }
        } message: {
            Text("Local game saves on this device stay untouched. You can re-join with a ticket or 6-digit PIN later.")
        }
        .sheet(isPresented: $showInviteSheet) {
            IrohInviteDeviceSheet()
                .padSheet()
        }
        .sheet(isPresented: $showJoinSheet) {
            IrohJoinGroupSheet(
                initialTab: joinInitialTab,
                initialHost: joinInitialHost,
                initialPort: joinInitialPort
            )
            .padSheet()
        }
    }

    // MARK: Header & Status

    private var headerSection: some View {
        Section {
            Toggle(isOn: $setting.on) {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "arrow.triangle.2.circlepath.icloud", color: IrohVisuals.brandGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Peer-to-peer save sync (iroh)")
                            .foregroundStyle(Color.primary)
                        Text("Direct save sync with Unifideck or another Madeira device.")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            .padToggle("iroh-enabled", $setting.on)

            if setting.on {
                if let st = sync.status {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(st.paired ? "Sync Group Active" : "Not in a Sync Group")
                                .font(.subheadline.weight(.semibold))
                            if st.paired {
                                Text("\(st.peersConnected) peer\(st.peersConnected == 1 ? "" : "s") connected · \(st.savedGamesCount) synced game\(st.savedGamesCount == 1 ? "" : "s")")
                                    .font(.footnote)
                                    .foregroundStyle(Color.secondary)
                            } else {
                                Text("Create a new group or join your Steam Deck / PC.")
                                    .font(.footnote)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        IrohStatusPill(
                            text: st.paired ? (st.peersConnected > 0 ? "Connected" : "Ready") : "Unpaired",
                            symbol: st.paired ? (st.peersConnected > 0 ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right") : "circle.dashed",
                            tint: st.paired ? (st.peersConnected > 0 ? .green : IrohVisuals.brandBlue) : .orange
                        )
                    }
                    .padding(.vertical, 2)
                } else if sync.busyNode {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Starting iroh node…")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                    }
                }

                HStack(spacing: 12) {
                    NewLookBadge(symbol: "iphone", color: IrohVisuals.brandBlue)
                    TextField("Device name", text: $setting.deviceName)
                        .textInputAutocapitalization(.words)
                }

                if let st = sync.status {
                    Button {
                        UIPasteboard.general.string = st.nodeID
                        copiedNodeID = true
                        note = "Full Node ID copied to clipboard."
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedNodeID = false }
                    } label: {
                        LabeledContent("Node ID") {
                            HStack(spacing: 6) {
                                Text(String(st.nodeID.prefix(16)) + "…")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Color.secondary)
                                Image(systemName: copiedNodeID ? "checkmark" : "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(copiedNodeID ? .green : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy Node ID")
                    .accessibilityValue(st.nodeID)
                    .padRow("iroh-copy-node") {
                        UIPasteboard.general.string = st.nodeID
                        copiedNodeID = true
                        note = "Full Node ID copied to clipboard."
                    }
                }
            }
        } header: {
            Text("Peer-to-peer save sync")
        } footer: {
            Text("Sync game saves directly with Unifideck on Steam Deck, a headless iroh seed server, or another Madeira device. Compatible with Unifideck pairing tickets, LAN discovery, and 6-digit PIN pairing.")
        }
    }

    // MARK: Unpaired Setup Flow

    private var setupGroupSection: some View {
        Section {
            Button {
                note = nil
                Task {
                    if await sync.createSyncGroup() {
                        showInviteSheet = true
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "plus.circle.fill", color: IrohVisuals.brandGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Create New Sync Group")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.primary)
                        Text("Start a private group and get a QR code, ticket, and 6-digit PIN.")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 8)
                    if sync.busyNode {
                        ProgressView()
                    } else {
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.busyNode)
            .padRow("iroh-create-group", when: !sync.busyNode) {
                Task { if await sync.createSyncGroup() { showInviteSheet = true } }
            }

            Button {
                note = nil
                joinInitialTab = .nearby
                joinInitialHost = ""
                joinInitialPort = "9877"
                showJoinSheet = true
            } label: {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "person.2.badge.key.fill", color: IrohVisuals.brandBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Join Existing Group")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.primary)
                        Text("Find Unifideck on Wi-Fi, paste a pairing ticket, or enter a 6-digit PIN.")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.busyNode)
            .padRow("iroh-join-group", when: !sync.busyNode) {
                joinInitialTab = .nearby
                joinInitialHost = ""
                joinInitialPort = "9877"
                showJoinSheet = true
            }

            Button {
                Task { await sync.discoverLANPeers() }
            } label: {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "wifi", color: IrohVisuals.brandPurple)
                    Text("Scan Wi-Fi for Unifideck Peers")
                        .foregroundStyle(Color.primary)
                    Spacer()
                    if sync.discovering { ProgressView() }
                }
            }
            .buttonStyle(.plain)
            .disabled(sync.discovering || sync.busyNode)
            .padRow("iroh-scan-lan", when: !sync.discovering && !sync.busyNode) {
                Task { await sync.discoverLANPeers() }
            }

            ForEach(sync.discoveredPeers) { peer in
                Button {
                    joinInitialTab = .pin
                    joinInitialHost = peer.host
                    joinInitialPort = String(peer.pairPort)
                    showJoinSheet = true
                } label: {
                    HStack(spacing: 12) {
                        NewLookBadge(symbol: "desktopcomputer", color: .green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Color.primary)
                            Text("\(peer.host):\(peer.pairPort) · \(peer.mode)")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer(minLength: 8)
                        if peer.pinActive {
                            IrohStatusPill(text: "PIN Ready", symbol: "checkmark.circle.fill", tint: .green)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Set up sync group")
        } footer: {
            Text("Already using Unifideck on your Steam Deck? Tap Join Existing Group to connect over Wi-Fi with a 6-digit PIN or paste your sync ticket.")
        }
    }

    // MARK: Paired Group Dashboard

    private var pairedGroupSection: some View {
        Section {
            Button {
                showInviteSheet = true
            } label: {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "qrcode", color: IrohVisuals.brandBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Invite Another Device")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.primary)
                        Text(sync.pinSession?.active == true
                             ? "6-digit PIN active · tap to view QR code, ticket, or PIN."
                             : "Show QR code, copy or share ticket, or generate a 6-digit LAN PIN.")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 8)
                    if let pin = sync.pinSession, pin.active {
                        Text(IrohVisuals.formattedPIN(pin.pin))
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(IrohVisuals.brandGreen)
                    }
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.busyNode)
            .padRow("iroh-invite-device", when: !sync.busyNode) { showInviteSheet = true }

            Button {
                Task { await sync.syncNow() }
            } label: {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "arrow.triangle.2.circlepath", color: IrohVisuals.brandGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sync.syncingAll ? "Syncing Saves…" : "Sync Now")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.primary)
                        if let summary = sync.lastSyncSummary {
                            Text(summary)
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                        } else {
                            Text("Refresh peer status and check installed games.")
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    if sync.syncingAll { ProgressView() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.syncingAll || sync.busyNode)
            .padRow("iroh-sync-now", when: !sync.syncingAll && !sync.busyNode) {
                Task { await sync.syncNow() }
            }

            if let pin = sync.pinSession, pin.active {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "number.square.fill", color: IrohVisuals.brandOrange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active LAN PIN: \(IrohVisuals.formattedPIN(pin.pin))")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                        HStack(spacing: 4) {
                            Text("\(pin.hosts.first ?? "LAN"):\(pin.port)")
                            if let exp = sync.pinExpiresAt {
                                Text("· expires in")
                                Text(exp, style: .timer)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Button("Stop") {
                        Task { await sync.closePinPairing() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } header: {
            Text("Sync group")
        }
    }

    private var syncOptionsSection: some View {
        Section {
            Toggle(isOn: $setting.autoPull) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-pull newer saves on launch")
                    Text("Downloads newer peer saves before starting a game (never overwrites conflicts).")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
            }
            .padToggle("iroh-auto-pull", $setting.autoPull)

            Toggle(isOn: $setting.autoPush) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-push newer saves on exit")
                    Text("Uploads newer local saves automatically when a game session ends.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
            }
            .padToggle("iroh-auto-push", $setting.autoPush)
        } header: {
            Text("Automatic sync")
        }
    }

    private var recentActivitySection: some View {
        Section {
            ForEach(sync.recentActivity.prefix(6)) { item in
                HStack(spacing: 10) {
                    Image(systemName: item.verdict?.symbol ?? "checkmark.circle.fill")
                        .foregroundStyle(item.verdict?.tint ?? .green)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(item.date.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
        } header: {
            Text("Recent sync activity")
        }
    }

    private var maintenanceSection: some View {
        Section {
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
            .padRow("iroh-gc", when: !sync.busyNode) {
                Task {
                    if let gc = await sync.runGC() {
                        note = "Cleaned \(gc.prunedHistoryKeys) old snapshot(s), kept \(gc.retainedGames) game(s)."
                    }
                }
            }

            Button(role: .destructive) {
                confirmLeave = true
            } label: {
                Label("Leave sync group", systemImage: "link.badge.minus")
            }
            .disabled(sync.busyNode)
            .padRow("iroh-leave", when: !sync.busyNode) { confirmLeave = true }
        }
    }

    @ViewBuilder private var feedbackSections: some View {
        if let note {
            Section {
                Label(note, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            }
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

// MARK: - Invite Another Device Sheet (QR Code + Ticket + Share + 6-Digit PIN)

struct IrohInviteDeviceSheet: View {
    enum Method: String, CaseIterable, Identifiable {
        case ticket = "Ticket & QR"
        case pin = "6-Digit PIN"
        var id: String { rawValue }
    }

    @ObservedObject private var sync = IrohSync.shared
    @Environment(\.dismiss) private var dismiss
    @State private var method: Method = .ticket
    @State private var copiedTicket = false
    @State private var copiedPIN = false
    @State private var showFullTicket = false

    private var ticket: String { sync.status?.ticket ?? "" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Invite method", selection: $method) {
                        ForEach(Method.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                if method == .ticket {
                    ticketSection
                } else {
                    pinSection
                }

                if let err = sync.error {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Invite Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private var ticketSection: some View {
        if !ticket.isEmpty {
            Section {
                VStack(spacing: 16) {
                    if let qr = IrohVisuals.qrImage(for: ticket) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .accessibilityLabel("Sync group pairing ticket QR code")
                    }

                    Text("Scan this QR code or share the pairing ticket with Unifideck on Steam Deck or another Madeira device.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = ticket
                            copiedTicket = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedTicket = false }
                        } label: {
                            Label(copiedTicket ? "Copied" : "Copy Ticket", systemImage: copiedTicket ? "checkmark" : "doc.on.doc")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(copiedTicket ? .green : .accentColor)

                        ShareLink(
                            item: ticket,
                            subject: Text("Madeira Save Sync Ticket"),
                            message: Text("Paste this pairing ticket into Madeira or Unifideck to join my save sync group.")
                        ) {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } header: {
                Text("Pairing ticket")
            }

            Section {
                DisclosureGroup("Show raw ticket text", isExpanded: $showFullTicket) {
                    Text(ticket)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                }
            } footer: {
                Text("Keep your ticket private: anyone with this ticket can join your save sync group.")
            }
        } else {
            Section {
                ContentUnavailableView(
                    "Ticket Unavailable",
                    systemImage: "qrcode",
                    description: Text("Refresh your sync group status and try again.")
                )
            }
        }
    }

    @ViewBuilder private var pinSection: some View {
        if let pin = sync.pinSession, pin.active {
            Section {
                VStack(spacing: 14) {
                    Text("Enter this 6-digit PIN on the other device")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)

                    Button {
                        UIPasteboard.general.string = pin.pin
                        copiedPIN = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedPIN = false }
                    } label: {
                        HStack(spacing: 10) {
                            Text(IrohVisuals.formattedPIN(pin.pin))
                                .font(.system(size: 36, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                            Image(systemName: copiedPIN ? "checkmark.circle.fill" : "doc.on.doc")
                                .font(.title3)
                                .foregroundStyle(copiedPIN ? .green : Color.secondary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy pairing PIN \(pin.pin)")

                    VStack(spacing: 4) {
                        Text("Address: \(pin.hosts.first ?? "LAN"):\(pin.port)")
                            .font(.caption.monospaced())
                            .foregroundStyle(Color.secondary)
                        if let exp = sync.pinExpiresAt {
                            HStack(spacing: 4) {
                                Text("Expires in")
                                Text(exp, style: .timer)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(IrohVisuals.brandOrange)
                        }
                    }

                    Button(role: .destructive) {
                        Task { await sync.closePinPairing() }
                    } label: {
                        Text("Stop PIN Pairing")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } header: {
                Text("Same Wi-Fi pairing")
            } footer: {
                Text("Your device advertises itself on the local network while this PIN is active so Unifideck or another Madeira device can find it automatically.")
            }
        } else {
            Section {
                VStack(spacing: 14) {
                    NewLookBadge(symbol: "number.square.fill", color: IrohVisuals.brandGreen)
                    Text("Pair Over Wi-Fi with a 6-Digit PIN")
                        .font(.headline)
                    Text("Starts a temporary 3-minute local pairing session. Ideal for pairing with Unifideck on a Steam Deck on the same Wi-Fi without copying long tickets.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await sync.openPinPairing() }
                    } label: {
                        HStack {
                            if sync.busyNode { ProgressView().tint(.white) }
                            Text("Generate 6-Digit PIN")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sync.busyNode)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
        }
    }
}

// MARK: - Join Existing Group Sheet (LAN Discovery + Ticket Paste + IP/PIN)

struct IrohJoinGroupSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case nearby = "Nearby"
        case ticket = "Ticket"
        case pin = "IP & PIN"
        var id: String { rawValue }
    }

    @ObservedObject private var sync = IrohSync.shared
    @Environment(\.dismiss) private var dismiss

    @State private var tab: Tab
    @State private var ticketInput = ""
    @State private var pinHost: String
    @State private var pinPort: String
    @State private var pinCode = ""
    @State private var pasteNote: String?

    init(initialTab: Tab = .nearby, initialHost: String = "", initialPort: String = "9877") {
        _tab = State(initialValue: initialTab)
        _pinHost = State(initialValue: initialHost)
        _pinPort = State(initialValue: initialPort)
    }

    private var cleanTicket: String { ticketInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanHost: String { pinHost.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanPIN: String { pinCode.filter(\.isNumber) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Join method", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                switch tab {
                case .nearby:
                    nearbySection
                case .ticket:
                    ticketSection
                case .pin:
                    pinSection
                }

                if let err = sync.error {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Join Sync Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                sync.error = nil
                if tab == .nearby {
                    Task { await sync.discoverLANPeers() }
                }
            }
        }
    }

    @ViewBuilder private var nearbySection: some View {
        Section {
            Button {
                Task { await sync.discoverLANPeers() }
            } label: {
                HStack {
                    Label(sync.discovering ? "Scanning Wi-Fi…" : "Scan Again", systemImage: "wifi")
                    Spacer()
                    if sync.discovering { ProgressView() }
                }
            }
            .disabled(sync.discovering || sync.busyNode)

            if sync.discoveredPeers.isEmpty && !sync.discovering {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No peers found on this Wi-Fi yet.")
                        .font(.subheadline.weight(.medium))
                    Text("Make sure Unifideck or Madeira on the other device has PIN pairing open on the same Wi-Fi network, or join with a pairing ticket instead.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                    Button("Paste a Pairing Ticket Instead") {
                        tab = .ticket
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .padding(.top, 2)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(sync.discoveredPeers) { peer in
                    Button {
                        pinHost = peer.host
                        pinPort = String(peer.pairPort)
                        pinCode = ""
                        tab = .pin
                    } label: {
                        HStack(spacing: 12) {
                            NewLookBadge(symbol: "desktopcomputer", color: .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Text("\(peer.host):\(peer.pairPort) · \(peer.mode)")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer(minLength: 8)
                            if peer.pinActive {
                                IrohStatusPill(text: "PIN Ready", symbol: "checkmark.circle.fill", tint: .green)
                            }
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("Peers on your Wi-Fi")
        } footer: {
            Text("Discovers Unifideck on Steam Deck, headless iroh seed servers, and other Madeira devices broadcasting on your local network.")
        }
    }

    @ViewBuilder private var ticketSection: some View {
        Section {
            Button {
                let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if clip.isEmpty {
                    pasteNote = "Clipboard is empty. Copy a pairing ticket from Unifideck or Madeira first."
                } else {
                    ticketInput = clip
                    pasteNote = IrohVisuals.looksLikeTicket(clip)
                        ? "Ticket pasted from clipboard."
                        : "Pasted text — double-check that it is a complete iroh pairing ticket."
                }
            } label: {
                Label("Paste Ticket from Clipboard", systemImage: "doc.on.clipboard")
                    .fontWeight(.medium)
            }

            TextField("Paste Unifideck or Madeira ticket (doc…)", text: $ticketInput, axis: .vertical)
                .lineLimit(3...6)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if let pasteNote {
                Label(pasteNote, systemImage: IrohVisuals.looksLikeTicket(cleanTicket) ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(IrohVisuals.looksLikeTicket(cleanTicket) ? .green : Color.secondary)
            }
        } header: {
            Text("Pairing ticket")
        } footer: {
            Text("Compatible with tickets generated by Unifideck (Steam Deck / PC) or another Madeira device. Works across Wi-Fi and remote networks via iroh relay.")
        }

        Section {
            Button {
                let t = cleanTicket
                Task {
                    if await sync.joinSyncGroup(ticket: t) {
                        dismiss()
                    }
                }
            } label: {
                HStack {
                    if sync.busyNode { ProgressView().tint(.white) }
                    Text(sync.busyNode ? "Joining Sync Group…" : "Join Sync Group")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(cleanTicket.isEmpty || sync.busyNode)
        }
    }

    @ViewBuilder private var pinSection: some View {
        Section("Peer address") {
            TextField("Host IP (e.g. 192.168.1.50)", text: $pinHost)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Port (default 9877)", text: $pinPort)
                .keyboardType(.numberPad)
        }

        Section {
            TextField("6-digit PIN (e.g. 123456)", text: $pinCode)
                .keyboardType(.numberPad)
                .font(.title2.monospacedDigit().weight(.semibold))
        } header: {
            Text("6-digit pairing PIN")
        } footer: {
            Text(cleanPIN.count == 6
                 ? "PIN ready — tap Pair & Join Group below."
                 : "Enter the 6-digit PIN currently shown on Unifideck or the host device.")
        }

        Section {
            Button {
                let host = cleanHost
                let port = UInt16(pinPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 9877
                let pin = cleanPIN
                Task {
                    if await sync.joinViaPIN(host: host, port: port, pin: pin) {
                        dismiss()
                    }
                }
            } label: {
                HStack {
                    if sync.busyNode { ProgressView().tint(.white) }
                    Text(sync.busyNode ? "Pairing…" : "Pair & Join Group")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(cleanHost.isEmpty || cleanPIN.count != 6 || sync.busyNode)
        }
    }
}

// MARK: - Game details › Peer-to-peer saves section

/// Game details › Peer-to-peer saves (iroh): per-game Pull/Push/History and save-folder override.
struct IrohGameSyncSection: View {
    let entry: LibraryEntry
    @ObservedObject private var setting = IrohSyncSetting.shared
    @ObservedObject private var sync = IrohSync.shared

    @State private var showHistory = false
    @State private var showFolderEditor = false
    @State private var showJoinSheet = false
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
                    Text(key.compositeKey).font(.caption.monospaced()).foregroundStyle(Color.secondary)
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
                                    .foregroundStyle(copiedFolder ? .green : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                            Text(pathText)
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy save folder path")
                    .accessibilityValue(pathText)

                    if !target.includeGlobs.isEmpty {
                        LabeledContent("Filter") {
                            Text("RPG Maker saves only").font(.caption).foregroundStyle(Color.secondary)
                        }
                    }
                } else {
                    Text("Save folder not detected yet. Launch the game once or set a custom folder.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }

                if !sync.isPaired {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Join or create an iroh sync group to sync this game's saves with Unifideck or other devices.")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                        Button {
                            showJoinSheet = true
                        } label: {
                            Label("Join Sync Group…", systemImage: "person.2.badge.key.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 2)
                } else {
                    switch state.phase {
                    case .checking:
                        HStack { ProgressView(); Text("Checking peer saves…").foregroundStyle(Color.secondary) }
                    case .pulling:
                        HStack { ProgressView(); Text("Pulling saves from peer…").foregroundStyle(Color.secondary) }
                    case .pushing:
                        HStack { ProgressView(); Text("Pushing saves to peer…").foregroundStyle(Color.secondary) }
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
                                IrohStatusPill(text: verdict.label, symbol: verdict.symbol, tint: verdict.tint)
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
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                        }
                    }

                    if let note = state.note {
                        Text(note).font(.footnote).foregroundStyle(Color.secondary)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            pullButton(state: state, disabled: state.target == nil || isTransferring)
                            pushButton(disabled: state.target == nil || isTransferring)
                            checkButton(disabled: state.phase == .checking || isTransferring)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            pullButton(state: state, disabled: state.target == nil || isTransferring)
                            pushButton(disabled: state.target == nil || isTransferring)
                            checkButton(disabled: state.phase == .checking || isTransferring)
                        }
                    }

                    Button {
                        showHistory = true
                    } label: {
                        Label("Snapshot history", systemImage: "clock.arrow.circlepath")
                    }
                    .padRow("iroh-game-history") { showHistory = true }
                }

                Button {
                    customFolder = sync.manualPath(for: entry)
                    showFolderEditor = true
                } label: {
                    Label("Set custom save folder", systemImage: "folder.badge.gearshape")
                }
                .padRow("iroh-game-folder") {
                    customFolder = sync.manualPath(for: entry)
                    showFolderEditor = true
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
                    .padSheet()
            }
            .sheet(isPresented: $showJoinSheet) {
                IrohJoinGroupSheet()
                    .padSheet()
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
                .padSheet()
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
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(disabled)
    }

    private func pushButton(disabled: Bool) -> some View {
        Button {
            Task { _ = await sync.push(entry: entry) }
        } label: {
            Label("Push", systemImage: "arrow.up.circle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(disabled)
    }

    private func checkButton(disabled: Bool) -> some View {
        Button {
            Task { await sync.check(entry: entry) }
        } label: {
            Label("Check", systemImage: "arrow.clockwise")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(disabled)
    }
}

// MARK: - Snapshot History Sheet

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
                    HStack { ProgressView(); Text("Loading snapshots…").foregroundStyle(Color.secondary) }
                } else if let error {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                } else if versions.isEmpty {
                    ContentUnavailableView(
                        "No Snapshots Yet",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Snapshots appear here after you or a peer push saves for this game.")
                    )
                } else {
                    if let restoredNote {
                        Label(restoredNote, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    ForEach(versions) { snap in
                        HStack(spacing: 12) {
                            NewLookBadge(symbol: "clock.arrow.circlepath", color: IrohVisuals.brandBlue)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snap.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.body.weight(.medium))
                                Text("\(snap.deviceID) · \(snap.fileCount) file(s) · \(ByteCountFormatter.string(fromByteCount: Int64(snap.totalBytes), countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            if restoringHash == snap.archiveHash {
                                ProgressView()
                            } else {
                                Button("Restore") {
                                    pendingRestore = snap
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(restoringHash != nil)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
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
