import CoreAudio
import Foundation

/// Sets up the output device (headphones, speakers) while something plays, to stop
/// stutter on Bluetooth headphones:
///  • the largest I/O buffer the device allows (up to 4096 frames), to ride out dropouts;
///  • the device's sample rate set to the recording's own (no resampling), when offered.
/// Both are put back when the window closes.
/// Turn it off with: defaults write com.decentespresso.blink ExclusiveAudio -bool NO
final class ExclusiveAudio: @unchecked Sendable {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "ExclusiveAudio") as? Bool ?? true }

    private let queue = DispatchQueue(label: "blink.exclusive-audio")
    private var device: AudioObjectID = 0
    private var hogging = false
    private var originalRate: Double?
    private var originalBuffer: UInt32?
    /// The recording's sample rate, once known.
    var wantedRate: Double = 0

    /// Called when playback starts.
    func take() {
        guard Self.enabled else { return }
        queue.async { [self] in
            guard let dev = Self.defaultOutput() else { return }
            device = dev
            // No exclusive (hog) mode: taking or releasing it makes macOS announce an
            // output-device change, and AVPlayer then starts playing again by itself,
            // even after its window has closed.

            if wantedRate > 0, let rate = Self.rate(dev), abs(rate - wantedRate) > 1,
               Self.availableRates(dev).contains(where: { wantedRate >= $0.mMinimum - 1 && wantedRate <= $0.mMaximum + 1 }) {
                if originalRate == nil { originalRate = rate }
                Self.setRate(dev, wantedRate)
            }
            if let range = Self.bufferRange(dev), let now = Self.buffer(dev) {
                let want = UInt32(min(range.mMaximum, 4096))
                if want > now {
                    if originalBuffer == nil { originalBuffer = now }
                    Self.setBuffer(dev, want)
                }
            }
        }
    }

    /// Called when playback pauses: other apps can be heard again.
    func release() {
        queue.async { [self] in
            guard hogging else { return }
            if Self.hogOwner(device) == getpid() { _ = Self.setHog(device, -1) }
            hogging = false
        }
    }

    /// Called when the window closes: everything back as it was.
    func restore() {
        queue.sync { [self] in
            guard device != 0 else { return }
            if hogging, Self.hogOwner(device) == getpid() { _ = Self.setHog(device, -1) }
            hogging = false
            if let r = originalRate { Self.setRate(device, r) }
            if let b = originalBuffer { Self.setBuffer(device, b) }
            originalRate = nil
            originalBuffer = nil
        }
    }

    // MARK: Core Audio properties

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var addr = address(selector, scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    @discardableResult
    private static func set<T>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var addr = address(selector, scope)
        var v = value
        return AudioObjectSetPropertyData(obj, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }

    static func defaultOutput() -> AudioObjectID? {
        guard let id = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)),
              id != 0 else { return nil }
        return id
    }

    static func hogOwner(_ dev: AudioObjectID) -> pid_t { get(dev, kAudioDevicePropertyHogMode, pid_t(-1)) ?? -1 }
    static func setHog(_ dev: AudioObjectID, _ pid: pid_t) -> Bool { set(dev, kAudioDevicePropertyHogMode, pid) }

    static func rate(_ dev: AudioObjectID) -> Double? { get(dev, kAudioDevicePropertyNominalSampleRate, Float64(0)) }
    static func setRate(_ dev: AudioObjectID, _ r: Double) { set(dev, kAudioDevicePropertyNominalSampleRate, Float64(r)) }

    static func availableRates(_ dev: AudioObjectID) -> [AudioValueRange] {
        var addr = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges
    }

    static func buffer(_ dev: AudioObjectID) -> UInt32? { get(dev, kAudioDevicePropertyBufferFrameSize, UInt32(0)) }
    static func setBuffer(_ dev: AudioObjectID, _ frames: UInt32) { set(dev, kAudioDevicePropertyBufferFrameSize, frames) }
    static func bufferRange(_ dev: AudioObjectID) -> AudioValueRange? {
        get(dev, kAudioDevicePropertyBufferFrameSizeRange, AudioValueRange())
    }
}
