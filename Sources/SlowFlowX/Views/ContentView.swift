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

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            ImportBar()
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 14)
            if let song = model.selectedSong {
                SongWorkspace(song: song)
            } else {
                EmptyStateView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }
}
