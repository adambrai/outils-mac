import Foundation
import CoreMediaIO

// Shared by the root daemon (camguardd) and the menu bar app.

// MARK: - Cameras through CoreMediaIO

func addr(_ sel: Int, _ scope: UInt32 = UInt32(kCMIOObjectPropertyScopeGlobal), _ elem: UInt32 = UInt32(kCMIOObjectPropertyElementMain)) -> CMIOObjectPropertyAddress {
    CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(sel),
                              mScope: CMIOObjectPropertyScope(scope),
                              mElement: CMIOObjectPropertyElement(elem))
}

func cmioDevices() -> [CMIOObjectID] {
    var a = addr(kCMIOHardwarePropertyDevices)
    var size: UInt32 = 0
    let sys = CMIOObjectID(kCMIOObjectSystemObject)
    guard CMIOObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == 0, size > 0 else { return [] }
    var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(sys, &a, 0, nil, size, &used, &ids) == 0 else { return [] }
    return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
}

func deviceName(_ id: CMIOObjectID) -> String {
    var a = addr(kCMIOObjectPropertyName)
    var name: Unmanaged<CFString>?
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &name) == 0,
          let n = name else { return "caméra" }
    return n.takeRetainedValue() as String
}

func runningCameras(_ devices: [CMIOObjectID]) -> [String] {
    devices.compactMap { id in
        var a = addr(kCMIODevicePropertyDeviceIsRunningSomewhere, UInt32(kCMIOObjectPropertyScopeWildcard), UInt32(kCMIOObjectPropertyElementWildcard))
        var running: UInt32 = 0
        var used: UInt32 = 0
        let r = CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running)
        return (r == 0 && running != 0) ? deviceName(id) : nil
    }
}

/// kCMIODevicePropertyTransportType ('tran'): 'bltn' built-in, 'usb ', 'virt' virtual, ...
func transportType(_ id: CMIOObjectID) -> UInt32 {
    var a = addr(0x7472616E)
    var value: UInt32 = 0
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == 0 else { return 0 }
    return value
}

func fourCC(_ v: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
    guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "????" }
    return String(decoding: bytes, as: UTF8.self)
}

/// Lets CoreMediaIO deliver its notifications on its own thread instead of the main run loop,
/// so a long-running process keeps an up-to-date view of the cameras.
func cmioUseOwnThread() {
    var a = addr(0x726E6C70)   // kCMIOHardwarePropertyRunLoop ('rnlp'), value: a CFRunLoopRef, NULL = own thread
    var none: UnsafeRawPointer? = nil
    _ = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil,
                                  UInt32(MemoryLayout<UnsafeRawPointer?>.size), &none)
}

// MARK: - Paths (everything here is owned by root and only writable by root)

let stateDir = "/Library/Application Support/CamGuard"
let stateFile = stateDir + "/state"     // "blocked" | "allowed <unix expiry, 0 = until reboot>"
let eventsFile = stateDir + "/events"   // one line per event: "<unix>|<info|warn|alert>|<text>"
let statusFile = stateDir + "/status"   // key=value lines, rewritten every second by camguardd
let requestsDir = stateDir + "/requests" // drop box (mode 1733): any account can ask for "blocked"
let helperDir = "/Library/PrivilegedHelperTools"
let ctlPath = helperDir + "/camguard-ctl"

// MARK: - State

struct GuardState {
    let blocked: Bool
    let allowUntil: TimeInterval   // 0 = until reboot (only meaningful when allowed)
}

func rawState() -> String {
    ((try? String(contentsOfFile: stateFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Fails closed: a missing, unreadable, malformed or expired state means "blocked".
func readState(_ raw: String = rawState()) -> GuardState {
    let parts = raw.split(separator: " ")
    guard parts.first == "allowed", parts.count <= 2 else { return GuardState(blocked: true, allowUntil: 0) }
    let until = parts.count == 2 ? (TimeInterval(String(parts[1])) ?? -1) : 0
    guard until >= 0, until == 0 || until > Date().timeIntervalSince1970 else { return GuardState(blocked: true, allowUntil: 0) }
    return GuardState(blocked: false, allowUntil: until)
}

func readStatus() -> [String: String] {
    var out: [String: String] = [:]
    for line in ((try? String(contentsOfFile: statusFile, encoding: .utf8)) ?? "").split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2 { out[String(kv[0])] = String(kv[1]) }
    }
    return out
}

/// Text that came from a device or extension name: printable, no field separators,
/// no quotes or backslashes (it ends up inside AppleScript strings), bounded length.
func sanitize(_ s: String, max: Int = 80) -> String {
    let banned = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "|\"\\`$"))
    var out = String(String.UnicodeScalarView(s.unicodeScalars.filter { !banned.contains($0) }))
        .trimmingCharacters(in: .whitespaces)
    while out.hasPrefix("!") { out.removeFirst() }
    if out.count > max { out = String(out.prefix(max)) + "…" }
    return out.isEmpty ? "caméra" : out
}
