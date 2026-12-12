import CoreAudio

struct PlaybackRouteConfiguration: Equatable {
    let output: OutputDevice
    var sources: [AppMixerSource] = [], includeRemainder = true
    var excludedProcessIDs: Set<AudioObjectID> = []
    var outputChannels: StereoOutputChannels?
    var processIDs: [AudioObjectID] { sources.flatMap(\.processIDs) }
    func exclusions(host: AudioObjectID) throws -> Set<AudioObjectID> {
        let ids = processIDs, local = Set(ids).union([host])
        guard local.count == ids.count + 1, local.isDisjoint(with: excludedProcessIDs) else {
            throw SystemAudioRouteError.unsupportedOutput("An audio process belongs to more than one app mixer source.")
        }
        return local.union(excludedProcessIDs)
    }

    var surroundLayout: InputLayout? {
        guard includeRemainder, let layout = output.captureLayout, layout.channels.count > 2 else { return nil }
        return layout
    }
}
