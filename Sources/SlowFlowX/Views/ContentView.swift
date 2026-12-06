import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeStore.self) private var themes
    @Environment(\.appTheme) private var theme
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
        } detail: {
            DetailView()
                .environment(\.sidebarHidden, columnVisibility == .detailOnly)
        }
        .background(theme.background)
        // No toolbar: the theme is chosen in the Theme menu and the sidebar is toggled from
        // View › Show/Hide Sidebar (⌃⌘S), so the window has no empty strip at the top.
        .toolbar(removing: .sidebarToggle)
        .sheet(isPresented: $model.showDemucsInstaller) {
            InstallDemucsSheet()
        }
        .alert(item: $model.alert) { a in
            Alert(title: Text(a.title), message: Text(a.message), dismissButton: .default(Text("OK")))
        }
        .onAppear { KeyMonitor.shared.install(model: model) }
    }
}

private struct SidebarHiddenKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// The sidebar is collapsed, so the window buttons sit over the top-left of the detail pane.
    var sidebarHidden: Bool {
        get { self[SidebarHiddenKey.self] }
        set { self[SidebarHiddenKey.self] = newValue }
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme

    var body: some View {
        Group {
            if let song = model.selectedSong {
                SongWorkspace(song: song)
            } else {
                EmptyStateView()
                    .padding(.top, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The title bar is hidden: use its height for content (the window buttons are over the sidebar).
        .ignoresSafeArea(.container, edges: .top)
        .background(theme.background)
    }
}
