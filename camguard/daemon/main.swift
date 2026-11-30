import Foundation
import CoreMediaIO
import Darwin

// camguardd: CamGuard's root daemon. launchd starts it at boot, before any login, and keeps it alive.
// The state is forced to "blocked" at every boot. While blocked:
//
//  1. Prevention: the macOS camera driver jobs are disabled and unloaded in launchd, so nothing can
//     start them. Used only if a one-time self-test proves launchd also lets us load them back
//     (System Integrity Protection may refuse); otherwise CamGuard relies on 2 and 3.
//  2. Enforcement, independent of CoreMediaIO: every 100 ms, every process of the camera driver
//     account (_cmiodalassistants) and every known camera provider is killed.
//  3. Detection: a child process (--watch) follows the cameras through CoreMediaIO and reports a
//     running camera at once. A fresh --probe every 5 s checks the child's view and restarts the
//     child when it is stale. The daemon itself never exits on purpose.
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
let driverUID: uid_t? = getpwnam("_cmiodalassistants").map { $0.pointee.pw_uid }

struct Proc { let pid: pid_t; let name: String; let uid: uid_t; let start: UInt64 }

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
        out.append(Proc(pid: pid, name: (String(cString: path) as NSString).lastPathComponent, uid: info.uid, start: info.start))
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

let q = DispatchQueue(label: "camguardd")
let pq = DispatchQueue(label: "camguardd.prevention")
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

func noteKills(_ k: [String]) {
    guard !k.isEmpty else { return }
    killsTotal += k.count
    lastKillAt = Date()
}

// MARK: - Probe (fresh process, fresh CoreMediaIO view)

func probe() -> (devices: Int, running: [String])? {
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
        recordEvent("info", "Autorisation terminée : caméra rebloquée")
        log("autorisation expirée : bloqué")
    }
    if currentBlocked != s.blocked {
        currentBlocked = s.blocked
        episode = false; stage = 0
        if s.blocked {
            log("état : bloqué")
        } else {
            let until = s.allowUntil > 0 ? "jusqu'à \(Date(timeIntervalSince1970: s.allowUntil))" : "jusqu'au redémarrage"
            log("état : autorisé \(until)")
        }
        schedulePrevention()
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
    watcher_restarts=\(max(0, watcherStarts - 1))

    """
    atomicWrite(text, to: statusFile)
}

func tick() {
    syncState()
    let now = Date()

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
    withExtendedLifetime(timer) { dispatchMain() }
}

let args = CommandLine.arguments
if args.contains("--probe") {
    runProbe()
} else if args.contains("--watch") {
    runWatcher()
} else if args.contains("--targets") {
    for p in allProcs() where isTarget(p, all: false) { print("\(p.pid)\t\(p.uid)\t\(p.name)") }
    exit(0)
} else {
    runDaemon()
}
