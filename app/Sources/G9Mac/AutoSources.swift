import AppKit
import CoreAudio
import CoreMediaIO
import Foundation
import G9Core
import IOKit

/// Idle time (IOHIDSystem's HIDIdleTime) and whether a microphone or camera is in use by any app.
public final class MacSensors: AutoSensors {
    public init() {}

    public func macIdleSeconds() -> Double? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let v = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return v.doubleValue / 1_000_000_000
    }

    public func inCall() -> Bool? { micInUse() || cameraInUse() }

    func micInUse() -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return false }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return false }
        for id in ids {
            // Input devices only.
            var inAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                    mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &inAddr, 0, nil, &streamSize) == noErr, streamSize > 0 else { continue }
            var running: UInt32 = 0
            var rs = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(id, &runAddr, 0, nil, &rs, &running) == noErr, running != 0 { return true }
        }
        return false
    }

    func cameraInUse() -> Bool {
        var addr = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &size) == noErr else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, size, &used, &ids) == noErr else { return false }
        for id in ids {
            var runAddr = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                                    mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
                                                    mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
            var running: UInt32 = 0
            var got: UInt32 = 0
            if CMIOObjectGetPropertyData(id, &runAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &got, &running) == noErr, running != 0 {
                return true
            }
        }
        return false
    }
}

/// mac.wake (the system woke), mac.screens.wake (the screens woke without a system sleep).
/// mac.launch is sent by the app itself a few seconds after it starts (at login = boot).
public final class MacWakeSource: TriggerSource {
    var tokens: [NSObjectProtocol] = []
    public init() {}
    public func start(_ emit: @escaping (String) -> Void) {
        let nc = NSWorkspace.shared.notificationCenter
        tokens.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in emit("mac.wake") })
        tokens.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in emit("mac.screens.wake") })
    }
    public func stop() { tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; tokens = [] }
}

/// Watches a host on the network (the PC needs no software): "<name>.online" after `upAfter` answers in a
/// row, "<name>.offline" after `downAfter` misses. The first state it sees after starting is only
/// remembered, so launching the app while the PC is on doesn't count as the PC coming online.
public final class PresenceSource: TriggerSource {
    public let p: Presence
    let stopped = Atomic(false)
    public init(_ p: Presence) { self.p = p }

    public func start(_ emit: @escaping (String) -> Void) {
        let interval = p.interval ?? 10, up = p.upAfter ?? 2, down = p.downAfter ?? 3
        let host = p.host, name = p.name
        Thread.detachNewThread { [stopped] in
            var online: Bool? = nil
            var hits = 0, misses = 0
            while !stopped.value {
                let ok = Shell.run("/sbin/ping", ["-c", "1", "-t", "1", "-q", host], timeout: 3).status == 0
                if ok { hits += 1; misses = 0 } else { misses += 1; hits = 0 }
                if online != true && hits >= up {
                    if online == false { DispatchQueue.main.async { emit("\(name).online") } }
                    online = true
                } else if online != false && misses >= down {
                    if online == true { DispatchQueue.main.async { emit("\(name).offline") } }
                    online = false
                }
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }

    public func stop() { stopped.value = true }
}

/// Command-line countdown: prints the seconds; Ctrl-C cancels (the process ends before switching).
public final class TerminalCountdown: AutoCountdown {
    public init() {}
    public func confirm(_ message: String, seconds: Double) -> Bool {
        print("\(message) (Ctrl-C to cancel)")
        var left = Int(seconds.rounded(.up))
        while left > 0 { print("  \(left)…"); Thread.sleep(forTimeInterval: 1); left -= 1 }
        return true
    }
}
