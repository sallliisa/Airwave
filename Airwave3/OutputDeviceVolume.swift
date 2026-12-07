import AudioToolbox
import CoreAudio

struct OutputDeviceVolume {
    let level: Double

    private let device: OutputDevice
    private let selector: AudioObjectPropertySelector

    static func read(from device: OutputDevice) -> OutputDeviceVolume? {
        let scope = kAudioObjectPropertyScopeOutput
        let selectors = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar]
        for selector in selectors {
            var address = HAL.address(selector, scope: scope)
            var writable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(device.id, &address, &writable) == noErr, writable.boolValue,
                  let level = try? HAL.read(selector, of: device.id, as: Float32.self, scope: scope),
                  (0...1).contains(level) else { continue }
            return OutputDeviceVolume(level: Double(level), device: device, selector: selector)
        }
        return nil
    }

    func setLevel(_ level: Double) throws {
        guard (0...1).contains(level),
              let current = try? HAL.read(kAudioHardwarePropertyDefaultOutputDevice,
                                          of: AudioObjectID(kAudioObjectSystemObject), as: AudioDeviceID.self),
              current != device.id,
              (try? HAL.string(kAudioDevicePropertyDeviceUID, of: device.id)) == device.uid else { return }
        var address = HAL.address(selector, scope: kAudioObjectPropertyScopeOutput)
        var value = Float32(level)
        let status = AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        try HAL.check(status, "Set output volume")
    }
}
