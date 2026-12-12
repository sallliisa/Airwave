import XCTest
@testable import Airwave

@MainActor
final class DeviceProfileRuntimeCoordinatorTests: XCTestCase {
    func testLiveReplacementChangesAudioWithoutDroppingExplicitRoute() async throws {
        let root = try presetDirectory()
        let output = profileDevice(id: 8, uid: "dac", name: "Interface", channels: 4,
                                   channelLabels: [1, 2, 1, 2], preferredStereoChannels: .init(left: 1, right: 2))
        let platform = RecordingAudioPlatformClient(device: output)
        let state = AudioRuntimeState()
        let profiles = DeviceProfileManager(defaults: try profileDefaults())
        let spatial = HRIRManager(presetsDirectory: root.appendingPathComponent("spatial"))
        let eq = EqualizerManager(managedDirectory: root.appendingPathComponent("eq"), startWatcher: false)
        let graph = AudioEffectGraph(spatial: spatial, equalizer: eq.runtimeEffect)
        let controller = AudioRuntimeController(
            state: state, platform: platform, pipelineFactory: { AudioPipeline(platform: platform, processor: graph) },
            scheduler: DispatchRuntimeScheduler(), effectGraph: graph)
        let coordinator = DeviceProfileRuntimeCoordinator(
            profiles: profiles, hrir: spatial, equalizer: eq, controller: controller)
        defer {
            controller.terminate()
            withExtendedLifetime(coordinator) {}
        }

        let source = try writeWAV(to: root.appendingPathComponent("Room.wav"), channels: 14, gain: 0.5)
        let selected = try XCTUnwrap(spatial.importPresets([source], collisionPolicy: .reject).imported.first)
        let pair = StereoOutputChannels(left: 4, right: 2)
        profiles.observeCurrentOutput(output)
        profiles.setHRIRPresetID(selected.id, for: output.uid)
        XCTAssertTrue(profiles.setOutputChannels(pair, for: output.uid))
        controller.launch(effectReadiness: .init(spatialReady: false, equalizerDefinition: nil), captureVerified: true)
        coordinator.launch()
        try await waitUntil { state.status == .processing }
        let before = settledGain(spatial)
        XCTAssertGreaterThan(before, 0)

        let attributes = try FileManager.default.attributesOfItem(atPath: selected.fileURL.path)
        let date = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try writeWAV(to: selected.fileURL, channels: 14, gain: 0.25)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: selected.fileURL.path)
        try await waitUntil { abs(self.settledGain(spatial) - before / 2) < 1e-4 }
        XCTAssertEqual(profiles.currentProfile?.hrirPresetID, selected.id)

        profiles.setHRIRPresetID(nil, for: output.uid)
        try await waitUntil { state.status == .routing }
        XCTAssertEqual(platform.liveCount, 1)
        XCTAssertEqual(platform.routings.map(\.outputChannels), [pair])
        XCTAssertTrue(profiles.resetProfile(deviceUID: output.uid))
        try await waitUntil { state.status == .inactive && platform.liveCount == 0 }
    }

    private func settledGain(_ manager: HRIRManager) -> Float {
        let input = [Float](repeating: 1, count: 512)
        var left = input, right = input
        input.withUnsafeBufferPointer { buffer in
            for _ in 0..<6 {
                _ = manager.processAudio(inputChannels: [buffer.baseAddress, buffer.baseAddress], inputChannelCount: 2,
                                         leftOutput: &left, rightOutput: &right, frameCount: input.count)
            }
        }
        return left.reduce(0, +) / Float(left.count)
    }

    private func waitUntil(line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !ready() {
            if Date() > deadline { return XCTFail("Timed out waiting for the profile change", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
