import Foundation
import CoreMediaIO
import Darwin
import IOKit

// camguardd: CamGuard's root daemon. launchd starts it at boot, before any login, and keeps it alive.
// The state is forced to "blocked" at every boot. While blocked:
//
//  1. Prevention: the macOS camera driver jobs are disabled and unloaded in launchd, so nothing can
//     start them. Used only if a one-time self-test proves launchd also lets us load them back
//     (System Integrity Protection may refuse); otherwise CamGuard relies on 2 and 3.
//  2. Enforcement, independent of CoreMediaIO: every 10 ms, every process of the camera driver
//     account (_cmiodalassistants) is killed; every 50 ms, every process that opened a USB webcam
//     directly (libusb/libuvc, no driver, no camera permission) is killed; every 100 ms, every
//     known camera provider of any account is killed. Each cut driver becomes an event.
//  3. Detection: a child process (--watch) follows the cameras through CoreMediaIO and reports a
//     running camera at once. A fresh --probe every 5 s checks the child's view and restarts the
//     child when it is stale. The daemon itself never exits on purpose.
//
// It also keeps the menu bar app alive for the user at the console, and takes "block" requests
// from anyone through a drop box (blocking is the safe direction, so it needs no password).
//
// Modes: (none) daemon · --watch child · --probe one-shot check · --targets dry run (lists what
// would be killed, kills nothing).

setvbuf(stdout, nil, _IOLBF, 0)
func log(_ s: String) { print("\(Date()) \(s)") }

// MARK: - Processes

let knownProcs: Set<String> = [
    "appleh13camerad", "appleh16camerad", "cameracaptured", "cameraispd", "VDCAssistant",
    "AppleCameraAssistant", "UVCAssistant", "ContinuityCaptureAgent",
    "com.apple.cmio.videodriverkithostextension", "com.apple.cmio.uvcassistantextension",
]
// Generic helpers that also run under the driver account but never touch a camera.
let genericHelpers: Set<String> = ["distnoted", "cfprefsd", "trustd", "secinitd", "containermanagerd", "com.apple.geod"]
// 262 is the standard id of _cmiodalassistants: never lose the account-wide kill over a lookup.
let driverUID: uid_t? = getpwnam("_cmiodalassistants").map { $0.pointee.pw_uid } ?? 262
/// Processes that can deliver camera frames: their death means someone asked for a camera.
func isFrameSource(_ name: String) -> Bool {
    let n = name.lowercased()
    return ["appleh13camerad", "appleh16camerad", "cameracaptured", "cameraispd", "vdcassistant",
            "applecameraassistant", "uvcassistant", "continuitycaptureagent",
            "com.apple.cmio.videodriverkithostextension", "com.apple.cmio.uvcassistantextension"].contains(n)
        || n.contains("camera") || n.hasPrefix("usb:")
}

struct Proc { let pid: pid_t; let name: String; let path: String; let uid: uid_t; let start: UInt64 }

func bsdInfo(_ pid: pid_t) -> (uid: uid_t, start: UInt64)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (info.pbi_uid, info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec)
}

func allProcs() -> [Proc] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 256)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard count > 0 else { return [] }
    var out: [Proc] = []
    var path = [CChar](repeating: 0, count: 4096)
    for pid in pids.prefix(min(Int(count), pids.count)) where pid > 1 && pid != getpid() {
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, let info = bsdInfo(pid) else { continue }
        let full = String(cString: path)
        out.append(Proc(pid: pid, name: (full as NSString).lastPathComponent, path: full, uid: info.uid, start: info.start))
    }
    return out
}

/// all = false: every driver-account process except the generic helpers, plus known providers.
/// all = true (escalation): every driver-account process, helpers included.
func isTarget(_ p: Proc, all: Bool) -> Bool {
    if knownProcs.contains(p.name) { return true }
    guard let d = driverUID, p.uid == d else { return false }
    return all || !genericHelpers.contains(p.name)
}

@discardableResult
func killTargets(all: Bool = false) -> [String] {
    var killed: [String] = []
    for p in allProcs() where isTarget(p, all: all) {
        // The PID may have been reused since the listing: only kill the very same process.
        guard let now = bsdInfo(p.pid), now.uid == p.uid, now.start == p.start else { continue }
        if kill(p.pid, SIGKILL) == 0 { killed.append(p.name) }
    }
    return killed
}

// MARK: - Fast path (own queue, every 10 ms)

func procName(_ pid: pid_t) -> String? {
    var path = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    return (String(cString: path) as NSString).lastPathComponent
}

