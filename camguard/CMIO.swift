import Foundation
import CoreMediaIO

// Camera detection through CoreMediaIO (shared by the daemon and the menu bar app).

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
    return ids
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

let stateDir = "/Library/Application Support/CamGuard"
let stateFile = stateDir + "/state"     // "blocked" or "allowed", root-owned
let eventsFile = stateDir + "/events"   // one line per blocked attempt

func readState() -> String {
    (try? String(contentsOfFile: stateFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "blocked"
}
