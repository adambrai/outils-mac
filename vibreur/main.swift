// Vibreur : fait vibrer le trackpad du Mac quand une notification s'affiche.
// Menu bar app. Détection via la base du Centre de notifications (marche en Ne pas déranger),
// vibration via le Taptic Engine (framework privé MultitouchSupport, marche sans doigt posé).

import Cocoa
import IOKit
import SQLite3

// MARK: - Vibration

final class Haptics {
    private typealias CreateFn = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias OpenFn = @convention(c) (CFTypeRef) -> Int32
    private typealias ActuateFn = @convention(c) (CFTypeRef, Int32, UInt32, Float, Float) -> Int32

    private var actuator: CFTypeRef?
    private var actuate: ActuateFn?

    init() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let c = dlsym(h, "MTActuatorCreateFromDeviceID"),
              let o = dlsym(h, "MTActuatorOpen"),
              let a = dlsym(h, "MTActuatorActuate") else { log("MultitouchSupport introuvable"); return }
        let create = unsafeBitCast(c, to: CreateFn.self)
        let open = unsafeBitCast(o, to: OpenFn.self)
        actuate = unsafeBitCast(a, to: ActuateFn.self)

        // Premier trackpad qui sait vibrer (intégré ou Magic Trackpad).
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            let supported = IORegistryEntryCreateCFProperty(svc, "ActuationSupported" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
            guard supported,
                  let id = IORegistryEntryCreateCFProperty(svc, "Multitouch ID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
                  let act = create(id.uint64Value)?.takeRetainedValue(),
                  open(act) == 0 else { continue }
            actuator = act
            log("Trackpad prêt (id \(id))")
            return
        }
        log("Aucun trackpad avec retour haptique trouvé")
    }

    var available: Bool { actuator != nil }

    /// Joue `bursts` salves de `pulses` coups rapprochés (force 1 = léger … 6 = fort).
    /// Des coups très rapprochés se fondent en un bourdonnement, plus facile à sentir.
    func buzz(bursts: Int, pulses: Int, gapMs: Int, strength: Int32) {
        guard let act = actuator, let actuate else { return }
        let burstLength = pulses * gapMs + 250
        for b in 0..<bursts {
            for p in 0..<pulses {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(b * burstLength + p * gapMs)) {
                    _ = actuate(act, strength, 0, 0, 2.0)
                }
            }
        }
    }
}

// MARK: - Détection des notifications
// Lit la base du Centre de notifications. Elle est remplie même en mode
// Ne pas déranger / Concentration, quand aucune bannière ne s'affiche.
// Il faut donner à Vibreur l'« Accès complet au disque ».

final class NotificationWatcher {
    var onNew: (String) -> Void = { _ in }
    private(set) var hasAccess = false
    private var db: OpaquePointer?
    private var lastID: Int64 = -1
    private var timer: Timer?
    private let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db").path

    func start() {
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func openDB() -> Bool {
        if db != nil { return true }
        var h: OpaquePointer?
        if sqlite3_open_v2(path, &h, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
           sqlite3_exec(h, "SELECT 1 FROM record LIMIT 1", nil, nil, nil) == SQLITE_OK {
            db = h
            if !hasAccess { log("Base des notifications ouverte") }
            hasAccess = true
            return true
        }
        sqlite3_close(h)
        if hasAccess || lastID == -1 { log("Base des notifications inaccessible : donner l'Accès complet au disque à Vibreur") }
        hasAccess = false
        lastID = -2
        return false
    }

    private func poll() {
        guard openDB(), let db else { return }
        if lastID < 0 {
            // Premier passage : on ne vibre pas pour les anciennes notifs.
            lastID = queryInt("SELECT IFNULL(MAX(rec_id), 0) FROM record") ?? 0
            return
        }
        var stmt: OpaquePointer?
        let sql = "SELECT r.rec_id, IFNULL(a.identifier, '?') FROM record r LEFT JOIN app a ON a.app_id = r.app_id WHERE r.rec_id > ? ORDER BY r.rec_id"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { reset(); return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, lastID)
        var apps: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            lastID = max(lastID, sqlite3_column_int64(stmt, 0))
            apps.append(String(cString: sqlite3_column_text(stmt, 1)))
        }
        if !apps.isEmpty {
            log("Nouvelle(s) notification(s) : " + apps.joined(separator: ", "))
            onNew(apps.last!)
        }
    }

    private func queryInt(_ sql: String) -> Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
    }

