// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// SwiftUI views for SteamGridDB artwork support, styled to match Madeira's
// NewLook / FluxLook design language and controller highlight navigation:
// - Settings › SteamGridDB Artwork (SteamGridDBSettingsPage)
// - Game details › SteamGridDB Artwork section (SteamGridDBGameSection)
// - Per-game Cover / Hero / Logo browser sheet (SteamGridDBPickerSheet)
// - Transparent title logo view for hero headers (LibraryLogoView)

import SwiftUI
import UIKit

// MARK: - Brand Palette & Logo Renderer

private enum SteamGridDBVisuals {
    static let accentBlue = Color(red: 0.17, green: 0.49, blue: 0.70)
    static let verifiedGreen = Color(red: 0.20, green: 0.65, blue: 0.42)
}

/// Renders a game's custom transparent SteamGridDB title logo (if set and readable),
/// falling back cleanly to the provided title text view.
struct LibraryLogoView<Fallback: View>: View {
    let entry: LibraryEntry
    var maxHeight: CGFloat = 72
    var maxWidth: CGFloat = 320
    var alignment: Alignment = .leading
    @ViewBuilder var fallback: () -> Fallback

    @State private var logoImage: UIImage?
    @State private var loadedFile: String?

    var body: some View {
        Group {
            if let name = entry.logoFile, let logoImage, loadedFile == name {
                Image(uiImage: logoImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: alignment)
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                    .accessibilityLabel(entry.title)
                    .accessibilityAddTraits(.isHeader)
            } else {
                fallback()
            }
        }
        .task(id: entry.logoFile ?? "") {
            guard let name = entry.logoFile, !name.isEmpty else {
                logoImage = nil
                loadedFile = nil
                return
            }
            let path = LibraryModel.artFileURL(named: name).path
            let decoded = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: path)
            }.value
            if !Task.isCancelled {
                logoImage = decoded
                loadedFile = decoded == nil ? nil : name
            }
        }
    }
}

private struct SteamGridDBStatusPill: View {
    let connected: Bool

    var body: some View {
        Label(
            connected ? L("Connected") : L("Add API Key"),
            systemImage: connected ? "checkmark.circle.fill" : "key.fill"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(connected ? SteamGridDBVisuals.verifiedGreen : .orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            (connected ? SteamGridDBVisuals.verifiedGreen : Color.orange).opacity(0.14),
            in: Capsule()
        )
    }
}

/// Subtle dark checkerboard background so white or dark transparent logos are always legible.
private struct SteamGridDBCheckerboard: View {
    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 12
            let light = Color.white.opacity(0.09)
            let dark = Color.black.opacity(0.32)
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            for row in 0..<rows {
                for col in 0..<cols {
                    let rect = CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                    context.fill(Path(rect), with: .color((row + col).isMultiple(of: 2) ? light : dark))
                }
            }
        }
        .background(Color(white: 0.14))
    }
}

// MARK: - Settings › SteamGridDB Artwork

/// Settings page (rendered inside SettingsPageView's Form) for managing the user's
/// personal SteamGridDB API key and NSFW artwork preference.
struct SteamGridDBSettingsPage: View {
    @ObservedObject private var settings = SteamGridDBSettings.shared
    @State private var apiKeyInput = ""
    @State private var verifying = false
    @State private var verifiedSuccess = false
    @State private var errorMessage: String?
    @State private var confirmRemove = false

