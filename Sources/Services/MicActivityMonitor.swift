import CoreAudio
import Foundation

/// Notices when another app starts using the microphone (a call starting) so
/// Sensen can offer to record it. It only watches; it never starts a recording.
///
/// It listens to the default input device's "running somewhere" property and,
/// when that turns on, checks Core Audio's process list (macOS 14.2+) for a
/// process other than Sensen with input running, so Sensen's own dictation
/// never triggers it. A use has to last `settle` seconds before it counts, and
/// one stretch of mic use produces at most one offer.
@available(macOS 14.2, *)
final class MicActivityMonitor {

    /// Called on the main queue with the bundle id of the app using the mic, if known.
    var onOtherAppStartedMic: ((String?) -> Void)?

    var settle: TimeInterval = 3

    private let queue = DispatchQueue(label: "com.alexspitz.sensen.micmonitor")
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var running = false
    private var offeredThisStretch = false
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
            offeredThisStretch = false
            return
        }
        guard !offeredThisStretch else { return }
        pendingCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.checkOtherProcess() }
        pendingCheck = check
        queue.asyncAfter(deadline: .now() + settle, execute: check)
    }

    private func checkOtherProcess() {
        guard running, !offeredThisStretch else { return }
        guard let other = Self.otherProcessUsingInput() else {
            // Only Sensen has the mic (say, a dictation). Another app can join
            // without the device's "running somewhere" changing, so keep
            // looking while the device stays on.
            if Self.uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 {
                let again = DispatchWorkItem { [weak self] in self?.checkOtherProcess() }
                pendingCheck = again
                queue.asyncAfter(deadline: .now() + settle, execute: again)
            }
            return
        }
        offeredThisStretch = true
        let bundleID = other.bundleID
        DispatchQueue.main.async { [weak self] in self?.onOtherAppStartedMic?(bundleID) }
    }

    // MARK: - Core Audio

    /// A process other than this one that has audio input running.
    static func otherProcessUsingInput() -> (pid: pid_t, bundleID: String?)? {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        let me = getpid()
        for object in objects where uint32(object, kAudioProcessPropertyIsRunningInput) == 1 {
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = Self.address(kAudioProcessPropertyPID)
            guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid != me else { continue }
            return (pid, string(object, kAudioProcessPropertyBundleID))
        }
        return nil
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
