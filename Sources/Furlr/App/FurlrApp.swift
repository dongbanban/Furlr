import AppKit

/// Application launcher invoked by the executable entry target.
@MainActor
public enum FurlrAppLauncher {
    private static var delegate: AppDelegate?

    public static func run() {
        let app = NSApplication.shared
        let appDelegate = AppDelegate()
        self.delegate = appDelegate
        app.delegate = appDelegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