    var body: some View {
        Group {
            headerSection
            apiKeySection
            optionsSection
        }
        .onAppear { settings.refreshKeyState() }
        .alert("Remove SteamGridDB API key?", isPresented: $confirmRemove) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Key", role: .destructive) {
                settings.clearKey()
                apiKeyInput = ""
                verifiedSuccess = false
                errorMessage = nil
            }
        } message: {
            Text("Artwork you already downloaded stays on this device. You can add a key again at any time.")
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 12) {
                NewLookBadge(symbol: "photo.on.rectangle.angled", color: SteamGridDBVisuals.accentBlue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("SteamGridDB Artwork").font(.headline)
                    Text("Browse community covers, wide hero banners, and transparent title logos for any game.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                SteamGridDBStatusPill(connected: settings.hasKey)
            }
            .padding(.vertical, 4)

            Link(destination: SteamGridDBAPI.preferencesURL) {
                HStack {
                    Label("Get your free API key on SteamGridDB", systemImage: "safari")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padRow("sgdb-get-key") {
                UIApplication.shared.open(SteamGridDBAPI.preferencesURL)
            }
        } footer: {
            Text("SteamGridDB requires your own free personal API key. Your key is stored only in this device's Keychain and is never synced or logged.")
        }
    }

    private var apiKeySection: some View {
        Section {
            SecureField(
                settings.hasKey ? L("Enter new API key to replace") : L("Paste your SteamGridDB API key"),
                text: $apiKeyInput
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textContentType(.password)
            .submitLabel(.done)
            .onSubmit { verifyAndSave() }

            Button {
                pasteFromClipboard()
            } label: {
                Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
            }
            .padRow("sgdb-paste") { pasteFromClipboard() }

            Button {
                verifyAndSave()
            } label: {
                HStack(spacing: 10) {
                    if verifying {
                        ProgressView()
                    } else if verifiedSuccess {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(SteamGridDBVisuals.verifiedGreen)
                    } else {
                        Image(systemName: "checkmark.shield")
                    }
                    Text(verifying ? L("Verifying Key…") : L("Save & Verify Key"))
                        .fontWeight(.semibold)
                }
            }
            .disabled(verifying || SteamGridDBAPI.sanitizeKey(apiKeyInput).isEmpty)
            .padRow("sgdb-save-verify", when: !verifying && !SteamGridDBAPI.sanitizeKey(apiKeyInput).isEmpty) {
                verifyAndSave()
            }

            if settings.hasKey {
                Button(role: .destructive) {
                    confirmRemove = true
                } label: {
                    Label("Remove Key", systemImage: "trash")
                }
                .padRow("sgdb-remove-key") { confirmRemove = true }
            }

            if verifiedSuccess {
                Label("API key verified and saved on this device.", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(SteamGridDBVisuals.verifiedGreen)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("API Key")
        }
    }

    private var optionsSection: some View {
        Section {
            Toggle("Include NSFW Artwork", isOn: $settings.includeNSFW)
                .padToggle("sgdb-nsfw", $settings.includeNSFW)
        } header: {
            Text("Content Filter")
        } footer: {
            Text("Off by default. Custom artwork is stored locally on this device and is never included in shared .madeirasetup exports.")
        }
    }

    private func pasteFromClipboard() {
        guard let pasted = UIPasteboard.general.string else { return }
        let cleaned = SteamGridDBAPI.sanitizeKey(pasted)
        if !cleaned.isEmpty {
            apiKeyInput = cleaned
            errorMessage = nil
            verifiedSuccess = false
        }
    }

    private func verifyAndSave() {
        let candidate = SteamGridDBAPI.sanitizeKey(apiKeyInput)
        guard !candidate.isEmpty, !verifying else { return }
        verifying = true
        verifiedSuccess = false
        errorMessage = nil

        Task {
            do {
                let valid = try await SteamGridDBAPI.shared.verifyKey(candidate)
                await MainActor.run {
                    verifying = false
                    if valid {
                        if settings.saveKey(candidate) {
                            apiKeyInput = ""
                            verifiedSuccess = true
                        } else {
                            errorMessage = L("Could not save the API key in this device's Keychain.")
                        }
                    } else {
                        errorMessage = SteamGridDBError.invalidAPIKey.localizedDescription
                    }
                }
            } catch {
                await MainActor.run {
                    verifying = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Game Details Artwork Section

/// Compact section on a game's detail page (NewLook) providing direct access to
/// SteamGridDB Artwork and a quick Reset Custom Artwork action when custom art is active.
struct SteamGridDBGameSection: View {
    @Binding var entry: LibraryEntry
    let openPicker: () -> Void
    let onResetAll: () -> Void
    @ObservedObject private var settings = SteamGridDBSettings.shared
    @State private var confirmReset = false

    private var activeSummary: String {
        var slots: [String] = []
        if entry.coverFile != nil { slots.append(L("Cover")) }
        if entry.heroFile != nil { slots.append(L("Hero")) }
        if entry.logoFile != nil { slots.append(L("Logo")) }
        if !slots.isEmpty { return slots.joined(separator: " · ") }
        return settings.hasKey ? L("Browse") : L("Add API Key")
    }

    var body: some View {
        if SteamGridDBSettings.enabled, entry.desktop != true {
            Section {
                Button {
                    openPicker()
                } label: {
                    HStack(spacing: 12) {
                        NewLookBadge(symbol: "photo.on.rectangle.angled", color: SteamGridDBVisuals.accentBlue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SteamGridDB Artwork").foregroundStyle(.primary)
                            Text("Set custom cover, wide hero banner, and title logo.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        Text(activeSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .padItem("gp-sgdb", cornerRadius: 12, inset: -6) { openPicker() }

                if entry.hasCustomArtwork {
                    Button(role: .destructive) {
                        confirmReset = true
                    } label: {
                        Label("Reset Custom Artwork", systemImage: "arrow.counterclockwise")
                    }
                    .padItem("gp-sgdb-reset", cornerRadius: 12, inset: -6) { confirmReset = true }
                    .confirmationDialog(
                        "Reset custom artwork for \(entry.title)?",
                        isPresented: $confirmReset,
                        titleVisibility: .visible
                    ) {
                        Button("Reset Custom Artwork", role: .destructive) { onResetAll() }
                    } message: {
                        Text("Removes custom cover, hero, and logo files and restores default artwork.")
                    }
                }
            } header: {
                Text("Artwork")
            }
        }
    }
}

// MARK: - Per-Game SteamGridDB Picker Sheet

struct SteamGridDBPickerSheet: View {
    @Binding var entry: LibraryEntry
    var onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = SteamGridDBSettings.shared

    // Inline API key onboarding state (used when no key is stored yet)
    @State private var setupKeyInput = ""
    @State private var setupVerifying = false
    @State private var setupError: String?

    // Game search & selection
    @State private var searchQuery: String = ""
    @State private var matchedGames: [SGDBGame] = []
    @State private var selectedGame: SGDBGame?
    @State private var searchingGames = false
    @State private var searchError: String?

    // Asset browsing & application
    @State private var selectedKind: SGDBAssetKind = .grid
    @State private var assets: [SGDBAsset] = []
    @State private var loadingAssets = false
    @State private var assetsError: String?
    @State private var applyingAssetID: Int?
    @State private var appliedAssetIDs: [SGDBAssetKind: Int] = [:]
    @State private var bannerFeedback: String?

    var body: some View {
        NavigationStack {
            Group {
                if settings.hasKey {
                    browserContent
                } else {
                    inlineAPIKeySetup
                }
            }
            .navigationTitle("SteamGridDB Artwork")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            settings.refreshKeyState()
            if searchQuery.isEmpty { searchQuery = entry.title }
        }
        .task(id: settings.hasKey) {
            guard settings.hasKey else { return }
            await autoResolveInitialGame()
        }
    }

    // MARK: Inline API Key Setup

    private var inlineAPIKeySetup: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "key.fill", color: SteamGridDBVisuals.accentBlue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Connect SteamGridDB").font(.headline)
                        Text("Enter your free personal SteamGridDB API key to browse covers, heroes, and logos right here.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)

                Link(destination: SteamGridDBAPI.preferencesURL) {
                    HStack {
                        Label("Get your free API key", systemImage: "safari")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padRow("sgdb-inline-link") {
                    UIApplication.shared.open(SteamGridDBAPI.preferencesURL)
                }
            } footer: {
                Text("Stored only in this device's Keychain (never synced or logged).")
            }

            Section {
                SecureField("Paste your SteamGridDB API key", text: $setupKeyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.password)
                    .submitLabel(.done)
                    .onSubmit { verifyInlineKey() }

                Button {
                    if let pasted = UIPasteboard.general.string {
                        let cleaned = SteamGridDBAPI.sanitizeKey(pasted)
                        if !cleaned.isEmpty {
                            setupKeyInput = cleaned
                            setupError = nil
                        }
                    }
                } label: {
                    Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                }
                .padRow("sgdb-inline-paste") {
                    if let pasted = UIPasteboard.general.string {
                        let cleaned = SteamGridDBAPI.sanitizeKey(pasted)
                        if !cleaned.isEmpty {
                            setupKeyInput = cleaned
                            setupError = nil
                        }
                    }
                }

                Button {
                    verifyInlineKey()
                } label: {
                    HStack(spacing: 10) {
                        if setupVerifying {
                            ProgressView()
                        } else {
                            Image(systemName: "checkmark.shield.fill")
                        }
                        Text(setupVerifying ? L("Verifying Key…") : L("Save & Verify Key"))
                            .fontWeight(.semibold)
                    }
                }
                .disabled(setupVerifying || SteamGridDBAPI.sanitizeKey(setupKeyInput).isEmpty)
                .padRow("sgdb-inline-save", when: !setupVerifying && !SteamGridDBAPI.sanitizeKey(setupKeyInput).isEmpty) {
                    verifyInlineKey()
                }

                if let setupError {
                    Label(setupError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("API Key")
            }
        }
        .modifier(PadSettingsForm())
    }

    private func verifyInlineKey() {
        let candidate = SteamGridDBAPI.sanitizeKey(setupKeyInput)
        guard !candidate.isEmpty, !setupVerifying else { return }
        setupVerifying = true
        setupError = nil

        Task {
            do {
                let valid = try await SteamGridDBAPI.shared.verifyKey(candidate)
                await MainActor.run {
                    setupVerifying = false
                    if valid {
                        if settings.saveKey(candidate) {
                            setupKeyInput = ""
                        } else {
                            setupError = L("Could not save the API key in this device's Keychain.")
                        }
                    } else {
                        setupError = SteamGridDBError.invalidAPIKey.localizedDescription
                    }
                }
            } catch {
                await MainActor.run {
                    setupVerifying = false
                    setupError = error.localizedDescription
                }
            }
        }
    }

    // MARK: Artwork Browser

    private var browserContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                searchBar
                if searchingGames {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Searching SteamGridDB…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                } else if let searchError {
                    errorBanner(searchError)
                } else if !matchedGames.isEmpty {
                    gameMatchSelector
                }

                controlsBar
                slotStatusBar

                if let bannerFeedback {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(SteamGridDBVisuals.verifiedGreen)
                        Text(bannerFeedback)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                    .padding(12)
                    .background(SteamGridDBVisuals.verifiedGreen.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 16)
                }

                assetGridSection
            }
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onChange(of: selectedKind) { _, _ in
            Task { await loadAssetsForSelectedGame() }
        }
        .onChange(of: settings.includeNSFW) { _, _ in
            Task { await loadAssetsForSelectedGame() }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search game title on SteamGridDB", text: $searchQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { Task { await searchByTitle() } }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button("Search") {
                Task { await searchByTitle() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searchingGames)
            .padItem("sgdb-search-btn", cornerRadius: 12) {
                Task { await searchByTitle() }
            }
        }
        .padding(.horizontal, 16)
    }

    private var gameMatchSelector: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Matched Games")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(matchedGames) { game in
                        let isSelected = selectedGame?.id == game.id
                        Button {
                            selectedGame = game
                            Task { await loadAssetsForSelectedGame() }
                        } label: {
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(game.name)
                                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                        if game.verified == true {
                                            Image(systemName: "checkmark.seal.fill")
                                                .font(.caption2)
                                                .foregroundStyle(isSelected ? .white : SteamGridDBVisuals.accentBlue)
                                        }
                                    }
                                    if let year = game.releaseYear {
                                        Text(String(year))
                                            .font(.caption2)
                                            .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .foregroundStyle(isSelected ? .white : .primary)
                            .background(
                                isSelected ? SteamGridDBVisuals.accentBlue : Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(isSelected ? Color.clear : Color.primary.opacity(0.1), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .padItem("sgdb-game-\(game.id)", cornerRadius: 12) {
                            selectedGame = game
                            Task { await loadAssetsForSelectedGame() }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var controlsBar: some View {
        VStack(spacing: 10) {
            Picker("Artwork Type", selection: $selectedKind) {
                Text("Cover").tag(SGDBAssetKind.grid)
                Text("Hero").tag(SGDBAssetKind.hero)
                Text("Logo").tag(SGDBAssetKind.logo)
            }
            .pickerStyle(.segmented)

            HStack {
                Toggle("Include NSFW", isOn: $settings.includeNSFW)
                    .font(.subheadline)
                    .toggleStyle(.switch)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var slotStatusBar: some View {
        let hasCurrentSlot = currentSlotFile(for: selectedKind) != nil
        if hasCurrentSlot || entry.hasCustomArtwork {
            HStack(spacing: 10) {
                if hasCurrentSlot {
                    Button(role: .destructive) {
                        resetSlot(selectedKind)
                    } label: {
                        Label(resetSlotLabel(for: selectedKind), systemImage: "arrow.counterclockwise")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .padItem("sgdb-reset-slot", cornerRadius: 10) {
                        resetSlot(selectedKind)
                    }
                }
                if entry.hasCustomArtwork {
                    Button(role: .destructive) {
                        resetAllSlots()
                    } label: {
                        Text("Reset All")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .padItem("sgdb-reset-all", cornerRadius: 10) {
                        resetAllSlots()
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private var assetGridSection: some View {
        if loadingAssets {
            HStack {
                Spacer()
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Loading \(selectedKind.title.lowercased()) artwork…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 48)
                Spacer()
            }
        } else if let assetsError {
            errorBanner(assetsError)
        } else if selectedGame == nil {
            emptyState(
                symbol: "magnifyingglass",
                title: "Search for a game",
                message: "Type a title above to find covers, heroes, and logos on SteamGridDB."
            )
        } else if assets.isEmpty {
            emptyState(
                symbol: "photo.on.rectangle",
                title: "No \(selectedKind.title.lowercased()) artwork found",
                message: "Try another matched game above, switch artwork tabs, or search a different title."
            )
        } else {
            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(assets) { asset in
                    assetCard(asset)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var gridColumns: [GridItem] {
        switch selectedKind {
        case .grid:
            return [GridItem(.adaptive(minimum: 145, maximum: 220), spacing: 12)]
        case .hero:
            return [GridItem(.adaptive(minimum: 290, maximum: 520), spacing: 12)]
        case .logo:
            return [GridItem(.adaptive(minimum: 165, maximum: 280), spacing: 12)]
        }
    }

    private func assetCard(_ asset: SGDBAsset) -> some View {
        let isApplying = applyingAssetID == asset.id
        let isApplied = appliedAssetIDs[selectedKind] == asset.id

        return Button {
            Task { await applyAsset(asset) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    switch selectedKind {
                    case .grid:
                        Color(uiColor: .tertiarySystemFill)
                        thumbnailView(for: asset, fit: false)
                    case .hero:
                        Color(uiColor: .tertiarySystemFill)
                        thumbnailView(for: asset, fit: false)
                    case .logo:
                        SteamGridDBCheckerboard()
                        thumbnailView(for: asset, fit: true)
                            .padding(12)
                    }

                    if isApplying {
                        Color.black.opacity(0.45)
                        ProgressView().tint(.white)
                    } else if isApplied {
                        Color.black.opacity(0.25)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white, SteamGridDBVisuals.verifiedGreen)
                            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                    }
                }
                .aspectRatio(cardAspectRatio, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isApplied ? SteamGridDBVisuals.verifiedGreen : Color.primary.opacity(0.12),
                            lineWidth: isApplied ? 2.5 : 0.5
                        )
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if let dims = asset.dimensionsText {
                            Text(dims)
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        if let style = asset.styleLabel {
                            Text(style)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if asset.nsfw == true {
                            Text("NSFW")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.orange)
                        }
                    }
                    if let author = asset.author?.name, !author.isEmpty {
                        Text("by \(author)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(6)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(applyingAssetID != nil)
        .padItem("sgdb-asset-\(asset.id)", cornerRadius: 14) {
            Task { await applyAsset(asset) }
        }
    }

    private var cardAspectRatio: CGFloat {
        switch selectedKind {
        case .grid: return 2.0 / 3.0
        case .hero: return 16.0 / 5.0
        case .logo: return 16.0 / 9.0
        }
    }

    @ViewBuilder
    private func thumbnailView(for asset: SGDBAsset, fit: Bool) -> some View {
        if let url = asset.thumbURL ?? asset.assetURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    if fit {
                        image.resizable().scaledToFit()
                    } else {
                        image.resizable().scaledToFill()
                    }
                case .failure:
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                default:
                    ProgressView()
                }
            }
        } else {
            Image(systemName: "photo")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func emptyState(symbol: String, title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
    }

    // MARK: Actions & Loading

    private func currentSlotFile(for kind: SGDBAssetKind) -> String? {
        switch kind {
        case .grid: return entry.coverFile
        case .hero: return entry.heroFile
        case .logo: return entry.logoFile
        }
    }

    private func resetSlotLabel(for kind: SGDBAssetKind) -> String {
        switch kind {
        case .grid: return L("Reset Cover")
        case .hero: return L("Reset Hero")
        case .logo: return L("Reset Logo")
        }
    }

    private func autoResolveInitialGame() async {
        searchingGames = true
        searchError = nil
        var combined: [SGDBGame] = []

        if let steamID = entry.steamAppID ?? entry.steamID {
            do {
                if let direct = try await SteamGridDBAPI.shared.game(bySteamAppID: steamID) {
                    combined.append(direct)
                }
            } catch {
                // Non-fatal: fall through to title autocomplete search below.
                searchError = error.localizedDescription
            }
        }

        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            do {
                let searched = try await SteamGridDBAPI.shared.searchGames(term: title)
                searchError = nil
                for game in searched where !combined.contains(where: { $0.id == game.id }) {
                    combined.append(game)
                }
            } catch {
                if combined.isEmpty {
                    searchError = error.localizedDescription
                }
            }
        }

        searchingGames = false
        matchedGames = combined
        selectedGame = combined.first
        await loadAssetsForSelectedGame()
    }

    private func searchByTitle() async {
        let term = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searchingGames = true
        searchError = nil
        do {
            let results = try await SteamGridDBAPI.shared.searchGames(term: term)
            searchingGames = false
            matchedGames = results
            selectedGame = results.first
            await loadAssetsForSelectedGame()
        } catch {
            searchingGames = false
            searchError = error.localizedDescription
        }
    }

    private func loadAssetsForSelectedGame() async {
        guard let game = selectedGame else {
            assets = []
            assetsError = nil
            return
        }
        loadingAssets = true
        assetsError = nil
        do {
            let fetched = try await SteamGridDBAPI.shared.fetchAssets(
                gameID: game.id,
                kind: selectedKind,
                includeNSFW: settings.includeNSFW
            )
            loadingAssets = false
            assets = fetched
        } catch {
            loadingAssets = false
            assets = []
            assetsError = error.localizedDescription
        }
    }

    private func applyAsset(_ asset: SGDBAsset) async {
        guard let url = asset.assetURL else {
            assetsError = SteamGridDBError.invalidURL.localizedDescription
            return
        }
        let kind = selectedKind
        applyingAssetID = asset.id
        assetsError = nil
        bannerFeedback = nil

        do {
            let normalized = try await SteamGridDBAPI.shared.downloadArtwork(from: url, kind: kind)
            _ = try LibraryModel.shared.applyCustomArtwork(normalized, kind: kind, assetID: asset.id, to: &entry)
            applyingAssetID = nil
            appliedAssetIDs[kind] = asset.id
            bannerFeedback = "\(kind.title) updated for \(entry.title)."
            onChanged()
        } catch {
            applyingAssetID = nil
            assetsError = error.localizedDescription
        }
    }

    private func resetSlot(_ kind: SGDBAssetKind) {
        LibraryModel.shared.clearCustomArtwork(kind: kind, from: &entry)
        appliedAssetIDs[kind] = nil
        bannerFeedback = "\(kind.title) reset to default."
        onChanged()
    }

    private func resetAllSlots() {
        LibraryModel.shared.clearCustomArtwork(kind: nil, from: &entry)
        appliedAssetIDs.removeAll()
        bannerFeedback = L("Custom artwork reset to default.")
        onChanged()
    }
}
