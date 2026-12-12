import Combine
import Foundation

@MainActor
protocol AudioRuntimeControlling: AnyObject {
    var canUpdateSpatialLive: Bool { get }
    var isDeferredTeardownPending: Bool { get }
    @discardableResult
    func updateSpatialLive(isReady: Bool) -> Bool
    func updateCurrentEqualizer(_ definition: EqualizerDefinition?)
    func presetActivationFailed(_ message: String)
    func reprepareCurrentOutput()
}

extension AudioRuntimeController: AudioRuntimeControlling {}

@MainActor
final class DeviceProfileRuntimeCoordinator: OutputEffectProfilePreparing {
    static let shared = DeviceProfileRuntimeCoordinator(
        profiles: .shared,
        hrir: .shared,
        equalizer: .shared,
        controller: AudioRuntimeController.shared
    )

    private let profiles: DeviceProfileManager
    private let hrir: HRIRManager
    private let equalizer: EqualizerManager
    private let controller: any AudioRuntimeControlling
    private let preparerHost: AudioRuntimeController?
    private var cancellables: Set<AnyCancellable> = []
    private var generation = 0
    private var launched = false
    private var isSanitizing = false
    private var pendingPreparation: (routing: ResolvedOutputRouting, completion: (AudioRuntimeEffectReadiness) -> Void)?
    private var preparedRouting: ResolvedOutputRouting?
    // @Published emits in willSet, before the backing array changes.
    private var latestHRIRSnapshot: [HRIRPreset] = []
    private var latestEqualizerSnapshot: [EqualizerPreset] = []
    private var lastAppliedEqualizerDefinition: EqualizerDefinition?

    init(
        profiles: DeviceProfileManager,
        hrir: HRIRManager,
        equalizer: EqualizerManager,
        controller: any AudioRuntimeControlling,
        preparerHost: AudioRuntimeController? = nil
    ) {
        self.profiles = profiles
        self.hrir = hrir
        self.equalizer = equalizer
        self.controller = controller
        self.preparerHost = preparerHost ?? (controller as? AudioRuntimeController)
    }

    func launch() {
        guard !launched else { return }
        launched = true
        preparerHost?.setProfilePreparer(self)

        profiles.changes.sink { [weak self] change in
            self?.profileChanged(change)
        }.store(in: &cancellables)

        hrir.$presets.combineLatest(hrir.$initialLibrarySyncReady)
            .sink { [weak self] presets, ready in
                guard ready else { return }
                self?.latestHRIRSnapshot = presets
                self?.reconcileLibraries(hrirSnapshot: presets)
                self?.reloadSelectedHRIRIfChanged()
                self?.resumePendingPreparation()
            }.store(in: &cancellables)
        equalizer.$presets.sink { [weak self] presets in
            guard self?.hrir.initialLibrarySyncReady == true else { return }
            self?.latestEqualizerSnapshot = presets
            self?.reconcileLibraries(equalizerSnapshot: presets)
            self?.reloadSelectedEqualizerIfChanged()
        }.store(in: &cancellables)

        preparerHost?.launch(
            effectReadiness: .init(spatialReady: false, equalizerDefinition: nil)
        )
    }

    func savedOutputChannels(for output: OutputDeviceDescriptor) -> StereoOutputChannels? {
        // Keep the active UID visible even when a saved pair no longer matches
        // the device geometry, so the configuration editor can repair it.
        profiles.observeCurrentOutput(output)
        return profiles.profile(for: output.uid)?.outputChannels
    }

    func prepare(
        routing: ResolvedOutputRouting,
        completion: @escaping (AudioRuntimeEffectReadiness) -> Void
    ) {
        generation += 1
        let requestedGeneration = generation
        let output = routing.device
        // Full preparation always follows a pipeline teardown; drop render state
        // instead of fading, so a rebuilt pipeline never resumes a stale preset.
        hrir.deactivatePreset(immediate: true)
        preparedRouting = routing
        profiles.observeCurrentOutput(output)

        var hrirPresetID = profiles.currentProfile?.hrirPresetID
        var equalizerPresetID = profiles.currentProfile?.equalizerPresetID
        if let id = equalizerPresetID, equalizer.preset(id: id) == nil {
            isSanitizing = true
            profiles.clearMissingEqualizerPresetIDs([id])
            isSanitizing = false
            equalizerPresetID = nil
        }
        if hrir.initialLibrarySyncReady,
           let id = hrirPresetID,
           !hrir.presets.contains(where: { $0.id == id }) {
            isSanitizing = true
            profiles.clearMissingHRIRPresetIDs([id])
            isSanitizing = false
            hrirPresetID = nil
        }

        let definition = equalizer.preset(id: equalizerPresetID)?.definition
        if hrirPresetID != nil && !hrir.initialLibrarySyncReady {
            pendingPreparation = (routing, completion)
            return
        }
        guard let hrirID = hrirPresetID,
              let preset = hrir.presets.first(where: { $0.id == hrirID }) else {
            lastAppliedEqualizerDefinition = definition
            completion(.init(spatialReady: false, equalizerDefinition: definition))
            return
        }

        hrir.activatePreset(
            preset,
            targetSampleRate: routing.sampleRate,
            inputLayout: routing.inputLayout
        ) { [weak self] result in
            guard let self, requestedGeneration == self.generation else { return }
            switch result {
            case .success:
                self.lastAppliedEqualizerDefinition = definition
                completion(.init(spatialReady: true, equalizerDefinition: definition))
            case .failure(let message):
                completion(.init(
                    spatialReady: false,
                    equalizerDefinition: definition,
                    spatialError: message
                ))
            }
        }
    }

