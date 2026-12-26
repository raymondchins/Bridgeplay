// Epic Games library powered by Legendary and Bridgeplay's standalone WineCX runner.

import AppKit
import BridgeplayUI
import SwiftUI
import WebKit

struct EpicView: View {

    private enum Filter: String, CaseIterable, Identifiable {
        case all
        case installed

        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: String(localized: "All")
            case .installed: String(localized: "Installed")
            }
        }
    }

    private static let pageSize = 25

    @Environment(EpicModel.self) private var epic
    @State private var search = ""
    @State private var filter: Filter = .all
    @State private var authCode = ""
    @State private var showLoginSheet = false
    @State private var showManualCode = false
    @State private var page = 1

    private var filteredGames: [EpicGame] {
        let base = filter == .installed ? epic.games.filter(\.isInstalled) : epic.games
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.appName.localizedCaseInsensitiveContains(query)
        }
    }

    private var totalPages: Int {
        max(1, (filteredGames.count + Self.pageSize - 1) / Self.pageSize)
    }

    private var currentPage: Int {
        min(max(1, page), totalPages)
    }

    private var pagedGames: [EpicGame] {
        let games = filteredGames
        guard !games.isEmpty else { return [] }
        let start = (currentPage - 1) * Self.pageSize
        let end = min(start + Self.pageSize, games.count)
        return Array(games[start..<end])
    }

    var body: some View {
        Group {
            if !epic.hasLoaded && epic.isLoading {
                EpicSkeletonList()
            } else if epic.legendaryPath == nil {
                missingLegendaryView
            } else if !epic.isSignedIn {
                signInView
            } else if epic.games.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Epic Games"),
                    systemImage: "bag",
                    description: Text("Your Epic Games library is empty.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                libraryList
            }
        }
        .navigationTitle("Epic Games")
        .searchable(text: $search, placement: .toolbar)
        .onChange(of: search) { page = 1 }
        .onChange(of: filter) { page = 1 }
        .onChange(of: epic.games.count) { page = min(page, totalPages) }
        .safeAreaInset(edge: .bottom) { bottomBanner }
        .sheet(isPresented: $showLoginSheet) {
            EpicLoginSheet { code in
                showLoginSheet = false
                Task { await epic.signIn(code: code) }
            } onCancel: {
                showLoginSheet = false
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if epic.isLoading && epic.hasLoaded {
                    ProgressView()
                        .controlSize(.small)
                }

                if epic.isSignedIn {
                    Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") {
                        Task { await epic.signOut() }
                    }
                    .disabled(epic.isLoading || epic.activeInstall != nil || epic.runningAppName != nil || epic.syncingAppName != nil)
                }

                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await epic.refresh() }
                }
                .disabled(epic.isLoading)
            }
        }
        .task {
            if !epic.hasLoaded { await epic.refresh() }
        }
    }

    private var missingLegendaryView: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 36))
                .foregroundStyle(BP.fg3)
                .accessibilityHidden(true)
            Text("Install Legendary to use Epic Games")
                .font(BP.sans(16, .semibold))
                .foregroundStyle(BP.fg)
            Text("Bridgeplay uses Legendary, a free and open-source app, to sign in to Epic Games and download your games. It is a 15 MB download from Legendary's GitHub page.")
                .font(BP.sans(13))
                .foregroundStyle(BP.fg2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            if let status = epic.legendaryInstallStatus {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(status)
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg2)
                }
            } else {
                Button("Install Legendary") {
                    Task { await epic.installLegendary() }
                }
                .buttonStyle(.pillLarge)
                Button("Check Again") {
                    Task { await epic.refresh() }
                }
                .buttonStyle(.pillSecondary)
                .help("Use this if you installed Legendary yourself.")
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var signInView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.badge.key")
                .font(.system(size: 36))
                .foregroundStyle(BP.fg3)
                .accessibilityHidden(true)
            Text("Sign in to Epic Games")
                .font(BP.sans(16, .semibold))
                .foregroundStyle(BP.fg)
            Text("Sign in inside Bridgeplay to capture your Epic authorization automatically, or paste the code manually from your browser.")
                .font(BP.sans(13))
                .foregroundStyle(BP.fg2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Button("Sign In with Epic") {
                showLoginSheet = true
            }
            .buttonStyle(.pillLarge)
            .disabled(epic.isLoading)

            Button(showManualCode ? "Hide Manual Code" : "Or paste authorization code manually") {
                showManualCode.toggle()
            }
            .buttonStyle(.link)
            .font(BP.sans(12))

            if showManualCode {
                VStack(spacing: 10) {
                    Button("Open Epic Login in Browser") {
                        NSWorkspace.shared.open(LegendaryClient.epicLoginURL)
                    }
                    .buttonStyle(.pillSecondary)

                    HStack(spacing: 8) {
                        TextField("Authorization code", text: $authCode)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 280)

                        Button("Sign In") {
                            let code = authCode
                            authCode = ""
                            Task { await epic.signIn(code: code) }
                        }
                        .buttonStyle(.pillSecondary)
                        .disabled(authCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || epic.isLoading)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var libraryList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                HStack(spacing: 12) {
                    Picker("Filter", selection: $filter) {
                        ForEach(Filter.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 180)

                    if let account = epic.account {
                        Text("Signed in as \(account)")
                            .font(BP.sans(12))
                            .foregroundStyle(BP.fg3)
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        if !epic.cloudSavesEnabled {
                            ResetButton(title: String(localized: "Cloud Saves")) {
                                epic.cloudSavesEnabled = true
                            }
                        }

                        Toggle(
                            "Cloud Saves",
                            isOn: Binding(
                                get: { epic.cloudSavesEnabled },
                                set: { epic.cloudSavesEnabled = $0 }
                            )
                        )
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg2)
                    }

                    Text("\(epic.games.filter(\.isInstalled).count) installed · \(filteredGames.count) matching")
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg3)
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 2)

                if pagedGames.isEmpty {
                    if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView.search(text: search)
                            .padding(.top, 48)
                    } else {
                        ContentUnavailableView(
                            String(localized: "No Installed Games"),
                            systemImage: "square.and.arrow.down",
                            description: Text("Switch to All to browse and install games from your Epic library.")
                        )
                        .padding(.top, 48)
                    }
                } else {
                    ForEach(pagedGames) { game in
                        EpicGameRow(game: game)
                    }

                    if totalPages > 1 {
                        paginationBar
                            .padding(.top, 8)
                    }
                }
            }
            .padding(20)
        }
    }

    private var paginationBar: some View {
        let start = (currentPage - 1) * Self.pageSize + 1
        let end = min(currentPage * Self.pageSize, filteredGames.count)
        return HStack(spacing: 12) {
            Text("Showing \(start)–\(end) of \(filteredGames.count)")
                .font(BP.sans(12))
                .foregroundStyle(BP.fg3)

            Spacer(minLength: 0)

            Button("Previous") {
                page = max(1, currentPage - 1)
            }
            .buttonStyle(.pillSecondary)
            .disabled(currentPage <= 1)

            Text("Page \(currentPage) of \(totalPages)")
                .font(BP.sans(12, .medium))
                .foregroundStyle(BP.fg2)
                .monospacedDigit()

            Button("Next") {
                page = min(totalPages, currentPage + 1)
            }
            .buttonStyle(.pillSecondary)
            .disabled(currentPage >= totalPages)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(BP.raise, in: RoundedRectangle(cornerRadius: BP.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BP.radius, style: .continuous).strokeBorder(BP.line, lineWidth: 1))
    }

    @ViewBuilder
    private var bottomBanner: some View {
        if let install = epic.activeInstall {
            HStack(spacing: 12) {
                if let percent = install.percent {
                    let clamped = min(max(percent, 0), 100)
                    HStack(spacing: 8) {
                        GradientProgress(fraction: clamped / 100)
                            .frame(width: 140)
                        Text(verbatim: "\(Int(clamped.rounded()))%")
                            .font(BP.sans(12, .medium))
                            .foregroundStyle(BP.fg2)
                            .monospacedDigit()
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Installing \(install.title)")
                        .font(BP.sans(13, .semibold))
                    Text(install.statusLine)
                        .font(BP.sans(11))
                        .foregroundStyle(BP.fg2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button("Cancel") { epic.cancelInstall() }
                    .buttonStyle(.pillPlain)
                    .disabled(install.isCancelling)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(BP.raise)
            .overlay(alignment: .top) { Rectangle().fill(BP.line).frame(height: 1) }
        } else if let activity = epic.activityMessage {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(activity)
                    .font(BP.sans(12))
                    .foregroundStyle(BP.fg)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(BP.raise)
            .overlay(alignment: .top) { Rectangle().fill(BP.line).frame(height: 1) }
        } else if let error = epic.errorMessage {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(BP.red)
                    .accessibilityHidden(true)
                Text(error)
                    .font(BP.sans(12))
                    .foregroundStyle(BP.fg)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if let folder = epic.errorFolder {
                    Button("Reveal Game Folder") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder)
                    }
                    .buttonStyle(.pillSecondary)
                }
                Button("Dismiss") { epic.errorMessage = nil }
                    .buttonStyle(.pillSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(BP.raise)
            .overlay(alignment: .top) { Rectangle().fill(BP.line).frame(height: 1) }
        } else if let status = epic.statusMessage {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(BP.green)
                    .accessibilityHidden(true)
                Text(status)
                    .font(BP.sans(12))
                    .foregroundStyle(BP.fg)
                Spacer(minLength: 0)
                Button("Dismiss") { epic.statusMessage = nil }
                    .buttonStyle(.pillSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(BP.raise)
            .overlay(alignment: .top) { Rectangle().fill(BP.line).frame(height: 1) }
        }
    }
}

private struct EpicGameRow: View {

    let game: EpicGame
    @Environment(EpicModel.self) private var epic
    @State private var selectedBackend: EpicBackend = .d3dmetal
    @State private var retinaMode = true
    @State private var confirmUninstall = false
    @State private var confirmClearRecovery = false

    var body: some View {
        let pendingRecovery = epic.pendingSaveRecovery(for: game.appName)
        HStack(spacing: 14) {
            EpicCoverArt(url: game.coverURL)

            VStack(alignment: .leading, spacing: 4) {
                Text(game.title)
                    .font(BP.sans(14, .semibold))
                    .foregroundStyle(BP.fg)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(game.isInstalled ? String(localized: "Installed") : String(localized: "Not Installed"))
                        .font(BP.sans(12))
                        .foregroundStyle(game.isInstalled ? BP.accent : BP.fg3)
                    if let version = game.version, !version.isEmpty {
                        Text(verbatim: version)
                            .font(BP.sans(11))
                            .foregroundStyle(BP.fg3)
                            .lineLimit(1)
                    }
                    if game.isInstalled && selectedBackend == .d3dmetal && !epic.isD3DMetalAvailable {
                        Text("Using DXMT (Game Porting Toolkit not linked)")
                            .font(BP.sans(11))
                            .foregroundStyle(BP.orange)
                            .lineLimit(1)
                    }
                    if pendingRecovery != nil {
                        Text("Save recovery pending")
                            .font(BP.sans(11))
                            .foregroundStyle(BP.orange)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 0)

            if game.isInstalled {
                HStack(spacing: 6) {
                    if !retinaMode {
                        ResetButton(title: String(localized: "Retina")) {
                            retinaMode = true
                        }
                    }

                    Toggle("Retina", isOn: $retinaMode)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg2)
                        .help("Use native Retina display resolution in Wine.")
                        .onChange(of: retinaMode) { _, newValue in
                            epic.setRetinaMode(newValue, for: game.appName)
                        }
                }

                HStack(spacing: 6) {
                    if selectedBackend != .d3dmetal {
                        ResetButton(title: String(localized: "Backend")) {
                            selectedBackend = .d3dmetal
                        }
                    }

                    Picker("Backend", selection: $selectedBackend) {
                        ForEach(EpicBackend.allCases) { backend in
                            Text(backend.label).tag(backend)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .onChange(of: selectedBackend) { _, newValue in
                        epic.setBackend(newValue, for: game.appName)
                    }
                }

                let updateBlockedReason: String? = if epic.activeInstall != nil {
                    String(localized: "Wait for the current installation to finish.")
                } else if epic.uninstallingAppName != nil {
                    String(localized: "Wait for uninstall to finish.")
                } else if epic.runningAppName == game.appName {
                    String(localized: "Wait for the running Epic game to exit.")
                } else if epic.syncingAppName == game.appName {
                    String(localized: "Wait for cloud save sync to finish.")
                } else {
                    nil
                }

                if game.needsUpdate {
                    Button("Update") {
                        epic.install(game)
                    }
                    .buttonStyle(.pillSecondary)
                    .disabled(updateBlockedReason != nil)
                    .help(updateBlockedReason ?? "")
                }

                let playBlockedReason: String? = if pendingRecovery != nil {
                    String(localized: "Local save recovery is pending. Check your backup or clear the recovery block from the menu.")
                } else if epic.runningAppName != nil {
                    String(localized: "Wait for the running Epic game to exit.")
                } else if epic.syncingAppName != nil {
                    String(localized: "Wait for cloud save sync to finish.")
                } else if epic.activeInstall?.appName == game.appName {
                    String(localized: "Wait for the current installation to finish.")
                } else if epic.uninstallingAppName == game.appName {
                    String(localized: "Wait for uninstall to finish.")
                } else {
                    nil
                }

                Button("Play") {
                    Task { await epic.play(game) }
                }
                .buttonStyle(.pill)
                .disabled(playBlockedReason != nil)
                .help(playBlockedReason ?? "")
            } else {
                let installBlockedReason: String? = if epic.activeInstall != nil {
                    String(localized: "Wait for the current installation to finish.")
                } else if epic.uninstallingAppName != nil {
                    String(localized: "Wait for uninstall to finish.")
                } else {
                    nil
                }

                Button("Install") {
                    epic.install(game)
                }
                .buttonStyle(.pillSecondary)
                .disabled(installBlockedReason != nil)
                .help(installBlockedReason ?? "")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(BP.raise, in: RoundedRectangle(cornerRadius: BP.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BP.radius, style: .continuous).strokeBorder(BP.line, lineWidth: 1))
        .onAppear {
            selectedBackend = epic.backend(for: game.appName)
            retinaMode = epic.retinaMode(for: game.appName)
        }
        .contextMenu {
            if let path = game.installPath {
                let isGameBusy = epic.runningAppName == game.appName
                    || epic.syncingAppName == game.appName
                    || epic.activeInstall?.appName == game.appName
                    || epic.uninstallingAppName == game.appName
                Button("Update Game") {
                    epic.install(game)
                }
                .disabled(isGameBusy || epic.activeInstall != nil || epic.uninstallingAppName != nil)
                Button("Sync Cloud Saves") {
                    Task { await epic.syncSaves(game) }
                }
                .disabled(pendingRecovery != nil || epic.runningAppName != nil || epic.syncingAppName != nil || epic.activeInstall?.appName == game.appName || epic.uninstallingAppName == game.appName)
                if let pendingRecovery {
                    Divider()
                    Button("Reveal Save Backup") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pendingRecovery.backupPath)
                    }
                    Button("Clear Save Recovery Block", role: .destructive) {
                        confirmClearRecovery = true
                    }
                }
                Divider()
                Button("Reveal Game Folder") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                }
                Button("Reveal Prefix") {
                    let pfx = epic.prefixURL(for: game.appName)
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pfx.path(percentEncoded: false))
                }
                Divider()
                Button("Uninstall", role: .destructive) {
                    confirmUninstall = true
                }
                .disabled(isGameBusy || epic.uninstallingAppName != nil || epic.activeInstall != nil)
            }
        }
        .confirmationDialog(
            String(localized: "Clear save recovery block for \(game.title)?"),
            isPresented: $confirmClearRecovery,
            titleVisibility: .visible
        ) {
            Button("Proceed Anyway", role: .destructive) {
                epic.clearSaveRecovery(for: game.appName)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Bridgeplay could not restore your local saves automatically. Your backup folder is kept; only continue after checking it.")
        }
        .confirmationDialog(
            String(localized: "Uninstall \(game.title)?"),
            isPresented: $confirmUninstall,
            titleVisibility: .visible
        ) {
            Button("Uninstall", role: .destructive) {
                Task { await epic.uninstall(game) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the downloaded game files. Your Wine prefix and local saves are kept.")
        }
    }
}

private struct EpicCoverArt: View {

    let url: URL?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: 48, height: 64)
        .clipShape(shape)
        .overlay(shape.strokeBorder(BP.line, lineWidth: 1))
    }

    private var placeholder: some View {
        ZStack {
            BP.raise2
            Image(systemName: "gamecontroller")
                .font(.system(size: 16))
                .foregroundStyle(BP.fg3)
                .accessibilityHidden(true)
        }
    }
}

private struct EpicSkeletonList: View {

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(0..<8, id: \.self) { index in
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(BP.raise2)
                            .frame(width: 48, height: 64)

                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BP.raise2)
                                .frame(width: index.isMultiple(of: 2) ? 240 : 180, height: 15)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BP.chipFill)
                                .frame(width: 110, height: 12)
                        }

                        Spacer(minLength: 0)

                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(BP.raise2)
                            .frame(width: 72, height: 28)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(BP.raise, in: RoundedRectangle(cornerRadius: BP.radius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: BP.radius, style: .continuous).strokeBorder(BP.line, lineWidth: 1))
                }
            }
            .padding(20)
            .shimmer()
        }
        .scrollDisabled(true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Loading Epic Games"))
    }
}

