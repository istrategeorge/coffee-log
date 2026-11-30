import SwiftUI
import SwiftData

@main
struct EspressoLogApp: App {
    private let container: ModelContainer

    init() {
        do {
            container = try ModelContainerFactory.make()
        } catch {
            fatalError("Unable to create SwiftData container: \(error)")
        }
        ModelContainerFactory.seedDefaultsIfNeeded(in: container.mainContext)
        // Started here (not in a view) so Bluetooth state restoration also works when iOS relaunches
        // the app in the background to deliver a shot from the Strumento display.
        ShotSyncService.shared.start(container: container)
    }

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ActiveBeanDashboardView()
                .tint(Palette.accent)
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                AutoBackup.runIfEnabled(context: container.mainContext)
            } else if phase == .active {
                ShotSyncService.shared.refresh()
            }
        }
    }
}
