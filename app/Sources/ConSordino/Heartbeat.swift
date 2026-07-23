import Foundation

/// Keeps the ConSordino virtual audio device visible.
///
/// The driver hides itself unless this file has been touched recently. A
/// heartbeat rather than a flag set once at launch, because the failure worth
/// designing for is the app *dying*, not the app quitting: on a crash or
/// SIGKILL no cleanup runs, but the file goes stale by itself and the device
/// disappears. Without that, a killed app would leave a dead "ConSordino" input
/// selected in Meet that silently records nothing — the exact failure this
/// project has been trying to avoid from the start.
///
/// The driver's timeout is 6 s; beating every 2 s leaves room for scheduling
/// delay without the device flickering.
final class Heartbeat {

    static let path = "/tmp/.consordino-visible"

    private var timer: DispatchSourceTimer?

    func start() {
        guard timer == nil else { return }
        touch()

        // Main queue: one stat + one utimes every 2 s is nothing, and it puts
        // `failed` on the same thread as the menu code that reads it.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.touch() }
        t.resume()
        timer = t
    }

    /// Removes the file so the device disappears immediately on a clean quit,
    /// rather than lingering for the driver's timeout.
    func stop() {
        timer?.cancel()
        timer = nil
        try? FileManager.default.removeItem(atPath: Heartbeat.path)
    }

    /// True if the last touch failed. Silent failure here is the nastiest
    /// symptom in the app: the file goes stale, the device disappears from
    /// Meet, and the menu still cheerfully says "Denoising".
    private(set) var failed = false

    private func touch() {
        let fm = FileManager.default
        if fm.fileExists(atPath: Heartbeat.path) {
            do {
                try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: Heartbeat.path)
                failed = false
                return
            } catch {
                // Most likely owned by another user — one `sudo` run of the
                // binary leaves a root-owned file we can never touch again.
                try? fm.removeItem(atPath: Heartbeat.path)
            }
        }
        failed = !fm.createFile(atPath: Heartbeat.path, contents: nil)
    }
}
