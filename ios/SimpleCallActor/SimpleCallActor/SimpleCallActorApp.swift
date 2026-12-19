import SwiftUI

@main
struct SimpleCallActorApp: App {
    @StateObject private var client = ActorClient()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ActorRootView(client: client)
                .preferredColorScheme(client.isInCall ? .dark : .light)
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        client.handleAppBecameActive()
                    }
                }
        }
    }
}
