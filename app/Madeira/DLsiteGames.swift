// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit
import WebKit

// The library's DLsite section, a work's download sheet, its Game details section,
// Settings › DLsite, and the interactive WKWebView sign-in sheet.

/// One work in the DLsite section: owned, installed by Madeira, or both.
struct DLsiteItem: Identifiable {
    let id: String
    var title: String
    var cover: URL?
    var owned: DLsiteOwnedWork?
    var installed: DLsiteInstalledGame?
}

enum DLsiteGamesRules {
    @MainActor static func items(_ dlsite: DLsiteLibrary, search: String) -> [DLsiteItem] {
        var items: [String: DLsiteItem] = [:]
        for work in dlsite.owned {
            items[work.id] = DLsiteItem(id: work.id, title: work.title, cover: work.cover, owned: work)
        }
        for (id, record) in dlsite.installed {
            items[id, default: DLsiteItem(id: id, title: record.title)].installed = record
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
    func dlsiteEntry(_ game: DLsiteInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.dlsiteWorkID == game.workID }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.dlsiteWorkID = game.workID
        entry.folderBytes = game.installBytes
        return entry
    }
}

// MARK: - Library section

struct DLsiteGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    let open: (LibraryEntry) -> Void
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideDLsite") private var hidden = false
    @AppStorage("madeiraDLsiteShowUninstalled") private var showUninstalled = true
    @AppStorage("madeiraNewLookDLsiteShowInstalled") private var showInstalled = false
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = DLsiteGamesRules.items(dlsite, search: search)
        let mine = items.filter { $0.installed != nil || dlsite.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && dlsite.downloads[$0.id] == nil }
        let top = mine.filter { dlsite.downloads[$0.id] != nil }
        let folded = mine.filter { dlsite.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "DLsite", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if dlsite.refreshing { ProgressView().accessibilityLabel("Refreshing DLsite library") }
            }
            if !(hidden && collapsible) {
                if !dlsite.signedIn {
                    Button { sheets.dlsiteSignIn = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sign in to DLsite").font(.headline)
                                Text("See the Windows PC games you bought on DLsite here and install them directly in Madeira.")
                                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.padding(14)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.buttonStyle(.plain)
                        .padItem("signin:dlsite", cornerRadius: 16) { sheets.dlsiteSignIn = true }
                }
                if !top.isEmpty {
                    LibraryCells(items: top, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if dlsite.signedIn && !dlsite.refreshing && others.isEmpty && folded.isEmpty && search.isEmpty {
                    Text(dlsite.libraryUpdated == nil ? "Pull down to load your DLsite library."
                         : "No Windows PC games found in this DLsite account.")
                        .foregroundStyle(.secondary)
                }
                if dlsite.signedIn && !others.isEmpty {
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
                        .padItem("dlsite-not-installed", cornerRadius: 16) { showUninstalled.toggle() }
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
                if !folded.isEmpty {
                    let only = top.isEmpty && !(dlsite.signedIn && !others.isEmpty)
                    NewLookInstalledHeader(id: "dlsite-installed", count: folded.count, open: only ? nil : $showInstalled)
                    if only || showInstalled {
                        LibraryCells(items: folded, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(DLsiteSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: DLsiteItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, dlsite.downloads[item.id] == nil {
                open(library.dlsiteEntry(installed))
            } else {
                sheets.dlsiteGame = .init(id: item.id)
            }
        } label: { DLsiteGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list, pad: "dlsite:\(item.id)")
    }
}

struct DLsiteSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
                .onAppear { if DLsiteLibrary.enabled { dlsite.start(); dlsite.reconcileSession() } }
                .onChange(of: scenePhase) { _, phase in if phase == .active && DLsiteLibrary.enabled { dlsite.reconcileSession() } }
                .sheet(item: $sheets.dlsiteGame) { selection in
                    DLsiteGameSheet(workID: selection.id) { entry in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                    }
                }
                .sheet(isPresented: $sheets.dlsiteSignIn) { DLsiteSignInView().storePadSheet() }
                .storeAsk(dlsite.error != nil) { dlsite.error = nil }
                .alert("DLsite", isPresented: Binding(get: { dlsite.error != nil }, set: { if !$0 { dlsite.error = nil } })) {
                    Button("OK", role: .cancel) { dlsite.error = nil }
                } message: { Text(dlsite.error ?? "") }
        } else {
            content
        }
    }
}

struct DLsiteGameArtwork: View {
    let item: DLsiteItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.dlsiteWorkID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else if LibraryCachedArtwork.enabled {
            LibraryCachedArtwork(source: .store("dlsite", item.id, item.cover))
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

struct DLsiteGameCell: View {
    let item: DLsiteItem
    var list = false
    var dense = false
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = dlsite.downloads[item.id]
        let entry = library.entries.first { $0.dlsiteWorkID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    DLsiteGameArtwork(item: item).frame(width: 44, height: 33).clipShape(RoundedRectangle(cornerRadius: 5))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    DLsiteGameArtwork(item: item).frame(width: 76, height: 57)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let download { DLsiteDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    // DLsite main package art is 4:3 (560x420).
                    DLsiteGameArtwork(item: item).aspectRatio(4.0 / 3.0, contentMode: .fit)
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

    @ViewBuilder private func pills(_ download: DLsiteLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(DLsiteDownloadStatus.state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry, note: dlsite.updateAvailable(item.id) ? "Update" : item.installed?.setup != nil ? "Installer" : nil)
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

    @ViewBuilder private func overlay(_ download: DLsiteLibrary.Download?) -> some View {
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

private func dlsiteBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

struct DLsiteDownloadStatus: View {
    let download: DLsiteLibrary.Download

    static func state(_ download: DLsiteLibrary.Download) -> String {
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
        case .queued: return "Waiting for the other DLsite download to finish…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing: return "Preparing DLsite download…"
            case .unpacking: return p.totalBytes > 0 ? "Unpacking… \(Int(p.fraction * 100))%" : "Unpacking…"
            case .downloading:
                var parts: [String] = []
                if p.partCount > 1 { parts.append("Part \(p.partIndex)/\(p.partCount)") }
                if p.totalBytes > 0 {
                    parts.append("\(Int(p.fraction * 100))%")
                    parts.append("\(dlsiteBytes(p.doneBytes)) of \(dlsiteBytes(p.totalBytes))")
                } else {
                    parts.append(dlsiteBytes(p.doneBytes))
                }
                if p.bytesPerSecond > 0 {
                    parts.append("\(dlsiteBytes(UInt64(p.bytesPerSecond)))/s")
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

struct DLsiteGameSheet: View {
    let workID: String
    var open: (LibraryEntry) -> Void
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false
    @State private var copiedSerial: String?

    var body: some View {
        let item = DLsiteGamesRules.items(dlsite, search: "").first { $0.id == workID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            DLsiteGameArtwork(item: item).frame(width: 152, height: 114).clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title3.bold())
                                if let maker = item.owned?.maker {
                                    Text(maker).font(.subheadline).foregroundStyle(.secondary)
                                }
                                primaryAction(item)
                            }
                        }.padding(.vertical, 16)
                    }
                    if let record = item.installed, record.setup != nil, dlsite.downloads[workID] == nil {
                        Section("Installer") {
                            Text("This work uses a self-extracting archive or Windows installer. Run installer starts it in the Wine desktop into the game's folder. When it closes, leave the session: Madeira finds the game it unpacked, and from then on Play starts the game.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let download = dlsite.downloads[workID] {
                        Section("Download") {
                            DLsiteDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                        }
                    }
                    if case .ready(let plan)? = dlsite.plans[workID], !plan.serialNumbers.isEmpty {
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
                    Section {
                        LabeledContent("Product ID", value: item.id)
                        if let size = item.owned?.pcFileSize, size > 0 {
                            LabeledContent("Download size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        }
                        if case .ready(let plan)? = dlsite.plans[workID], plan.files.count > 1 {
                            LabeledContent("Archive parts", value: "\(plan.files.count)")
                        } else if case .unavailable(let reason)? = dlsite.plans[workID] {
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                        }
                        if let freeSpace {
                            LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file))
                        }
                        if let url = item.owned?.storeURL {
                            Link(destination: url) { Label("Store page", systemImage: "safari") }
                        }
                        Text("Games download directly from DLsite with your signed-in session into C:\\DLsite. Keep Madeira open while it downloads: in the background iOS allows only a short time, then the download pauses and continues when you return.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your DLsite library and try again."))
                }
            }
            .navigationTitle("DLsite").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: dlsite.downloads[workID]?.state) { freeSpace = ItchLibrary.freeSpace(at: URL.documentsDirectory) }
            .task(id: workID) { await dlsite.loadPlan(workID) }
            .confirmationDialog("Cancel this download? What was downloaded is deleted.", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { dlsite.cancel(workID) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func primaryAction(_ item: DLsiteItem) -> some View {
        if let download = dlsite.downloads[workID] {
            switch download.state {
            case .active, .queued:
                Button { dlsite.pause(workID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { dlsite.install(workID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { dlsite.install(workID) } label: { steamActionLabel("Try again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.dlsiteEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: installed.setup != nil ? "shippingbox.fill" : "play.fill")
                    Text(installed.setup != nil ? "Run installer" : "Open").fontWeight(.semibold)
                }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            Button { dlsite.install(workID) } label: {
                steamActionLabel(dlsite.hasPartialDownload(workID) ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!dlsite.signedIn)
        }
    }
}

// MARK: - Game details

struct DLsiteEntrySection: View {
    @Binding var entry: LibraryEntry
    var uninstalled: () -> Void
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let id = entry.dlsiteWorkID ?? ""
        let record = dlsite.installed[id]
        let download = dlsite.downloads[id]
        Section {
            if !dlsite.signedIn {
                Text("Sign in to DLsite in Settings › DLsite to check for updates. Installed games play without a sign-in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let download {
                DLsiteDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { dlsite.pause(id) }.padRow("dlsite-pause-download") { dlsite.pause(id) }
                case .paused, .failed: Button("Resume download") { dlsite.install(id) }.padRow("dlsite-resume-download") { dlsite.install(id) }
                }
            } else if dlsite.updateAvailable(id) {
                Button { dlsite.install(id) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!dlsite.signedIn)
                    .padRow("dlsite-update", when: dlsite.signedIn) { dlsite.install(id) }
            }
            if let record {
                if !record.version.isEmpty { LabeledContent("Release", value: record.version) }
                LabeledContent(record.setup != nil ? "Installer" : "Program", value: record.launchExe)
            }
            LabeledContent("DLsite product ID", value: id)
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .storeAsk(confirmUninstall) { confirmUninstall = false }
                    .padRow("dlsite-uninstall") { confirmUninstall = true }
            }
        } header: {
            Text("DLsite")
        } footer: {
            Text(record?.setup != nil
                 ? "Play runs this work's self-extracting archive or installer in the Wine desktop. Once it has finished, Madeira switches Play to the game's own program."
                 : "The game starts its own program in Wine. If Madeira picked the wrong program, change it in Launch.")
        }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                dlsite.uninstall(id)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings and web sign-in

struct DLsiteSettingsSection: View {
    var open: (SettingsSheet) -> Void
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if dlsite.signedIn {
                LabeledContent("Signed in as", value: dlsite.accountName ?? "DLsite account")
                Button("Sign out of DLsite", role: .destructive) { confirmSignOut = true }
                    .storeAsk(confirmSignOut) { confirmSignOut = false }
                    .padRow("dlsite-sign-out") { confirmSignOut = true }
            } else {
                Button { open(.dlsiteSignIn) } label: { Label("Sign in to DLsite", systemImage: "person.crop.circle.badge.plus") }
                    .padRow("dlsite-sign-in") { open(.dlsiteSignIn) }
            }
        } header: {
            Text("DLsite")
        } footer: {
            Text("Madeira signs in through DLsite's own login page so you can complete any verification or two-factor step directly. Session cookies stay in this device's Keychain for this device only; installed games stay and still play after signing out.")
        }
        .onAppear { dlsite.start() }
        .confirmationDialog("Sign out of DLsite?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { dlsite.signOut() }
        }
    }
}

struct DLsiteSignInView: View {
    @ObservedObject private var dlsite = DLsiteLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var reload = 0
    @State private var captureTrigger = 0
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if dlsite.signedIn {
                    Form {
                        LabeledContent("Signed in as", value: dlsite.accountName ?? "DLsite account")
                        Button("Sign out", role: .destructive) { dlsite.signOut() }
                    }
                } else {
                    DLsiteLoginWebView(reload: reload, captureTrigger: captureTrigger) { cookies, manual in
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
            .navigationTitle("DLsite").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !dlsite.signedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("Complete sign-in", systemImage: "checkmark.circle") { captureTrigger += 1 }
                            Button("Reload", systemImage: "arrow.clockwise") { reload += 1 }
                        } label: { Label("More", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .alert("DLsite", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) { failure = nil }
            } message: { Text(failure ?? "") }
        }
    }

    private func submit(cookies: [DLsiteSessionCookie], manual: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await dlsite.signIn(cookies: cookies)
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

/// WKWebView with DLsite's login page in a private (non-persistent) data store.
/// Once the player finishes signing in (including any captcha or 2FA) and lands back
/// on www.dlsite.com or play.dlsite.com, Madeira captures the DLsite session cookies.
struct DLsiteLoginWebView: UIViewRepresentable {
    var reload: Int
    var captureTrigger: Int
    var onCookies: ([DLsiteSessionCookie], Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCookies: onCookies) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: DLsiteAPI.signInURL))
        context.coordinator.loadedReload = reload
        context.coordinator.lastCapture = captureTrigger
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onCookies = onCookies
        if context.coordinator.loadedReload != reload {
            context.coordinator.loadedReload = reload
            context.coordinator.delivered = false
            view.load(URLRequest(url: DLsiteAPI.signInURL))
        }
        if context.coordinator.lastCapture != captureTrigger {
            context.coordinator.lastCapture = captureTrigger
            context.coordinator.captureCookies(from: view, manual: true)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onCookies: ([DLsiteSessionCookie], Bool) -> Void
        var loadedReload = 0
        var lastCapture = 0
        var delivered = false

        init(onCookies: @escaping ([DLsiteSessionCookie], Bool) -> Void) {
            self.onCookies = onCookies
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url, DLsiteFormat.isSignInReturnURL(url) else { return }
            captureCookies(from: webView, manual: false)
        }

        func captureCookies(from webView: WKWebView, manual: Bool) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] all in
                guard let self else { return }
                let mapped = all.map { cookie in
                    DLsiteSessionCookie(
                        name: cookie.name,
                        value: cookie.value,
                        domain: cookie.domain,
                        path: cookie.path,
                        expires: cookie.expiresDate,
                        secure: cookie.isSecure,
                        httpOnly: cookie.isHTTPOnly
                    )
                }
                let filtered = DLsiteFormat.filterCookies(mapped)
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
