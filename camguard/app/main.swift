import AppKit

// CamGuard menu bar remote. The blocking itself is done by the root daemon (camguardd);
// this app only shows the state, switches it, and notifies blocked attempts.

@discardableResult
func run(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
}

func notify(_ text: String) {
    let safe = text.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "'")
    run("/usr/bin/osascript", ["-e", "display notification \"\(safe)\" with title \"CamGuard\" sound name \"Basso\""])
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var timer: Timer?
    var shownState = ""
    var eventsSize: UInt64 = 0
    var blockedCount = 0
    var lastAlert = Date.distantPast
    var serviceUp = true
    var ticks = 0
    var warnedDown = false

    var daemonInstalled: Bool { FileManager.default.fileExists(atPath: stateFile) }
    var blocked: Bool { readState() != "allowed" }

    func applicationDidFinishLaunching(_ n: Notification) {
        eventsSize = fileSize(eventsFile)
        if blocked { run("/usr/bin/tccutil", ["reset", "Camera"]) }
        serviceUp = daemonRunning()
        refresh()
        if !serviceUp { startService() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func fileSize(_ path: String) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    func daemonRunning() -> Bool { run("/usr/bin/pgrep", ["-x", "camguardd"]) == 0 }

    // Starts (or restarts) the root service. Needs the admin password.
    @objc func startService() {
        let cmd = "launchctl enable system/local.camguardd; launchctl bootstrap system /Library/LaunchDaemons/local.camguardd.plist 2>/dev/null; launchctl kickstart -k system/local.camguardd"
        let script = "do shell script \"\(cmd)\" with prompt \"CamGuard veut démarrer la protection de la caméra.\" with administrator privileges"
        NSApp.activate(ignoringOtherApps: true)
        run("/usr/bin/osascript", ["-e", script])
        usleep(500_000)
        serviceUp = daemonRunning()
        if serviceUp { warnedDown = false; notify("Protection caméra active.") }
        refresh()
    }

    // Double-click on the Desktop icon while CamGuard is already running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        serviceUp = daemonRunning()
        if serviceUp { notify(blocked ? "Protection active : caméra bloquée." : "Protection active : caméra autorisée.") }
        else { startService() }
        refresh()
        return false
    }

    func tick() {
        ticks += 1
        if ticks % 4 == 0 {   // every 2 s
            let up = daemonRunning()
            if up != serviceUp {
                serviceUp = up
                if !up && !warnedDown {
                    warnedDown = true
                    notify("⚠️ Protection caméra ARRÊTÉE. Clique l'icône CamGuard pour la redémarrer.")
                }
                refresh()
            }
        }
        let size = fileSize(eventsFile)
        if size > eventsSize, let h = FileHandle(forReadingAtPath: eventsFile) {
            h.seek(toFileOffset: eventsSize)
            let text = String(data: h.readDataToEndOfFile(), encoding: .utf8) ?? ""
            try? h.close()
            let lines = text.split(separator: "\n")
            blockedCount += lines.count
            // Lines starting with "!" are serious (unknown driver, or the cut failed): always shown.
            for line in lines {
                let msg = line.split(separator: "|", maxSplits: 1).last.map(String.init) ?? ""
                guard msg.hasPrefix("!") else { continue }
                notify("⚠️ " + msg.dropFirst())
                if msg.contains("ALERTE") {
                    let a = NSAlert()
                    a.alertStyle = .critical
                    a.messageText = "CamGuard n'arrive pas à couper la caméra"
                    a.informativeText = String(msg.dropFirst()) + "\n\nCouvre la caméra et regarde si le voyant vert est allumé."
                    NSApp.activate(ignoringOtherApps: true)
                    a.runModal()
                }
            }
            if let last = lines.last(where: { !$0.contains("|!") }), Date().timeIntervalSince(lastAlert) > 5 {
                lastAlert = Date()
                let who = last.split(separator: "|", maxSplits: 1).last.map(String.init) ?? "caméra"
                notify("Accès caméra bloqué : \(who)")
            }
            shownState = ""   // force menu refresh for the counter
        }
        eventsSize = size
        if shownState != readState() { refresh() }
    }

    @objc func block() {
        run("/usr/bin/sudo", ["-n", "/usr/local/libexec/camguard-ctl", "block"])
        run("/usr/bin/tccutil", ["reset", "Camera"])
        refresh()
    }

    @objc func allow() {
        // Admin password required: a script running as you cannot do this silently.
        let script = "do shell script \"/usr/local/libexec/camguard-ctl allow\" with prompt \"CamGuard veut autoriser la caméra.\" with administrator privileges"
        NSApp.activate(ignoringOtherApps: true)
        run("/usr/bin/osascript", ["-e", script])
        refresh()
    }

    @objc func quit() { exit(0) }

    func refresh() {
        shownState = readState()
        let b = blocked
        let img = NSImage(systemSymbolName: b ? "video.slash.fill" : "video.fill",
                          accessibilityDescription: b ? "Caméra bloquée" : "Caméra autorisée")
        item.button?.image = b ? img?.withSymbolConfiguration(.init(paletteColors: [.systemRed])) : img
        item.button?.image?.isTemplate = !b
        if !serviceUp {
            item.button?.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Protection arrêtée")?
                .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        }

        let menu = NSMenu()
        func label(_ s: String) { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        if !serviceUp {
            label("⚠︎ Protection ARRÊTÉE")
            let s = NSMenuItem(title: "Démarrer la protection… (mot de passe)", action: #selector(startService), keyEquivalent: "")
            s.target = self
            menu.addItem(s)
            menu.addItem(.separator())
        }
        label(b ? "Caméra BLOQUÉE (même pour macOS)" : "Caméra autorisée")
        if blockedCount > 0 { label("Tentatives bloquées : \(blockedCount)") }
        if !daemonInstalled { label("⚠︎ Service non installé : lance install.sh") }
        menu.addItem(.separator())
        let t = b ? NSMenuItem(title: "Autoriser la caméra… (mot de passe)", action: #selector(allow), keyEquivalent: "")
                  : NSMenuItem(title: "Bloquer la caméra", action: #selector(block), keyEquivalent: "")
        t.target = self
        menu.addItem(t)
        menu.addItem(.separator())
        let q = NSMenuItem(title: "Masquer l'icône (le blocage continue)", action: #selector(quit), keyEquivalent: "q")
        q.target = self
        menu.addItem(q)
        item.menu = menu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
