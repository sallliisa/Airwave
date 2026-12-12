import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import os

nonisolated enum CoreAudioStatus {
    static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw AudioRuntimeError.cleanupFailed("\(operation) failed (OSStatus \(status))")
        }
    }

    static func creationError(_ status: OSStatus, operation: String) -> String {
        "\(operation) failed (OSStatus \(status))"
    }

    static func isAlreadyGone(_ status: OSStatus) -> Bool {
        status == kAudioHardwareBadObjectError
    }
}

nonisolated enum CoreAudioErrorMapping {
    static func tapCreation(_ status: OSStatus) -> AudioRuntimeError {
        if isPermissionDenied(status) { return .permissionDenied }
        return .tapCreationFailed(CoreAudioStatus.creationError(status, operation: "Create process tap"))
    }

    static func aggregateCreation(_ status: OSStatus) -> AudioRuntimeError {
        if isPermissionDenied(status) { return .permissionDenied }
        return .aggregateCreationFailed(CoreAudioStatus.creationError(status, operation: "Create private aggregate"))
    }

    static func ioCreation(_ status: OSStatus, operation: String) -> AudioRuntimeError {
        if isPermissionDenied(status) { return .permissionDenied }
        return .ioCreationFailed(CoreAudioStatus.creationError(status, operation: operation))
    }

    static func ioStart(_ status: OSStatus) -> AudioRuntimeError {
        if isPermissionDenied(status) {
            return .permissionDenied
        }
        return .ioStartFailed(CoreAudioStatus.creationError(status, operation: "Start HAL unit"))
    }

    static func isPermissionDenied(_ status: OSStatus) -> Bool {
        status == kAudioHardwareIllegalOperationError || status == kAudioDevicePermissionsError
    }
}

nonisolated enum AudioCaptureVerificationPolicy {
    static func event(forRenderStatus status: OSStatus) -> AudioCaptureVerificationEvent {
        if CoreAudioErrorMapping.isPermissionDenied(status) { return .permissionDenied }
        return .renderFailed(status)
    }
}

/// One-shot callback state. Core Audio invokes this state only from its render
/// callback; it performs no allocation or controller work on that realtime path.
nonisolated struct CoreAudioIOVerificationState: Equatable, Sendable {
    private(set) var signalReported = false
    private(set) var renderFailureReported = false
    private var channelPolicies: [CaptureSignalPolicy]

    init(inputChannelCount: Int) {
        channelPolicies = Array(repeating: CaptureSignalPolicy(), count: max(inputChannelCount, 1))
    }

    mutating func observeSignal(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        frameCount: Int
    ) -> AudioCaptureVerificationEvent? {
        guard !signalReported else { return nil }
        var detected = false
        for index in 0..<min(inputChannelCount, channelPolicies.count) {
            // Missing channels advance through silence so activity cannot bridge a gap.
            if let channel = inputChannels[index] {
                _ = channelPolicies[index].observe(channel: channel, frameCount: frameCount)
            } else {
                _ = channelPolicies[index].observeMissing(frameCount: frameCount)
            }
            if channelPolicies[index].hasDetectedSignal { detected = true }
        }
        guard detected else { return nil }
        signalReported = true
        return .signalDetected
    }

    mutating func observeRenderFailure(status: OSStatus) -> AudioCaptureVerificationEvent? {
        guard !renderFailureReported else { return nil }
        renderFailureReported = true
        return AudioCaptureVerificationPolicy.event(forRenderStatus: status)
    }
}

nonisolated struct CoreAudioIOCleanupDisposition: Equatable {
    let shouldRemoveContext: Bool
    let error: AudioRuntimeError?
}

nonisolated enum CoreAudioIOCleanup {
    static func disposition(uninitializeStatus: OSStatus, disposeStatus: OSStatus) -> CoreAudioIOCleanupDisposition {
        let disposeCompleted = disposeStatus == noErr || CoreAudioStatus.isAlreadyGone(disposeStatus)
        guard disposeCompleted else {
            return CoreAudioIOCleanupDisposition(
                shouldRemoveContext: false,
                error: .cleanupFailed(CoreAudioStatus.creationError(disposeStatus, operation: "Dispose HAL unit"))
            )
        }
        let uninitializeCompleted = uninitializeStatus == noErr
            || uninitializeStatus == kAudioUnitErr_Uninitialized
            || CoreAudioStatus.isAlreadyGone(uninitializeStatus)
        return CoreAudioIOCleanupDisposition(
            shouldRemoveContext: true,
            error: uninitializeCompleted ? nil : .cleanupFailed(
                CoreAudioStatus.creationError(uninitializeStatus, operation: "Uninitialize HAL unit")
            )
        )
    }
}

nonisolated enum AUHALChannelMapInstallationError: Error, Equatable {
    case input(OSStatus)
    case output(OSStatus)
}

/// Installs the maps on the private AUHAL instance. The setter seam keeps
/// ordering and failure behavior unit-testable; production passes a closure
/// that synchronously calls AudioUnitSetProperty with each map's storage.
nonisolated enum AUHALChannelMapInstaller {
    typealias Setter = (AudioUnitScope, AudioUnitElement, [Int32]) -> OSStatus

    static func install(_ maps: AUHALChannelMaps, setProperty: Setter) throws {
        let inputStatus = setProperty(kAudioUnitScope_Output, 1, maps.input)
        guard inputStatus == noErr else { throw AUHALChannelMapInstallationError.input(inputStatus) }
        let outputStatus = setProperty(kAudioUnitScope_Input, 0, maps.output)
        guard outputStatus == noErr else { throw AUHALChannelMapInstallationError.output(outputStatus) }
    }
}

nonisolated struct StereoCallbackOutput {
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    let frameCount: Int
}

nonisolated struct StereoCallbackPreparation {
    let output: StereoCallbackOutput?
    let status: OSStatus
}

