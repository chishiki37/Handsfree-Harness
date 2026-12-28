import CoreAudio
import Darwin
import Foundation

/// Which other processes have a microphone open now (macOS 14.2; older: none known).
enum MicrophoneUse {
    static func others() -> [String] { recording().map(\.name) }

    /// Each with its bundle id, or its name when it has none.
    static func recording() -> [(pid: pid_t, name: String)] {
        guard #available(macOS 14.2, *) else { return [] }
        let me = getpid()
        return processes().compactMap { id in
            var recording: UInt32 = 0
            var pid: pid_t = 0
            guard read(id, kAudioProcessPropertyIsRunningInput, into: &recording), recording != 0,
                  read(id, kAudioProcessPropertyPID, into: &pid), pid != me else { return nil }
            return (pid: pid, name: bundle(id) ?? name(pid))
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<V>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout V) -> Bool {
        var at = address(selector)
        var size = UInt32(MemoryLayout<V>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &at, 0, nil, &size, $0) } == noErr
    }

    @available(macOS 14.2, *)
    private static func processes() -> [AudioObjectID] {
        var at = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &at, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &at, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    @available(macOS 14.2, *)
    private static func bundle(_ id: AudioObjectID) -> String? {
        var value: Unmanaged<CFString>?
        guard read(id, kAudioProcessPropertyBundleID, into: &value), let s = value?.takeRetainedValue() as String?, !s.isEmpty else { return nil }
        return s
    }

    private static func name(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : "pid \(pid)"
    }
}
