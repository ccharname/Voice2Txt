import SwiftUI

@main
struct Voice2TxtApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(viewModel: viewModel)
        } label: {
            Image(systemName: viewModel.state.isRecording ? "record.circle" : viewModel.state.iconName)
                .symbolRenderingMode(.palette)
                .foregroundStyle(menuBarIconColor, .primary)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(viewModel: viewModel)
        }
    }

    private var menuBarIconColor: Color {
        switch viewModel.state {
        case .idle: return .primary
        case .recording: return .red
        case .processing: return .orange
        case .enhancing: return .purple
        case .inserting: return .blue
        case .error: return .red
        }
    }

    init() {
        // Setup is deferred to onAppear in MenuBarView
    }
}