nonisolated enum StereoCallbackBridge {
    static let maximumFrames = 4_096

    static func zero(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        memset(left, 0, frameCount * MemoryLayout<Float>.size)
        memset(right, 0, frameCount * MemoryLayout<Float>.size)
    }

    static func prepare(
        ioData: UnsafeMutablePointer<AudioBufferList>?,
        requestedFrames: UInt32
    ) -> StereoCallbackPreparation {
        guard let ioData else {
            return StereoCallbackPreparation(output: nil, status: kAudio_ParamError)
        }
        let output = UnsafeMutableAudioBufferListPointer(ioData)
        // Silence all channels before validating the pair. A malformed layout must never play stale samples.
        for buffer in output {
            guard let data = buffer.mData else { continue }
            let available = min(Int(buffer.mDataByteSize) / MemoryLayout<Float>.size, Int(requestedFrames), maximumFrames)
            memset(data, 0, available * MemoryLayout<Float>.size)
        }
        guard output.count == 2,
              output[0].mNumberChannels == 1,
              output[1].mNumberChannels == 1,
              let left = output[0].mData?.assumingMemoryBound(to: Float.self),
              let right = output[1].mData?.assumingMemoryBound(to: Float.self) else {
            return StereoCallbackPreparation(output: nil, status: kAudio_ParamError)
        }
        let availableFrames = Int(min(output[0].mDataByteSize, output[1].mDataByteSize)) / MemoryLayout<Float>.size
        let frames = Int(requestedFrames)
        guard frames <= maximumFrames, frames <= availableFrames else {
            return StereoCallbackPreparation(output: nil, status: kAudioUnitErr_TooManyFramesToProcess)
        }
        return .init(output: .init(left: left, right: right, frameCount: frames), status: noErr)
    }
}

nonisolated enum DefaultOutputObservationDecision: Equatable {
    case output(OutputDeviceDescriptor)
    case missing
    case retainLastValid

    static func make(from result: Result<OutputDeviceDescriptor, Error>) -> Self {
        switch result {
        case .success(let output): .output(output)
        case .failure(AudioRuntimeError.noOutputDevice): .missing
        case .failure: .retainLastValid
        }
    }
}

nonisolated struct CurrentDeviceListenerRecord: Equatable, Sendable {
    let deviceID: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
    let element: AudioObjectPropertyElement
    let isRequired: Bool
}

/// Watched properties that can change the output descriptor or route. Stream
/// inventory and preferred stereo are optional metadata, so a temporarily
/// unavailable selector does not invalidate the last readable device shape.
nonisolated enum CurrentDeviceFormatObservation {
    static func records(for deviceID: AudioObjectID) -> [CurrentDeviceListenerRecord] {
        func record(_ selector: AudioObjectPropertySelector, required: Bool = false,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> CurrentDeviceListenerRecord {
            .init(deviceID: deviceID, selector: selector, scope: scope,
                  element: kAudioObjectPropertyElementMain, isRequired: required)
        }
        return [
            record(kAudioDevicePropertyNominalSampleRate, required: true, scope: kAudioObjectPropertyScopeGlobal),
            record(kAudioDevicePropertyStreamConfiguration, required: true),
            record(kAudioDevicePropertyPreferredChannelLayout),
            record(kAudioDevicePropertyStreams),
            record(kAudioDevicePropertyPreferredChannelsForStereo)
        ]
    }

    static func address(for record: CurrentDeviceListenerRecord) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: record.selector,
            mScope: record.scope,
            mElement: record.element
        )
    }
}

nonisolated protocol CurrentDeviceRetryScheduling: AnyObject {
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> AudioRuntimeCancellation
}

