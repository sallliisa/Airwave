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
            let address = HAL.address(selector, scope: scope)
            let hardware = AudioHardwareDevice(id: device.id)
            guard (try? hardware.isPropertySettable(address: address)) == true,
                  let data = try? hardware.propertyData(address: address), data.count == MemoryLayout<Float>.size else { continue }
            let level = data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            guard (0...1).contains(level) else { continue }
            return OutputDeviceVolume(level: Double(level), device: device, selector: selector)
        }
        return nil
    }

    func setLevel(_ level: Double) throws {
        guard (0...1).contains(level),
              (try? AudioHardwareDevice(id: device.id).uid) == device.uid else { return }
        var address = HAL.address(selector, scope: kAudioObjectPropertyScopeOutput)
        var value = Float32(level)
        let status = AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        try HAL.check(status, "Set output volume")
    }
}