private struct EpicLoginSheet: View {

    let onCode: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sign in to Epic Games")
                    .font(BP.sans(14, .semibold))
                    .foregroundStyle(BP.fg)
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.pillPlain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(BP.raise)
            .overlay(alignment: .bottom) { Rectangle().fill(BP.line).frame(height: 1) }

            EpicLoginWebView(url: LegendaryClient.epicLoginURL, onCode: onCode)
        }
        .frame(width: 520, height: 660)
    }
}

private struct EpicLoginWebView: NSViewRepresentable {

    let url: URL
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onCode: (String) -> Void
        private var delivered = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !delivered else { return }
            webView.evaluateJavaScript("document.body ? document.body.innerText : ''") { [weak self] result, _ in
                guard let self, !self.delivered, let text = result as? String else { return }
                guard let code = Self.extractAuthCode(from: text) else { return }
                self.delivered = true
                Task { @MainActor in
                    self.onCode(code)
                }
            }
        }

        private struct RedirectPayload: Decodable {
            let authorizationCode: String?
        }

        private static func extractAuthCode(from text: String) -> String? {
            guard text.contains("authorizationCode"),
                  let data = text.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(RedirectPayload.self, from: data),
                  let code = payload.authorizationCode,
                  !code.isEmpty else {
                return nil
            }
            return code
        }
    }
}