nonisolated final class DispatchCurrentDeviceRetryScheduler: CurrentDeviceRetryScheduling {
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> AudioRuntimeCancellation {
        let item = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
}

nonisolated enum CurrentDeviceDescriptorRetry {
    static let delays: [TimeInterval] = [0.1, 0.25, 1.0]
}

nonisolated final class CurrentDeviceListenerSet {
    typealias AddListener = (AudioObjectID, AudioObjectPropertyAddress) -> OSStatus
    typealias RemoveListener = (AudioObjectID, AudioObjectPropertyAddress) -> OSStatus
    typealias ReadDescriptor = (AudioObjectID) -> Result<OutputDeviceDescriptor, Error>

    private let add: AddListener
    private let remove: RemoveListener
    private let read: ReadDescriptor?
    private let retryScheduler: CurrentDeviceRetryScheduling?
    private(set) var installed: [CurrentDeviceListenerRecord] = []
    private(set) var deviceID: AudioObjectID?
    private(set) var generation: UInt64 = 0
    private(set) var lastDelivered: OutputDeviceDescriptor?
    private var retry: Retry?

    private nonisolated final class Retry {
        let device: AudioObjectID
        let generation: UInt64
        let onOutput: (OutputDeviceDescriptor) -> Void
        let onMissing: () -> Void
        var token: AudioRuntimeCancellation?
        var attempt = 0

        init(device: AudioObjectID, generation: UInt64,
             onOutput: @escaping (OutputDeviceDescriptor) -> Void, onMissing: @escaping () -> Void) {
            self.device = device
            self.generation = generation
            self.onOutput = onOutput
            self.onMissing = onMissing
        }
    }

    init(
        add: @escaping AddListener,
        remove: @escaping RemoveListener,
        read: ReadDescriptor? = nil,
        scheduler: CurrentDeviceRetryScheduling? = nil
    ) {
        self.add = add
        self.remove = remove
        self.read = read
        self.retryScheduler = scheduler
    }

    var installedCount: Int { installed.count }

    var hasPendingRetry: Bool { retry != nil }
    var pendingRetryAttempt: Int { retry?.attempt ?? 0 }

    /// Bind a new device: remove old registrations, then install the watched
    /// properties. A required failure removes this attempt's successes and
    /// throws. An optional layout failure keeps the required listeners.
    func bind(deviceID: AudioObjectID, seed: OutputDeviceDescriptor? = nil) throws {
        unbind()
        for record in CurrentDeviceFormatObservation.records(for: deviceID) {
            if add(deviceID, CurrentDeviceFormatObservation.address(for: record)) == noErr {
                installed.append(record)
            } else if record.isRequired {
                unbind()
                throw AudioRuntimeError.deviceLost
            }
        }
        self.deviceID = deviceID
        generation &+= 1
        lastDelivered = seed
    }

    @discardableResult
    func rebindIfNeeded(deviceID: AudioObjectID, seed: OutputDeviceDescriptor) -> Bool {
        guard deviceID != self.deviceID else {
            coalescePendingRetry(for: deviceID, eventGeneration: generation)
            return true
        }
        do {
            try bind(deviceID: deviceID, seed: seed)
            return true
        } catch {
            return false
        }
    }

    func unbind() {
        cancelPendingRetry()
        for record in installed {
            _ = remove(record.deviceID, CurrentDeviceFormatObservation.address(for: record))
        }
        installed = []
        deviceID = nil
        generation &+= 1
        lastDelivered = nil
    }

    /// Decide whether a current-device event reaches the descriptor handler.
    /// Stale generations, empty sets, and unchanged values are ignored. A
    /// first read after bind (no seed) is delivered.
    func shouldDeliver(_ fresh: OutputDeviceDescriptor, eventGeneration: UInt64) -> Bool {
        guard eventGeneration == generation, !installed.isEmpty else { return false }
        guard let last = lastDelivered else {
            lastDelivered = fresh
            return true
        }
        let retained = fresh.retainingMissingRoutingMetadata(from: last)
        guard retained.hasProcessingFormatChange(from: last) else { return false }
        lastDelivered = retained
        return true
    }

    @discardableResult
    func noteTransientReadFailure(
        for device: AudioObjectID,
        eventGeneration: UInt64,
        onOutput: @escaping (OutputDeviceDescriptor) -> Void,
        onMissing: @escaping () -> Void
    ) -> Bool {
        guard eventGeneration == generation, device == deviceID, !installed.isEmpty else { return false }
        guard retry == nil else { return true }
        guard let retryScheduler, read != nil else {
            onMissing()
            return true
        }
        let request = Retry(device: device, generation: eventGeneration, onOutput: onOutput, onMissing: onMissing)
        retry = request
        schedule(request, on: retryScheduler)
        return true
    }

    private func schedule(_ request: Retry, on scheduler: CurrentDeviceRetryScheduling) {
        let delay = CurrentDeviceDescriptorRetry.delays[request.attempt]
        request.token = scheduler.schedule(after: delay) { [weak self, weak request] in
            guard let self, let request, self.retry === request, let read = self.read, let scheduler = self.retryScheduler,
                  self.generation == request.generation, self.deviceID == request.device else { return }
            request.token?.cancel()
            request.token = nil
            switch read(request.device) {
            case .success(let output):
                self.retry = nil
                if self.shouldDeliver(output, eventGeneration: request.generation) { request.onOutput(output) }
            case .failure(AudioRuntimeError.noOutputDevice):
                self.retry = nil
                request.onMissing()
            case .failure:
                request.attempt += 1
                if request.attempt < CurrentDeviceDescriptorRetry.delays.count {
                    self.schedule(request, on: scheduler)
                } else {
                    self.retry = nil
                    request.onMissing()
                }
            }
        }
    }

    func coalescePendingRetry(for device: AudioObjectID, eventGeneration: UInt64) {
        if let retry, retry.device != device || retry.generation != eventGeneration { cancelPendingRetry() }
    }

    private func cancelPendingRetry() {
        retry?.token?.cancel()
        retry = nil
    }
}

nonisolated final class CoreAudioPlatformClient: AudioPlatformClient, OutputDeviceDiscovering {
    fileprivate final class IOContext {
        let unit: AudioUnit
        let callback: AudioIOCallback
        let verificationHandler: AudioCaptureVerificationHandler
        let inputChannelCount: Int
        private let samples: UnsafeMutablePointer<Float>
        let inputPointers: UnsafeMutablePointer<UnsafePointer<Float>?>
        let inputList: UnsafeMutableAudioBufferListPointer
        var verificationState: CoreAudioIOVerificationState

        init(
            unit: AudioUnit,
            callback: @escaping AudioIOCallback,
            verificationHandler: @escaping AudioCaptureVerificationHandler,
            routing: ResolvedOutputRouting
        ) {
            let inputChannelCount = routing.sourceChannelIndices.count
            precondition((1...16).contains(inputChannelCount))
            self.unit = unit
            self.callback = callback
            self.verificationHandler = verificationHandler
            self.inputChannelCount = inputChannelCount
            verificationState = CoreAudioIOVerificationState(inputChannelCount: inputChannelCount)
            let frames = StereoCallbackBridge.maximumFrames
            samples = .allocate(capacity: inputChannelCount * frames)
            inputPointers = .allocate(capacity: inputChannelCount)
            inputList = AudioBufferList.allocate(maximumBuffers: inputChannelCount)
            inputList.count = inputChannelCount
            for index in 0..<inputChannelCount {
                let channel = samples + index * frames
                (inputPointers + index).initialize(to: UnsafePointer(channel))
                inputList[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                                               mData: channel)
            }
        }

        deinit {
            inputList.unsafeMutablePointer.deallocate()
            inputPointers.deinitialize(count: inputChannelCount)
            inputPointers.deallocate()
            samples.deallocate()
        }
    }

    private let instanceUUID = UUID()
    private var tapUIDs: [AudioObjectID: String] = [:]
    /// Route metadata shares the aggregate's ownership lifetime. A failed
    /// aggregate teardown keeps both the handle and its routing record.
    private var aggregateRoutings: [AudioObjectID: ResolvedOutputRouting] = [:]
    private var ioContexts: [UInt64: IOContext] = [:]
    private var nextIOHandle: UInt64 = 1
    private var defaultOutputHandler: DefaultOutputChangeHandler?
    private var lastObservedOutput: OutputDeviceDescriptor?
    private var availableOutputHandler: AvailableOutputChangeHandler?

    private func assertExclusiveResourceCreation(
        resource: String,
        conflictsWithLiveHandle: Bool
    ) {
        guard conflictsWithLiveHandle else { return }
        Logger.log(
            "[CoreAudio] Exclusive-ownership violation: \(resource) created while prior tap/aggregate handles are still registered (taps: \(tapUIDs.keys.sorted()), aggregates: \(aggregateRoutings.keys.sorted()))."
        )
        #if DEBUG
        assertionFailure("Airwave created a second \(resource) while a previous tap/aggregate was still registered — leaked concurrent pipeline.")
        #else
        AirwaveLog.audioRuntime.fault(
            "Exclusive pipeline ownership violated: \(resource, privacy: .public) created while prior tap/aggregate handles are still registered."
        )
        #endif
    }

    func defaultOutputDevice() throws -> OutputDeviceDescriptor {
        let deviceID = try getObjectValue(AudioObjectID(kAudioObjectSystemObject), as: AudioObjectID.self,
                                          selector: kAudioHardwarePropertyDefaultOutputDevice)
        guard deviceID != kAudioObjectUnknown else { throw AudioRuntimeError.noOutputDevice }
        return try descriptor(for: deviceID)
    }

    func availableOutputDevices() throws -> [OutputDeviceDescriptor] {
        let deviceIDs = try uint32Values(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDevices,
                                          scope: kAudioObjectPropertyScopeGlobal)
        var descriptorsByUID: [String: OutputDeviceDescriptor] = [:]
        for deviceID in deviceIDs {
            do {
                let descriptor = try descriptor(for: deviceID)
                guard descriptor.isConfigurationEligible else { continue }
                descriptorsByUID[descriptor.uid] = descriptor
            } catch {
                Logger.log("[CoreAudio] Skipping unavailable device \(deviceID): \(error)")
            }
        }
        return descriptorsByUID.values.sorted(by: Self.sortDescriptors)
    }

    private func systemListener(_ selector: AudioObjectPropertySelector,
                                _ block: @escaping AudioObjectPropertyListenerBlock,
                                install: Bool) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        if install { return AudioObjectAddPropertyListenerBlock(system, &address, .main, block) }
        return AudioObjectRemovePropertyListenerBlock(system, &address, .main, block)
    }

    func observeAvailableOutputs(_ handler: @escaping AvailableOutputChangeHandler) throws {
        stopObservingAvailableOutputs()
        guard systemListener(kAudioHardwarePropertyDevices, availableOutputListener, install: true) == noErr else {
            throw AudioRuntimeError.deviceLost
        }
        availableOutputHandler = handler
    }

    func stopObservingAvailableOutputs() {
        guard availableOutputHandler != nil else { return }
        _ = systemListener(kAudioHardwarePropertyDevices, availableOutputListener, install: false)
        availableOutputHandler = nil
    }

    func observeDefaultOutput(_ handler: @escaping DefaultOutputChangeHandler) throws {
        stopObservingDefaultOutput()
        guard systemListener(kAudioHardwarePropertyDefaultOutputDevice, defaultOutputListener, install: true) == noErr else {
            throw AudioRuntimeError.deviceLost
        }
        defaultOutputHandler = handler
        // Device discovery can race connection. A later default-output event will retry the read.
        guard let output = try? defaultOutputDevice() else { return }
        do {
            try currentDeviceListeners.bind(deviceID: AudioObjectID(output.id.value), seed: output)
            lastObservedOutput = output
        } catch {
            stopObservingDefaultOutput()
            throw error
        }
    }

    func stopObservingDefaultOutput() {
        currentDeviceListeners.unbind()
        lastObservedOutput = nil
        guard defaultOutputHandler != nil else { return }
        _ = systemListener(kAudioHardwarePropertyDefaultOutputDevice, defaultOutputListener, install: false)
        defaultOutputHandler = nil
    }

    func handleCurrentDeviceDescriptor(_ fresh: OutputDeviceDescriptor, eventGeneration: UInt64) {
        if currentDeviceListeners.shouldDeliver(fresh, eventGeneration: eventGeneration) { deliver(fresh) }
    }

    private func deliver(_ output: OutputDeviceDescriptor) {
        lastObservedOutput = output
        defaultOutputHandler?(output)
    }

    // HAL requires the same block instance for registration and removal.
    private lazy var currentDeviceListeners: CurrentDeviceListenerSet = {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.currentDeviceChanged() }
        return CurrentDeviceListenerSet(
            add: { id, address in
                var address = address
                return AudioObjectAddPropertyListenerBlock(id, &address, .main, block)
            },
            remove: { id, address in
                var address = address
                return AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
            },
            read: { [weak self] id in
                guard let self else { return .failure(AudioRuntimeError.deviceLost) }
                return Result { try self.descriptor(for: id) }
            },
            scheduler: DispatchCurrentDeviceRetryScheduler()
        )
    }()

    private func currentDeviceChanged() {
        let listeners = currentDeviceListeners
        guard let id = listeners.deviceID else { return }
        let generation = listeners.generation
        listeners.coalescePendingRetry(for: id, eventGeneration: generation)
        do {
            handleCurrentDeviceDescriptor(try descriptor(for: id), eventGeneration: generation)
        } catch AudioRuntimeError.noOutputDevice {
            defaultOutputHandler?(nil)
        } catch {
            listeners.noteTransientReadFailure(
                for: id, eventGeneration: generation, onOutput: { [weak self] in self?.deliver($0) },
                onMissing: { [weak self] in self?.defaultOutputHandler?(nil) }
            )
        }
    }

    private lazy var defaultOutputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self, self.defaultOutputHandler != nil else { return }
        let result = Result { try self.defaultOutputDevice() }
        switch DefaultOutputObservationDecision.make(from: result) {
        case .output(let fresh):
            let output = self.lastObservedOutput.map {
                fresh.retainingMissingRoutingMetadata(from: $0)
            } ?? fresh
            let id = AudioObjectID(output.id.value)
            if !self.currentDeviceListeners.rebindIfNeeded(deviceID: id, seed: output) {
                Logger.log("[CoreAudio] Current-device listener rebind failed for \(output.uid); delivered without format observation.")
            }
            self.deliver(output)
        case .missing:
            self.currentDeviceListeners.unbind()
            self.lastObservedOutput = nil
            self.defaultOutputHandler?(nil)
        case .retainLastValid:
            // A property notification can race the device graph becoming readable.
            // Preserve the last valid output; a later notification will retry.
            Logger.log("[CoreAudio] Default output changed before its descriptor was readable: \(result)")
        }
    }

    private lazy var availableOutputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self else { return }
        guard let outputs = try? self.availableOutputDevices() else {
            Logger.log("[CoreAudio] Unable to refresh available output devices")
            return
        }
        self.availableOutputHandler?(outputs)
    }

    func resolveOwnProcess() throws -> AudioProcessHandle {
        var pid = getpid()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &processID
        )
        guard status == noErr, processID != kAudioObjectUnknown else {
            throw AudioRuntimeError.tapCreationFailed(CoreAudioStatus.creationError(status, operation: "Resolve process"))
        }
        return AudioProcessHandle(value: UInt64(processID))
    }

    func createGlobalStereoTap(_ request: GlobalStereoTapRequest) throws -> AudioTapHandle {
        guard request.isGlobal,
              (2...16).contains(request.channelCount),
              request.isPrivate,
              !request.outputDeviceUID.isEmpty,
              request.streamIndex >= 0 else {
            throw AudioRuntimeError.tapCreationFailed("Invalid global tap request")
        }
        assertExclusiveResourceCreation(
            resource: "process tap",
            conflictsWithLiveHandle: !tapUIDs.isEmpty || !aggregateRoutings.isEmpty
        )
        let description = CATapDescription(
            excludingProcesses: request.excludedProcesses.map { AudioObjectID($0.value) },
            deviceUID: request.outputDeviceUID,
            stream: UInt(request.streamIndex)
        )
        description.name = "Airwave Process Tap"
        description.uuid = instanceUUID
        description.isPrivate = true
        description.muteBehavior = request.muteBehavior == .unmuted ? .unmuted : .mutedWhenTapped

        var tapID = AudioObjectID(kAudioObjectUnknown)
        guard AudioCapturePolicy.current.allowsProcessTaps else {
            throw AudioRuntimeError.tapCreationFailed("Live system audio is disabled during tests")
        }
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw CoreAudioErrorMapping.tapCreation(status)
        }
        tapUIDs[tapID] = instanceUUID.uuidString
        return AudioTapHandle(value: UInt64(tapID))
    }

    func destroyTap(_ tap: AudioTapHandle) throws {
        let tapID = AudioObjectID(tap.value)
        let status = AudioHardwareDestroyProcessTap(tapID)
        guard status == noErr || CoreAudioStatus.isAlreadyGone(status) else {
            throw AudioRuntimeError.cleanupFailed(CoreAudioStatus.creationError(status, operation: "Destroy process tap"))
        }
        tapUIDs.removeValue(forKey: tapID)
    }

    func createPrivateAggregate(tap: AudioTapHandle, routing: ResolvedOutputRouting) throws -> PrivateAggregateHandle {
        let output = routing.device
        guard OutputRoutingResolver.isValid(routing),
              (2...16).contains(output.outputChannelCount), !output.isVirtual, !output.isAggregate,
              (1...16).contains(routing.nativeWidth),
              routing.sourceChannelIndices.count == routing.inputLayout.channels.count else {
            throw AudioRuntimeError.unsupportedOutput(output.name)
        }
        let tapID = AudioObjectID(tap.value)
        guard let tapUID = tapUIDs[tapID] else {
            throw AudioRuntimeError.aggregateCreationFailed("Unknown process tap")
        }
        // Our own tap is guaranteed registered above; a second tap or any
        // aggregate signals a leaked concurrent pipeline.
        assertExclusiveResourceCreation(
            resource: "private aggregate",
            conflictsWithLiveHandle: !aggregateRoutings.isEmpty || tapUIDs.count > 1
        )
        let aggregateUID = "com.southneuhof.Airwave.private.\(instanceUUID.uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceNameKey: "Airwave Private Pipeline",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[
                kAudioSubDeviceUIDKey: output.uid,
                kAudioSubDeviceDriftCompensationKey: false
            ]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != kAudioObjectUnknown else {
            throw CoreAudioErrorMapping.aggregateCreation(status)
        }
        aggregateRoutings[aggregateID] = routing
        return PrivateAggregateHandle(value: UInt64(aggregateID))
    }

    func destroyPrivateAggregate(_ aggregate: PrivateAggregateHandle) throws {
        let aggregateID = AudioObjectID(aggregate.value)
        let status = AudioHardwareDestroyAggregateDevice(aggregateID)
        guard status == noErr || CoreAudioStatus.isAlreadyGone(status) else {
            throw AudioRuntimeError.cleanupFailed(CoreAudioStatus.creationError(status, operation: "Destroy private aggregate"))
        }
        aggregateRoutings.removeValue(forKey: aggregateID)
    }

    func streamFormat(for tap: AudioTapHandle) throws -> AudioStreamFormat {
        let asbd: AudioStreamBasicDescription = try getObjectValue(
            AudioObjectID(tap.value),
            as: AudioStreamBasicDescription.self,
            selector: kAudioTapPropertyFormat
        )
        return streamFormat(asbd)
    }

    func streamFormat(for aggregate: PrivateAggregateHandle) throws -> AudioStreamFormat {
        let id = AudioObjectID(aggregate.value)
        let sampleRate: Float64 = try getObjectValue(
            id,
            as: Float64.self,
            selector: kAudioDevicePropertyNominalSampleRate
        )
        return AudioStreamFormat(
            sampleRate: sampleRate,
            channelCount: try streamChannelCounts(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +),
            sampleType: .float32,
            isInterleaved: false
        )
    }

    func createIO(
        aggregate: PrivateAggregateHandle,
        routing: ResolvedOutputRouting,
        callback: @escaping AudioIOCallback,
        verificationHandler: @escaping AudioCaptureVerificationHandler
    ) throws -> AudioIOHandle {
        let aggregateID = AudioObjectID(aggregate.value)
        guard aggregateRoutings[aggregateID] == routing else {
            throw AudioRuntimeError.ioCreationFailed("Unknown aggregate routing")
        }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AudioRuntimeError.ioCreationFailed("HAL output component unavailable")
        }
        var candidate: AudioUnit?
        var status = AudioComponentInstanceNew(component, &candidate)
        guard status == noErr, let unit = candidate else {
            throw CoreAudioErrorMapping.ioCreation(status, operation: "Create HAL unit")
        }
        do {
            var enabled: UInt32 = 1
            try setUnit(unit, property: kAudioOutputUnitProperty_EnableIO, scope: kAudioUnitScope_Input, element: 1, value: &enabled)
            try setUnit(unit, property: kAudioOutputUnitProperty_EnableIO, scope: kAudioUnitScope_Output, element: 0, value: &enabled)
            var currentDevice = aggregateID
            try setUnit(unit, property: kAudioOutputUnitProperty_CurrentDevice, scope: kAudioUnitScope_Global, element: 0, value: &currentDevice)

            let aggregateFormat = try streamFormat(for: aggregate)
            let expectedOutput = AudioStreamFormat.capturing(
                channels: routing.device.outputChannelCount,
                sampleRate: routing.sampleRate
            )
            guard aggregateFormat.matchesChannelCountAndSampleRate(of: expectedOutput) else {
                throw AudioRuntimeError.ioCreationFailed("Aggregate output format changed before AUHAL setup")
            }
            let rate = aggregateFormat.sampleRate
            let inputChannelMap = try AUHALChannelMapBuilder.make(
                routing: routing,
                physicalInputStreamChannelCounts: streamChannelCounts(
                    AudioObjectID(routing.device.id.value),
                    scope: kAudioObjectPropertyScopeInput
                ),
                aggregateInputStreamChannelCounts: streamChannelCounts(
                    aggregateID,
                    scope: kAudioObjectPropertyScopeInput
                )
            )
            let captureWidth = inputChannelMap.input.count
            var inputFormat = Self.canonicalNonInterleavedFloat32Format(sampleRate: rate, channelCount: captureWidth)
            try setUnit(unit, property: kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Output, element: 1, value: &inputFormat)
            var format = Self.canonicalNonInterleavedFloat32Format(sampleRate: rate, channelCount: 2)
            try setUnit(unit, property: kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Input, element: 0, value: &format)

            do {
                try AUHALChannelMapInstaller.install(inputChannelMap) { scope, element, channels in
                    channels.withUnsafeBufferPointer { buffer in
                        guard let baseAddress = buffer.baseAddress else { return kAudio_ParamError }
                        return AudioUnitSetProperty(
                            unit,
                            kAudioOutputUnitProperty_ChannelMap,
                            scope,
                            element,
                            UnsafeRawPointer(baseAddress),
                            UInt32(buffer.count * MemoryLayout<Int32>.size)
                        )
                    }
                }
            } catch AUHALChannelMapInstallationError.input(let mapStatus) {
                throw CoreAudioErrorMapping.ioCreation(mapStatus, operation: "Set AUHAL input channel map")
            } catch AUHALChannelMapInstallationError.output(let mapStatus) {
                throw CoreAudioErrorMapping.ioCreation(mapStatus, operation: "Set AUHAL output channel map")
            }
            AirwaveLog.audio.info(
                "IO formats: selected input bus (\(captureWidth) ch) / stereo output bus @ \(rate) Hz"
            )
            var maximumFrames = UInt32(StereoCallbackBridge.maximumFrames)
            try setUnit(unit, property: kAudioUnitProperty_MaximumFramesPerSlice, scope: kAudioUnitScope_Global, element: 0, value: &maximumFrames)

            let context = IOContext(
                unit: unit,
                callback: callback,
                verificationHandler: verificationHandler,
                routing: routing
            )
            var render = AURenderCallbackStruct(
                inputProc: coreAudioRenderCallback,
                inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
            )
            try setUnit(unit, property: kAudioUnitProperty_SetRenderCallback, scope: kAudioUnitScope_Input, element: 0, value: &render)
            status = AudioUnitInitialize(unit)
            guard status == noErr else {
                throw CoreAudioErrorMapping.ioCreation(status, operation: "Initialize HAL unit")
            }
            let handle = AudioIOHandle(value: nextIOHandle)
            nextIOHandle += 1
            ioContexts[handle.value] = context
            return handle
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    func startIO(_ io: AudioIOHandle) throws {
        guard let context = ioContexts[io.value] else { throw AudioRuntimeError.ioStartFailed("Unknown I/O") }
        let status = AudioOutputUnitStart(context.unit)
        guard status == noErr else {
            throw CoreAudioErrorMapping.ioStart(status)
        }
    }

    func stopIO(_ io: AudioIOHandle) throws {
        guard let context = ioContexts[io.value] else { return }
        let status = AudioOutputUnitStop(context.unit)
        guard status == noErr || status == kAudioUnitErr_Uninitialized else {
            throw AudioRuntimeError.cleanupFailed(CoreAudioStatus.creationError(status, operation: "Stop HAL unit"))
        }
    }

    func destroyIO(_ io: AudioIOHandle) throws {
        guard let context = ioContexts[io.value] else { return }
        let uninitializeStatus = AudioUnitUninitialize(context.unit)
        let disposeStatus = AudioComponentInstanceDispose(context.unit)
        let disposition = CoreAudioIOCleanup.disposition(
            uninitializeStatus: uninitializeStatus,
            disposeStatus: disposeStatus
        )
        if disposition.shouldRemoveContext {
            ioContexts.removeValue(forKey: io.value)
        }
        if let error = disposition.error { throw error }
    }

    func openAudioCapturePermissionSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    private func uint32Values(
        _ id: AudioObjectID, selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput, limit: Int = .max
    ) throws -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let stride = MemoryLayout<UInt32>.stride
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              Int(size).isMultiple(of: stride), Int(size) / stride <= limit else { throw AudioRuntimeError.deviceLost }
        guard size > 0 else { return [] }
        var values = [UInt32](repeating: 0, count: Int(size) / stride)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &values)
        guard status == noErr, Int(size).isMultiple(of: stride), Int(size) / stride <= values.count else {
            throw AudioRuntimeError.deviceLost
        }
        values.removeLast(values.count - Int(size) / stride)
        return values
    }

    private func descriptor(for deviceID: AudioObjectID) throws -> OutputDeviceDescriptor {
        let uid: String = try getObjectCFString(deviceID, selector: kAudioDevicePropertyDeviceUID)
        let name: String = try getObjectCFString(deviceID, selector: kAudioObjectPropertyName)
        let transport = try getObjectValue(deviceID, as: UInt32.self, selector: kAudioDevicePropertyTransportType)
        let sampleRate = try getObjectValue(deviceID, as: Float64.self, selector: kAudioDevicePropertyNominalSampleRate)
        let streamChannels = try streamChannelCounts(deviceID, scope: kAudioObjectPropertyScopeOutput)
        let outputStreams = outputStreamDescriptors(deviceID)
        let isAggregate = transport == kAudioDeviceTransportTypeAggregate
        let isVirtual = transport == kAudioDeviceTransportTypeVirtual || isAggregate
        return OutputDeviceDescriptor(
            id: .init(UInt64(deviceID)),
            uid: uid,
            name: name,
            transport: fourCC(transport),
            channelLabels: outputChannelLabels(deviceID),
            outputChannelCount: streamChannels.reduce(0, +),
            nominalSampleRate: sampleRate,
            isVirtual: isVirtual,
            isAggregate: isAggregate,
            outputStreamCount: OutputStreamInventory.count(
                actualStreams: outputStreams,
                fallbackBufferCount: streamChannels.count
            ),
            outputStreams: outputStreams ?? [],
            preferredStereoChannels: preferredStereoChannels(deviceID)
        )
    }

    private static func sortDescriptors(_ lhs: OutputDeviceDescriptor, _ rhs: OutputDeviceDescriptor) -> Bool {
        let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        return comparison == .orderedSame ? lhs.uid < rhs.uid : comparison == .orderedAscending
    }

    private func getObjectValue<T>(
        _ objectID: AudioObjectID,
        as _: T.Type,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        let expectedSize = MemoryLayout<T>.size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: expectedSize, alignment: MemoryLayout<T>.alignment)
        defer { storage.deallocate() }
        var size = UInt32(expectedSize)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, storage)
        guard status == noErr, Int(size) == expectedSize else { throw AudioRuntimeError.deviceLost }
        return storage.load(as: T.self)
    }

    private func getObjectCFString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { throw AudioRuntimeError.deviceLost }
        // Core Audio returns owned values for the device UID and object name.
        return value.takeRetainedValue() as String
    }

    private func streamChannelCounts(_ objectID: AudioObjectID, scope: AudioObjectPropertyScope) throws -> [Int] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr else {
            throw AudioRuntimeError.deviceLost
        }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, storage) == noErr else {
            throw AudioRuntimeError.deviceLost
        }
        let list = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    /// Reads actual AudioStream objects, which are distinct from the buffers
    /// reported by kAudioDevicePropertyStreamConfiguration. A malformed or
    /// temporarily unreadable optional property yields no ranges; callers keep
    /// the physical device visible but the pure resolver will refuse to guess.
    private func outputStreamDescriptors(_ objectID: AudioObjectID) -> [OutputStreamDescriptor]? {
        guard let streams = try? uint32Values(objectID, selector: kAudioDevicePropertyStreams, limit: 64),
              !streams.isEmpty else { return nil }
        var descriptors: [OutputStreamDescriptor] = []
        for (index, id) in streams.enumerated() {
            guard let start = try? getObjectValue(id, as: UInt32.self, selector: kAudioStreamPropertyStartingChannel),
                  let format = try? getObjectValue(id, as: AudioStreamBasicDescription.self,
                                                   selector: kAudioStreamPropertyVirtualFormat),
                  start > 0, format.mChannelsPerFrame > 0 else { return nil }
            descriptors.append(.init(streamIndex: index, startingChannel: Int(start),
                                     channelCount: Int(format.mChannelsPerFrame)))
        }
        return descriptors
    }

    private func preferredStereoChannels(_ objectID: AudioObjectID) -> StereoOutputChannels? {
        guard let pair = try? uint32Values(objectID, selector: kAudioDevicePropertyPreferredChannelsForStereo, limit: 2),
              pair.count == 2 else { return nil }
        return StereoOutputChannels(left: Int(pair[0]), right: Int(pair[1]))
    }

    private func outputChannelLabels(_ objectID: AudioObjectID) -> [UInt32]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr else { return nil }
        let minimumSize = MemoryLayout<AudioChannelLayout>.size - MemoryLayout<AudioChannelDescription>.size
        guard Int(size) >= minimumSize else { return nil }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, storage) == noErr else { return nil }

        let base = storage.assumingMemoryBound(to: AudioChannelLayout.self).pointee
        // Variable-length trailing array: descriptions begin where the
        // fixed-size header ends (both types share 4-byte alignment).
        let headerBytes = minimumSize
        switch base.mChannelLayoutTag {
        case kAudioChannelLayoutTag_UseChannelDescriptions:
            return NativeChannelLayoutReader.labelsFromDescriptions(
                count: Int(base.mNumberChannelDescriptions),
                descriptions: storage.advanced(by: headerBytes).assumingMemoryBound(to: AudioChannelDescription.self),
                capacityBytes: Int(size) - headerBytes
            )
        case kAudioChannelLayoutTag_UseChannelBitmap:
            return NativeChannelLayoutReader.labelsFromBitmap(base.mChannelBitmap)
        case kAudioChannelLayoutTag_Unknown:
            return nil
        default:
            return NativeChannelLayoutReader.labelsFromTag(base.mChannelLayoutTag)
        }
    }

    /// Pure native-layout boundary. Tag and bitmap expand through public
    /// AudioFormat conversion; description buffers need checked size
    /// arithmetic and a count check before any read. Small injectable seam
    /// for regression tests: no hardware needed.
    nonisolated enum NativeChannelLayoutReader {
        static let maximumDescriptions = 64

        /// Stub override for host-side diagnosis and regression tests.
        /// Production path leaves this nil and calls AudioFormat. Tests set
        /// it to replay recorded AudioFormat results without hardware.
        nonisolated(unsafe) static var convertedLayoutStub: ((_ tag: AudioChannelLayoutTag, _ bitmap: UInt32?) -> [UInt32]?)?

        static func labelsFromDescriptions(
            count: Int,
            descriptions: UnsafePointer<AudioChannelDescription>,
            capacityBytes: Int
        ) -> [UInt32]? {
            guard count > 0, count <= maximumDescriptions else { return nil }
            guard count <= capacityBytes / MemoryLayout<AudioChannelDescription>.stride else { return nil }
            return (0..<count).map { descriptions[$0].mChannelLabel }
        }

        static func labelsFromBitmap(_ bitmap: AudioChannelBitmap) -> [UInt32]? {
            guard bitmap.rawValue != 0 else { return nil }
            if let stub = convertedLayoutStub {
                return stub(kAudioChannelLayoutTag_UseChannelBitmap, bitmap.rawValue)
            }
            return convertedLabels(kAudioFormatProperty_ChannelLayoutForBitmap, bitmap.rawValue)
        }

        static func labelsFromTag(_ tag: AudioChannelLayoutTag) -> [UInt32]? {
            if let stub = convertedLayoutStub { return stub(tag, nil) }
            return convertedLabels(kAudioFormatProperty_ChannelLayoutForTag, tag)
        }

        private static func convertedLabels(_ property: AudioFormatPropertyID, _ value: UInt32) -> [UInt32]? {
            var specifier = value
            let specifierSize = UInt32(MemoryLayout<UInt32>.size)
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(property, specifierSize, &specifier, &size) == noErr else { return nil }
            let headerBytes = MemoryLayout<AudioChannelLayout>.size - MemoryLayout<AudioChannelDescription>.size
            guard Int(size) >= headerBytes, Int(size) <= headerBytes + maximumDescriptions * MemoryLayout<AudioChannelDescription>.stride else {
                return nil
            }
            let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
            defer { storage.deallocate() }
            var outputSize = size
            guard AudioFormatGetProperty(property, specifierSize, &specifier, &outputSize, storage) == noErr,
                  outputSize == size else { return nil }
            let base = storage.assumingMemoryBound(to: AudioChannelLayout.self).pointee
            // Standard tags keep their tag on return (e.g. Stereo returns
            // tag Stereo with 2 inline descriptions); bitmap conversion
            // returns UseChannelDescriptions. Either form is valid when the
            // description count matches the returned byte size exactly.
            let count = Int(base.mNumberChannelDescriptions)
            guard count > 0, count <= maximumDescriptions else { return nil }
            guard Int(outputSize) == headerBytes + count * MemoryLayout<AudioChannelDescription>.stride else { return nil }
            return labelsFromDescriptions(
                count: Int(base.mNumberChannelDescriptions),
                descriptions: storage.advanced(by: headerBytes).assumingMemoryBound(to: AudioChannelDescription.self),
                capacityBytes: Int(outputSize) - headerBytes
            )
        }
    }

    private func streamFormat(_ asbd: AudioStreamBasicDescription) -> AudioStreamFormat {
        let isFloat32 = asbd.mFormatID == kAudioFormatLinearPCM
            && asbd.mBitsPerChannel == 32
            && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        return AudioStreamFormat(
            sampleRate: asbd.mSampleRate,
            channelCount: Int(asbd.mChannelsPerFrame),
            sampleType: isFloat32 ? .float32 : .unsupported,
            isInterleaved: asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        )
    }

    /// Canonical capture-side ASBD: packed Float32, non-interleaved. Every
    /// AudioBuffer carries exactly one channel, so `mBytesPerFrame` stays
    /// 4 (one sample per buffer per frame) no matter how wide the stream is.
    nonisolated static func canonicalNonInterleavedFloat32Format(
        sampleRate: Double,
        channelCount: Int
    ) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private func setUnit<T>(
        _ unit: AudioUnit,
        property: AudioUnitPropertyID,
        scope: AudioUnitScope,
        element: AudioUnitElement,
        value: inout T
    ) throws {
        let status = withUnsafePointer(to: &value) { pointer in
            AudioUnitSetProperty(
                unit,
                property,
                scope,
                element,
                UnsafeRawPointer(pointer),
                UInt32(MemoryLayout<T>.size)
            )
        }
        guard status == noErr else {
            throw CoreAudioErrorMapping.ioCreation(status, operation: "Configure HAL unit")
        }
    }

    private func fourCC(_ value: UInt32) -> String {
        String(bytes: [
            UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff), UInt8(value & 0xff)
        ], encoding: .macOSRoman) ?? String(value)
    }
}

nonisolated private func coreAudioRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let context = Unmanaged<CoreAudioPlatformClient.IOContext>.fromOpaque(inRefCon).takeUnretainedValue()
    let preparation = StereoCallbackBridge.prepare(ioData: ioData, requestedFrames: inNumberFrames)
    guard let output = preparation.output else { return preparation.status }

    let inputList = context.inputList.unsafeMutablePointer
    var flags: AudioUnitRenderActionFlags = []
    let status = AudioUnitRender(context.unit, &flags, inTimeStamp, 1, inNumberFrames, inputList)
    guard status == noErr else {
        if let event = context.verificationState.observeRenderFailure(status: status) {
            context.verificationHandler(event)
        }
        return status
    }
    if let event = context.verificationState.observeSignal(
        inputChannels: UnsafePointer(context.inputPointers),
        inputChannelCount: context.inputChannelCount,
        frameCount: output.frameCount
    ) {
        context.verificationHandler(event)
    }
    context.callback(
        UnsafePointer(context.inputPointers),
        context.inputChannelCount,
        output.left,
        output.right,
        output.frameCount
    )
    return noErr
}
