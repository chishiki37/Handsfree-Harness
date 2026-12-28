import AppKit
import AVFoundation
import CoreAudio
import Darwin
import Foundation
import HandsfreeCore
import ScreenCaptureKit

/// Observer mode: what one app plays, as 24 kHz mono chunks, and nothing else
/// that this Mac plays. A Core Audio tap on that app and the helpers it
/// started (a browser plays its sound in a process of its own). With no app
/// (in the room): everything this Mac plays, except Handsfree itself.
@available(macOS 14.2, *)
final class AppSound {
    let pid: pid_t?
    /// While it is recorded, this Mac does not also play it: for Handsfree's
    /// own participant, next to the app the user hears the meeting in.
    let silent: Bool
    let onChunk: (Data) -> Void
    /// The loudest sample since the start: 0 means nothing ever came.
    private(set) var peak: Int16 = 0
    /// Checks that found another app playing something.
    private(set) var playing = 0

    private let queue = DispatchQueue(label: "handsfree.meeting.sound")
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var converter: PCMConverter?
    private var chunker = PCMChunker()
    private var tapped: [AudioObjectID] = []
    private var output = ""

    init(pid: pid_t?, silent: Bool, onChunk: @escaping (Data) -> Void) {
        self.pid = pid
        self.silent = silent
        self.onChunk = onChunk
    }

    deinit { stop() }

    /// Starts, and starts again when the app got a new sound process or the
    /// Mac another output (headphones). Call it every few seconds.
    func refresh() {
        // For one app: its processes. For the whole Mac: the ones left out.
        let now = Self.processes(of: pid ?? getpid()), out = Self.outputUID() ?? ""
        guard pid == nil || !now.isEmpty, !out.isEmpty else { return }
        if pid == nil, peak == 0, Self.somethingPlays(besides: now) { playing += 1 }
        if now == tapped, out == output, proc != nil { return }
        stop()
        guard start(now, output: out) else {
            stop()
            return
        }
        tapped = now
        output = out
    }

    private func start(_ processes: [AudioObjectID], output uid: String) -> Bool {
        let what = pid == nil ? CATapDescription(stereoGlobalTapButExcludeProcesses: processes) : CATapDescription(stereoMixdownOfProcesses: processes)
        what.uuid = UUID()
        what.muteBehavior = silent ? .mutedWhenTapped : .unmuted
        guard AudioHardwareCreateProcessTap(what, &tap) == noErr else { return false }
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Handsfree meeting",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: what.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device) == noErr else { return false }
        var asbd = AudioStreamBasicDescription()
        guard Self.read(tap, kAudioTapPropertyFormat, into: &asbd), let format = AVAudioFormat(streamDescription: &asbd),
              let conv = PCMConverter(from: format) else { return false }
        converter = conv
        let made = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, input, _, _, _ in
            guard let self, let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            self.heard(buffer)
        }
        return made == noErr && AudioDeviceStart(device, proc) == noErr
    }

    private func heard(_ buffer: AVAudioPCMBuffer) {
        guard let samples = converter?.convert(buffer), !samples.isEmpty else { return }
        peak = max(peak, samples.max() ?? 0)
        for c in chunker.push(samples) { onChunk(c) }
    }

    func stop() {
        if device != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(device, proc)
                AudioDeviceDestroyIOProcID(device, proc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
        tapped = []
    }

    // MARK: - Core Audio's lists

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Reads one plain value (a number, a struct).
    private static func read<V>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout V) -> Bool {
        var at = address(selector)
        var size = UInt32(MemoryLayout<V>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &at, 0, nil, &size, $0) } == noErr
    }

    private static func somethingPlays(besides own: [AudioObjectID]) -> Bool {
        all().contains { id in
            var plays: UInt32 = 0
            return !own.contains(id) && read(id, kAudioProcessPropertyIsRunningOutput, into: &plays) && plays != 0
        }
    }

    private static func all() -> [AudioObjectID] {
        var at = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &at, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &at, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func processes(of pid: pid_t) -> [AudioObjectID] {
        var byPid: [pid_t: AudioObjectID] = [:]
        for id in all() {
            var p: pid_t = 0
            if read(id, kAudioProcessPropertyPID, into: &p), p > 0 { byPid[p] = id }
        }
        return MeetingApps.family(of: pid, among: Array(byPid.keys), parent: parent).compactMap { byPid[$0] }.sorted()
    }

    static func parent(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    static func outputUID() -> String? {
        var id = AudioObjectID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: &id), id != kAudioObjectUnknown else { return nil }
        var at = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &at, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }
}

