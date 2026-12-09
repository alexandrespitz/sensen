import CoreAudio
import Foundation

/// Notices when another app starts using the microphone (a call starting) so
/// Sensen can offer to record it. It only watches; it never starts a recording.
///
/// It listens to the default input device's "running somewhere" property and,
/// when that turns on, checks Core Audio's process list (macOS 14.2+) for
/// processes other than Sensen with input running, so Sensen's own dictation
/// never triggers it. A use has to last `settle` seconds before it counts.
/// While the mic stays on it keeps looking, because a second app can join
/// without the device's property changing: a note taker often takes the mic
/// first and the browser with the call after it. Each app is reported once
/// per stretch of mic use.
@available(macOS 14.2, *)
final class MicActivityMonitor {

    /// Called on the main queue with the bundle ids of the apps that newly
    /// have the mic (nil when one has none).
    var onOtherAppsStartedMic: (([String?]) -> Void)?

    var settle: TimeInterval = 3

    private let queue = DispatchQueue(label: "com.alexspitz.sensen.micmonitor")
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var running = false
    private var reported: Set<String?> = []
    private var pendingCheck: DispatchWorkItem?

    private lazy var runningListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.deviceRunningChanged()
    }
    private lazy var defaultDeviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.attachToDefaultDevice()
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, defaultDeviceListener)
            attachToDefaultDevice()
        }
    }

    func stop() {
        queue.sync {
            guard running else { return }
            running = false
            pendingCheck?.cancel()
            var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, defaultDeviceListener)
            detach()
        }
    }

    deinit { stop() }

    // MARK: - On `queue`

    private func attachToDefaultDevice() {
        detach()
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return }
        device = id
        var running = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(device, &running, queue, runningListener)
        deviceRunningChanged()
    }

    private func detach() {
        guard device != kAudioObjectUnknown else { return }
        var running = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectRemovePropertyListenerBlock(device, &running, queue, runningListener)
        device = AudioObjectID(kAudioObjectUnknown)
    }

    private func deviceRunningChanged() {
        guard Self.uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 else {
            // The mic went quiet: the next use is a new stretch.
            pendingCheck?.cancel()
            reported = []
            return
        }
        scheduleCheck()
    }

    private func scheduleCheck() {
        pendingCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.checkOtherProcesses() }
        pendingCheck = check
        queue.asyncAfter(deadline: .now() + settle, execute: check)
    }

    private func checkOtherProcesses() {
        guard running, Self.uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 else { return }
        let new = Self.otherAppsUsingInput().filter { !reported.contains($0) }
        if !new.isEmpty {
            reported.formUnion(new)
            DispatchQueue.main.async { [weak self] in self?.onOtherAppsStartedMic?(new) }
        }
        scheduleCheck()
    }

    // MARK: - Core Audio

    /// The bundle ids of every process but this one with audio input running.
    static func otherAppsUsingInput() -> [String?] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        let me = getpid()
        var found: [String?] = []
        for object in objects where uint32(object, kAudioProcessPropertyIsRunningInput) == 1 {
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = Self.address(kAudioProcessPropertyPID)
            guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid != me else { continue }
            let id = string(object, kAudioProcessPropertyBundleID)
            if !found.contains(id) { found.append(id) }
        }
        return found
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        guard object != kAudioObjectUnknown else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = address(selector)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = address(selector)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }
}