    private func reset() { sqlite3_close(db); db = nil }
}

// MARK: - Journal (~/Library/Logs/Vibreur.log)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Vibreur.log")
func log(_ s: String) {
    let line = "[\(Date())] \(s)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - App (icône dans la barre des menus)

final class AppDelegate: NSObject, NSApplicationDelegate {
    let haptics = Haptics()
    let watcher = NotificationWatcher()
    var statusItem: NSStatusItem!
    let defaults = UserDefaults.standard

    var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled"); refreshMenu() }
    }
    // Niveaux : (nom, salves, coups par salve, écart en ms, force)
    let levels: [(String, Int, Int, Int, Int32)] = [
        ("Léger", 1, 2, 140, 3),
        ("Normal", 1, 3, 140, 6),
        ("Fort", 2, 8, 30, 6),
        ("Très fort", 3, 14, 25, 6),
    ]
    var level: Int {
        get { defaults.object(forKey: "level") as? Int ?? 2 }
        set { defaults.set(newValue, forKey: "level"); refreshMenu() }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refreshMenu()

        watcher.onNew = { [weak self] _ in self?.vibrate() }
        watcher.start()
        refreshMenu()
        if !watcher.hasAccess { openFDASettings() }

        // Met à jour le menu dès que l'accès est donné.
        var access = watcher.hasAccess
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.watcher.hasAccess != access { access = self.watcher.hasAccess; self.refreshMenu() }
        }
    }

    func vibrate() {
        guard enabled else { return }
        play()
    }

    func play() {
        let l = levels[min(max(level, 0), levels.count - 1)]
        haptics.buzz(bursts: l.1, pulses: l.2, gapMs: l.3, strength: l.4)
    }

    func refreshMenu() {
        let symbol = enabled ? "iphone.radiowaves.left.and.right" : "iphone.slash"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Vibreur")

        let menu = NSMenu()
        if !haptics.available {
            menu.addItem(withTitle: "⚠️ Pas de trackpad haptique", action: nil, keyEquivalent: "")
        }
        if !watcher.hasAccess {
            menu.addItem(item("⚠️ Donner l'Accès complet au disque…", #selector(openFDASettings)))
        }
        menu.addItem(item("Activé", #selector(toggleEnabled), state: enabled))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Intensité", action: nil, keyEquivalent: "")
        for (i, l) in levels.enumerated() {
            let it = item("   " + l.0, #selector(pickLevel(_:)), state: i == level)
            it.tag = i
            menu.addItem(it)
        }
        menu.addItem(.separator())
        menu.addItem(item("Tester la vibration", #selector(test), key: "t"))
        menu.addItem(.separator())
        menu.addItem(item("Ouvrir le journal", #selector(openLog)))
        menu.addItem(item("Quitter Vibreur", #selector(NSApplication.terminate(_:)), key: "q"))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector, key: String = "", state: Bool? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = action == #selector(NSApplication.terminate(_:)) ? nil : self
        if let state { i.state = state ? .on : .off }
        return i
    }

    @objc func toggleEnabled() { enabled.toggle() }
    @objc func pickLevel(_ sender: NSMenuItem) { level = sender.tag; play() }
    @objc func test() { play() }
    @objc func openLog() { NSWorkspace.shared.open(logURL) }
    @objc func openFDASettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
