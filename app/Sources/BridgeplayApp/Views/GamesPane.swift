import SwiftUI

struct GamesPane: View {
    enum Tab: Hashable, CaseIterable { case installed, storage, backups }

    @Environment(PrefixesModel.self) private var prefixes
    @State private var tab: Tab

    init(tab: Tab = .installed) { _tab = State(initialValue: tab) }

    var body: some View {
        VStack(spacing: 0) {
            switch tab {
            case .installed: GamesView()
            case .storage: PrefixesView()
            case .backups: BackupsView()
            }
        }
        .navigationTitle("Games")
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                Picker("Show", selection: $tab) {
                    Text("Installed").tag(Tab.installed)
                    Text("Storage").tag(Tab.storage)
                    Text("Backups").tag(Tab.backups)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.vertical, 10)
                Divider()
            }
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .onChange(of: tab) { _, next in
            prefixes.forgetOutcome()
            if next == .backups { prefixes.selection.removeAll() }
        }
        .onDisappear { prefixes.selection.removeAll() }
    }
}
