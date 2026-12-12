import AppKit
import Combine
import Foundation
import os

nonisolated struct HRIRPreset: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    let name: String
    let fileURL: URL
    let channelCount: Int
    let sampleRate: Double

    static func == (lhs: HRIRPreset, rhs: HRIRPreset) -> Bool {
        return lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum HRIRActivationResult: Equatable {
    case success
    case failure(String)
}

nonisolated struct HRIRContentIdentity: Hashable, Sendable {
    /// FNV-1a 64-bit digest over the raw managed bytes, computed off the
    /// audio thread with one bounded read. Size and mtime are hints only;
    /// a same-size/same-time replacement still changes this digest.
    let digest: UInt64
    let byteCount: Int

    static func digest(bytes: UnsafeRawBufferPointer, seed: UInt64 = 0xcbf29ce484222325) -> UInt64 {
        bytes.reduce(seed) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }

    static func ofFile(at url: URL, maximumBytes: Int = WAVLoader.maximumFileSize) throws -> HRIRContentIdentity {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash: UInt64 = 0xcbf29ce484222325
        var total = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            total += chunk.count
            guard total <= maximumBytes else { throw WAVError.fileTooLarge }
            hash = chunk.withUnsafeBytes { digest(bytes: $0, seed: hash) }
        }
        return HRIRContentIdentity(digest: hash, byteCount: total)
    }
}

struct PresetActivationKey: Hashable {
    let presetID: UUID
    let fileURL: URL
    let sampleRate: Double
    let inputChannels: [VirtualSpeaker]
    // Replacing the bytes of a managed preset keeps its ID but invalidates the renderer.
    let contentRevision: HRIRContentIdentity?

    init(preset: HRIRPreset, targetSampleRate: Double, inputLayout: InputLayout, contentRevision: HRIRContentIdentity? = nil) {
        self.presetID = preset.id
        self.fileURL = preset.fileURL.standardizedFileURL
        self.sampleRate = targetSampleRate
        self.inputChannels = inputLayout.channels
        self.contentRevision = contentRevision
    }
}

nonisolated final class ActivationCancellationToken: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
}

/// Fixed-capacity hand-off slots. The render thread never releases a renderer
/// state; it parks it here and the control thread drains it.
nonisolated struct SpatialRetirementSlots {
    private var first: HRIRManager.RendererState?
    private var second: HRIRManager.RendererState?
    private var third: HRIRManager.RendererState?
    private var fourth: HRIRManager.RendererState?

    var isEmpty: Bool { first == nil && second == nil && third == nil && fourth == nil }

    var count: Int {
        var total = 0
        if first != nil { total += 1 }
        if second != nil { total += 1 }
        if third != nil { total += 1 }
        if fourth != nil { total += 1 }
        return total
    }

    mutating func insert(_ state: HRIRManager.RendererState) -> Bool {
        if first == nil { first = state; return true }
        if second == nil { second = state; return true }
        if third == nil { third = state; return true }
        if fourth == nil { fourth = state; return true }
        return false
    }

    /// Moves everything it can into `other`, keeping whatever does not fit.
    /// Allocation-free so the render thread can call it.
    mutating func moveAll(into other: inout SpatialRetirementSlots) -> Bool {
        var moved = true
        if let value = first {
            if other.insert(value) { first = nil } else { moved = false }
        }
        if let value = second {
            if other.insert(value) { second = nil } else { moved = false }
        }
        if let value = third {
            if other.insert(value) { third = nil } else { moved = false }
        }
        if let value = fourth {
            if other.insert(value) { fourth = nil } else { moved = false }
        }
        return moved
    }

    mutating func clear() {
        first = nil
        second = nil
        third = nil
        fourth = nil
    }
}

