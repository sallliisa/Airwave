import CoreServices
import Foundation

@MainActor
final class PresetDirectoryWatcher {
    private final class Callback {
        weak var watcher: PresetDirectoryWatcher?

        func schedule() {
            watcher?.schedule()
        }
    }

    private let stream: FSEventStreamRef
    private let callback: Callback
    private let reload: () -> Void
    private var pending: DispatchWorkItem?

    init?(directory: URL, reload: @escaping () -> Void) {
        let callback = Callback()
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { raw in
                guard let raw else { return nil }
                _ = Unmanaged<Callback>.fromOpaque(raw).retain()
                return raw
            },
            release: { raw in
                if let raw { Unmanaged<Callback>.fromOpaque(raw).release() }
            },
            copyDescription: nil
        )
        let changed: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { callback.schedule() }
        }
        guard let stream = FSEventStreamCreate(
            nil, changed, &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1, UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
        self.callback = callback
        self.reload = reload
        callback.watcher = self
    }

    deinit {
        pending?.cancel()
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func schedule() {
        pending?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.reload() }
        pending = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: task)
    }

#if DEBUG
    var eventForTesting: () -> Void { callback.schedule }
#endif
}
