import SwiftUI

@main
struct ZoneCamApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(model.settings)
                .environmentObject(model.store)
                .environmentObject(model.camera)
                .preferredColorScheme(.dark)
                .tint(Theme.manual)
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let settings: AppSettings
    let store: ShotStore
    let camera: CameraEngine

    init() {
        let settings = AppSettings(), store = ShotStore()
        self.settings = settings
        self.store = store
        camera = CameraEngine(settings: settings, store: store)
    }
}

enum Theme {
    static let background = Color(red: 0.063, green: 0.067, blue: 0.075)
    static let panel = Color(red: 0.098, green: 0.106, blue: 0.118)
    static let raised = Color(red: 0.165, green: 0.176, blue: 0.196)
    static let text = Color(red: 0.925, green: 0.933, blue: 0.945)
    static let quiet = Color(red: 0.64, green: 0.655, blue: 0.68)
    /// Blue always means "you set this by hand".
    static let manual = Color(red: 0.55, green: 0.8, blue: 1)
    static let warning = Color(red: 1, green: 0.6, blue: 0.24)
    static let record = Color(red: 1, green: 0.29, blue: 0.23)
    static let scrim = Color(red: 0.063, green: 0.067, blue: 0.075).opacity(0.78)
}

/// A button that fills in when it is on.
struct ToggleTile: View {
    let title: String
    let isOn: Bool
    var background = Theme.panel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(isOn ? Theme.background : Theme.text)
                .background(isOn ? Theme.text : background, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