/// Blends the outgoing and incoming renderer states on the render thread so a
/// preset change never has to tear down the Core Audio chain.
///
/// The incoming state is fed input for `primeLength` frames before it is blended
/// in: `RealtimeAudioProcessor` emits silence until it holds one full DSP block,
/// and blending that silence would click. Only after the priming window does the
/// equal-power ramp run.
nonisolated final class SpatialRendererCrossfader {
    typealias RendererState = HRIRManager.RendererState

    let primeLength: Int
    let fadeLength: Int
    let maxFramesPerCallback: Int

    private let fadeOutGain: UnsafeMutablePointer<Float>
    private let fadeInGain: UnsafeMutablePointer<Float>
    private let fromLeftScratch: UnsafeMutablePointer<Float>
    private let fromRightScratch: UnsafeMutablePointer<Float>
    private let toLeftScratch: UnsafeMutablePointer<Float>
    private let toRightScratch: UnsafeMutablePointer<Float>

    private let retirementLock = OSAllocatedUnfairLock<SpatialRetirementSlots>(initialState: SpatialRetirementSlots())
    private let resetLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    // Render-thread-only state.
    private var activeState: RendererState?
    private var observedState: RendererState?
    private var fadeFrom: RendererState?
    private var fadeTo: RendererState?
    private var pendingTarget: RendererState?
    private var hasPendingTarget = false
    private var isFading = false
    private var fadeFrame = 0
    private var primeFrames = 0
    private var pendingRetirement = SpatialRetirementSlots()
    // Both retirement tiers can fill before a fade ends. Keep the outgoing state off the release path.
    private var failedRetirementHold: RendererState?

    init(primeLength: Int, fadeLength: Int = 1_024, maxFramesPerCallback: Int = 4_096) {
        precondition(primeLength >= 0)
        precondition(fadeLength > 0)
        precondition(maxFramesPerCallback > 0)
        self.primeLength = primeLength
        self.fadeLength = fadeLength
        self.maxFramesPerCallback = maxFramesPerCallback

        fadeOutGain = UnsafeMutablePointer<Float>.allocate(capacity: fadeLength)
        fadeInGain = UnsafeMutablePointer<Float>.allocate(capacity: fadeLength)
        for index in 0..<fadeLength {
            let theta = (Double(index + 1) / Double(fadeLength)) * (.pi / 2)
            fadeOutGain[index] = Float(cos(theta))
            fadeInGain[index] = Float(sin(theta))
        }

        fromLeftScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
        fromRightScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
        toLeftScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
        toRightScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
    }

    deinit {
        fadeOutGain.deallocate()
        fadeInGain.deallocate()
        fromLeftScratch.deallocate()
        fromRightScratch.deallocate()
        toLeftScratch.deallocate()
        toRightScratch.deallocate()
    }

    #if DEBUG
    var retiredStateCountForTesting: Int { retirementLock.withLock { $0.count } }
    var isFadingForTesting: Bool { isFading }
    var activeStateForTesting: RendererState? { activeState }
    typealias DestructionRecorder = ParametricEqualizerProcessor.DestructionRecorder
    typealias DestructionProbe = ParametricEqualizerProcessor.DestructionProbe
    nonisolated static var destructionAudioKey: DispatchSpecificKey<Void>?
    nonisolated static var destructionRecorder: DestructionRecorder?
    nonisolated static func configureDestructionProbeForTesting(
        audioKey: DispatchSpecificKey<Void>?,
        recorder: DestructionRecorder?
    ) {
        destructionAudioKey = audioKey
        destructionRecorder = recorder
    }
    var forceRetireFailureForTesting = false
    #endif

    /// Releases states retired by the render thread. Call from the control thread.
    func drainRetiredStates() {
        retirementLock.withLock { $0.clear() }
    }

    /// Call only after the I/O callback has stopped.
    func cleanupAfterIOStopped() {
        retirementLock.withLock { $0.clear() }
        pendingRetirement.clear()
        failedRetirementHold = nil
        activeState = nil
        observedState = nil
        fadeFrom = nil
        fadeTo = nil
        pendingTarget = nil
        hasPendingTarget = false
        isFading = false
        fadeFrame = 0
        primeFrames = 0
    }

    /// Drops the render-thread state without fading. Used when the pipeline is
    /// torn down, so a rebuilt pipeline never resumes a stale preset.
    func requestReset() {
        resetLock.withLock { $0 = true }
    }

    // BEGIN REALTIME CALLBACK
    func observe(_ published: RendererState?) {
        guard published !== observedState else { return }
        if isFading || !pendingRetirement.isEmpty {
            if let old = pendingTarget, old !== published, !retire(old) { return }
            hasPendingTarget = !isFading || published !== fadeTo
            pendingTarget = hasPendingTarget ? published : nil
        } else {
            beginFade(to: published)
        }
        observedState = published
    }

    func processIfNeeded(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool {
        precondition(frameCount <= maxFramesPerCallback)
        applyPendingReset()
        flushPendingRetirement()
        guard frameCount > 0 else { return false }
        guard isFading || activeState != nil else { return false }

        var passthroughSpeakers: [VirtualSpeaker]?
        var offset = 0
        while offset < frameCount {
            let left = leftOutput.advanced(by: offset)
            let right = rightOutput.advanced(by: offset)
            guard isFading else {
                render(activeState, inputChannels: inputChannels, inputChannelCount: inputChannelCount,
                       inputOffset: offset, leftOutput: left, rightOutput: right,
                       frameCount: frameCount - offset, fallbackSpeakers: passthroughSpeakers)
                return true
            }

            let priming = fadeFrame < primeFrames
            let boundary = priming ? primeFrames : primeFrames + fadeLength
            let segment = min(boundary - fadeFrame, frameCount - offset)
            // Warm the incoming adapter before mixing its output.
            render(fadeFrom, inputChannels: inputChannels, inputChannelCount: inputChannelCount,
                   inputOffset: offset, leftOutput: priming ? left : fromLeftScratch,
                   rightOutput: priming ? right : fromRightScratch, frameCount: segment)
            render(fadeTo, inputChannels: inputChannels, inputChannelCount: inputChannelCount,
                   inputOffset: offset, leftOutput: toLeftScratch, rightOutput: toRightScratch, frameCount: segment)
            if !priming {
                let base = fadeFrame - primeFrames
                for index in 0..<segment {
                    let outGain = fadeOutGain[base + index]
                    let inGain = fadeInGain[base + index]
                    leftOutput[offset + index] = fromLeftScratch[index] * outGain + toLeftScratch[index] * inGain
                    rightOutput[offset + index] = fromRightScratch[index] * outGain + toRightScratch[index] * inGain
                }
            }

            fadeFrame += segment
            offset += segment
            if fadeFrame == primeFrames + fadeLength {
                if fadeTo == nil {
                    passthroughSpeakers = fadeFrom?.fallbackSpeakers
                }
                finishFade()
            }
        }
        return true
    }
    // END REALTIME CALLBACK

    @inline(__always)
    private func render(
        _ state: RendererState?,
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        inputOffset: Int,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int,
        fallbackSpeakers: [VirtualSpeaker]? = nil
    ) {
        guard let state, !state.renderers.isEmpty else {
            let speakers = state?.fallbackSpeakers
                ?? fadeTo?.fallbackSpeakers
                ?? fadeFrom?.fallbackSpeakers
                ?? fallbackSpeakers
            guard let speakers else { return }
            StereoDownmixGains.downmix(
                inputChannels: inputChannels,
                inputChannelCount: inputChannelCount,
                inputOffset: inputOffset,
                inputSpeakers: speakers,
                outputLeft: leftOutput,
                outputRight: rightOutput,
                frameCount: frameCount
            )
            return
        }
        state.processor.process(
            inputChannels: inputChannels,
            inputChannelCount: inputChannelCount,
            inputOffset: inputOffset,
            leftOutput: leftOutput,
            rightOutput: rightOutput,
            frameCount: frameCount
        )
    }

    private func beginFade(to target: RendererState?) {
        guard target !== activeState else { return }
        fadeFrom = activeState
        fadeTo = target
        fadeFrame = 0
        primeFrames = target == nil ? 0 : primeLength
        isFading = true
    }

    private func finishFade() {
        let outgoing = fadeFrom
        activeState = fadeTo
        fadeFrom = nil
        fadeTo = nil
        fadeFrame = 0
        primeFrames = 0
        isFading = false
        if let outgoing, !retire(outgoing) {
            failedRetirementHold = outgoing
            return
        }
        startPendingFadeIfNeeded()
    }

    private func startPendingFadeIfNeeded() {
        guard hasPendingTarget, pendingRetirement.isEmpty, failedRetirementHold == nil else { return }
        let pending = pendingTarget
        pendingTarget = nil
        hasPendingTarget = false
        if pending !== activeState { beginFade(to: pending) }
    }

    private func applyPendingReset() {
        guard let requested = resetLock.withLockIfAvailable({ requested -> Bool in
            let value = requested
            requested = false
            return value
        }), requested else {
            return
        }
        isFading = false
        fadeFrame = 0
        primeFrames = 0

        // Aliases share a retirement slot. If a slot is unavailable its first
        // owner stays in place until the next reset attempt.
        let active = activeState
        let incoming = fadeTo
        let pending = pendingTarget
        let observed = observedState
        if let active, retire(active) { activeState = nil }
        if let incoming, incoming === active || retire(incoming) { fadeTo = nil }
        if let pending, pending === active || pending === incoming || retire(pending) { pendingTarget = nil }
        hasPendingTarget = pendingTarget != nil
        if let observed, observed === active || observed === incoming || observed === pending || retire(observed) {
            observedState = nil
        }
        if let from = fadeFrom,
           from === active || from === incoming || from === pending || from === observed || retire(from) {
            fadeFrom = nil
        }
        if activeState != nil || fadeTo != nil || hasPendingTarget || observedState != nil || fadeFrom != nil {
            _ = resetLock.withLockIfAvailable { $0 = true }
        }
    }

    #if DEBUG
    nonisolated static func makeProbedStateForTesting(
        renderers: [VirtualSpeakerRenderer],
        inputChannelCount: Int,
        fallbackSpeakers: [VirtualSpeaker],
        blockSize: Int
    ) -> RendererState {
        let state = RendererState(
            renderers: renderers,
            inputChannelCount: inputChannelCount,
            fallbackSpeakers: fallbackSpeakers,
            blockSize: blockSize
        )
        let key = ObjectIdentifier(state)
        state.destructionProbe = DestructionProbe(
            id: key.hashValue, kind: "renderer",
            recorder: destructionRecorder,
            audioKey: destructionAudioKey
        )
        return state
    }
    #endif

    @discardableResult
    private func retire(_ state: RendererState) -> Bool {
        #if DEBUG
        if forceRetireFailureForTesting { return false }
        #endif
        if pendingRetirement.isEmpty,
           retirementLock.withLockIfAvailable({ slots in slots.insert(state) }) == true {
            return true
        }
        return pendingRetirement.insert(state)
    }

    private func flushPendingRetirement() {
        if let held = failedRetirementHold {
            guard retire(held) else { return }
            failedRetirementHold = nil
        }
        if !pendingRetirement.isEmpty {
            guard retirementLock.withLockIfAvailable({ pendingRetirement.moveAll(into: &$0) }) == true else { return }
        }
        startPendingFadeIfNeeded()
    }
}

/// Manages HRIR presets and multi-channel convolution processing
class HRIRManager: ObservableObject {

    static let shared = HRIRManager()

    @Published var presets: [HRIRPreset] = []
    @Published var activePreset: HRIRPreset?
    @Published var errorMessage: String?
    @Published private(set) var initialLibrarySyncReady = false
    private(set) var currentInputLayout: InputLayout?
    private(set) var currentHRIRMap: HRIRChannelMap?
    var isConvolutionActive: Bool { activePreset != nil && rendererState != nil }

    nonisolated class RendererState {
        let renderers: [VirtualSpeakerRenderer]
        let processor: RealtimeAudioProcessor
        let fallbackSpeakers: [VirtualSpeaker]
        #if DEBUG
        // DEBUG-only destruction sentinel. Assigned from control with the
        // state identity before publication; frees on the thread that drops
        // the last state owner, so its recorder sees audio-thread releases.
        // Never read or written inside the realtime callback.
        var destructionProbe: SpatialRendererCrossfader.DestructionProbe?
        #endif

        init(renderers: [VirtualSpeakerRenderer], inputChannelCount: Int, fallbackSpeakers: [VirtualSpeaker], blockSize: Int) {
            self.renderers = renderers
            self.fallbackSpeakers = fallbackSpeakers
            self.processor = RealtimeAudioProcessor(
                renderers: renderers,
                inputChannelCount: inputChannelCount,
                fallbackSpeakers: fallbackSpeakers,
                blockSize: blockSize
            )
        }
    }

    // Writers publish immutable state under one lock. Render thread makes one non-blocking snapshot attempt.
    nonisolated private let stateLock = OSAllocatedUnfairLock<RendererState?>(initialState: nil)
    // Render-thread blend between the outgoing and incoming state. A preset
    // change never stops the pipeline; it publishes a new state and fades.
    nonisolated private let crossfader = SpatialRendererCrossfader(
        primeLength: HRIRManager.processingBlockSize
    )

    private let activation = PresetActivationCoordinator<HRIRRenderPlan>()
    private let importWorkQueue = DispatchQueue(label: "com.airwave.hrir.import", qos: .userInitiated)
    private var importGeneration = 0

    private var rendererState: RendererState? {
        get { stateLock.withLock { $0 } }
        set { stateLock.withLock { $0 = newValue } }
    }

    nonisolated static let processingBlockSize = HRIRRenderPlan.blockSize  // Balance between latency (~10.7ms @ 48kHz) and CPU efficiency

    private let presetsDirectory: URL
    private let fileManager: FileManager
    private var contentRevisions: [String: HRIRContentIdentity] = [:]
    private(set) var watcher: PresetDirectoryWatcher?

    // MARK: - Initialization

    init(
        presetsDirectory: URL? = nil,
        fileManager: FileManager = .default,
        startWatcher: Bool = true,
        bundledPresetCatalog: BundledPresetCatalog? = nil
    ) {
        self.fileManager = fileManager
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.presetsDirectory = presetsDirectory ?? appSupport.appendingPathComponent("Airwave/presets", isDirectory: true)

        try? fileManager.createDirectory(at: self.presetsDirectory, withIntermediateDirectories: true)
        let catalog = bundledPresetCatalog ?? BundledPresetCatalog.fromMainBundle()
        BundledPresetSeeder.seed(
            files: catalog.hrirFiles, into: self.presetsDirectory,
            markerURL: self.presetsDirectory.appendingPathComponent(".bundled-presets.json"),
            fileManager: fileManager
        ) { _ = try WAVLoader.load(from: $0) }
        loadAndSyncPresets()
        if startWatcher {
            watcher = PresetDirectoryWatcher(directory: self.presetsDirectory) { [weak self] in self?.loadAndSyncPresets() }
        }
    }

    /// Opens the presets directory in Finder
    func openPresetsDirectory() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: presetsDirectory.path)
    }

    func preflightImport(_ urls: [URL]) -> PresetLibraryPreflight {
        .check(urls, conflictsWithExisting: { url in
            let input = try validateImport(url)
            defer { input.close() }
            return fileManager.fileExists(atPath: input.destination.path)
        }, failure: { url, error in
            if case HRIRError.batchImportFailed(let reason) = error {
                return .init(filename: url.lastPathComponent, reason: reason)
            }
            return .init(filename: url.lastPathComponent, reason: error.localizedDescription)
        })
    }

    private nonisolated struct ImportSource: Sendable {
        let source: URL
        let destination: URL
        let scoped: Bool

        func close() {
            if scoped { source.stopAccessingSecurityScopedResource() }
        }
    }

    private func validateImport(_ url: URL) throws -> ImportSource {
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw HRIRError.batchImportFailed("Choose a WAV file, not a folder.")
            }
            guard url.pathExtension.lowercased() == "wav" else {
                throw HRIRError.batchImportFailed("Only WAV files can be imported.")
            }
            guard fileManager.isReadableFile(atPath: url.path) else {
                throw HRIRError.batchImportFailed("The file could not be read.")
            }
            let header = try WAVLoader.headerInfo(from: url)
            guard header.channelCount >= 2 else { throw HRIRError.invalidChannelCount(header.channelCount) }
            let destination = presetsDirectory.appendingPathComponent(url.lastPathComponent, isDirectory: false).standardizedFileURL
            guard destination.deletingLastPathComponent() == presetsDirectory.standardizedFileURL else {
                throw HRIRError.batchImportFailed("Invalid filename.")
            }
            return ImportSource(source: url, destination: destination, scoped: scoped)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private nonisolated struct StagedFile: Sendable {
        let temporary: URL
        let destination: URL
        let channelCount: Int
        let sampleRate: Double
        let revision: HRIRContentIdentity
        var filename: String { destination.lastPathComponent }
    }

    private nonisolated struct ImportBatch: Sendable {
        let sources: [ImportSource]
        var files: [StagedFile] = []
        var failures: [PresetLibraryFailure]

        mutating func stage(using fileManager: FileManager, cancellation: ActivationCancellationToken? = nil,
                            workerGate: (@Sendable () -> Bool)? = nil) {
            defer { sources.forEach { $0.close() } }
            for input in sources {
                while workerGate?() == true && cancellation?.isCancelled != true {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                guard cancellation?.isCancelled != true else { break }
                let temporary = input.destination.deletingLastPathComponent().appendingPathComponent(".\(UUID()).wav")
                do {
                    try fileManager.copyItem(at: input.source, to: temporary)
                    // Validate and fingerprint the exact bytes that will be committed.
                    let wav = try WAVLoader.load(from: temporary)
                    guard wav.channelCount >= 2 else { throw HRIRError.invalidChannelCount(wav.channelCount) }
                    files.append(try StagedFile(temporary: temporary, destination: input.destination,
                                                channelCount: wav.channelCount, sampleRate: wav.sampleRate,
                                                revision: HRIRContentIdentity.ofFile(at: temporary)))
                } catch {
                    try? fileManager.removeItem(at: temporary)
                    failures.append(.init(filename: input.destination.lastPathComponent, reason: error.localizedDescription))
                }
            }
        }
    }

    private func validatedBatch(_ urls: [URL]) -> ImportBatch {
        var failures: [PresetLibraryFailure] = []
        let sources = urls.compactMap { url -> ImportSource? in
            do { return try validateImport(url) }
            catch {
                failures.append(.init(filename: url.lastPathComponent, reason: error.localizedDescription))
                return nil
            }
        }
        return ImportBatch(sources: sources, failures: failures)
    }

    private func commit(_ batch: ImportBatch, collisionPolicy: PresetCollisionPolicy) -> PresetImportResult<HRIRPreset> {
        dispatchPrecondition(condition: .onQueue(.main))
        var failures = batch.failures
        var skipped: [String] = []
        var imported: [HRIRPreset] = []
        for file in batch.files.sorted(by: { $0.filename < $1.filename }) {
            do {
                if fileManager.fileExists(atPath: file.destination.path) {
                    if collisionPolicy == .reject {
                        try? fileManager.removeItem(at: file.temporary)
                        skipped.append(file.filename)
                        continue
                    }
                    _ = try fileManager.replaceItemAt(file.destination, withItemAt: file.temporary)
                } else {
                    try fileManager.moveItem(at: file.temporary, to: file.destination)
                }
            } catch {
                try? fileManager.removeItem(at: file.temporary)
                failures.append(.init(filename: file.filename, reason: error.localizedDescription))
                continue
            }
            let index = presets.firstIndex { $0.fileURL.lastPathComponent == file.filename }
            let preset = HRIRPreset(id: index.map { presets[$0].id } ?? UUID(),
                                    name: file.destination.deletingPathExtension().lastPathComponent,
                                    fileURL: file.destination, channelCount: file.channelCount, sampleRate: file.sampleRate)
            contentRevisions[file.filename] = file.revision
            if let index { presets[index] = preset }
            else { presets.append(preset) }
            if activePreset?.id == preset.id { activePreset = preset }
            imported.append(preset)
        }
        savePresets()
        return PresetImportResult<HRIRPreset>(imported: imported, skipped: skipped, failures: failures)
    }

    func importPresets(_ urls: [URL], collisionPolicy: PresetCollisionPolicy) -> PresetImportResult<HRIRPreset> {
        dispatchPrecondition(condition: .onQueue(.main))
        var batch = validatedBatch(urls)
        batch.stage(using: fileManager)
        return commit(batch, collisionPolicy: collisionPolicy)
    }

    func importPresetsAsync(_ urls: [URL], collisionPolicy: PresetCollisionPolicy) async -> PresetImportResult<HRIRPreset> {
        importGeneration += 1
        return await importBatch(urls, collisionPolicy: collisionPolicy, generation: importGeneration)
    }

    private func importBatch(
        _ urls: [URL], collisionPolicy: PresetCollisionPolicy, generation: Int,
        workerGate: (@Sendable () -> Bool)? = nil, onWorkerEntry: (@Sendable () -> Void)? = nil
    ) async -> PresetImportResult<HRIRPreset> {
        let empty = PresetImportResult<HRIRPreset>(imported: [], skipped: [], failures: [])
        guard generation == importGeneration, !Task.isCancelled else { return empty }
        let batch = validatedBatch(urls)
        let token = ActivationCancellationToken()
        let staged = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let item = DispatchWorkItem { [fileManager] in
                    var work = batch
                    onWorkerEntry?()
                    work.stage(using: fileManager, cancellation: token, workerGate: workerGate)
                    continuation.resume(returning: work)
                }
                importWorkQueue.async(execute: item)
            }
        } onCancel: {
            token.cancel()
        }
        // Check after the worker returns, before replacing any managed file.
        guard generation == importGeneration, !Task.isCancelled else {
            for file in staged.files { try? fileManager.removeItem(at: file.temporary) }
            return empty
        }
        return commit(staged, collisionPolicy: collisionPolicy)
    }