/// Only the processes of the camera driver account: a handful, about 15 µs to list.
func driverPIDs() -> [pid_t] {
    guard let d = driverUID else { return [] }
    let bytes = proc_listpids(UInt32(PROC_UID_ONLY), d, nil, 0)
    guard bytes > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 64)
    let got = proc_listpids(UInt32(PROC_UID_ONLY), d, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard got > 0 else { return [] }
    return pids.prefix(Int(got) / MemoryLayout<pid_t>.size).filter { $0 > 1 }
}

func ioInt(_ e: io_registry_entry_t, _ key: String) -> Int? {
    (IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
}

func ioCreatorPID(_ e: io_registry_entry_t) -> pid_t? {
    // "IOUserClientCreator" = "pid 1234, name"
    guard let c = IORegistryEntryCreateCFProperty(e, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String,
          c.hasPrefix("pid "), let comma = c.firstIndex(of: ",") else { return nil }
    return pid_t(c[c.index(c.startIndex, offsetBy: 4)..<comma].trimmingCharacters(in: .whitespaces))
}

/// Processes with an IOKit connection to a USB webcam: on the device itself (how libusb opens it)
/// or anywhere under one of its video interfaces (class 14). Connections under its other
/// interfaces (the webcam's microphone, for instance) are left alone.
func usbVideoClients() -> [pid_t] {
    var out: [pid_t] = []
    var devices: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &devices) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(devices) }
    while case let dev = IOIteratorNext(devices), dev != 0 {
        defer { IOObjectRelease(dev) }
        var video = ioInt(dev, "bDeviceClass") == 14
        var found: [pid_t] = []
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(dev, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            if let pid = ioCreatorPID(child) { found.append(pid) }
            guard ioInt(child, "bInterfaceClass") == 14 else { continue }
            video = true
            var sub: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(child, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &sub) == KERN_SUCCESS else { continue }
            while case let e = IOIteratorNext(sub), e != 0 {
                if let pid = ioCreatorPID(e) { found.append(pid) }
                IOObjectRelease(e)
            }
            IOObjectRelease(sub)
        }
        IOObjectRelease(children)
        if video { out.append(contentsOf: found) }
    }
    return out.filter { $0 > 1 && $0 != getpid() }
}

let fq = DispatchQueue(label: "camguardd.fast", qos: .userInteractive)
var fastTicks = 0   // fq only

func fastTick() {
    guard readState().blocked else { return }
    var killed: [String] = []
    for pid in driverPIDs() {
        guard let name = procName(pid), !genericHelpers.contains(name),
              let info = bsdInfo(pid), info.uid == driverUID else { continue }
        if kill(pid, SIGKILL) == 0 { killed.append(name) }
    }
    fastTicks += 1
    if fastTicks % 5 == 0 {
        for pid in usbVideoClients() {
            let name = procName(pid) ?? "pid \(pid)"
            if kill(pid, SIGKILL) == 0 { killed.append("usb:" + name) }
        }
    }
    if !killed.isEmpty { q.async { noteKills(killed) } }
}

// MARK: - Files

func atomicWrite(_ text: String, to path: String, mode: mode_t = 0o644) {
    let tmp = path + ".tmp"
    unlink(tmp)
    guard FileManager.default.createFile(atPath: tmp, contents: Data(text.utf8),
                                         attributes: [.posixPermissions: Int(mode)]) else { return }
    chown(tmp, 0, 0)
    rename(tmp, path)
}

func recordEvent(_ level: String, _ text: String) {
    let fm = FileManager.default
    if let size = (try? fm.attributesOfItem(atPath: eventsFile))?[.size] as? NSNumber, size.intValue > 256 * 1024 {
        rename(eventsFile, eventsFile + ".1")
    }
    if !fm.fileExists(atPath: eventsFile) {
        fm.createFile(atPath: eventsFile, contents: nil, attributes: [.posixPermissions: 0o644])
        chown(eventsFile, 0, 0)
    }
    let line = "\(Int(Date().timeIntervalSince1970))|\(level)|\(sanitize(text, max: 200))\n"
    if let h = FileHandle(forWritingAtPath: eventsFile) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    }
}

// MARK: - launchd prevention

let systemJobs = ["com.apple.appleh13camerad", "com.apple.appleh16camerad", "com.apple.cameracaptured",
                  "com.apple.cameraispd", "com.apple.cmio.VDCAssistant", "com.apple.cmio.uvcassistantextension",
                  "com.apple.cmio.videodriverkithostextension"]
