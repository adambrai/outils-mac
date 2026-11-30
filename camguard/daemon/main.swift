import Foundation
import CoreMediaIO
import Darwin

// CamGuard root daemon. Started by launchd at boot (before any login), always restarted.
// While the state is "blocked" (the default, and forced at every boot), it kills the
// camera driver processes the moment any camera starts, whoever asked for it:
// apps, browsers, scripts or macOS itself.
//
// Detection: CoreMediaIO change callbacks (instant) + a 100 ms scan as a safety net.
// Kill: direct kill(2) by PID, no subprocess.
// Unknown driver: if a camera keeps running after the kill, every process of the
// camera driver account (_cmiodalassistants) is killed, then an alert is raised.

setvbuf(stdout, nil, _IOLBF, 0)
func log(_ s: String) { print("\(Date()) \(s)") }

let knownProcs: Set<String> = ["appleh13camerad", "appleh16camerad", "cameracaptured", "VDCAssistant",
                               "AppleCameraAssistant", "UVCAssistant", "ContinuityCaptureAgent"]
let driverUID: uid_t? = getpwnam("_cmiodalassistants").map { $0.pointee.pw_uid }
let q = DispatchQueue(label: "camguardd")

// MARK: - Processes

struct Proc { let pid: pid_t; let name: String; let uid: uid_t }

func allProcs() -> [Proc] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 64)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    var out: [Proc] = []
    var path = [CChar](repeating: 0, count: 4096)
    for pid in pids.prefix(Int(max(count, 0))) where pid > 1 {
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
        let name = (String(cString: path) as NSString).lastPathComponent
        var info = proc_bsdinfo()
        let sz = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        out.append(Proc(pid: pid, name: name, uid: sz > 0 ? info.pbi_uid : uid_t.max))
    }
    return out
}

@discardableResult
func killWhere(_ match: (Proc) -> Bool) -> [String] {
    var killed: [String] = []
    for p in allProcs() where match(p) {
        if kill(p.pid, SIGKILL) == 0 { killed.append(p.name) }
    }
    return killed
}

func killKnown() -> [String] { killWhere { knownProcs.contains($0.name) } }
// Generic helpers that also run under the driver account but never touch the camera.
let genericHelpers: Set<String> = ["distnoted", "cfprefsd", "trustd", "secinitd", "containermanagerd", "com.apple.geod"]
func killAllDrivers() -> [String] {
    guard let uid = driverUID else { return [] }
    return killWhere { ($0.uid == uid && !genericHelpers.contains($0.name)) || knownProcs.contains($0.name) }
}

// Ground truth: after a driver is killed, this process's CoreMediaIO view can keep saying
// "running" for a while (nobody is left to update it). A fresh process asks again.
// nil = inconclusive (timeout, or no camera visible yet): never treated as off or as a failure.
func probe() -> [String]? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/local/libexec/camguardd")
    p.arguments = ["--probe"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(5)
    while p.isRunning && Date() < deadline { usleep(10_000) }
    if p.isRunning { p.terminate(); return nil }
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    var lines = out.split(separator: "\n").map(String.init)
    guard let first = lines.first, first.hasPrefix("#"), first != "#0" else { return nil }
    lines.removeFirst()
    return lines
}

// MARK: - Events for the menu bar app

func recordEvent(_ text: String) {
    let line = "\(Int(Date().timeIntervalSince1970))|\(text.replacingOccurrences(of: "\n", with: " "))\n"
    if let h = FileHandle(forWritingAtPath: eventsFile) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    }
}

// MARK: - Enforcement

var episode = false          // a camera was reported running and we cut it
var stale = false            // fresh probe said it is actually off: old report, ignore
var stage = 0                // 0 normal, 1 unknown driver cut, 2 alert raised
var lastProbe = Date.distantPast
var probing = false
var lastSweep = Date.distantPast
var watched = Set<CMIOObjectID>()

var tickCount = 0
var lastQuietLog = Date.distantPast
var lastWatchdog = Date()