/// Observer mode: the meeting's sound, and a picture of its window every
/// moment (to read who is speaking), also while other windows cover it. With
/// no `pid`, in the room: everything this Mac plays, and no pictures.
public final class MeetingCapture {
    public static let pictureEvery: TimeInterval = 1.5
    static let longEdge: CGFloat = 1280

    let pid: pid_t?
    private let onPicture: (Data) -> Void
    private var sound: AnyObject?
    private var timers: [Timer] = []
    private var looking = false
    private let started = Date()

    /// Sound needs macOS 14.2.
    public static var available: Bool { if #available(macOS 14.2, *) { return true } else { return false } }

    public init(pid: pid_t?, silent: Bool, onSound: @escaping (Data) -> Void, onPicture: @escaping (Data) -> Void) {
        self.pid = pid
        self.onPicture = onPicture
        if #available(macOS 14.2, *) { sound = AppSound(pid: pid, silent: silent, onChunk: onSound) }
    }

    deinit { stop() }

    /// On the main thread. The first time, macOS asks to allow recording sound.
    public func start() {
        refresh()
        look()
        timers = [
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() },
            Timer.scheduledTimer(withTimeInterval: Self.pictureEvery, repeats: true) { [weak self] _ in self?.look() },
        ]
    }

    public func stop() {
        timers.forEach { $0.invalidate() }
        timers = []
        if #available(macOS 14.2, *) { (sound as? AppSound)?.stop() }
    }

    /// Nothing at all has come for a while: macOS gives silence when recording
    /// is not allowed. In the room that counts only once something played.
    public var heardNothing: Bool {
        guard #available(macOS 14.2, *), let s = sound as? AppSound else { return true }
        return s.peak == 0 && (pid != nil || s.playing >= 5) && Date().timeIntervalSince(started) > 40
    }

    private func refresh() {
        if #available(macOS 14.2, *) { (sound as? AppSound)?.refresh() }
    }

    private func look() {
        guard let pid, !looking else { return }
        looking = true
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { [weak self] content, _ in
            guard let self, let window = Self.meetingWindow(content?.windows ?? [], pid: pid) else {
                DispatchQueue.main.async { self?.looking = false }
                return
            }
            let cfg = SCStreamConfiguration()
            let scale = min(2, Self.longEdge / max(window.frame.width, window.frame.height))
            cfg.width = max(1, Int(window.frame.width * scale))
            cfg.height = max(1, Int(window.frame.height * scale))
            cfg.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg) { image, _ in
                let jpeg = image.flatMap { ScreenCapturer.jpeg($0, quality: 0.7) }
                DispatchQueue.main.async {
                    self.looking = false
                    if let jpeg { self.onPicture(jpeg) }
                }
            }
        }
    }

    /// The app's window that looks most like the meeting, the largest of those.
    static func meetingWindow(_ windows: [SCWindow], pid: pid_t) -> SCWindow? {
        windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 150 }
            .max { a, b in
                let (x, y) = (score(a), score(b))
                return x == y ? a.frame.width * a.frame.height < b.frame.width * b.frame.height : x < y
            }
    }

    private static func score(_ w: SCWindow) -> Int {
        MeetingApps.score(bundle: w.owningApplication?.bundleIdentifier ?? "", title: w.title ?? "")
    }

    /// The windows that may be a meeting, for the user to pick from.
    public static func offers(_ done: @escaping ([MeetingApps.Found]) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, _ in
            let recording = MicrophoneUse.recording()
            let windows: [(pid: Int32, bundle: String, app: String, title: String, mic: Bool)] = (content?.windows ?? []).compactMap { w in
                guard w.windowLayer == 0, w.frame.width > 200, w.frame.height > 150, let app = w.owningApplication, let title = w.title, !title.isEmpty
                else { return nil }
                let mic = recording.contains { $0.pid == app.processID || MeetingApps.records($0.name, for: app.bundleIdentifier) }
                return (pid: app.processID, bundle: app.bundleIdentifier, app: app.applicationName, title: title, mic: mic)
            }
            let found = MeetingApps.offers(windows)
            DispatchQueue.main.async { done(found) }
        }
    }
}
