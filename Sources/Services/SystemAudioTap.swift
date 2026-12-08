import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures everything the Mac plays (the other side of a call) through a
/// Core Audio process tap: a global tap that excludes this app, wrapped in a
/// private aggregate device whose IO proc hands us the tapped audio.
///
/// Creating the tap is what triggers macOS's "record system audio" prompt
/// (NSAudioCaptureUsageDescription), so it is only ever created when a
/// meeting starts, never at launch or during dictation.
@available(macOS 14.2, *)
final class SystemAudioTap {

    struct TapError: LocalizedError {
        var step: String
        var status: OSStatus
        var errorDescription: String? { "Could not \(step) (Core Audio error \(status))." }
    }

    private(set) var format: AVAudioFormat?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    let queue = DispatchQueue(label: "com.alexspitz.sensen.meeting.tap", qos: .userInitiated)

    deinit { stop() }

    /// Starts the tap. `onBuffer` runs on `queue` with a copy of each buffer
    /// and the host time of its first sample.
    func start(onBuffer: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws {
        let excluded = Self.processObject(for: getpid()).map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "Sensen meeting"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the system-audio tap")
        tapID = tap

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = Self.address(kAudioTapPropertyFormat)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd), "read the tap's format")
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            throw TapError(step: "understand the tap's audio format", status: -1)
        }
        self.format = format

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sensen meeting tap",
            kAudioAggregateDeviceUIDKey: "com.alexspitz.sensen.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device),
                  "create the capture device")
        aggregateID = device

        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, inputTime, _, _ in
            let time = inputTime.pointee
            let host = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : mach_absolute_time()
            guard let buffer = Self.copy(input, format: format) else { return }
            onBuffer(buffer, host)
        }, "attach to the capture device")
        procID = proc

        try check(AudioDeviceStart(device, proc), "start capturing system audio")
        Log.info("System-audio tap running — \(format.sampleRate)Hz × \(format.channelCount)ch, output \(outputUID)")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        // Let any IO block already queued finish before the caller moves on.
        queue.sync {}
    }

    // MARK: - Helpers

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            stop()
            throw TapError(step: step, status: status)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// This process as a Core Audio object, so the tap can leave it out.
    private static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            throw TapError(step: "find the output device", status: status)
        }

        address = Self.address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else {
            throw TapError(step: "read the output device's ID", status: status)
        }
        return uid.takeRetainedValue() as String
    }

    /// Copies the tap's audio out of the IO proc's buffer list, which is only
    /// valid during the callback. When the aggregate also carries the output
    /// device's own input streams, the tap's streams are the last ones.
    private static func copy(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let needed = format.isInterleaved ? 1 : Int(format.channelCount)
        guard buffers.count >= needed else { return nil }
        let source = Array(buffers.suffix(needed))

        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, let first = source.first, first.mDataByteSize > 0 else { return nil }
        let frames = Int(first.mDataByteSize) / bytesPerFrame

        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        copy.frameLength = AVAudioFrameCount(frames)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (i, src) in source.enumerated() where i < destination.count {
            guard let from = src.mData, let to = destination[i].mData else { continue }
            let bytes = min(Int(src.mDataByteSize), Int(destination[i].mDataByteSize))
            to.copyMemory(from: from, byteCount: bytes)
        }
        return copy
    }
}
