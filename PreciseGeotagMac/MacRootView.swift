import SwiftUI

struct MacRootView: View {
    @StateObject private var store = CloudKitTracksStore()
    @StateObject private var indexStore = WaypointIndexStore()

    var body: some View {
        TabView {
            TrackMapView()
                .tabItem { Label("照片與地圖", systemImage: "map") }
            TrackLibraryView()
                .tabItem { Label("軌跡", systemImage: "point.topleft.down.curvedto.point.bottomright.up") }
            SettingsView()
                .tabItem { Label("設定", systemImage: "gearshape") }
        }
        .environmentObject(store)
        .environmentObject(indexStore)
        .padding()
        .frame(minWidth: 1280, minHeight: 720)
        .task {
            indexStore.prepare()
            await store.refresh()
            await indexStore.syncFromCloud(store)
        }
    }
}