let userJobs = ["com.apple.cmio.ContinuityCaptureAgent", "com.apple.cmio.LaunchCMIOUserExtensionsAgent"]
let preventionFile = stateDir + "/prevention"   // "<ok|unsupported> <macOS build>", from the self-test

@discardableResult
func launchctl(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    let deadline = Date().addingTimeInterval(10)
    while p.isRunning && Date() < deadline { usleep(20_000) }
    if p.isRunning { p.terminate(); return -2 }
    return p.terminationStatus
}

func loaded(_ target: String) -> Bool { launchctl(["print", target]) == 0 }

func consoleUID() -> uid_t? {
    var st = stat()
    guard stat("/dev/console", &st) == 0, st.st_uid != 0 else { return nil }
    return st.st_uid
}

func osBuild() -> String {
    var size = 0
    sysctlbyname("kern.osversion", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("kern.osversion", &buf, &size, nil, 0)
    return String(cString: buf)
}

/// Can we unload an Apple camera job AND load it back? Tested once per macOS build on a legacy
/// driver (VDCAssistant), and only trusted if both steps work. Never retried after a failure on
/// the same build, so a refusal can never leave a camera driver unloaded twice.
func preventionSelfTest() -> String {
    let build = osBuild()
    let saved = ((try? String(contentsOfFile: preventionFile, encoding: .utf8)) ?? "").split(separator: " ").map(String.init)
    if saved.count == 2, saved[1].trimmingCharacters(in: .whitespacesAndNewlines) == build, ["ok", "unsupported"].contains(saved[0]) {
        return saved[0]
    }
    let label = "com.apple.cmio.VDCAssistant", target = "system/\(label)"
    let plist = "/System/Library/LaunchDaemons/\(label).plist"
    var result = "unsupported"
    if FileManager.default.fileExists(atPath: plist), loaded(target),
       launchctl(["bootout", target]) == 0, !loaded(target) {
        if launchctl(["bootstrap", "system", plist]) == 0, loaded(target) {
            result = "ok"
        } else {
            log("ATTENTION : \(label) n'a pas pu être rechargé, il reviendra au prochain redémarrage")
        }
    }
    atomicWrite("\(result) \(build)\n", to: preventionFile)
    return result
}

/// on = true: disable + unload every camera driver job. on = false: enable + load them back.
/// Returns "done/total" for the jobs that ended in the wanted state.
func applyPrevention(_ on: Bool, guiUID: uid_t?) -> (done: Int, total: Int) {
    var done = 0, total = 0
    func handle(_ domain: String, _ label: String, _ plist: String) {
        guard FileManager.default.fileExists(atPath: plist) else { return }
        total += 1
        let target = "\(domain)/\(label)"
        if on {
            launchctl(["disable", target])
            if loaded(target) { launchctl(["bootout", target]) }
            if !loaded(target) { done += 1 }
        } else {
            launchctl(["enable", target])
            if !loaded(target) { launchctl(["bootstrap", domain, plist]) }
            if loaded(target) { done += 1 }
        }
    }
    for l in systemJobs { handle("system", l, "/System/Library/LaunchDaemons/\(l).plist") }
    if let u = guiUID { for l in userJobs { handle("gui/\(u)", l, "/System/Library/LaunchAgents/\(l).plist") } }
    return (done, total)
}

// MARK: - Daemon state (only touched on q)

let q = DispatchQueue(label: "camguardd", qos: .userInteractive)
let pq = DispatchQueue(label: "camguardd.prevention", qos: .userInitiated)
let appExec = stateDir + "/CamGuard.app/Contents/MacOS/CamGuard"
let agentPlist = "/Library/LaunchAgents/local.camguard.plist"
var selfPath = "/Library/PrivilegedHelperTools/camguardd"

var currentBlocked: Bool? = nil
var preventionMode = "untested"      // ok | unsupported | untested
var preventionActive = false
var preventionSummary = "-"
var preventionUID: uid_t? = nil

var watcher: Process? = nil
var watcherStarts = 0
var lastWatcherStart = Date.distantPast
var lastBeat = Date.distantPast
var watcherDevices = -1
var probeDevices = -1
var probing = false
var lastProbeAt = Date.distantPast
var probeFailures = 0

var episode = false
var episodeStart = Date.distantPast
var stage = 0
var killsTotal = 0
var lastKillAt: Date? = nil
var lastKilled = "-"
var lastSelfTrigger = Date.distantPast    // our own probe / watcher start can wake a driver
var lastSourceEvent: [String: Date] = [:]
var lastTickAt = Date()
var lateTicks = 0
var lastLateLog = Date.distantPast
var consoleSince: (uid: uid_t, at: Date)? = nil
var lastAppCheck = Date.distantPast
var lastAppRelaunch = Date.distantPast
var lastKillLog = Date.distantPast
var lastStatus = Date.distantPast
var lastConsoleCheck = Date.distantPast

func ownPath() -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(getpid(), &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : selfPath
}

// MARK: - Watcher child

final class LineReader {
    private var buf = Data()
    private let onLine: (String) -> Void
    init(_ onLine: @escaping (String) -> Void) { self.onLine = onLine }
    func feed(_ d: Data) {
        buf.append(d)
        while let i = buf.firstIndex(of: 0x0A) {
            let line = String(decoding: buf[buf.startIndex..<i], as: UTF8.self)
            buf.removeSubrange(buf.startIndex...i)
            onLine(line)
        }
        if buf.count > 65_536 { buf.removeAll() }
    }
}

func restartWatcher(reason: String) {
    if let w = watcher, w.isRunning { kill(w.processIdentifier, SIGKILL) }
    watcher = nil
    watcherDevices = -1
    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["--watch"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    let reader = LineReader { line in q.async { handleWatcherLine(line) } }
    pipe.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { h.readabilityHandler = nil } else { reader.feed(d) }
    }
    lastWatcherStart = Date()
    lastBeat = Date()
    lastSelfTrigger = Date()
    do { try p.run() } catch { log("observateur impossible à lancer : \(error)"); return }
    watcher = p
    watcherStarts += 1
    if watcherStarts > 1 { log("observateur relancé : \(reason)") }
}

/// "S <device count> <running camera names separated by |>"
func handleWatcherLine(_ line: String) {
    let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count >= 2, parts[0] == "S", let n = Int(parts[1]) else { return }
    lastBeat = Date()
    watcherDevices = n
    let names = parts.count == 3 ? parts[2].split(separator: "|").map(String.init) : []
    if names.isEmpty { episode = false; stage = 0 } else { cameraRunning(names, source: "instantané") }
}

func cameraRunning(_ names: [String], source: String) {
    guard currentBlocked == true else { return }
    let killed = killTargets()
    noteKills(killed)
    let now = Date()
    let list = names.joined(separator: ", ")
    if !episode {
        episode = true; episodeStart = now; stage = 0
        recordEvent("info", "Accès caméra bloqué : \(list)")
        log("bloqué (\(source)) : \(list) ; coupé : \(killed.joined(separator: " "))")
        return
    }
    let age = now.timeIntervalSince(episodeStart)
    if stage == 0 && age > 1 {
        // Still reported after a second: cut everything under the driver account and get a
        // fresh view (a stale view keeps saying "running" for a camera that is already off).
        stage = 1
        let k = killTargets(all: true)
        noteKills(k)
        restartWatcher(reason: "caméra encore signalée active")
        recordEvent("warn", "Caméra toujours signalée active, coupure renforcée : \(list)")
        log("ESCALADE : \(list) ; coupé : \(k.joined(separator: " "))")
    } else if stage == 1 && age > 4 {
        stage = 2
        recordEvent("alert", "Impossible de couper \(list). Couvre la caméra.")
        log("ALERTE : impossible de couper \(list)")
    }
}

// launchd relaunches some agents on its own (ContinuityCaptureAgent every ~10 s, even with no app
// asking for a camera). Those restarts are killed like any other but are not camera requests:
// a name killed at a steady 5-20 s rhythm (3 times in a row) is treated as such until it stops.
var killTimes: [String: [Date]] = [:]
let keptAliveByLaunchd: Set<String> = ["ContinuityCaptureAgent"]

func respawnsOnItsOwn(_ name: String, _ now: Date) -> Bool {
    if keptAliveByLaunchd.contains(name) { return true }
    var t = (killTimes[name] ?? []).filter { now.timeIntervalSince($0) < 60 }
    t.append(now)
    killTimes[name] = Array(t.suffix(4))
    guard t.count >= 4 else { return false }
    let gaps = zip(t.dropFirst(), t).map { $0.timeIntervalSince($1) }.suffix(3)
    return gaps.allSatisfy { $0 >= 5 && $0 <= 20 }
}

func noteKills(_ k: [String]) {
    guard !k.isEmpty else { return }
    let now = Date()
    killsTotal += k.count
    lastKillAt = now
    lastKilled = k.last ?? "-"
    // A frame-capable driver that started on its own means a camera was requested: say so,
    // unless our own probe or watcher (re)start just woke it, or launchd simply keeps it alive.
    let selfInduced = now.timeIntervalSince(lastSelfTrigger) < 2
    for name in Set(k) where isFrameSource(name) && (!selfInduced || name.hasPrefix("usb:")) {
        guard !respawnsOnItsOwn(name, now) || name.hasPrefix("usb:") else { continue }
        if let last = lastSourceEvent[name], now.timeIntervalSince(last) < 10 { continue }
        lastSourceEvent[name] = now
        if name.hasPrefix("usb:") {
            recordEvent("warn", "Accès direct à une webcam USB coupé : \(name.dropFirst(4))")
            log("ACCÈS USB DIRECT coupé : \(name)")
        } else {
            // Level "kill": counted by the menu, summarised at most every 10 min (macOS itself
            // retries camera registration in bursts, so one notification per kill is noise).
            recordEvent("kill", "Accès caméra bloqué : pilote \(name) démarré puis coupé")
            log("pilote démarré puis coupé : \(name)")
        }
    }
}

// MARK: - Probe (fresh process, fresh CoreMediaIO view)

func probe() -> (devices: Int, running: [String])? {
    q.async { lastSelfTrigger = Date() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["--probe"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(5)
    while p.isRunning && Date() < deadline { usleep(10_000) }
    if p.isRunning { kill(p.processIdentifier, SIGKILL); return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    var lines = out.split(separator: "\n").map(String.init)
    guard let first = lines.first, first.hasPrefix("#"), let n = Int(first.dropFirst()) else { return nil }
    lines.removeFirst()
    return (n, lines)
}

func handleProbe(_ r: (devices: Int, running: [String])?) {
    guard let r else {
        probeFailures += 1
        if probeFailures % 12 == 1 { log("sonde sans réponse (\(probeFailures))") }
        return
    }
    probeFailures = 0
    probeDevices = r.devices
    if !r.running.isEmpty && currentBlocked == true && !episode {
        // The child did not report it: its view is stale.
        recordEvent("warn", "Caméra active non signalée par l'observateur : \(r.running.joined(separator: ", "))")
        cameraRunning(r.running, source: "chien de garde")
        restartWatcher(reason: "caméra active manquée")
        return
    }
    if Date().timeIntervalSince(lastWatcherStart) > 3, watcherDevices >= 0, r.devices != watcherDevices {
        restartWatcher(reason: "vue périmée (\(watcherDevices) caméra(s) contre \(r.devices))")
    }
}

// MARK: - State and prevention

func syncState() {
    let raw = rawState()
    let s = readState(raw)
    if s.blocked && raw.hasPrefix("allowed") {
        atomicWrite("blocked\n", to: stateFile)
        pendingBlockReason = " : fin de l'autorisation"
        log("autorisation expirée : bloqué")
    }
    if currentBlocked != s.blocked {
        let wasBlocked = currentBlocked
        currentBlocked = s.blocked
        episode = false; stage = 0
        if s.blocked {
            log("état : bloqué")
            relaunchGeneration += 1        // cancels a camera restart still in progress
            if wasBlocked == false {
                // Drivers legitimately running during the allowed period are now cut: not an attack.
                lastSelfTrigger = Date()
                recordEvent("state", "Caméra bloquée" + (pendingBlockReason ?? ""))
            }
            schedulePrevention()
        } else {
            log("état : autorisé \(untilText(s))")
            schedulePrevention()           // in launchd prevention mode, jobs must be back first (same queue)
            scheduleRelaunch(s)
        }
        pendingBlockReason = nil
    }
}

// MARK: - Allow: bring the camera back

// While blocked, every camera driver is killed as soon as it starts. After enough of those deaths,
// registerassistantservice (Apple's root service that registers camera extensions) stops asking
// launchd to start cameracaptured, so no camera is published at all until it is reset — normally
// by a reboot. "Allow" therefore has to undo that, in steps, stopping as soon as the camera is back:
//   1. start cameracaptured directly;
//   2. restart registerassistantservice (what a reboot does). launchctl refuses it under SIP
//      (error 150), but a direct SIGKILL from root is allowed and launchd starts it again clean
//      (verified on macOS 27.2.1: all cameras were published again within 5 s);
//   3. start every camera job again.
// Success means the camera an app of the logged-in user would use is visible again (checked by a
// child that runs as that user, not as root). Nothing here changes a job's enabled/disabled setting.

var pendingBlockReason: String? = nil
var relaunchGeneration = 0
var relaunchReport = "-"

func untilText(_ s: GuardState) -> String {
    guard s.allowUntil > 0 else { return "jusqu'au redémarrage" }
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return "jusqu'à " + f.string(from: Date(timeIntervalSince1970: s.allowUntil))
}

/// Real (non-virtual) cameras visible to the logged-in user right now, with their transport
/// (built-in, USB...). nil = the check itself could not run.
func cameraBack(_ uid: uid_t?, dropPrivileges: Bool) -> [String]? {
    let p = Process()
    if let u = uid {
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["asuser", String(u), selfPath, "--devices"] + (dropPrivileges ? [String(u)] : [])
    } else {
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["--devices"]
    }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(4)
    while p.isRunning && Date() < deadline { usleep(10_000) }
    if p.isRunning { kill(p.processIdentifier, SIGKILL); return nil }
    guard p.terminationStatus == 0 else { return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    var found: [String] = []
    for line in out.split(separator: "\n") {
        let f = line.split(separator: "\t", maxSplits: 1).map(String.init)
        guard f.count == 2 else { continue }
        if f[0] == "bltn" || f[0] == "usb " { found.append(f[1]) }   // the Mac's own or a USB webcam
    }
    return found
}

func shortLabel(_ l: String) -> String { String(l.split(separator: ".").last ?? Substring(l)) }

let registrarPath = "/System/Library/Frameworks/CoreMediaIO.framework/Versions/A/Resources/com.apple.cmio.registerassistantservice"

/// Restart Apple's camera registration service. Returns a short report for the status file.
func restartRegistrar() -> String {
    let r = launchctl(["kickstart", "-k", "system/com.apple.cmio.registerassistantservice"])
    if r == 0 { return "registerassistant=0" }
    // Only that exact root process, identified by its full path.
    let victims = allProcs().filter { $0.uid == 0 && $0.path == registrarPath }
    var killed = 0
    for p in victims {
        guard let now = bsdInfo(p.pid), now.uid == 0, now.start == p.start else { continue }
        if kill(p.pid, SIGKILL) == 0 { killed += 1 }
    }
    usleep(300_000)
    // It is started on demand; make sure it is running again.
    let k = launchctl(["kickstart", "system/com.apple.cmio.registerassistantservice"])
    return "registerassistant=\(r) arrêt-direct=\(killed) relance=\(k)"
}

func scheduleRelaunch(_ s: GuardState) {
    relaunchGeneration += 1
    let gen = relaunchGeneration
    let uid = consoleUID()
    let until = untilText(s)
    pq.async {
        let deadline = Date().addingTimeInterval(25)
        var steps: [String] = []
        var cams: [String] = []
        var drop = true
        func go() -> Bool { !readState().blocked && Date() < deadline }
        func waitForCamera(_ seconds: Double) -> Bool {
            let end = min(deadline, Date().addingTimeInterval(seconds))
            repeat {
                if readState().blocked { return false }
                var r = cameraBack(uid, dropPrivileges: drop)
                if r == nil && drop {
                    drop = false                          // could not switch to the user: say so
                    steps.append("vérif-en-root")
                    r = cameraBack(uid, dropPrivileges: false)
                }
                cams = r ?? []
                if !cams.isEmpty { return true }
                usleep(500_000)
            } while Date() < end
            return false
        }
        var ok = waitForCamera(1)
        if !ok && go() {
            steps.append("cameracaptured=\(launchctl(["kickstart", "system/com.apple.cameracaptured"]))")
            ok = waitForCamera(4)
        }
        if !ok && go() {
            steps.append(restartRegistrar())
            ok = waitForCamera(8)
        }
        if !ok && go() {
            for l in systemJobs where loaded("system/\(l)") {
                steps.append("\(shortLabel(l))=\(launchctl(["kickstart", "system/\(l)"]))")
            }
            if let u = uid {
                for l in userJobs where loaded("gui/\(u)/\(l)") {
                    steps.append("\(shortLabel(l))=\(launchctl(["kickstart", "gui/\(u)/\(l)"]))")
                }
            }
            ok = waitForCamera(8)
        }
        let report = (steps.isEmpty ? "déjà là" : steps.joined(separator: " ")) + (ok ? " -> ok" : " -> échec")
        q.async {
            relaunchReport = report
            log("autorisation : relance caméra \(report)")
            guard gen == relaunchGeneration, currentBlocked == false else { return }
            if ok {
                recordEvent("state", "Caméra autorisée \(until) : \(cams.joined(separator: ", ")) prête. Si une app était déjà ouverte, rouvre-la.")
            } else {
                recordEvent("warn", "Caméra autorisée \(until), mais macOS ne la rend pas encore. Rouvre l'app dans un instant ; sinon redémarre le Mac.")
            }
        }
    }
}

func schedulePrevention() {
    guard preventionMode == "ok", let blocked = currentBlocked else { return }
    let uid = consoleUID()
    preventionUID = uid
    pq.async {
        let r = applyPrevention(blocked, guiUID: uid)
        q.async {
            preventionActive = blocked && r.done == r.total
            preventionSummary = "\(r.done)/\(r.total)"
            log("prévention : pilotes \(blocked ? "déchargés" : "rechargés") \(r.done)/\(r.total)")
            if !blocked && r.done < r.total {
                recordEvent("warn", "Caméra autorisée, mais certains pilotes ne sont pas revenus : redémarre le Mac si elle ne marche pas.")
            }
        }
    }
}

func writeStatus() {
    let s = readState()
    let prevention = preventionMode == "ok" ? (preventionActive ? "on" : "off") : preventionMode
    let text = """
    updated=\(Int(Date().timeIntervalSince1970))
    pid=\(getpid())
    state=\(s.blocked ? "blocked" : "allowed")
    allow_until=\(Int(s.allowUntil))
    devices_watch=\(watcherDevices)
    devices_probe=\(probeDevices)
    prevention=\(prevention)
    prevention_jobs=\(preventionSummary)
    kills=\(killsTotal)
    last_kill=\(lastKillAt.map { Int($0.timeIntervalSince1970) } ?? 0)
    last_killed=\(sanitize(lastKilled))
    late_ticks=\(lateTicks)
    relaunch=\(sanitize(relaunchReport, max: 300))
    watcher_restarts=\(max(0, watcherStarts - 1))

    """
    atomicWrite(text, to: statusFile)
}

/// Anyone may ask for "blocked" by dropping a file; the content is never read.
func checkRequests() {
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: requestsDir), !items.isEmpty else { return }
    for i in items { unlink(requestsDir + "/" + i) }
    if rawState() != "blocked" {
        atomicWrite("blocked\n", to: stateFile)
        pendingBlockReason = " à ta demande"
        log("blocage demandé")
    }
}

/// The menu bar app is the user's only alarm: whoever stops it, root starts it again.
func superviseApp() {
    guard let u = consoleUID(), FileManager.default.fileExists(atPath: appExec) else { consoleSince = nil; return }
    if consoleSince?.uid != u { consoleSince = (u, Date()) }
    guard let since = consoleSince, Date().timeIntervalSince(since.at) > 20 else { return }   // let the login finish
    if allProcs().contains(where: { $0.uid == u && $0.path == appExec }) { return }
    guard Date().timeIntervalSince(lastAppRelaunch) > 30 else { return }
    lastAppRelaunch = Date()
    recordEvent("warn", "L'icône CamGuard avait été arrêtée : relancée")
    log("icône absente pour l'utilisateur \(u) : relance")
    pq.async {
        let t = "gui/\(u)/local.camguard"
        launchctl(["enable", t])
        if !loaded(t) { launchctl(["bootstrap", "gui/\(u)", agentPlist]) }
        launchctl(["kickstart", t])
    }
}

func tick() {
    let now = Date()
    let gap = now.timeIntervalSince(lastTickAt)
    lastTickAt = now
    if gap > 0.25 {
        lateTicks += 1
        if now.timeIntervalSince(lastLateLog) > 60 { lastLateLog = now; log("service en retard de \(Int(gap * 1000)) ms (\(lateTicks) fois)") }
    }
    checkRequests()
    syncState()

    // Layer 2: while blocked, no camera driver may live, whatever CoreMediaIO says.
    if currentBlocked == true {
        let k = killTargets()
        noteKills(k)
        if !k.isEmpty && now.timeIntervalSince(lastKillLog) > 30 {
            lastKillLog = now
            log("pilotes caméra relancés puis coupés : \(k.joined(separator: " ")) (total \(killsTotal))")
        }
    }

    // Layer 3: the watcher must be alive and talking.
    if (watcher?.isRunning != true || now.timeIntervalSince(lastBeat) > 2), now.timeIntervalSince(lastWatcherStart) > 1 {
        restartWatcher(reason: watcher?.isRunning == true ? "muet depuis 2 s" : "arrêté")
    }
    if !probing && now.timeIntervalSince(lastProbeAt) > 5 {
        lastProbeAt = now
        probing = true
        DispatchQueue.global().async {
            let r = probe()
            q.async { probing = false; handleProbe(r) }
        }
    }

    // A different user at the console gets the same treatment for their session's camera jobs.
    if now.timeIntervalSince(lastConsoleCheck) > 5 {
        lastConsoleCheck = now
        if preventionMode == "ok", consoleUID() != preventionUID { schedulePrevention() }
    }

    if now.timeIntervalSince(lastAppCheck) > 5 {
        lastAppCheck = now
        superviseApp()
    }

    if now.timeIntervalSince(lastStatus) >= 1 {
        lastStatus = now
        writeStatus()
    }
}

// MARK: - Modes

func runProbe() -> Never {
    let devices = cmioDevices()
    print("#\(devices.count)")
    for name in runningCameras(devices) { print(sanitize(name)) }
    exit(0)
}

let wq = DispatchQueue(label: "camguardd.watch")
var wWatched = Set<CMIOObjectID>()
var wTimer: DispatchSourceTimer? = nil

func wReport() {
    let devices = cmioDevices()
    for id in devices where !wWatched.contains(id) {
        var a = addr(kCMIODevicePropertyDeviceIsRunningSomewhere,
                     UInt32(kCMIOObjectPropertyScopeWildcard), UInt32(kCMIOObjectPropertyElementWildcard))
        if CMIOObjectAddPropertyListenerBlock(id, &a, wq, { _, _ in wReport() }) == 0 { wWatched.insert(id) }
    }
    wWatched.formIntersection(devices)
    let running = runningCameras(devices).map { sanitize($0) }
    print("S \(devices.count) \(running.joined(separator: "|"))")
}

func runWatcher() -> Never {
    cmioUseOwnThread()
    var sys = addr(kCMIOHardwarePropertyDevices)
    _ = CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &sys, wq) { _, _ in wReport() }
    let t = DispatchSource.makeTimerSource(queue: wq)
    t.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
    t.setEventHandler {
        if getppid() == 1 { exit(0) }   // the daemon is gone: do not linger
        wReport()
    }
    t.resume()
    wTimer = t
    RunLoop.main.run()
    exit(0)
}

func runDaemon() -> Never {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
    chown(stateDir, 0, 0)
    chmod(stateDir, 0o755)
    atomicWrite("blocked\n", to: stateFile)
    if !fm.fileExists(atPath: eventsFile) { fm.createFile(atPath: eventsFile, contents: nil) }
    chown(eventsFile, 0, 0)
    chmod(eventsFile, 0o644)
    var st = stat()
    if lstat(requestsDir, &st) == 0 && (st.st_mode & S_IFMT) != S_IFDIR { unlink(requestsDir) }
    mkdir(requestsDir, 0o755)
    chown(requestsDir, 0, 0)
    chmod(requestsDir, 0o1733)
    selfPath = ownPath()

    q.sync {
        restartWatcher(reason: "démarrage")
        log("camguardd démarré (pid \(getpid())), état bloqué")
    }
    pq.async {
        let mode = preventionSelfTest()
        q.async {
            preventionMode = mode
            log(mode == "ok" ? "prévention par launchd : disponible"
                             : "prévention par launchd : refusée par macOS, protection par coupure seule")
            schedulePrevention()
        }
    }

    let timer = DispatchSource.makeTimerSource(queue: q)
    timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
    timer.setEventHandler { tick() }
    timer.resume()
    let fast = DispatchSource.makeTimerSource(queue: fq)
    fast.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
    fast.setEventHandler { fastTick() }
    fast.resume()
    withExtendedLifetime((timer, fast)) { dispatchMain() }
}

let args = CommandLine.arguments
if args.contains("--probe") {
    runProbe()
} else if let i = args.firstIndex(of: "--devices") {
    // With a uid (and started as root): become that user for good before touching CoreMediaIO,
    // so the check sees what that user's apps see and nothing the user controls runs as root.
    if i + 1 < args.count, getuid() == 0 || geteuid() == 0 {
        guard let u = uid_t(args[i + 1]), u != 0, let pw = getpwuid(u),
              initgroups(pw.pointee.pw_name, Int32(bitPattern: pw.pointee.pw_gid)) == 0,
              setgid(pw.pointee.pw_gid) == 0, setuid(u) == 0,
              getuid() == u, geteuid() == u, setuid(0) != 0 else { exit(1) }
    }
    for id in cmioDevices() { print("\(fourCC(transportType(id)))\t\(sanitize(deviceName(id)))") }
    exit(0)
} else if args.contains("--watch") {
    runWatcher()
} else if args.contains("--targets") {
    for p in allProcs() where isTarget(p, all: false) { print("\(p.pid)\t\(p.uid)\t\(p.name)") }
    for pid in driverPIDs() { print("compte caméra : \(pid) \(procName(pid) ?? "?")") }
    for pid in usbVideoClients() { print("accès USB direct : \(pid) \(procName(pid) ?? "?")") }
    exit(0)
} else {
    runDaemon()
}
