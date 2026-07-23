import AppKit
import AVFoundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private let engine = AudioEngine()
    private let heartbeat = Heartbeat()

    /// Cached per menu-open. Reading CoreAudio properties is cheap but not free,
    /// and every menu row wants the same answer.
    private var deviceInUse = false
    private var health: AudioEngine.Health = .ok
    private var feedbackLoop = false
    private var startupError: Error?
    private var healthTimer: DispatchSourceTimer?
    /// `start()` retries for up to 3 s, and the menu offers "Reconnect
    /// Microphone" throughout. Without this, a click during that window starts
    /// a second retry chain; whichever one loses then calls heartbeat.stop()
    /// on a running engine, and the device vanishes from Meet while the menu
    /// still says "Denoising" — the exact failure the heartbeat prevents.
    private var starting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self          // rebuilt on every open, so it is never stale
        statusItem.menu = menu
        rebuildMenu()

        startHealthTimer()

        // Ask up front rather than at first toggle, so a denial is visible while
        // the user is still looking at the app.
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                // Start automatically: the point of this app is that the mic is
                // always routed and the only thing you touch is bypass.
                if granted {
                    self.start(userInitiated: false)
                } else {
                    // Without this the menu just says "Stopped" and never
                    // mentions why — and the fix is somewhere the user would
                    // never think to look.
                    self.startupError = AudioEngine.EngineError.microphoneNotAuthorized
                    self.rebuildMenu()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stop()
        heartbeat.stop()   // device disappears immediately rather than timing out
    }

    /// The chain can start successfully and then silently stop delivering
    /// audio, and nothing downstream would notice — the ring zero-fills, so
    /// Meet sees a healthy device with a flat meter. This is the only thing in
    /// the app that watches for that.
    private func startHealthTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            // No isRunning guard: the state this exists to catch is precisely
            // "engine stopped while an app still holds the device". pollHealth
            // already short-circuits when stopped.
            guard let self else { return }
            let now = self.engine.pollHealth()
            let loop = AudioEngine.outputDeviceIsAlsoSystemOutput
            // Refreshed here too: the icon badge for "an app is hearing
            // silence" is drawn from this, and reading it only on menu open
            // meant the one state that silently ruins a call was the one the
            // timer never re-checked.
            let inUse = AudioEngine.outputDeviceIsInUse
            if now != self.health || loop != self.feedbackLoop || inUse != self.deviceInUse {
                self.health = now
                self.feedbackLoop = loop
                self.deviceInUse = inUse
                self.updateIcon()
            }
        }
        t.resume()
        healthTimer = t
    }

    /// Ordered worst-first: the menu shows one line, so it must be the one that
    /// matters most.
    private var warning: String? {
        if heartbeat.failed {
            return "⚠︎ Cannot publish the audio device — check /tmp permissions"
        }
        if engine.isRunning {
            switch health {
            case .noInput:     return "⚠︎ No audio from the microphone"
            case .silentInput: return "⚠︎ Microphone is delivering silence — check its permission"
            case .ok:          break
            }
        }
        if feedbackLoop {
            return "⚠︎ ConSordino is also your system output — this will echo"
        }
        if !engine.isRunning && deviceInUse {
            return "⚠︎ An app is using ConSordino and hearing silence"
        }
        return nil
    }

    // MARK: - NSMenuDelegate

    /// Rebuilding on open replaces a polling timer: state that changes without
    /// the user doing anything — DeepFilterNet finishing its load, an app
    /// grabbing the device, the device vanishing — is correct whenever the menu
    /// is actually visible, and costs nothing when it is not.
    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    // MARK: - Menu

    private func rebuildMenu() {
        deviceInUse = AudioEngine.outputDeviceIsInUse
        if let menu = statusItem.menu { populate(menu) }
        updateIcon()
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        let device = AudioEngine.outputDeviceName

        let status = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        if let warning {
            let item = NSMenuItem(title: warning, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // Only shown when nothing is listening — the one-time setup step is
        // noise once it is done, but a genuine diagnostic when it is not.
        if !deviceInUse {
            let hint = NSMenuItem(title: "No app is using \(device) — select it as your mic",
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(.separator())

        if engine.isRunning {
            let toggle = NSMenuItem(
                title: engine.denoiseEnabled ? "Turn Off Noise Removal" : "Turn On Noise Removal",
                action: #selector(toggleDenoise), keyEquivalent: "")
            toggle.target = self
            if engine.denoiseEnabled { toggle.subtitle = "Your mic keeps working, unfiltered" }
            menu.addItem(toggle)

            // Option-alternate rather than its own row: this is the one control
            // that can leave you inaudible, and it does not belong sitting at
            // equal weight next to the toggle you use every day.
            let release = NSMenuItem(title: "Release Microphone",
                                     action: #selector(stopEngine), keyEquivalent: "")
            release.target = self
            release.isAlternate = true
            release.keyEquivalentModifierMask = [.option]
            release.subtitle = "Apps using \(device) will hear silence"
            menu.addItem(release)
        } else {
            let start = NSMenuItem(title: "Reconnect Microphone",
                                   action: #selector(startEngine), keyEquivalent: "")
            start.target = self
            menu.addItem(start)
        }

        // Only when there is a choice to make: one mic needs no picker.
        let inputs = AudioEngine.inputDevices()
        if inputs.count > 1 {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Microphone"))
            let defaultID = AudioEngine.defaultInputID
            for input in inputs {
                let item = NSMenuItem(title: input.name,
                                      action: #selector(selectInput(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = input.uid
                item.state = (input.uid == AudioEngine.activeInput?.uid) ? .on : .off
                if AudioEngine.preferredInputUID == nil, input.id == defaultID {
                    item.subtitle = "System default"
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Engine"))

        for kind in SuppressorKind.allCases {
            let item = NSMenuItem(title: kind.displayName,
                                  action: #selector(selectEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            item.state = (kind == engine.kind) ? .on : .off
            // The cost gap is a real battery decision on a laptop, and it is
            // invisible anywhere else. Numbers, not euphemisms.
            item.subtitle = kind == .rnnoise
                ? "≈4% of a core"
                : "≈26% of a core — better in a loud room"
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ConSordino", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func statusLine() -> String {
        let device = AudioEngine.outputDeviceName
        if let startupError, !engine.isRunning {
            return startupError.localizedDescription
                .split(separator: "\n").first.map(String.init) ?? "Could not start"
        }
        // The "an app is hearing silence" case is the warning line's job; it
        // does not need saying twice on adjacent rows.
        guard engine.isRunning else { return "Stopped" }
        guard engine.denoiseEnabled else { return "Bypassed — sending your raw mic → \(device)" }
        guard engine.isSuppressorReady else {
            return "Loading \(engine.kind.displayName)…"
        }
        // Naming the input too: if the user switches to a headset, macOS moves
        // the default input but this app keeps reading the built-in mic, and
        // nothing else would reveal that they are talking into the wrong one.
        let mic = AudioEngine.activeInput?.name ?? "microphone"
        return "Denoising with \(engine.kind.displayName) · \(mic) → \(device)"
    }

    // MARK: - Icon

    /// Four states, not two. Bypassed is harmless — Meet hears you, unfiltered.
    /// Stopped while an app holds the device is the one state that silently
    /// ruins a call, so it is the only one that gets a badge.
    private func updateIcon() {
        let symbol: String
        let description: String

        if let warning {
            // Anything wrong outranks every normal state: the icon is the only
            // thing visible without clicking.
            symbol = "waveform.badge.exclamationmark"
            description = warning
        } else {
            switch (engine.isRunning, engine.denoiseEnabled) {
            case (true, true):
                symbol = "waveform"
                description = "Denoising"
            case (true, false):
                symbol = "waveform.slash"
                description = "Bypassed"
            case (false, _):
                symbol = "waveform.slash"
                description = "Stopped"
            }
        }

        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        statusItem.button?.image = image
        // Standard template-safe way to say "this menu extra is inert".
        statusItem.button?.appearsDisabled = !engine.isRunning && warning == nil

        // Disabled menu items are skipped by keyboard and VoiceOver navigation,
        // so the status line alone leaves non-mouse users with no way to read
        // the app's state. The button carries it as an accessibility value.
        statusItem.button?.setAccessibilityLabel("ConSordino")
        statusItem.button?.setAccessibilityValue(statusLine())
    }

    // MARK: - Actions

    @objc private func startEngine() { start(userInitiated: true) }

    private func start(userInitiated: Bool) {
        guard !starting else { return }
        starting = true
        // The device must exist before the engine can open it, and must stop
        // existing when the engine does — otherwise "Release Microphone" leaves
        // Meet holding a device that produces nothing, which is the exact
        // failure the heartbeat was built to prevent.
        heartbeat.start()
        // The driver only notices the heartbeat on its next poll, so the device
        // is not there yet. Starting immediately fails, which would stop the
        // heartbeat and leave the device permanently absent.
        waitForDevice(userInitiated: userInitiated,
                      deadline: Date().addingTimeInterval(3))
    }

    private func waitForDevice(userInitiated: Bool, deadline: Date) {
        if AudioEngine.deviceID(named: AudioEngine.outputDeviceName, input: false) == nil {
            guard Date() < deadline else {
                finishStart(userInitiated: userInitiated,
                            error: AudioEngine.EngineError.deviceNotFound(
                                AudioEngine.outputDeviceName))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.waitForDevice(userInitiated: userInitiated, deadline: deadline)
            }
            return
        }
        do {
            try engine.start()
            finishStart(userInitiated: userInitiated, error: nil)
        } catch {
            finishStart(userInitiated: userInitiated, error: error)
        }
    }

    private func finishStart(userInitiated: Bool, error: Error?) {
        starting = false
        startupError = error
        if let error {
            heartbeat.stop()
            // A modal is right when the user just asked for this and is looking
            // at the app. On the automatic launch path it would throw a dialog
            // over whatever they are doing — possibly a call — so that reports
            // through the menu instead.
            if userInitiated { present(error) }
        }
        rebuildMenu()
    }

    @objc private func toggleDenoise() {
        // Bypass flips a flag; the engine keeps running. Stopping it would make
        // the virtual device go silent while Meet still showed a working mic.
        engine.denoiseEnabled.toggle()
        rebuildMenu()
    }

    @objc private func selectEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = SuppressorKind(rawValue: raw) else { return }
        engine.setSuppressor(kind)
        rebuildMenu()
    }

    /// Remembered by UID across launches. A restart is required because the
    /// input device is bound before the audio unit is initialised.
    @objc private func selectInput(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        AudioEngine.preferredInputUID = uid
        guard engine.isRunning else { rebuildMenu(); return }
        engine.stop()
        do {
            try engine.start()
            startupError = nil
        } catch {
            startupError = error
            present(error)
        }
        rebuildMenu()
    }

    @objc private func stopEngine() {
        engine.stop()
        heartbeat.stop()   // the device leaves Meet's picker with the audio
        rebuildMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)   // applicationWillTerminate stops the engine
    }

    private func present(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not start"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// Headless modes share the app's exact engine code paths. --bench only reads
// files, so it runs before the lock; --live opens the microphone and writes to
// the virtual device, so it must be behind it.
let args = CommandLine.arguments
if let benchIndex = args.firstIndex(of: "--bench") {
    exit(Benchmark.run(paths: Array(args[(benchIndex + 1)...])))
}

// Single instance. Two copies both open the mic and both write to the virtual
// device, and CoreAudio mixes them — the far end hears a doubled, comb-filtered
// voice at a random offset, degraded rather than silent, with no local symptom
// whatsoever. A modal is right here: it happens at launch, not mid-call.
let headless = args.contains("--live")
let lockFD = open("/tmp/.consordino.lock", O_CREAT | O_RDWR, 0o644)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    // A modal from a terminal invocation hangs forever with no window anyone
    // is looking at, which is what --live did before this.
    if headless {
        FileHandle.standardError.write(Data("ConSordino is already running — quit it first\n".utf8))
        exit(1)
    }
    let alert = NSAlert()
    alert.messageText = "ConSordino is already running"
    alert.informativeText = "Look for the waveform icon in the menu bar."
    alert.addButton(withTitle: "OK")
    NSApplication.shared.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
    exit(0)
}

if let liveIndex = args.firstIndex(of: "--live") {
    exit(LiveMeasure.run(args: Array(args[(liveIndex + 1)...])))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
