import ShelfarrCore
import SwiftUI

private enum MainTab: Hashable {
    case home
    case library
    case find
    case requests
    case settings
}

struct MainTabs: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        MainTabsContent(app: model)
    }
}

private struct MainTabsContent: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var playback: PlaybackEngine
    @StateObject private var findModel: FindModel
    @State private var selectedTab: MainTab = .home
    @State private var showPlayer = false
    @State private var reading: ShelfarrCore.Publication?
    @State private var listening: ShelfarrCore.Publication?

    init(app: AppModel) {
        _findModel = StateObject(wrappedValue: FindModel(app: app))
    }

    var body: some View {
        let _ = findModel.revision
        TabView(selection: $selectedTab) {
            NavigationStack { HomeView(open: start) }
                .tabItem { Label("Home", systemImage: "book") }
                .tag(MainTab.home)
            NavigationStack { LibraryView(open: start) }
                .tabItem { Label("Library", systemImage: "books.vertical") }
                .tag(MainTab.library)
            FindTab(model: findModel, open: start)
                .tabItem { Label("Find", systemImage: "magnifyingglass") }
                .tag(MainTab.find)
            RequestsTab(model: findModel, open: start) { selectedTab = .find }
                .tabItem { Label("Requests", systemImage: "tray.full") }
                .badge(findModel.activeRequestCount)
                .tag(MainTab.requests)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                .tag(MainTab.settings)
        }
        .task { await findModel.flow.onShown() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if playback.publication != nil {
                MiniPlayer { showPlayer = true }.padding(.bottom, 49)
            }
        }
        .fullScreenCover(item: $reading, onDismiss: refresh) { ReaderView(publicationId: $0.id, app: model) }
        .fullScreenCover(item: $listening, onDismiss: refresh) { PlayerView(publicationId: $0.id, app: model) }
        .fullScreenCover(isPresented: $showPlayer, onDismiss: refresh) {
            if let publication = playback.publication {
                PlayerView(publicationId: publication.id, app: model)
            }
        }
    }

    private func refresh() {
        model.libraryGeneration += 1
    }

    private func start(_ publication: ShelfarrCore.Publication) {
        model.markStarted(publication)
        switch publication.bookType {
        case .ebook: reading = publication
        case .audiobook: listening = publication
        }
    }
}
