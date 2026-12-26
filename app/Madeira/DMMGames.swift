// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit
import WebKit

// The library's FANZA / DMM section, a game's download sheet (including serial key
// tap-to-copy, DRM/region notes, and interactive WKWebView download handoff), its
// Game details section, Settings › FANZA / DMM, and the interactive private WKWebView
// sign-in sheet with FANZA (dmm.co.jp) / DMM (dmm.com) toggle.

/// One game in the FANZA / DMM section: owned, installed by Madeira, or both.
struct DMMItem: Identifiable {
    let id: String
    var title: String
    var cover: URL?
    var owned: DMMOwnedGame?
    var installed: DMMInstalledGame?
}

enum DMMGamesRules {
    @MainActor static func items(_ dmm: DMMLibrary, search: String) -> [DMMItem] {
        var items: [String: DMMItem] = [:]
        for game in dmm.owned {
            items[game.id] = DMMItem(id: game.id, title: game.title, cover: game.cover, owned: game)
        }
        for (id, record) in dmm.installed {
            items[id, default: DMMItem(id: id, title: record.title)].installed = record
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.values
            .filter {
                query.isEmpty
                    || $0.title.localizedCaseInsensitiveContains(query)
                    || $0.id.localizedCaseInsensitiveContains(query)
                    || ($0.owned?.maker?.localizedCaseInsensitiveContains(query) == true)
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryModel {
    func dmmEntry(_ game: DMMInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.dmmProductID == game.productID }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.dmmProductID = game.productID
        entry.folderBytes = game.installBytes
        return entry
    }
}

// MARK: - Library section

struct DMMGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    let open: (LibraryEntry) -> Void
    @ObservedObject private var dmm = DMMLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideDMM") private var hidden = false
    @AppStorage("madeiraDMMShowUninstalled") private var showUninstalled = true
    @AppStorage("madeiraNewLookDMMShowInstalled") private var showInstalled = false
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = DMMGamesRules.items(dmm, search: search)
        let mine = items.filter { $0.installed != nil || dmm.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && dmm.downloads[$0.id] == nil }
        let top = mine.filter { dmm.downloads[$0.id] != nil }
        let folded = mine.filter { dmm.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "FANZA / DMM", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if dmm.refreshing { ProgressView().accessibilityLabel("Refreshing FANZA / DMM library") }
            }
            if !(hidden && collapsible) {
                if !dmm.signedIn {
                    Button { sheets.dmmSignIn = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sign in to FANZA / DMM").font(.headline)
                                Text("See the Windows PC games you bought on FANZA (dmm.co.jp) or DMM (dmm.com) here and install them directly in Madeira.")
                                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.padding(14)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.buttonStyle(.plain)
                        .padItem("signin:dmm", cornerRadius: 16) { sheets.dmmSignIn = true }
                }
                if let notice = dmm.regionNotice, dmm.signedIn {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "globe.asia.australia.fill").foregroundStyle(.orange)
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                if !top.isEmpty {
                    LibraryCells(items: top, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if dmm.signedIn && !dmm.refreshing && others.isEmpty && folded.isEmpty && search.isEmpty {
                    Text(dmm.libraryUpdated == nil ? "Pull down to load your FANZA / DMM library."
                         : "No Windows PC games found in this FANZA / DMM account.")
                        .foregroundStyle(.secondary)
                }
                if dmm.signedIn && !others.isEmpty {
                    Button {
                        var instant = Transaction(); instant.disablesAnimations = true; withTransaction(instant) { showUninstalled.toggle() }
                    } label: {
                        HStack {
                            Text("Not installed").font(.headline)
                            Text("\(others.count)").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(showUninstalled ? 90 : 0)).foregroundStyle(.secondary)
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }.buttonStyle(.plain)
                        .accessibilityValue(showUninstalled ? "Shown" : "Hidden")
                        .padItem("dmm-not-installed", cornerRadius: 16) { showUninstalled.toggle() }
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
                if !folded.isEmpty {
                    let only = top.isEmpty && !(dmm.signedIn && !others.isEmpty)
                    NewLookInstalledHeader(id: "dmm-installed", count: folded.count, open: only ? nil : $showInstalled)
                    if only || showInstalled {
                        LibraryCells(items: folded, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(DMMSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: DMMItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, dmm.downloads[item.id] == nil {
                open(library.dmmEntry(installed))
            } else {
                sheets.dmmGame = .init(id: item.id)
            }
        } label: { DMMGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list, pad: "dmm:\(item.id)")
    }
}

struct DMMSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var dmm = DMMLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
                .onAppear { if DMMLibrary.enabled { dmm.start(); dmm.reconcileSession() } }
                .onChange(of: scenePhase) { _, phase in if phase == .active && DMMLibrary.enabled { dmm.reconcileSession() } }
                .sheet(item: $sheets.dmmGame) { selection in
                    DMMGameSheet(productID: selection.id) { entry in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                    }
                }
                .sheet(isPresented: $sheets.dmmSignIn) { DMMSignInView().storePadSheet() }
                .storeAsk(dmm.error != nil) { dmm.error = nil }
                .alert("FANZA / DMM", isPresented: Binding(get: { dmm.error != nil }, set: { if !$0 { dmm.error = nil } })) {
                    Button("OK", role: .cancel) { dmm.error = nil }
                } message: { Text(dmm.error ?? "") }
        } else {
            content
        }
    }
}

struct DMMGameArtwork: View {
    let item: DMMItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.dmmProductID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else if LibraryCachedArtwork.enabled {
            LibraryCachedArtwork(source: .store("dmm", item.id, item.cover))
        } else {
            GeometryReader { geometry in
                ZStack {
                    Color(uiColor: .secondarySystemFill)
                    Image(systemName: "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
                    AsyncImage(url: item.cover) { image in
                        image.resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } placeholder: { Color.clear }
                }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }.accessibilityHidden(true)
        }
    }
}

struct DMMGameCell: View {
    let item: DMMItem
    var list = false
    var dense = false
    @ObservedObject private var dmm = DMMLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = dmm.downloads[item.id]
        let entry = library.entries.first { $0.dmmProductID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    DMMGameArtwork(item: item).frame(width: 44, height: 33).clipShape(RoundedRectangle(cornerRadius: 5))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    DMMGameArtwork(item: item).frame(width: 76, height: 57)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let download { DMMDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    DMMGameArtwork(item: item).aspectRatio(4.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    pills(download, entry)
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .task(id: entry?.id, priority: .utility) { if let id = entry?.id { await library.refreshMetadata(id) } }
    }

    @ViewBuilder private func pills(_ download: DMMLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(DMMDownloadStatus.state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry, note: dmm.updateAvailable(item.id) ? "Update" : item.installed?.setup != nil ? "Installer" : nil)
                .foregroundStyle(.secondary)
        } else if item.installed == nil {
            badge("Not installed")
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private func overlay(_ download: DMMLibrary.Download?) -> some View {
        if let download {
            ZStack {
                Color.black.opacity(0.45)
                switch download.state {
                case .active: ProgressView(value: download.progress.fraction).progressViewStyle(.circular).tint(.white)
                case .queued: Image(systemName: "clock").font(.title2).foregroundStyle(.white)
                case .paused: Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.white)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.yellow)
                }
            }
        }
    }
}

private func dmmBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

struct DMMDownloadStatus: View {
    let download: DMMLibrary.Download

    static func state(_ download: DMMLibrary.Download) -> String {
        switch download.state {
        case .queued: return "Waiting"
        case .active: return download.progress.phase == .unpacking ? "Unpacking" : "Downloading \(Int(download.progress.fraction * 100))%"
        case .paused: return "Paused"
        case .failed: return "Download failed"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: download.progress.fraction)
            Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private var caption: String {
        let p = download.progress
        switch download.state {
        case .queued: return "Waiting for the other FANZA / DMM download to finish…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing: return "Preparing FANZA / DMM download…"
            case .unpacking: return p.totalBytes > 0 ? "Unpacking… \(Int(p.fraction * 100))%" : "Unpacking…"
            case .downloading:
                var parts: [String] = []
                if p.partCount > 1 { parts.append("Part \(p.partIndex)/\(p.partCount)") }
                if p.totalBytes > 0 {
                    parts.append("\(Int(p.fraction * 100))%")
                    parts.append("\(dmmBytes(p.doneBytes)) of \(dmmBytes(p.totalBytes))")
                } else {
                    parts.append(dmmBytes(p.doneBytes))
                }
                if p.bytesPerSecond > 0 {
                    parts.append("\(dmmBytes(UInt64(p.bytesPerSecond)))/s")
                    if p.totalBytes > p.doneBytes {
                        let left = Double(p.totalBytes - p.doneBytes) / p.bytesPerSecond
                        if left.isFinite, left > 60 { parts.append("about \(Int(left / 60) + 1) min left") }
                    }
                }
                return parts.joined(separator: " · ")
            }
        }
    }
}

// MARK: - Download sheet

struct DMMGameSheet: View {
    let productID: String
    var open: (LibraryEntry) -> Void
    @ObservedObject private var dmm = DMMLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false
    @State private var copiedSerial: String?
    @State private var interactiveDownloadURL: URL?

    var body: some View {
        let item = DMMGamesRules.items(dmm, search: "").first { $0.id == productID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            DMMGameArtwork(item: item).frame(width: 152, height: 114).clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title3.bold())
                                if let maker = item.owned?.maker {
                                    Text(maker).font(.subheadline).foregroundStyle(.secondary)
                                }
                                primaryAction(item)
                            }
                        }.padding(.vertical, 16)
                    }
                    if let record = item.installed, record.setup != nil, dmm.downloads[productID] == nil {
                        Section("Installer") {
                            Text("This title uses a self-extracting archive or Windows installer. Run installer starts it in the Wine desktop into the game's folder. When it closes, leave the session: Madeira finds the game it unpacked, and from then on Play starts the game.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let download = dmm.downloads[productID] {
                        Section("Download") {
                            DMMDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                        }
                    }
                    if case .ready(let plan)? = dmm.plans[productID] {
                        if let note = plan.note {
                            Section("Download & DRM") {
                                Text(note).font(.footnote).foregroundStyle(.secondary)
                                if let handoff = plan.interactiveURL, plan.protection != .direct {
                                    Button {
                                        interactiveDownloadURL = handoff
                                    } label: {
                                        Label("Open authenticated download page", systemImage: "arrow.down.doc")
                                    }
                                }
                            }
                        }
                        if !plan.serialNumbers.isEmpty {
                            Section("Serial number") {
                                ForEach(Array(plan.serialNumbers.enumerated()), id: \.offset) { _, serial in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(serial.label).font(.caption).foregroundStyle(.secondary)
                                            Text(serial.value).font(.body.monospaced()).textSelection(.enabled)
                                        }
                                        Spacer()
                                        Button(copiedSerial == serial.value ? "Copied" : "Copy") {
                                            UIPasteboard.general.string = serial.value
                                            copiedSerial = serial.value
                                        }.buttonStyle(.bordered)
                                    }
                                }
                            }
                        }
                    }
                    if let notice = dmm.regionNotice {
                        Section("Region notice") {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        LabeledContent("Product ID", value: item.id)
                        if let owned = item.owned {
                            LabeledContent("Store", value: "\(owned.site.displayName) · \(owned.floor.displayName)")
                            if owned.fileSize > 0 {
                                LabeledContent("Download size", value: ByteCountFormatter.string(fromByteCount: owned.fileSize, countStyle: .file))
                            }
                        }
                        if case .ready(let plan)? = dmm.plans[productID], plan.files.count > 1 {
                            LabeledContent("Archive parts", value: "\(plan.files.count)")
                        } else if case .unavailable(let reason)? = dmm.plans[productID] {
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                        }
                        if let freeSpace {
                            LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file))
                        }
                        if let url = item.owned?.storeURL {
                            Link(destination: url) { Label("Store page", systemImage: "safari") }
                        }
                        Text("Games download directly from FANZA / DMM with your signed-in session into C:\\DMM. Keep Madeira open while it downloads: in the background iOS allows only a short time, then the download pauses and continues when you return.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your FANZA / DMM library and try again."))
                }
            }
            .navigationTitle("FANZA / DMM").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: dmm.downloads[productID]?.state) { freeSpace = ItchLibrary.freeSpace(at: URL.documentsDirectory) }
            .task(id: productID) { await dmm.loadPlan(productID) }
            .sheet(isPresented: Binding(get: { interactiveDownloadURL != nil }, set: { if !$0 { interactiveDownloadURL = nil } })) {
                if let handoffURL = interactiveDownloadURL {
                    DMMInteractiveDownloadView(productID: productID, url: handoffURL) { fileURL, filename in
                        interactiveDownloadURL = nil
                        dmm.installFromInteractiveDownload(productID: productID, fileURL: fileURL, suggestedFilename: filename)
                    }
                    .storePadSheet()
                }
            }
            .confirmationDialog("Cancel this download? What was downloaded is deleted.", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { dmm.cancel(productID) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func primaryAction(_ item: DMMItem) -> some View {
        if let download = dmm.downloads[productID] {
            switch download.state {
            case .active, .queued:
                Button { dmm.pause(productID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { dmm.install(productID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { dmm.install(productID) } label: { steamActionLabel("Try again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.dmmEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: installed.setup != nil ? "shippingbox.fill" : "play.fill")
                    Text(installed.setup != nil ? "Run installer" : "Open").fontWeight(.semibold)
                }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            if case .ready(let plan)? = dmm.plans[productID], plan.files.isEmpty, let handoff = plan.interactiveURL {
                Button { interactiveDownloadURL = handoff } label: {
                    steamActionLabel("Web download", symbol: "safari.fill")
                }.buttonStyle(.borderedProminent).disabled(!dmm.signedIn)
            } else {
                Button { dmm.install(productID) } label: {
                    steamActionLabel(dmm.hasPartialDownload(productID) ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
                }.buttonStyle(.borderedProminent).disabled(!dmm.signedIn)
            }
        }
    }
}

// MARK: - Game details

struct DMMEntrySection: View {
    @Binding var entry: LibraryEntry
    var uninstalled: () -> Void
    @ObservedObject private var dmm = DMMLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let id = entry.dmmProductID ?? ""
        let record = dmm.installed[id]
        let download = dmm.downloads[id]
        Section {
            if !dmm.signedIn {
                Text("Sign in to FANZA / DMM in Settings › FANZA / DMM to check for updates. Installed games play without a sign-in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let download {
                DMMDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { dmm.pause(id) }.padRow("dmm-pause-download") { dmm.pause(id) }
                case .paused, .failed: Button("Resume download") { dmm.install(id) }.padRow("dmm-resume-download") { dmm.install(id) }
                }
            } else if dmm.updateAvailable(id) {
                Button { dmm.install(id) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!dmm.signedIn)
                    .padRow("dmm-update", when: dmm.signedIn) { dmm.install(id) }
            }
            if let record {
                if !record.version.isEmpty { LabeledContent("Release", value: record.version) }
                LabeledContent("Store", value: "\(record.site.displayName) · \(record.floor.displayName)")
                LabeledContent(record.setup != nil ? "Installer" : "Program", value: record.launchExe)
            }
            LabeledContent("Product ID", value: id)
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .storeAsk(confirmUninstall) { confirmUninstall = false }
                    .padRow("dmm-uninstall") { confirmUninstall = true }
            }
        } header: {
            Text("FANZA / DMM")
        } footer: {
            Text(record?.setup != nil
                 ? "Play runs this title's self-extracting archive or installer in the Wine desktop. Once it has finished, Madeira switches Play to the game's own program."
                 : "The game starts its own program in Wine. If Madeira picked the wrong program, change it in Launch.")
        }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                dmm.uninstall(id)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings and web sign-in

struct DMMSettingsSection: View {
    var open: (SettingsSheet) -> Void
    @ObservedObject private var dmm = DMMLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if dmm.signedIn {
                LabeledContent("Signed in as", value: dmm.accountName ?? "FANZA / DMM")
                Button("Sign out of FANZA / DMM", role: .destructive) { confirmSignOut = true }
                    .storeAsk(confirmSignOut) { confirmSignOut = false }
                    .padRow("dmm-sign-out") { confirmSignOut = true }
            } else {
                Button { open(.dmmSignIn) } label: { Label("Sign in to FANZA / DMM", systemImage: "person.crop.circle.badge.plus") }
                    .padRow("dmm-sign-in") { open(.dmmSignIn) }
            }
        } header: {
            Text("FANZA / DMM")
        } footer: {
            Text("Madeira signs in through FANZA / DMM's own login page so you can complete any verification, age check, or two-factor step directly. Session cookies stay in this device's Keychain for this device only; installed games stay and still play after signing out. Note: FANZA / DMM Games may require a Japan region network or VPN.")
        }
        .onAppear { dmm.start() }
        .confirmationDialog("Sign out of FANZA / DMM?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { dmm.signOut() }
        }
    }
}

typealias DMMSettingsPage = DMMSettingsSection

struct DMMSignInView: View {
    @ObservedObject private var dmm = DMMLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var site: DMMSite = .fanza
    @State private var reload = 0
    @State private var captureTrigger = 0
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if dmm.signedIn {
                    Form {
                        LabeledContent("Signed in as", value: dmm.accountName ?? "FANZA / DMM")
                        Button("Sign out", role: .destructive) { dmm.signOut() }
                    }
                } else {
                    VStack(spacing: 0) {
                        Picker("Site", selection: $site) {
                            Text("FANZA (dmm.co.jp)").tag(DMMSite.fanza)
                            Text("DMM (dmm.com)").tag(DMMSite.dmm)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        Text("Complete login, 2FA, or age confirmation directly below. If you see a region block (HTTP 403 / 801), connect via a Japan region network or VPN.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                        DMMLoginWebView(site: site, reload: reload, captureTrigger: captureTrigger) { cookies, manual in
                            submit(cookies: cookies, manual: manual)
                        }
                        .ignoresSafeArea(edges: .bottom)
                        .overlay {
                            if busy {
                                ProgressView("Signing in…").padding(20)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                            }
                        }
                    }
                }
            }
            .navigationTitle("FANZA / DMM").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !dmm.signedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("Complete sign-in", systemImage: "checkmark.circle") { captureTrigger += 1 }
                            Button("Reload", systemImage: "arrow.clockwise") { reload += 1 }
                        } label: { Label("More", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .alert("FANZA / DMM", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) { failure = nil }
            } message: { Text(failure ?? "") }
        }
    }

    private func submit(cookies: [DMMSessionCookie], manual: Bool) {
        guard !busy else { return }
        busy = true
        let chosenSite = site
        Task {
            do {
                try await dmm.signIn(cookies: cookies, site: chosenSite)
                busy = false
                dismiss()
            } catch {
                busy = false
                if manual {
                    failure = error.localizedDescription
                }
            }
        }
    }
}

/// WKWebView with FANZA / DMM's login page in a private (non-persistent) data store.
/// The player completes login, 2FA, CAPTCHA, and age verification directly; once they
/// land back on a post-login DMM/FANZA page, Madeira captures filtered session cookies.
struct DMMLoginWebView: UIViewRepresentable {
    var site: DMMSite
    var reload: Int
    var captureTrigger: Int
    var onCookies: ([DMMSessionCookie], Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCookies: onCookies) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: site.loginURL))
        context.coordinator.loadedSite = site
        context.coordinator.loadedReload = reload
        context.coordinator.lastCapture = captureTrigger
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onCookies = onCookies
        if context.coordinator.loadedSite != site || context.coordinator.loadedReload != reload {
            context.coordinator.loadedSite = site
            context.coordinator.loadedReload = reload
            view.load(URLRequest(url: site.loginURL))
        }
        if context.coordinator.lastCapture != captureTrigger {
            context.coordinator.lastCapture = captureTrigger
            context.coordinator.captureCookies(from: view, manual: true)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onCookies: ([DMMSessionCookie], Bool) -> Void
        var loadedSite: DMMSite = .fanza
        var loadedReload = 0
        var lastCapture = 0

        init(onCookies: @escaping ([DMMSessionCookie], Bool) -> Void) {
            self.onCookies = onCookies
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url, DMMFormat.isSignInReturnURL(url) else { return }
            captureCookies(from: webView, manual: false)
        }

        func captureCookies(from webView: WKWebView, manual: Bool) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] all in
                guard let self else { return }
                let mapped = all.map { cookie in
                    DMMSessionCookie(
                        name: cookie.name,
                        value: cookie.value,
                        domain: cookie.domain,
                        path: cookie.path,
                        expires: cookie.expiresDate,
                        secure: cookie.isSecure,
                        httpOnly: cookie.isHTTPOnly
                    )
                }
                let filtered = DMMFormat.filterCookies(mapped)
                guard manual || !filtered.isEmpty else { return }
                self.onCookies(filtered, manual)
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}

/// Authenticated private WKWebView download handoff for titles requiring interactive
/// confirmation on FANZA / DMM before a file download begins.
struct DMMInteractiveDownloadView: View {
    let productID: String
    let url: URL
    var onDownloaded: (URL, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cookies: [DMMSessionCookie]?
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let cookies {
                    DMMInteractiveWebView(
                        productID: productID,
                        url: url,
                        cookies: cookies,
                        onStatus: { statusMessage = $0 },
                        onDownloaded: onDownloaded
                    )
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) {
                        if let statusMessage {
                            Text(statusMessage)
                                .font(.caption)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(.regularMaterial, in: Capsule())
                                .padding(.bottom, 16)
                        }
                    }
                } else {
                    ProgressView("Preparing download page…")
                }
            }
            .navigationTitle("FANZA / DMM Download").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .task { cookies = await DMMLibrary.shared.currentCookies() }
        }
    }
}

private struct DMMInteractiveWebView: UIViewRepresentable {
    let productID: String
    let url: URL
    let cookies: [DMMSessionCookie]
    var onStatus: (String?) -> Void
    var onDownloaded: (URL, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(productID: productID, onStatus: onStatus, onDownloaded: onDownloaded)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator

        let store = config.websiteDataStore.httpCookieStore
        let filtered = DMMFormat.filterCookies(cookies)
        let group = DispatchGroup()
        for cookie in filtered {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: cookie.name,
                .value: cookie.value,
                .domain: cookie.domain,
                .path: cookie.path,
                .secure: "TRUE",
            ]
            if let exp = cookie.expires { props[.expires] = exp }
            if let httpCookie = HTTPCookie(properties: props) {
                group.enter()
                store.setCookie(httpCookie) { group.leave() }
            }
        }
        group.notify(queue: .main) {
            view.load(URLRequest(url: url))
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let productID: String
        var onStatus: (String?) -> Void
        var onDownloaded: (URL, String) -> Void
        private var destinationURL: URL?
        private var suggestedName: String?

        init(productID: String, onStatus: @escaping (String?) -> Void, onDownloaded: @escaping (URL, String) -> Void) {
            self.productID = productID
            self.onStatus = onStatus
            self.onDownloaded = onDownloaded
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
            DispatchQueue.main.async { self.onStatus("Downloading game archive…") }
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
            DispatchQueue.main.async { self.onStatus("Downloading game archive…") }
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            let safe = ItchLibrary.safeName(suggestedFilename.isEmpty ? "\(productID).zip" : suggestedFilename)
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dmm-handoff-\(UUID().uuidString)-\(safe)")
            destinationURL = dest
            suggestedName = safe
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let dest = destinationURL else { return }
            let name = suggestedName ?? "\(productID).zip"
            DispatchQueue.main.async {
                self.onStatus(nil)
                self.onDownloaded(dest, name)
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            DispatchQueue.main.async { self.onStatus(error.localizedDescription) }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
