// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// The library's JAST USA section, a game's download sheet, its Game details section,
// Settings › JAST USA, and the sign-in sheet.

struct JASTItem: Identifiable {
    let id: Int
    var title: String
    var cover: URL?
    var owned: JASTOwnedGame?
    var installed: JASTInstalledGame?
}

enum JASTGamesRules {
    @MainActor static func items(_ jast: JASTLibrary, search: String) -> [JASTItem] {
        var items: [Int: JASTItem] = [:]
        for game in jast.owned {
            items[game.id] = JASTItem(id: game.id, title: game.title, cover: game.cover, owned: game)
        }
        for (id, record) in jast.installed {
            items[id, default: JASTItem(id: id, title: record.title)].installed = record
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.values
            .filter {
                query.isEmpty
                    || $0.title.localizedCaseInsensitiveContains(query)
                    || ($0.owned?.productCode.localizedCaseInsensitiveContains(query) == true)
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryModel {
    func jastEntry(_ game: JASTInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.jastGameID == game.gameID }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.jastGameID = game.gameID
        entry.folderBytes = game.installBytes
        return entry
    }
}

// MARK: - Library section

struct JASTGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    let open: (LibraryEntry) -> Void
    @ObservedObject private var jast = JASTLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideJAST") private var hidden = false
    @AppStorage("madeiraJASTShowUninstalled") private var showUninstalled = true
    @AppStorage("madeiraNewLookJASTShowInstalled") private var showInstalled = false
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = JASTGamesRules.items(jast, search: search)
        let mine = items.filter { $0.installed != nil || jast.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && jast.downloads[$0.id] == nil }
        let top = mine.filter { jast.downloads[$0.id] != nil }
        let folded = mine.filter { jast.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "JAST USA", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if jast.refreshing { ProgressView().accessibilityLabel("Refreshing JAST USA library") }
            }
            if !(hidden && collapsible) {
                if !jast.signedIn {
                    Button { sheets.jastSignIn = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sign in to JAST USA").font(.headline)
                                Text("See the Windows games you bought on JAST USA here and install them without leaving Madeira.")
                                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.padding(14)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.buttonStyle(.plain)
                        .padItem("signin:jast", cornerRadius: 16) { sheets.jastSignIn = true }
                }
                if !top.isEmpty {
                    LibraryCells(items: top, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if jast.signedIn && !jast.refreshing && others.isEmpty && folded.isEmpty && search.isEmpty {
                    Text(jast.libraryUpdated == nil ? "Pull down to load your JAST USA library."
                         : "No Windows games found in this JAST USA account.")
                        .foregroundStyle(.secondary)
                }
                if jast.signedIn && !others.isEmpty {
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
                        .padItem("jast-not-installed", cornerRadius: 16) { showUninstalled.toggle() }
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
                if !folded.isEmpty {
                    let only = top.isEmpty && !(jast.signedIn && !others.isEmpty)
                    NewLookInstalledHeader(id: "jast-installed", count: folded.count, open: only ? nil : $showInstalled)
                    if only || showInstalled {
                        LibraryCells(items: folded, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(JASTSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: JASTItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, jast.downloads[item.id] == nil {
                open(library.jastEntry(installed))
            } else {
                sheets.jastGame = .init(id: item.id)
            }
        } label: { JASTGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list, pad: "jast:\(item.id)")
    }
}

struct JASTSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var jast = JASTLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
                .onAppear { if JASTLibrary.enabled { jast.start(); jast.reconcileSession() } }
                .onChange(of: scenePhase) { _, phase in if phase == .active && JASTLibrary.enabled { jast.reconcileSession() } }
                .sheet(item: $sheets.jastGame) { selection in
                    JASTGameSheet(gameID: selection.id) { entry in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                    }
                }
                .sheet(isPresented: $sheets.jastSignIn) { JASTSignInView().storePadSheet() }
                .storeAsk(jast.error != nil) { jast.error = nil }
                .alert("JAST USA", isPresented: Binding(get: { jast.error != nil }, set: { if !$0 { jast.error = nil } })) {
                    Button("OK", role: .cancel) { jast.error = nil }
                } message: { Text(jast.error ?? "") }
        } else {
            content
        }
    }
}

struct JASTGameArtwork: View {
    let item: JASTItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.jastGameID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else if LibraryCachedArtwork.enabled {
            LibraryCachedArtwork(source: .store("jast", "\(item.id)", item.cover))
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

struct JASTGameCell: View {
    let item: JASTItem
    var list = false
    var dense = false
    @ObservedObject private var jast = JASTLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = jast.downloads[item.id]
        let entry = library.entries.first { $0.jastGameID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    JASTGameArtwork(item: item).frame(width: 44, height: 33).clipShape(RoundedRectangle(cornerRadius: 5))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    JASTGameArtwork(item: item).frame(width: 76, height: 57)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let download { JASTDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    JASTGameArtwork(item: item).aspectRatio(460.0 / 215.0, contentMode: .fit)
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

    @ViewBuilder private func pills(_ download: JASTLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(JASTDownloadStatus.state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry, note: jast.updateAvailable(item.id) ? "Update" : item.installed?.setup != nil ? "Installer" : nil)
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

    @ViewBuilder private func overlay(_ download: JASTLibrary.Download?) -> some View {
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

private func jastBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

struct JASTDownloadStatus: View {
    let download: JASTLibrary.Download

    static func state(_ download: JASTLibrary.Download) -> String {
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
        case .queued: return "Waiting for the other JAST USA download to finish…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing: return "Requesting download link from JAST USA…"
            case .unpacking: return p.totalBytes > 0 ? "Unpacking… \(Int(p.fraction * 100))%" : "Unpacking…"
            case .downloading:
                var parts: [String] = []
                if p.totalBytes > 0 {
                    parts.append("\(Int(p.fraction * 100))%")
                    parts.append("\(jastBytes(p.doneBytes)) of \(jastBytes(p.totalBytes))")
                } else {
                    parts.append(jastBytes(p.doneBytes))
                }
                if p.bytesPerSecond > 0 {
                    parts.append("\(jastBytes(UInt64(p.bytesPerSecond)))/s")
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

struct JASTGameSheet: View {
    let gameID: Int
    var open: (LibraryEntry) -> Void
    @ObservedObject private var jast = JASTLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false
    @State private var pickedLinkID: Int?

    var body: some View {
        let item = JASTGamesRules.items(jast, search: "").first { $0.id == gameID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            JASTGameArtwork(item: item).frame(width: 152, height: 100).clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title3.bold())
                                primaryAction(item)
                            }
                        }.padding(.vertical, 16)
                    }
                    if let record = item.installed, record.setup != nil, jast.downloads[gameID] == nil {
                        Section("Installer") {
                            Text("This game comes with an installer. Run installer starts it in the Wine desktop into the game's folder. When it closes, leave the session: Madeira finds the game it installed, and from then on Play starts the game.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let download = jast.downloads[gameID] {
                        Section("Download") {
                            JASTDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                        }
                    }
                    Section {
                        if item.installed == nil {
                            switch jast.choices[gameID] {
                            case .entries(let entries):
                                let gameLinks = entries.filter { $0.kind == .game }
                                if gameLinks.count > 1 {
                                    Picker("Package", selection: Binding(
                                        get: { pickedLinkID ?? jast.primaryDownload(for: gameID)?.gameLinkID ?? gameLinks[0].gameLinkID },
                                        set: { pickedLinkID = $0 }
                                    )) {
                                        ForEach(gameLinks) { entry in
                                            Text(entry.version.isEmpty ? entry.label : "\(entry.label) (\(entry.version))").tag(entry.gameLinkID)
                                        }
                                    }
                                } else if let primary = gameLinks.first {
                                    LabeledContent("Package", value: primary.label)
                                    if !primary.version.isEmpty { LabeledContent("Version", value: primary.version) }
                                }
                            case .unavailable(let reason):
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            case nil:
                                if jast.signedIn { LabeledContent("Windows package") { ProgressView() } }
                            }
                        }
                        if let freeSpace {
                            LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file))
                        }
                        if let url = item.owned?.storeURL {
                            Link(destination: url) { Label("Store page", systemImage: "safari") }
                        }
                        Text("Games download directly from JAST USA with your account into C:\\JAST. Keep Madeira open while it downloads: in the background iOS allows only a short time, then the download pauses and continues when you return.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your JAST USA library and try again."))
                }
            }
            .navigationTitle("JAST USA").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: jast.downloads[gameID]?.state) { freeSpace = ItchLibrary.freeSpace(at: URL.documentsDirectory) }
            .task(id: gameID) { await jast.loadChoice(gameID) }
            .confirmationDialog("Cancel this download? What was downloaded is deleted.", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { jast.cancel(gameID) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func primaryAction(_ item: JASTItem) -> some View {
        if let download = jast.downloads[gameID] {
            switch download.state {
            case .active, .queued:
                Button { jast.pause(gameID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { jast.install(gameID, linkID: pickedLinkID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { jast.install(gameID, linkID: pickedLinkID) } label: { steamActionLabel("Try again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.jastEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: installed.setup != nil ? "shippingbox.fill" : "play.fill")
                    Text(installed.setup != nil ? "Run installer" : "Open").fontWeight(.semibold)
                }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            Button { jast.install(gameID, linkID: pickedLinkID) } label: {
                steamActionLabel(jast.hasPartialDownload(gameID) ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!jast.signedIn)
        }
    }
}

// MARK: - Game details

struct JASTEntrySection: View {
    @Binding var entry: LibraryEntry
    var uninstalled: () -> Void
    @ObservedObject private var jast = JASTLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let id = entry.jastGameID ?? 0
        let record = jast.installed[id]
        let download = jast.downloads[id]
        Section {
            if !jast.signedIn {
                Text("Sign in to JAST USA in Settings › JAST USA to update this game. Installed games play without a sign-in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let download {
                JASTDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { jast.pause(id) }.padRow("jast-pause-download") { jast.pause(id) }
                case .paused, .failed: Button("Resume download") { jast.install(id) }.padRow("jast-resume-download") { jast.install(id) }
                }
            } else if jast.updateAvailable(id) {
                Button { jast.install(id) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!jast.signedIn)
                    .padRow("jast-update", when: jast.signedIn) { jast.install(id) }
            }
            if let record {
                if !record.version.isEmpty { LabeledContent("Version", value: record.version) }
                LabeledContent(record.setup != nil ? "Installer" : "Program", value: record.launchExe)
            }
            LabeledContent("JAST USA game ID", value: "\(id)")
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .storeAsk(confirmUninstall) { confirmUninstall = false }
                    .padRow("jast-uninstall") { confirmUninstall = true }
            }
        } header: {
            Text("JAST USA")
        } footer: {
            Text(record?.setup != nil
                 ? "Play runs this game's installer in the Wine desktop. Once it has installed the game, Madeira switches Play to the game's own program."
                 : "The game starts its own program in Wine. If Madeira picked the wrong program, change it in Launch.")
        }
        .task(id: id) { await jast.loadChoice(id, force: true) }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                jast.uninstall(id)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings and sign-in

struct JASTSettingsSection: View {
    var open: (SettingsSheet) -> Void
    @ObservedObject private var jast = JASTLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if jast.signedIn {
                LabeledContent("Signed in as", value: jast.accountName ?? "JAST USA account")
                Button("Sign out of JAST USA", role: .destructive) { confirmSignOut = true }
                    .storeAsk(confirmSignOut) { confirmSignOut = false }
                    .padRow("jast-sign-out") { confirmSignOut = true }
            } else {
                Button { open(.jastSignIn) } label: { Label("Sign in to JAST USA", systemImage: "person.crop.circle.badge.plus") }
                    .padRow("jast-sign-in") { open(.jastSignIn) }
            }
        } header: {
            Text("JAST USA")
        } footer: {
            Text("Madeira signs in with JAST USA's API and keeps only the session refresh token in this device's Keychain (never your password). Installed games stay and still play after signing out.")
        }
        .onAppear { jast.start() }
        .confirmationDialog("Sign out of JAST USA?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { jast.signOut() }
        }
    }
}

struct JASTSignInView: View {
    @ObservedObject private var jast = JASTLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if jast.signedIn {
                    Section {
                        LabeledContent("Signed in as", value: jast.accountName ?? "JAST USA account")
                        Button("Sign out", role: .destructive) { jast.signOut() }
                    }
                } else {
                    Section {
                        TextField("Email", text: $email)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .onSubmit { submit() }
                    } footer: {
                        Text("Your email and password are sent directly to JAST USA to obtain a session token. Madeira never saves your password; only the session token stays in this device's Keychain.")
                    }
                    if let failure {
                        Section { Text(failure).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle("JAST USA").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if !jast.signedIn {
                    ToolbarItem(placement: .confirmationAction) {
                        if busy { ProgressView() } else {
                            Button("Sign in") { submit() }
                                .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                        }
                    }
                }
            }
        }
    }

    private func submit() {
        guard !busy, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !password.isEmpty else { return }
        busy = true
        failure = nil
        Task {
            do {
                try await jast.signIn(email: email, password: password)
                busy = false
                dismiss()
            } catch {
                busy = false
                failure = error.localizedDescription
            }
        }
    }
}
