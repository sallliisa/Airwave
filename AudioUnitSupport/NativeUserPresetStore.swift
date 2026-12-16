import Combine
import AudioToolbox
import Darwin
import SwiftUI

extension AUAudioUnitPreset {
    convenience init(name: String, number: Int) {
        self.init()
        self.name = name
        self.number = number
    }
}

nonisolated struct NativeUserPresetStore {
    private struct Record: Codable {
        let name: String, number: Int
        let state: Data
    }

    private struct Descriptor: Decodable {
        let name: String, number: Int
        var preset: AUAudioUnitPreset { AUAudioUnitPreset(name: name, number: number) }
    }

    private typealias Entry = (file: URL, descriptor: Descriptor)
    private let folder: URL
    init(effect: String, root: URL = .applicationSupportDirectory) {
        folder = root.appending(path: "Airwave Audio Units", directoryHint: .isDirectory)
            .appending(path: effect, directoryHint: .isDirectory)
    }

    var presets: [AUAudioUnitPreset] {
        entries.map { $0.descriptor.preset }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var entries: [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension == "plist" }.compactMap { file in
            guard let descriptor = try? decode(Descriptor.self, at: file) else { return nil }
            return Entry(file: file, descriptor: descriptor)
        }
    }

    func save(_ preset: AUAudioUnitPreset, state: [String: Any]) throws {
        let name = try checkedName(preset.name)
        preset.number = try withWriteLock {
            try store(named: name, suggestedNumber: preset.number, among: entries) { _ in state }.number
        }
        preset.name = name
    }

    func insert(named name: String, state: (String) -> [String: Any]) throws -> AUAudioUnitPreset {
        try withWriteLock { try store(named: checkedName(name), among: entries, state: state) }
    }

    // Native saves replace a matching name. Imports and defaults always allocate a new slot.
    private func store(named base: String, suggestedNumber: Int? = nil, among entries: [Entry],
                       state: (String) -> [String: Any]) throws -> AUAudioUnitPreset {
        var name = base, suffix = 2
        while suggestedNumber == nil && entries.contains(where: { equalNames($0.descriptor.name, name) }) {
            name = "\(base) (\(suffix))"
            suffix += 1
        }
        let saved = entries.first { equalNames($0.descriptor.name, name) }
        let file = saved?.file ?? folder.appending(path: UUID().uuidString + ".plist", directoryHint: .notDirectory)
        let number = saved?.descriptor.number ?? numberForNewPreset(suggestedNumber ?? -1, among: entries)
        let data = try PropertyListSerialization.data(fromPropertyList: state(name), format: .binary, options: 0)
        try write(Record(name: name, number: number, state: data), to: file)
        return AUAudioUnitPreset(name: name, number: number)
    }

    func seedDefaults(_ defaults: () throws -> [(name: String, state: [String: Any])],
                      matches: ([String: Any], [String: Any]) -> Bool) throws {
        let marker = folder.appending(path: ".initial-presets")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        try withWriteLock {
            guard !FileManager.default.fileExists(atPath: marker.path) else { return }
            for (baseName, state) in try defaults() {
                let entries = self.entries
                if entries.contains(where: { entry in
                    guard let saved = try? self.state(at: entry.file) else { return false }
                    return matches(state, saved)
                }) { continue }
                _ = try store(named: checkedName(baseName), among: entries) { _ in state }
            }
            try Data().write(to: marker, options: .atomic)
        }
    }
    func state(for preset: AUAudioUnitPreset) throws -> [String: Any] { try state(at: locate(preset).file) }
    private func state(at file: URL) throws -> [String: Any] {
        let record = try decode(Record.self, at: file)
        guard let state = try PropertyListSerialization.propertyList(from: record.state, format: nil) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return state
    }

    func delete(_ preset: AUAudioUnitPreset) throws {
        try withWriteLock { try FileManager.default.removeItem(at: locate(preset).file) }
    }
    func rename(_ preset: AUAudioUnitPreset, to name: String) throws {
        let name = try checkedName(name)
        try withWriteLock {
            let entries = self.entries, existing = try locate(preset, among: entries)
            guard !entries.contains(where: { $0.file != existing.file && equalNames($0.descriptor.name, name) }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            let record = try decode(Record.self, at: existing.file)
            try write(Record(name: name, number: record.number, state: record.state), to: existing.file)
        }
        preset.name = name
    }

    private func locate(_ preset: AUAudioUnitPreset, among entries: [Entry]? = nil) throws -> Entry {
        let name = try checkedName(preset.name)
        guard let entry = (entries ?? self.entries).first(where: { equalNames($0.descriptor.name, name) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return entry
    }

    private func checkedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        return name
    }
    private func equalNames(_ lhs: String, _ rhs: String) -> Bool { lhs.caseInsensitiveCompare(rhs) == .orderedSame }
    private func write(_ record: Record, to file: URL) throws {
        try PropertyListEncoder().encode(record).write(to: file, options: .atomic)
    }

    private func withWriteLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = folder.appending(path: ".lock").path, descriptor = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try operation()
    }

    private func decode<Value: Decodable>(_ type: Value.Type, at url: URL) throws -> Value {
        try PropertyListDecoder().decode(type, from: Data(contentsOf: url, options: .mappedIfSafe))
    }
    private func numberForNewPreset(_ suggested: Int, among entries: [Entry]) -> Int {
        let used = Set(entries.map(\.descriptor.number)), requested = suggested > 0 ? -suggested : min(suggested, -1)
        if !used.contains(requested) { return requested }
        return (1...used.count + 1).lazy.map { -$0 }.first { !used.contains($0) } ?? requested
    }
}

nonisolated protocol EditableEffect: AUAudioUnit {
    static var presetDidChange: Notification.Name { get }
    func renameUserPreset(_ preset: AUAudioUnitPreset, to name: String) throws
}

@MainActor class PresetEditor<Unit: EditableEffect>: ObservableObject {
    @Published private(set) var unit: Unit?
    @Published var error: String?
    @Published var renameText = ""
    @Published var renaming: AUAudioUnitPreset? {
        didSet { if let renaming { renameText = renaming.name } }
    }
    nonisolated func attach(_ unit: Unit) -> Unit {
        DispatchQueue.main.async { [weak self] in self?.unit = unit }
        return unit
    }

    func refresh() {}
    func handle(_ failure: Error) { error = failure.localizedDescription }

    // The unit posts one preset change on success, including changes made outside this editor.
    func apply(_ change: (Unit) throws -> Void) {
        guard let unit else { return }
        do {
            try change(unit)
            if error != nil { error = nil }
        } catch { handle(error) }
    }

    func choose(_ panel: NSOpenPanel, importFile: @escaping (Unit, URL) throws -> Void) {
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            self?.apply { try importFile($0, url) }
        }
    }
}

extension View {
    func editingPresets<Unit>(_ model: PresetEditor<Unit>, renameTitle: String) -> some View {
        let changes = NotificationCenter.default.publisher(for: Unit.presetDidChange, object: model.unit)
        let presented = Binding(get: { model.renaming != nil }, set: { if !$0 { model.renaming = nil } })
        return onChange(of: model.unit, initial: true) { model.refresh() }
            .onReceive(changes) { _ in DispatchQueue.main.async { model.refresh() } }
            .alert(renameTitle, isPresented: presented, presenting: model.renaming) { preset in
                TextField("Preset name", text: Binding(get: { model.renameText }, set: { model.renameText = $0 }))
                Button("Rename") { model.apply { try $0.renameUserPreset(preset, to: model.renameText) } }
                    .disabled(model.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
    }
}
