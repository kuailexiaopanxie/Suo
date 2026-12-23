import AppKit
import SwiftUI

/// Non-observable container so `SuoMainApp.body` (and its `MenuBarExtra` label) never re-evaluates
/// on unrelated `AppCoordinator` ticks — eliminating background `NSStatusItem` replicant redraws.
@MainActor
private final class CoordinatorStore {
    let coordinator = AppCoordinator()
}

private struct MenuBarLabelView: View {
    @ObservedObject var iconModel: MenuBarIconModel

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: iconModel.isDoorOpen
                  ? SesameMenuBarIconFactory.openDoorImage
                  : SesameMenuBarIconFactory.closedDoorImage)
            if let seconds = iconModel.leavingCountdownSeconds {
                Text("\(seconds)s")
                    .font(.caption2.monospacedDigit().weight(.bold))
            }
        }
    }
}

@main
struct SuoMainApp: App {
    @State private var store = CoordinatorStore()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(coordinator: store.coordinator)
        } label: {
            MenuBarLabelView(iconModel: store.coordinator.menuBarIconModel)
        }
        .menuBarExtraStyle(.window)

        Window("芝麻开门", id: "settings") {
            SettingsAndCalibrationView(coordinator: store.coordinator)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 590)
        .defaultPosition(.center)
    }
}
