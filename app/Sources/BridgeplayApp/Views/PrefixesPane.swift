import SwiftUI

// Prefixes and their backups on one page, switched in the toolbar.
struct PrefixesPane: View {
    enum Tab: Hashable { case prefixes, backups }

    @State private var tab: Tab

    init(tab: Tab = .prefixes) { _tab = State(initialValue: tab) }

    var body: some View {
        Group {
            switch tab {
            case .prefixes: PrefixesView()
            case .backups: BackupsView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $tab) {
                    Text("Prefixes").tag(Tab.prefixes)
                    Text("Backups").tag(Tab.backups)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}
