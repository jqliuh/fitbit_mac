import AppKit

@main
struct FitbitGlance {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let model = CardModel()
        let delegate = GlanceDelegate(model: model)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