#if DEBUG
    var presetsDirectoryForTesting: URL { presetsDirectory }

    func takeImportTicketForTesting() async -> Int {
        importGeneration += 1
        return importGeneration
    }

    func importPresetsStagedForTesting(
        _ urls: [URL], collisionPolicy: PresetCollisionPolicy, ticketTaker: @escaping () async -> Int
    ) async -> PresetImportResult<HRIRPreset> {
        await importBatch(urls, collisionPolicy: collisionPolicy, generation: ticketTaker())
    }

    func importPresetsStagedForTesting(
        _ urls: [URL], collisionPolicy: PresetCollisionPolicy, generation: Int,
        workerGate: (@Sendable () -> Bool)?, onWorkerEntry: (@Sendable () -> Void)? = nil
    ) async -> PresetImportResult<HRIRPreset> {
        await importBatch(urls, collisionPolicy: collisionPolicy, generation: generation,
                          workerGate: workerGate, onWorkerEntry: onWorkerEntry)
    }
#endif

    func removePreset(_ preset: HRIRPreset) {
        _ = deletePreset(preset)
    }

    @discardableResult
    func deletePreset(_ preset: HRIRPreset) -> Bool {
        guard let stored = presets.first(where: { $0.id == preset.id }),
              stored.fileURL.standardizedFileURL == preset.fileURL.standardizedFileURL else {
            return false
        }

        do {
            try fileManager.removeItem(at: stored.fileURL)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        presets.removeAll { $0.id == stored.id }
        if activePreset?.id == stored.id {
            deactivatePreset()
        }
        savePresets()
        return true
    }

    private func key(for preset: HRIRPreset, rate: Double, layout: InputLayout) -> PresetActivationKey {
        PresetActivationKey(preset: preset, targetSampleRate: rate, inputLayout: layout,
                            contentRevision: contentRevisions[preset.fileURL.lastPathComponent])
    }

    func activatePreset(
        _ preset: HRIRPreset,
        targetSampleRate: Double,
        inputLayout: InputLayout,
        completion: ((HRIRActivationResult) -> Void)? = nil
    ) {
        let key = self.key(for: preset, rate: targetSampleRate, layout: inputLayout)
        let blockSize = Self.processingBlockSize
        activation.request(key: key, build: { cancelled in
            try HRIRRenderPlan.prepare(url: preset.fileURL, inputLayout: inputLayout,
                                       sampleRate: targetSampleRate, blockSize: blockSize, isCancelled: cancelled)
        }, onSuccess: { [weak self] plan in
            guard let self else { return }
            self.crossfader.drainRetiredStates()
            self.rendererState = RendererState(renderers: plan.renderers, inputChannelCount: inputLayout.channels.count,
                                               fallbackSpeakers: inputLayout.channels, blockSize: blockSize)
            self.activePreset = preset
            self.currentInputLayout = inputLayout
            self.currentHRIRMap = plan.channelMap
            self.errorMessage = nil
        }, onFailure: { [weak self] message in
            self?.errorMessage = message
        }, completion: completion)
    }

    func deactivatePreset(immediate: Bool = false) {
        if immediate { crossfader.requestReset() }
        crossfader.drainRetiredStates()
        activation.deactivate()
        rendererState = nil
        activePreset = nil
        currentInputLayout = nil
        currentHRIRMap = nil
        errorMessage = nil
    }

    /// Control-only read of the published renderer state. Render-thread
    /// crossfader state is not part of readiness.
    nonisolated func hasPublishedRendererForControl() -> Bool {
        stateLock.withLock { $0?.renderers.isEmpty == false }
    }

    nonisolated func processAudio(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool {
        // A writer can never stall the render thread. A failed attempt keeps prior immutable state.
        if let publishedState = stateLock.withLockIfAvailable({ $0 }) {
            crossfader.observe(publishedState)
        }

        return crossfader.processIfNeeded(
            inputChannels: inputChannels,
            inputChannelCount: inputChannelCount,
            leftOutput: leftOutput,
            rightOutput: rightOutput,
            frameCount: frameCount
        )
    }

    /// Releases renderer states handed back by the render thread.
    func drainRetiredStates() {
        crossfader.drainRetiredStates()
    }

    nonisolated func cleanupAfterIOStopped() {
        crossfader.cleanupAfterIOStopped()
    }


    /// Reset the internal state of all convolution engines
    /// Useful when changing presets or seeking to clear old audio buffers
    func resetConvolutionState() {
        guard let state = rendererState else { return }
        state.processor.reset()
    }

    func contentRevision(filename: String) -> HRIRContentIdentity? {
        dispatchPrecondition(condition: .onQueue(.main))
        return contentRevisions[filename]
    }

    func needsReload(_ preset: HRIRPreset) -> Bool {
        guard let active = activation.currentKey, active.presetID == preset.id,
              let live = active.contentRevision,
              let stored = contentRevisions[preset.fileURL.lastPathComponent] else { return false }
        return stored != live
    }

#if DEBUG
    func stopWatcherForTesting() { watcher = nil }
#endif

    func waitForLibrarySync() async {
        // Drain pending import work, then publish the directory scan on main.
        await withCheckedContinuation { continuation in
            importWorkQueue.async {
                continuation.resume()
            }
        }
        loadAndSyncPresets()
    }

    private var metadataURL: URL { presetsDirectory.appendingPathComponent("presets.json") }

    private func loadAndSyncPresets() {
        dispatchPrecondition(condition: .onQueue(.main))
        defer { initialLibrarySyncReady = true }
        guard let files = try? fileManager.contentsOfDirectory(
            at: presetsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }

        let known = (try? JSONDecoder().decode([HRIRPreset].self, from: Data(contentsOf: metadataURL))) ?? []
        var remaining = Dictionary(known.map { ($0.fileURL.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
        var updated: [HRIRPreset] = []
        var changed = false
        for url in files where url.pathExtension.lowercased() == "wav" {
            let name = url.lastPathComponent
            if let existing = remaining.removeValue(forKey: name) {
                updated.append(HRIRPreset(id: existing.id, name: existing.name, fileURL: url,
                                          channelCount: existing.channelCount, sampleRate: existing.sampleRate))
                guard let revision = try? HRIRContentIdentity.ofFile(at: url) else { continue }
                if let previous = contentRevisions[name] {
                    // Keep the working renderer until the new samples pass full validation.
                    guard revision != previous, (try? WAVLoader.load(from: url)) != nil else { continue }
                    changed = true
                } else if (try? WAVLoader.headerInfo(from: url)) == nil {
                    continue
                }
                contentRevisions[name] = revision
            } else if let header = try? WAVLoader.headerInfo(from: url) {
                updated.append(HRIRPreset(id: UUID(), name: url.deletingPathExtension().lastPathComponent,
                                          fileURL: url, channelCount: header.channelCount, sampleRate: header.sampleRate))
                contentRevisions[name] = try? HRIRContentIdentity.ofFile(at: url)
                changed = true
            }
        }

        for name in remaining.keys { contentRevisions[name] = nil }
        if changed || !remaining.isEmpty || presets != updated {
            presets = updated
            savePresets()
        }
        if let activePreset, !updated.contains(activePreset) { deactivatePreset() }
    }

    private func savePresets() {
        guard let data = try? JSONEncoder().encode(presets) else {
            Logger.log("Failed to encode presets")
            return
        }

        try? data.write(to: metadataURL)
    }
}
