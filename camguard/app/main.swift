import AppKit

// CamGuard menu bar app. The blocking itself is done by the root daemon (camguardd).
// This app shows what the daemon reports in its root-owned status file, compares it with the
// cameras it can see itself, switches the state, and notifies blocked attempts.

@discardableResult
func run(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    // Never pass on this app's environment: it comes from the user's launchd domain, which any
    // process of the account can change, and osascript's admin mode runs a root shell with it.
    p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "fr_FR.UTF-8"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
}

func notify(_ text: String) {
    // sanitize() removes quotes and backslashes: the text cannot break out of the AppleScript string.
    run("/usr/bin/osascript", ["-e", "display notification \"\(sanitize(text, max: 200))\" with title \"CamGuard\" sound name \"Basso\""])
}

func adminRun(_ command: String, prompt: String) -> Bool {
    // Only fixed commands built in this file reach here, never text from outside.
    let script = "do shell script \"\(command)\" with prompt \"\(prompt)\" with administrator privileges"
    NSApp.activate(ignoringOtherApps: true)
    return run("/usr/bin/osascript", ["-e", script]) == 0
}

enum Health { case ok, notInstalled, down, blind }

/// Number of real cameras a brand-new process sees (the root helper, run as this user).
func freshCameraCount() -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: helperDir + "/camguardd")
    p.arguments = ["--devices"]
    p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return 0 }
    p.waitUntilExit()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return out.split(separator: "\n").filter { $0.hasPrefix("bltn") || $0.hasPrefix("usb ") }.count
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var timer: Timer?
    var eventsOffset: UInt64 = 0
    var blockedCount = 0
    var lastNotice = Date.distantPast
    var status: [String: String] = [:]
    var health = Health.ok
    var blindSince: Date?
    var shownKey = ""
    var alertShowing = false
    var ticks = 0
    var wasBlocked: Bool?
    var killsSinceSummary = 0
    var lastSummary = Date()
    var lastFreshCheck = Date.distantPast
    var freshCount = 0

    var state: GuardState { readState() }

    func applicationDidFinishLaunching(_ n: Notification) {
        eventsOffset = fileSize(eventsFile)
        if state.blocked { run("/usr/bin/tccutil", ["reset", "Camera"]) }
        cmioUseOwnThread()
        updateHealth()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func fileSize(_ path: String) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    // MARK: Health: trust only the root-owned status file, and cross-check the cameras.

    func updateHealth() {
        let before = health
        status = readStatus()
        let now = Date().timeIntervalSince1970
        if !FileManager.default.fileExists(atPath: stateDir) {
            health = .notInstalled
        } else if let t = Double(status["updated"] ?? ""), now - t <= 5 {
            let daemonSees = max(Int(status["devices_watch"] ?? "") ?? -1, Int(status["devices_probe"] ?? "") ?? -1)
            // A long-running process keeps an old camera list: ask a fresh one every 5 s.
            if Date().timeIntervalSince(lastFreshCheck) > 5 {
                lastFreshCheck = Date()
                freshCount = freshCameraCount()
            }
            let iSee = freshCount
            // The daemon cannot see a camera that this session sees: detection is blind
            // (enforcement still runs). With launchd prevention on, both normally see none.
            if iSee > 0 && daemonSees == 0 {
                if blindSince == nil { blindSince = Date() }
            } else {
                blindSince = nil
            }
            health = (blindSince.map { Date().timeIntervalSince($0) > 15 } ?? false) ? .blind : .ok
        } else {
            health = .down
        }
        if health != before {
            switch health {
            case .down: notify("⚠️ Protection caméra ARRÊTÉE. Clique l'icône CamGuard pour la redémarrer.")
            case .blind: notify("⚠️ CamGuard ne voit pas la caméra : seule la coupure des pilotes protège. Couvre la caméra par sécurité.")
            default: break
            }
        }
    }

    func tick() {
        ticks += 1
        // Whenever the camera goes back to blocked (menu, expiry, request), apps lose the camera
        // permission they were given meanwhile and must ask again.
        let b = state.blocked
        if b && wasBlocked == false { run("/usr/bin/tccutil", ["reset", "Camera"]) }
        wasBlocked = b
        if ticks % 2 == 0 { updateHealth() }
        readEvents()
        let key = "\(state.blocked)|\(state.allowUntil)|\(health)|\(blockedCount)|\(status["prevention"] ?? "")|\(status["kills"] ?? "")"
        if key != shownKey { refresh() }
    }

    func readEvents() {
        let size = fileSize(eventsFile)
        if size < eventsOffset { eventsOffset = 0 }   // the daemon rotated the file
        guard size > eventsOffset, let h = FileHandle(forReadingAtPath: eventsFile) else { return }
        h.seek(toFileOffset: eventsOffset)
        let data = h.readDataToEndOfFile()
        try? h.close()
        // Only consume complete lines.
        guard let lastNL = data.lastIndex(of: 0x0A) else { return }
        eventsOffset += UInt64(lastNL - data.startIndex + 1)
        let text = String(decoding: data[data.startIndex...lastNL], as: UTF8.self)
        var lastInfo: String?
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "|", maxSplits: 2).map(String.init)
            guard f.count == 3 else { continue }
            switch f[1] {
            case "alert":
                notify("⚠️ " + f[2])
                showAlert(f[2])
            case "warn":
                notify("⚠️ " + f[2])
            case "state":
                notify(f[2])   // camera allowed / blocked: always shown, never merged with attempts
            case "kill":
                blockedCount += 1
                killsSinceSummary += 1
            default:
                if f[2].hasPrefix("Accès caméra bloqué") { blockedCount += 1 }
                lastInfo = f[2]
            }
        }
        if killsSinceSummary > 0 && Date().timeIntervalSince(lastSummary) > 600 {
            notify("\(killsSinceSummary) démarrage(s) de pilote caméra bloqué(s) ces 10 dernières minutes.")
            killsSinceSummary = 0
            lastSummary = Date()
        }
        if let msg = lastInfo, Date().timeIntervalSince(lastNotice) > 5 {
            lastNotice = Date()
            notify(msg)
        }
    }

    func showAlert(_ text: String) {
        guard !alertShowing else { return }   // the timer keeps firing during a modal alert
        alertShowing = true
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "CamGuard n'arrive pas à couper la caméra"
        a.informativeText = text + "\n\nCouvre la caméra et regarde si le voyant vert est allumé."
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
        alertShowing = false
    }

    // MARK: Actions

    @objc func startService() {
        let cmd = "launchctl enable system/local.camguardd; launchctl bootstrap system /Library/LaunchDaemons/local.camguardd.plist 2>/dev/null; launchctl kickstart -k system/local.camguardd"
        if adminRun(cmd, prompt: "CamGuard veut redémarrer la protection de la caméra.") {
            usleep(1_500_000)
            updateHealth()
            if health == .ok { notify("Protection caméra active.") }
        }
        refresh()
    }

    @objc func block() {
        // Blocking needs no password: drop a request, the root service applies it within 100 ms.
        let dropped = FileManager.default.createFile(atPath: requestsDir + "/" + UUID().uuidString, contents: nil)
        var done = false
        if dropped {
            for _ in 0..<20 where !done { usleep(100_000); done = state.blocked }
        }
        if !done, !adminRun("\(ctlPath) block", prompt: "CamGuard veut bloquer la caméra.") {
            notify("⚠️ Impossible de bloquer la caméra.")
        }
        run("/usr/bin/tccutil", ["reset", "Camera"])
        refresh()
    }

    /// tag: minutes, 0 = until the next reboot.
    @objc func allow(_ sender: NSMenuItem) {
        let arg = sender.tag > 0 ? String(sender.tag) : "boot"
        if adminRun("\(ctlPath) allow \(arg)", prompt: "CamGuard veut autoriser la caméra.") {
            notify("Caméra en cours de réactivation : redémarrage des pilotes…")
        }
        refresh()
    }

    // Double-click on the shortcut while CamGuard is already running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        updateHealth()
        switch health {
        case .down: startService()
        case .notInstalled: notify("Service non installé : relance l'installation.")
        case .blind: notify("⚠️ Détection aveugle : seule la coupure des pilotes protège.")
        case .ok: notify(state.blocked ? "Protection active : caméra bloquée." : "Protection active : caméra autorisée.")
        }
        return false
    }

    // MARK: Menu

    func refresh() {
        let s = state
        shownKey = "\(s.blocked)|\(s.allowUntil)|\(health)|\(blockedCount)|\(status["prevention"] ?? "")|\(status["kills"] ?? "")"
        let warn = health != .ok
        let symbol = warn ? "exclamationmark.triangle.fill" : (s.blocked ? "video.slash.fill" : "video.fill")
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: s.blocked ? "Caméra bloquée" : "Caméra autorisée")
        item.button?.image = (warn || s.blocked)
            ? img?.withSymbolConfiguration(.init(paletteColors: [warn ? .systemOrange : .systemRed]))
            : img
        item.button?.image?.isTemplate = !(warn || s.blocked)

        let menu = NSMenu()
        func label(_ text: String) { let i = NSMenuItem(title: text, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        func action(_ text: String, _ sel: Selector, tag: Int = 0, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: text, action: sel, keyEquivalent: key); i.target = self; i.tag = tag; return i
        }

        switch health {
        case .notInstalled:
            label("⚠︎ Service non installé : relance l'installation")
        case .down:
            label("⚠︎ Protection ARRÊTÉE")
            menu.addItem(action("Redémarrer la protection… (mot de passe)", #selector(startService)))
        case .blind:
            label("⚠︎ Détection aveugle : coupure des pilotes seule")
        case .ok:
            break
        }
        if health != .ok { menu.addItem(.separator()) }

        if s.blocked {
            label("Caméra BLOQUÉE (même pour macOS)")
        } else if s.allowUntil > 0 {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            label("Caméra autorisée jusqu'à \(f.string(from: Date(timeIntervalSince1970: s.allowUntil)))")
        } else {
            label("Caméra autorisée jusqu'au redémarrage")
        }
        if health == .ok || health == .blind {
            if status["prevention"] == "on" {
                label("Pilotes caméra désactivés par CamGuard")
            } else if let k = status["kills"], k != "0" {
                label("Pilotes caméra coupés : \(k)")
            }
        }
        if blockedCount > 0 { label("Démarrages de caméra bloqués : \(blockedCount)") }
        menu.addItem(.separator())

        if s.blocked {
            let sub = NSMenu()
            sub.addItem(action("15 minutes… (mot de passe)", #selector(allow(_:)), tag: 15))
            sub.addItem(action("1 heure… (mot de passe)", #selector(allow(_:)), tag: 60))
            sub.addItem(action("Jusqu'au redémarrage… (mot de passe)", #selector(allow(_:)), tag: 0))
            let parent = NSMenuItem(title: "Autoriser la caméra", action: nil, keyEquivalent: "")
            parent.submenu = sub
            menu.addItem(parent)
        } else {
            menu.addItem(action("Bloquer la caméra", #selector(block)))
        }
        menu.addItem(.separator())
        label("Seul témoin sûr : le voyant vert de la caméra")
        label("CamGuard ne demande ton mot de passe que si TU cliques Autoriser")
        item.menu = menu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