func check(_ source: String) {
    guard readState() == "blocked" else { episode = false; return }

    // Layer 1, independent of CoreMediaIO: while blocked, no camera driver may live.
    // launchd only restarts them when something asks for a camera, so this kills every attempt.
    tickCount += 1
    if source == "scan" && tickCount % 2 == 0 {
        let k = killKnown()
        if !k.isEmpty && Date().timeIntervalSince(lastQuietLog) > 30 {
            lastQuietLog = Date()
            log("pilotes caméra relancés puis coupés : \(k.joined(separator: " "))")
        }
    }

    // Layer 3: every 5 s a fresh process checks the truth. If it sees a running camera that
    // this process missed, our CoreMediaIO view is stale: cut, then restart with a fresh view.
    if source == "scan" && !probing && !episode && Date().timeIntervalSince(lastWatchdog) > 5 {
        lastWatchdog = Date()
        probing = true
        DispatchQueue.global().async {
            let result = probe()
            q.async {
                probing = false
                guard readState() == "blocked", let real = result, !real.isEmpty,
                      runningCameras(cmioDevices()).isEmpty else { return }
                _ = killAllDrivers()
                recordEvent(real.joined(separator: ", "))
                log("CHIEN DE GARDE : \(real.joined(separator: ", ")) active mais non vue, coupée ; redémarrage du service")
                exit(1)   // launchd restarts us with a fresh CoreMediaIO view
            }
        }
    }

    // Layer 2: CoreMediaIO detection (instant callbacks + scan).
    let devices = cmioDevices()
    watch(devices)
    let cams = runningCameras(devices)

    guard !cams.isEmpty else {
        episode = false; stale = false; stage = 0
        if devices.isEmpty, Date().timeIntervalSince(lastSweep) > 2 {
            lastSweep = Date()          // detection unavailable: keep the drivers down anyway
            _ = killKnown()
        }
        return
    }

    // Always kill: this also catches drivers that launchd restarts during the episode.
    let killed = killKnown()
    let names = cams.joined(separator: ", ")
    let now = Date()

    if !episode {
        episode = true; lastProbe = now
        recordEvent(names)
        log("bloqué (\(source)) : \(names) ; coupé : \(killed.joined(separator: " "))")
        return
    }
    guard !stale, now.timeIntervalSince(lastProbe) >= 0.7 else { return }

    // Still reported running: check with a fresh process whether it really is.
    // Runs off the main queue so the kills above never wait for it.
    guard !probing else { return }
    probing = true
    DispatchQueue.global().async {
        let result = probe()
        q.async { probing = false; lastProbe = Date(); handleProbe(result) }
    }
}

func handleProbe(_ result: [String]?) {
    guard episode, !stale, let real = result else { return }
    if real.isEmpty {
        stale = true
        log("vérifié : caméra bien coupée (ancien signal ignoré)")
    } else if stage == 0 {
        stage = 1
        let k = killAllDrivers()
        recordEvent("!Pilote caméra inconnu coupé de force (\(real.joined(separator: ", ")))")
        log("ESCALADE : \(real.joined(separator: ", ")) toujours active, coupé : \(k.joined(separator: " "))")
    } else if stage == 1 {
        stage = 2
        _ = killAllDrivers()
        recordEvent("!ALERTE : impossible de couper \(real.joined(separator: ", ")). Couvre la caméra.")
        log("ALERTE : impossible de couper \(real.joined(separator: ", "))")
    } else {
        _ = killAllDrivers()
    }
}

// Instant notifications: a camera starts/stops, or a camera is plugged/unplugged.
func watch(_ devices: [CMIOObjectID]) {
    for id in devices where !watched.contains(id) {
        var a = addr(kCMIODevicePropertyDeviceIsRunningSomewhere,
                     UInt32(kCMIOObjectPropertyScopeWildcard), UInt32(kCMIOObjectPropertyElementWildcard))
        if CMIOObjectAddPropertyListenerBlock(id, &a, q, { _, _ in check("instantané") }) == 0 {
            watched.insert(id)
        }
    }
    watched = watched.intersection(devices)
}

// MARK: - Boot

if CommandLine.arguments.contains("--probe") {
    let devices = cmioDevices()
    print("#\(devices.count)")
    for name in runningCameras(devices) { print(name) }
    exit(0)
}

let fm = FileManager.default
try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
try? "blocked\n".write(toFile: stateFile, atomically: true, encoding: .utf8)
if !fm.fileExists(atPath: eventsFile) { fm.createFile(atPath: eventsFile, contents: nil) }
for f in [stateFile, eventsFile] {
    try? fm.setAttributes([.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: f)
}

// Let CoreMediaIO deliver its notifications on its own thread instead of the main run loop,
// so our view of the cameras stays current (it froze at boot without this).
var rlAddr = addr(0x726E6C70)   // kCMIOHardwarePropertyRunLoop ('rnlp')
var noRunLoop: CFRunLoop? = nil
CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &rlAddr, 0, nil,
                          UInt32(MemoryLayout<CFRunLoop?>.size), &noRunLoop)

q.sync {
    _ = killKnown()
    var sysAddr = addr(kCMIOHardwarePropertyDevices)
    CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &sysAddr, q) { _, _ in check("nouvelle caméra") }
    watch(cmioDevices())
    log("camguardd démarré, état bloqué, \(cmioDevices().count) caméras surveillées en direct")
}

let timer = DispatchSource.makeTimerSource(queue: q)
timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
timer.setEventHandler { check("scan") }
timer.resume()
RunLoop.main.run()   // keeps the main run loop alive too, for anything CoreMediaIO schedules there