    func cancelPreparation() {
        generation += 1
        pendingPreparation = nil
        preparedRouting = nil
        hrir.deactivatePreset(immediate: true)
    }

    func outputBecameUnsupportedOrUnavailable() {
        cancelPreparation()
        profiles.observeCurrentOutput(nil)
    }

    private func profileChanged(_ change: DeviceProfileChange) {
        guard !isSanitizing, change.deviceUID == profiles.currentDeviceUID else { return }
        switch change.effect {
        case .metadata:
            break
        case .routing, .reset:
            // Resolve and rebuild once for the active UID. Inactive profile
            // edits return above and leave the live route untouched.
            controller.reprepareCurrentOutput()
        case .equalizer:
            applyEqualizer()
        case .hrir, .both:
            spatialProfileChanged(includesEqualizer: change.effect == .both)
        }
    }

    private var liveRouting: ResolvedOutputRouting? {
        guard controller.canUpdateSpatialLive, !controller.isDeferredTeardownPending else { return nil }
        return preparedRouting
    }

    private var selectedDefinition: EqualizerDefinition? {
        equalizer.preset(id: profiles.currentProfile?.equalizerPresetID)?.definition
    }

    private func applyEqualizer() {
        lastAppliedEqualizerDefinition = selectedDefinition
        controller.updateCurrentEqualizer(lastAppliedEqualizerDefinition)
    }

    private func spatialProfileChanged(includesEqualizer: Bool) {
        if let id = profiles.currentProfile?.hrirPresetID, let preset = hrir.presets.first(where: { $0.id == id }) {
            guard let routing = liveRouting else { return controller.reprepareCurrentOutput() }
            activateLiveHRIR(preset: preset, routing: routing, includesEqualizer: includesEqualizer)
            return
        }

        generation += 1
        hrir.deactivatePreset()
        // Removing the last effect must let the renderer fade before releasing the tap.
        if selectedDefinition != nil && liveRouting == nil { return controller.reprepareCurrentOutput() }
        if includesEqualizer { controller.updateCurrentEqualizer(selectedDefinition) }
        controller.updateSpatialLive(isReady: false)
    }

    private func reconcileLibraries(
        hrirSnapshot: [HRIRPreset]? = nil,
        equalizerSnapshot: [EqualizerPreset]? = nil
    ) {
        guard hrir.initialLibrarySyncReady else { return }
        // Use the emitted snapshot on this event, not the backing property:
        // willSet timing can leave the property one event behind.
        let hrirPresets = hrirSnapshot ?? (latestHRIRSnapshot.isEmpty ? hrir.presets : latestHRIRSnapshot)
        let eqPresets = equalizerSnapshot ?? (latestEqualizerSnapshot.isEmpty ? equalizer.presets : latestEqualizerSnapshot)
        let hrirIDs = Set(hrirPresets.map(\.id))
        let eqIDs = Set(eqPresets.map(\.id))
        let missingHRIR = Set(profiles.profiles.compactMap(\.hrirPresetID)).subtracting(hrirIDs)
        let missingEQ = Set(profiles.profiles.compactMap(\.equalizerPresetID)).subtracting(eqIDs)
        let currentHRIRMissing = profiles.currentProfile?.hrirPresetID.map(missingHRIR.contains) == true
        let currentEQMissing = profiles.currentProfile?.equalizerPresetID.map(missingEQ.contains) == true
        isSanitizing = true
        profiles.clearMissingHRIRPresetIDs(missingHRIR)
        profiles.clearMissingEqualizerPresetIDs(missingEQ)
        isSanitizing = false
        if currentHRIRMissing {
            controller.reprepareCurrentOutput()
        } else if currentEQMissing {
            controller.updateCurrentEqualizer(nil)
        }
    }

    private func resumePendingPreparation() {
        guard let pending = pendingPreparation else { return }
        pendingPreparation = nil
        prepare(routing: pending.routing, completion: pending.completion)
    }

    private func reloadSelectedHRIRIfChanged() {
        guard let routing = liveRouting, let selectedID = profiles.currentProfile?.hrirPresetID,
              let preset = latestHRIRSnapshot.first(where: { $0.id == selectedID }),
              hrir.needsReload(preset) else { return }
        activateLiveHRIR(preset: preset, routing: routing, includesEqualizer: false)
    }

    private func reloadSelectedEqualizerIfChanged() {
        guard liveRouting != nil, let selectedID = profiles.currentProfile?.equalizerPresetID else { return }
        let definition = latestEqualizerSnapshot.first(where: { $0.id == selectedID })?.definition
            ?? equalizer.preset(id: selectedID)?.definition
        guard let definition else { return }
        guard definition != lastAppliedEqualizerDefinition else { return }
        lastAppliedEqualizerDefinition = definition
        controller.updateCurrentEqualizer(definition)
    }

    private func activateLiveHRIR(preset: HRIRPreset, routing: ResolvedOutputRouting, includesEqualizer: Bool) {
        generation += 1
        let requestedGeneration = generation
        hrir.activatePreset(
            preset,
            targetSampleRate: routing.sampleRate,
            inputLayout: routing.inputLayout
        ) { [weak self] result in
            guard let self, requestedGeneration == self.generation else { return }
            switch result {
            case .success:
                if includesEqualizer { self.applyEqualizer() }
                self.controller.updateSpatialLive(isReady: true)
            case .failure(let message):
                self.hrir.deactivatePreset(immediate: true)
                self.controller.presetActivationFailed(message)
            }
        }
    }
}
