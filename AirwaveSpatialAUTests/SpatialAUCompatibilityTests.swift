import AudioToolbox
import AVFoundation
import XCTest

final class SpatialAUCompatibilityTests: XCTestCase {
    private let sampleRate = 48_000.0

    func testReportsStereoOutputAndEachSupportedInputWidth() throws {
        let unit = try makeUnit()
        let pairs = try XCTUnwrap(unit.channelCapabilities).map(\.intValue)
        XCTAssertEqual(pairs, (1...16).flatMap { [$0, 2] })
    }

    func testReleasedWAVStatePreservesSurroundWithoutBlockLatency() throws {
        let cases: [(layout: AudioChannelLayoutTag, firstLeftSample: Float)] = [
            (kAudioChannelLayoutTag_MPEG_5_1_A, 0.3125),
            (kAudioChannelLayoutTag_DiscreteInOrder | 6, 0.40625)
        ]
        for (tag, firstLeftSample) in cases {
            let unit = try makeUnit()
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
            let wav = impulseResponse()
            unit.fullStateForDocument = [
                "AirwaveSpatial.presetName": "Legacy imported surround",
                "AirwaveSpatial.impulseResponse": wav,
                "AirwaveSpatial.bypass": false
            ]
            try configure(unit, inputFormat: format)
            defer { unit.deallocateRenderResources() }

            let result = try render(unit, impulses: [0, 0, 0, 0, 0.5, 0.25])
            XCTAssertEqual(unit.latency, 0)
            XCTAssertEqual(result.left[0], firstLeftSample, accuracy: 0.00001)
            XCTAssertEqual(result.right[0], 0.25, accuracy: 0.00001)
            XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)
            XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.presetName"] as? String, "Legacy imported surround")

            unit.reset()
            unit.shouldBypassEffect = true
            let bypass = try render(unit, impulses: [0, 0, 0, 0, 0.5, 0.25])
            XCTAssertEqual(bypass.left[0], 0.25, accuracy: 0.00001)
            XCTAssertEqual(bypass.right[0], 0.125, accuracy: 0.00001)
        }
    }

    func testBundledRoomAndStageRenderAndRestoreByName() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        var signatures: [[Float]] = []
        for name in ["neutral", "room", "stage"] {
            let first = try makeUnit()
            first.fullStateForDocument = ["AirwaveSpatial.bundledPreset": name]
            let state = try XCTUnwrap(first.fullStateForDocument)
            XCTAssertEqual(state["AirwaveSpatial.bundledPreset"] as? String, name)

            let restored = try makeUnit()
            restored.fullStateForDocument = state
            try configure(restored, inputFormat: format)
            defer { restored.deallocateRenderResources() }

            let response = try render(restored, impulses: [0.5, 0], frames: 2048)
            let stereo = response.left + response.right
            XCTAssertTrue(stereo.allSatisfy(\.isFinite))
            XCTAssertTrue(stereo.contains { abs($0) > 0.00001 })
            for previous in signatures {
                XCTAssertTrue(zip(stereo, previous).contains { abs($0 - $1) > 0.00001 },
                              "\(name) should render its own response")
            }
            signatures.append(stereo)
        }
    }

    func testNativeBypassPreservesSampleBitsDuringPresetChanges() throws {
        let unit = try makeUnit()
        unit.shouldBypassEffect = true
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        try configure(unit, inputFormat: stereo)
        defer { unit.deallocateRenderResources() }

        unit.fullStateForDocument = ["AirwaveSpatial.bundledPreset": "stage", "AirwaveSpatial.bypass": true]
        let bypassed = try render(unit, impulses: [-0.0, 2])
        XCTAssertEqual(bypassed.left[0].bitPattern, Float(-0.0).bitPattern)
        XCTAssertEqual(bypassed.right[0], 2)
    }

    func testNoPresetIsDryUntilASelectionIsMade() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let unit = try makeUnit(presetStore: NativeUserPresetStore(effect: "Spatial", root: root))
        unit.fullStateForDocument = ["AirwaveSpatial.noPreset": true]
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        try configure(unit, inputFormat: stereo)
        defer { unit.deallocateRenderResources() }

        XCTAssertNil(unit.currentPreset)
        XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.noPreset"] as? Bool, true)
        XCTAssertNil(unit.fullStateForDocument?["AirwaveSpatial.bundledPreset"])
        XCTAssertNil(unit.fullStateForDocument?["AirwaveSpatial.impulseResponse"])
        let dry = try render(unit, impulses: [-0.0, 2])
        XCTAssertEqual(dry.left[0].bitPattern, Float(-0.0).bitPattern)
        XCTAssertEqual(dry.right[0], 2)

        unit.currentPreset = unit.userPresets.first(where: { $0.name == "StageSH1.0" })
        XCTAssertEqual(unit.currentPreset?.name, "StageSH1.0")
        XCTAssertNil(unit.fullStateForDocument?["AirwaveSpatial.noPreset"])
        XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data,
                       try AirwaveSpatialAudioUnit.BundledPreset.stage.waveform())
    }

    func testImportedPresetIsAvailableToAnotherUnitAndKeepsItsBypass() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeUserPresetStore(effect: "Spatial", root: root)
        let source = root.appending(path: "My room.wav")
        let wav = impulseResponse()
        try wav.write(to: source)

        let importer = try makeUnit(presetStore: store)
        XCTAssertTrue(importer.supportsUserPresets)
        try importer.importPreset(from: source)
        XCTAssertEqual(importer.currentPreset?.name, "My room")

        let other = try makeUnit(presetStore: store)
        other.shouldBypassEffect = true
        let preset = try XCTUnwrap(other.userPresets.first { $0.name == "My room" })
        XCTAssertLessThan(preset.number, 0)
        XCTAssertEqual(preset.name, "My room")
        XCTAssertEqual(try other.presetState(for: preset)["AirwaveSpatial.impulseResponse"] as? Data, wav)
        other.currentPreset = preset
        XCTAssertTrue(other.shouldBypassEffect)
        XCTAssertEqual(other.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)

        try other.renameUserPreset(preset, to: "My studio")
        XCTAssertEqual(importer.userPresets.map(\.name), ["My studio", "NeutralSH1.0", "RoomSH1.0", "StageSH1.0"])
        XCTAssertEqual(other.currentPreset?.name, "My studio")
        XCTAssertEqual(other.fullStateForDocument?["AirwaveSpatial.presetName"] as? String, "My studio")
        XCTAssertEqual(other.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)

        try other.deleteUserPreset(preset)
        XCTAssertFalse(importer.userPresets.contains { $0.name == "My studio" })
        XCTAssertEqual(other.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)
    }

    func testImportPreservesAnExistingPresetAfterTrimmingTheFilename() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let unit = try makeUnit(presetStore: NativeUserPresetStore(effect: "Spatial", root: root))
        let original = try XCTUnwrap(unit.userPresets.first { $0.name == "RoomSH1.0" })
        let key = "AirwaveSpatial.impulseResponse"
        let wav = try XCTUnwrap(unit.presetState(for: original)[key] as? Data)
        let file = root.appending(path: "RoomSH1.0 .wav")
        try impulseResponse().write(to: file)
        try unit.importPreset(from: file)
        XCTAssertEqual(unit.currentPreset?.name, "RoomSH1.0 (2)")
        XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.presetName"] as? String, "RoomSH1.0 (2)")
        XCTAssertEqual(try unit.presetState(for: original)[key] as? Data, wav)
    }

    func testBundledPresetsJoinTheLibraryWithoutDuplicatingExistingCopies() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeUserPresetStore(effect: "Spatial", root: root)
        let stage = AUAudioUnitPreset()
        stage.name = "StageSH1.0"
        let stageWAV = try AirwaveSpatialAudioUnit.BundledPreset.stage.waveform()
        try store.save(stage, state: ["AirwaveSpatial.presetName": stage.name, "AirwaveSpatial.impulseResponse": stageWAV])
        let custom = AUAudioUnitPreset()
        custom.name = "Neutral"
        try store.save(custom, state: ["AirwaveSpatial.presetName": custom.name, "AirwaveSpatial.impulseResponse": impulseResponse()])

        let unit = try makeUnit(presetStore: store)
        XCTAssertTrue(unit.factoryPresets?.isEmpty ?? true)
        XCTAssertEqual(unit.userPresets.map(\.name), ["Neutral", "NeutralSH1.0", "RoomSH1.0", "StageSH1.0"])
        XCTAssertEqual(unit.userPresets.last?.number, stage.number)
        let selected = try XCTUnwrap(unit.currentPreset)
        XCTAssertEqual(selected.name, "NeutralSH1.0")
        try unit.renameUserPreset(selected, to: "Studio headphones")
        XCTAssertEqual(unit.currentPreset?.name, "Studio headphones")
        XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.presetName"] as? String, "Studio headphones")
        try unit.deleteUserPreset(stage)

        let reopened = try makeUnit(presetStore: store)
        XCTAssertEqual(reopened.userPresets.map(\.name), ["Neutral", "RoomSH1.0", "Studio headphones"])
        XCTAssertEqual(try reopened.presetState(for: custom)["AirwaveSpatial.impulseResponse"] as? Data, impulseResponse())
    }

    private func makeUnit(presetStore: NativeUserPresetStore? = nil) throws -> AirwaveSpatialAudioUnit {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0x4177_7370,
            componentManufacturer: 0x4177_7665, componentFlags: 0, componentFlagsMask: 0
        )
        if let presetStore { return try AirwaveSpatialAudioUnit(componentDescription: description, presetStore: presetStore) }
        return try AirwaveSpatialAudioUnit(componentDescription: description)
    }

    private func configure(_ unit: AUAudioUnit, inputFormat: AVAudioFormat) throws {
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        try unit.inputBusses[0].setFormat(inputFormat)
        try unit.outputBusses[0].setFormat(stereo)
        unit.inputBusses[0].isEnabled = true
        unit.maximumFramesToRender = 2048
        try unit.allocateRenderResources()
    }

    private func render(_ unit: AUAudioUnit, impulses: [Float], frames: Int = 17) throws -> (left: [Float], right: [Float]) {
        let format = unit.outputBusses[0].format
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        var stamp = AudioTimeStamp()
        stamp.mFlags = .sampleTimeValid
        var flags: AudioUnitRenderActionFlags = []
        let renderStatus = unit.renderBlock(&flags, &stamp, AVAudioFrameCount(frames), 0, buffer.mutableAudioBufferList) {
            _, _, frameCount, _, buffers in
            let input = UnsafeMutableAudioBufferListPointer(buffers)
            guard input.count == impulses.count else { return kAudioUnitErr_InvalidPropertyValue }
            for index in input.indices {
                guard let data = input[index].mData?.assumingMemoryBound(to: Float.self) else {
                    return kAudioUnitErr_InvalidPropertyValue
                }
                data.update(repeating: 0, count: Int(frameCount))
                data[0] = impulses[index]
            }
            return noErr
        }
        XCTAssertEqual(renderStatus, noErr)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        return (Array(UnsafeBufferPointer(start: channels[0], count: frames)),
                Array(UnsafeBufferPointer(start: channels[1], count: frames)))
    }

    /// HeSuVi seven-channel impulse. Distinct side and back gains distinguish
    /// labelled 5.1 surround from the legacy count-only fallback.
    private func impulseResponse() -> Data {
        let gains: [Float] = [0.125, 0.0625, 0.5, 0.25, 0.75, 0.125, 0.5]
        let bytesPerFrame = UInt16(gains.count * MemoryLayout<Int16>.stride)
        let dataSize = UInt32(bytesPerFrame) * 2
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ number: T) {
            var littleEndian = number.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: "RIFF".utf8)
        append(UInt32(36) + dataSize)
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(gains.count))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * UInt32(bytesPerFrame))
        append(bytesPerFrame)
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(dataSize)
        for gain in gains { append(Int16(gain * 32_768)) }
        for _ in gains { append(Int16(0)) }
        return bytes
    }
}
