import AudioToolbox
import Combine
import Darwin
import SwiftUI
import Foundation

extension AUAudioUnitPreset {
    convenience init(name: String, number: Int) {
        self.init()
        self.name = name
        self.number = number
    }
}

nonisolated struct NativeUserPresetStore {
    private struct Record: Codable {
        let name: String
        let number: Int
        let state: Data
    }

    private struct Descriptor: Decodable {
        let name: String
        let number: Int

        var preset: AUAudioUnitPreset { AUAudioUnitPreset(name: name, number: number) }
    }

    private struct LocatedPreset {
        let file: URL
        let descriptor: Descriptor
    }

    private let folder: URL

    init(effect: String, root: URL = .applicationSupportDirectory) {
        folder = root.appending(path: "Airwave Audio Units", directoryHint: .isDirectory)
            .appending(path: effect, directoryHint: .isDirectory)
    }

    var presets: [AUAudioUnitPreset] {
        entries.map { $0.descriptor.preset }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var entries: [LocatedPreset] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension == "plist" }.compactMap { file in
            guard let descriptor = try? decode(Descriptor.self, at: file) else { return nil }
            return LocatedPreset(file: file, descriptor: descriptor)
        }
    }

    func save(_ preset: AUAudioUnitPreset, state: [String: Any]) throws {
        let name = try checkedName(preset.name)
        let state = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        let number = try withWriteLock {
            let entries = self.entries
            let saved = entries.first { equalNames($0.descriptor.name, name) }
            let file = saved?.file ?? folder.appending(path: UUID().uuidString + ".plist", directoryHint: .notDirectory)
            let number = saved?.descriptor.number ?? numberForNewPreset(preset.number, among: entries)
            try write(Record(name: name, number: number, state: state), to: file)
            return number
        }
        preset.name = name
        preset.number = number
    }

    func insert(named name: String, state: (String) -> [String: Any]) throws -> AUAudioUnitPreset {
        try withWriteLock {
            try insert(named: name, among: entries, state: state)
        }
    }

    private func insert(
        named name: String, among entries: [LocatedPreset],
        state: (String) -> [String: Any]
    ) throws -> AUAudioUnitPreset {
        let base = try checkedName(name)
        var unique = base
        var suffix = 2
        while entries.contains(where: { equalNames($0.descriptor.name, unique) }) {
            unique = "\(base) (\(suffix))"
            suffix += 1
        }
        let number = numberForNewPreset(-1, among: entries)
        let data = try PropertyListSerialization.data(fromPropertyList: state(unique), format: .binary, options: 0)
        let file = folder.appending(path: UUID().uuidString + ".plist", directoryHint: .notDirectory)
        try write(Record(name: unique, number: number, state: data), to: file)
        return AUAudioUnitPreset(name: unique, number: number)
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

                _ = try insert(named: baseName, among: entries) { _ in state }
            }
            try Data().write(to: marker, options: .atomic)
        }
    }

    func state(for preset: AUAudioUnitPreset) throws -> [String: Any] {
        try state(at: locate(preset).file)
    }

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
            let entries = self.entries
            let existing = try locate(preset, among: entries)
            guard !entries.contains(where: { $0.file != existing.file && equalNames($0.descriptor.name, name) }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            let record = try decode(Record.self, at: existing.file)
            try write(Record(name: name, number: record.number, state: record.state), to: existing.file)
        }
        preset.name = name
    }

    private func locate(_ preset: AUAudioUnitPreset, among entries: [LocatedPreset]? = nil) throws -> LocatedPreset {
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

    private func equalNames(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private func write(_ record: Record, to file: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(record).write(to: file, options: .atomic)
    }

    private func withWriteLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = folder.appending(path: ".lock").path
        let descriptor = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try operation()
    }

    private func decode<Value: Decodable>(_ type: Value.Type, at url: URL) throws -> Value {
        try PropertyListDecoder().decode(type, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    private func numberForNewPreset(_ suggested: Int, among entries: [LocatedPreset]) -> Int {
        let used = Set(entries.map(\.descriptor.number))
        let requested = suggested > 0 ? -suggested : min(suggested, -1)
        if !used.contains(requested) { return requested }
        return (1...used.count + 1).lazy.map { -$0 }.first { !used.contains($0) } ?? requested
    }
}

@MainActor
class PresetEditor<Unit: AUAudioUnit>: ObservableObject {
    @Published private(set) var unit: Unit?
    @Published var error: String?

    nonisolated func attach(_ unit: Unit) -> Unit {
        DispatchQueue.main.async { [weak self] in self?.unit = unit }
        return unit
    }

    func refresh() {}

    func apply(_ change: (Unit) throws -> Void) {
        guard let unit else { return }
        do {
            try change(unit)
            error = nil
            refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension View {
    func observePresets<Unit>(_ model: PresetEditor<Unit>, event: Notification.Name) -> some View {
        let changes = NotificationCenter.default.publisher(for: event, object: model.unit)
        return onChange(of: model.unit, initial: true) { model.refresh() }
            .onReceive(changes.receive(on: DispatchQueue.main)) { _ in model.refresh() }
    }

    func renamePreset(_ title: String, preset: Binding<AUAudioUnitPreset?>, name: Binding<String>,
                      save: @escaping (AUAudioUnitPreset, String) -> Void) -> some View {
        alert(title, isPresented: Binding(
            get: { preset.wrappedValue != nil }, set: { if !$0 { preset.wrappedValue = nil } }
        ), presenting: preset.wrappedValue) { preset in
            TextField("Preset name", text: name)
            Button("Rename") { save(preset, name.wrappedValue) }
                .disabled(name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }
}
