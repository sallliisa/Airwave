import Darwin
import Foundation

nonisolated enum EqualizerConfigFiles {
    static let archiveExtension = "apo"
    static let maximumArchiveSize = 3 * EqualizerAPOParser.maximumDataSize + 2 * EqualizerConvolutionAsset.maximumTotalFileSize
    static func isArchive(_ url: URL) -> Bool { url.pathExtension.caseInsensitiveCompare(archiveExtension) == .orderedSame }
    struct SourceLocation: Equatable {
        let filename: String, lineNumber: Int
    }

    struct Import {
        let filename: String, data: Data
        let definition: EqualizerDefinition
    }

    private struct Snapshot: Codable {
        let rootFilename: String, files: [String: Data]
    }

    private struct FileError: LocalizedError {
        let reason: String
        var accessDenied = false
        var errorDescription: String? { reason }
        static func opening(_ name: String, code: Int32) -> Self {
            Self(reason: code == ENOENT ? "\(name) was not found" : "\(name) could not be opened",
                 accessDenied: code == EACCES || code == EPERM)
        }
    }

    struct FolderAccessRequired: LocalizedError {
        let config: URL
        var errorDescription: String? {
            if config.lastPathComponent == "config.txt" {
                return "Choose the folder containing config.txt so Airwave can read its companion files."
            }
            return "Put this config and its companion files in one folder with config.txt as the entry file, then import the folder."
        }
    }

    struct DependencyError: LocalizedError {
        let location: SourceLocation, reason: String
        var errorDescription: String? { "\(location.filename), line \(location.lineNumber): \(reason)" }
    }

    static func prepareImport(_ source: URL) throws -> Import {
        if isArchive(source) {
            let data = try readFile(at: source, limit: maximumArchiveSize)
            let filename = source.lastPathComponent
            return try Import(filename: filename, data: data, definition: parseManagedDefinition(data: data, filename: filename))
        }
        let metadata = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard metadata.isSymbolicLink != true else { throw FileError(reason: "symbolic links cannot be imported") }
        let isFolder = metadata.isDirectory == true
        let rootFilename = isFolder ? "config.txt" : source.lastPathComponent
        let folder = isFolder ? source : source.deletingLastPathComponent()
        guard isFolder || source.pathExtension.lowercased() == "txt" else {
            throw FileError(reason: "choose a .txt preset or a folder containing config.txt")
        }
        let expander = try Expander(rootFilename: rootFilename) { path, limit in
            if !isFolder && path == rootFilename { return try readFile(at: source, limit: limit) }
            do {
                return try readFile(path, inside: folder, limit: limit)
            } catch let error as FileError where !isFolder && error.accessDenied {
                throw FolderAccessRequired(config: source)
            }
        }
        if !isFolder, expander.standalone, let original = expander.files[rootFilename] {
            return try Import(filename: rootFilename, data: original,
                              definition: EqualizerAPOParser.parse(data: original, filename: rootFilename))
        }
        let title = (isFolder ? source : source.deletingPathExtension()).lastPathComponent, encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Snapshot(rootFilename: rootFilename, files: expander.files))
        try checkArchiveSize(data)
        return try Import(filename: "\(title).\(archiveExtension)", data: data, definition: expander.parse())
    }

    private static func checkArchiveSize(_ data: Data) throws {
        guard data.count <= maximumArchiveSize else { throw FileError(reason: "the managed config exceeds the archive size limit") }
    }
    static func parseManagedDefinition(data: Data, filename: String) throws -> EqualizerDefinition {
        guard (filename as NSString).pathExtension.lowercased() == archiveExtension else {
            return try EqualizerAPOParser.parse(data: data, filename: filename)
        }
        try checkArchiveSize(data)
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        return try Expander(rootFilename: snapshot.rootFilename) { path, _ in
            guard let bytes = snapshot.files[path] else { throw FileError(reason: "\(path) is missing from the managed config") }
            return bytes
        }.parse()
    }

    static func readFile(at url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileError(reason: "\(url.lastPathComponent) could not be opened") }
        return try readFile(descriptor, named: url.lastPathComponent, limit: limit)
    }

    private static func readFile(_ path: String, inside folder: URL, limit: Int) throws -> Data {
        var directory = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw FileError.opening("The config folder", code: errno) }
        defer { close(directory) }
        // A nested include can resolve to more than PATH_MAX bytes. Open each component relative to its parent.
        let parts = path.split(separator: "/")
        guard let file = parts.last else { throw FileError(reason: "empty config file path") }
        for name in parts.dropLast() {
            let next = openat(directory, String(name), O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard next >= 0 else { throw FileError.opening(path, code: errno) }
            close(directory)
            directory = next
        }
        let descriptor = openat(directory, String(file), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileError.opening(path, code: errno) }
        return try readFile(descriptor, named: path, limit: limit)
    }

    private static func readFile(_ descriptor: Int32, named name: String, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileError(reason: "\(name) is not a regular file")
        }
        guard attributes.st_size <= off_t(limit) else { throw FileError(reason: "\(name) exceeds the file size limit") }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw FileError(reason: "\(name) exceeds the file size limit") }
        return data
    }

    private static func resolve(_ argument: String, relativeTo parent: String) throws -> String {
        let path = argument.replacingOccurrences(of: "\\", with: "/"), parts = path.split(separator: "/")
        guard !parts.isEmpty, path.utf8.count <= 1_024, !path.hasPrefix("/"), !path.contains(":"), !path.utf8.contains(0) else {
            throw FileError(reason: "expected a relative path inside the config folder")
        }
        var resolved = Array(parent.split(separator: "/").dropLast())
        for part in parts where part != "." {
            if part == ".." {
                guard resolved.popLast() != nil else { throw FileError(reason: "path is outside the config folder") }
            } else { resolved.append(part) }
        }
        guard !resolved.isEmpty else { throw FileError(reason: "path does not name a file") }
        return resolved.joined(separator: "/")
    }

    private final class Expander {
        private let rootFilename: String
        private let load: (String, Int) throws -> Data
        private var output = [EqualizerConfigProgram.Line](), locations = [SourceLocation]()
        private var active = Set<String>()
        private var expandedBytes = 0, visits = 0
        private var assetBytes = 0
        private var assets: [Int: EqualizerConvolutionAsset] = [:]
        private(set) var files = [String: Data]()
        var standalone: Bool { visits == 1 && assets.isEmpty }
        init(rootFilename: String, load: @escaping (String, Int) throws -> Data) throws {
            self.rootFilename = rootFilename
            self.load = load
            guard !rootFilename.isEmpty, !rootFilename.contains("/"), !rootFilename.utf8.contains(0),
                  rootFilename != ".", rootFilename != ".." else {
                throw FileError(reason: "invalid config root filename")
            }
            try expand(rootFilename)
        }
        func parse() throws -> EqualizerDefinition {
            do {
                var definition = try EqualizerAPOParser.parse(lines: output, filename: rootFilename, assets: assets, lineCount: locations.count)
                definition.sourceLocations = locations
                return definition
            } catch let error as EqualizerParseError {
                let issues = error.issues.map { issue in
                    guard let line = issue.lineNumber, locations.indices.contains(line - 1) else { return issue }
                    let location = locations[line - 1]
                    if location.filename == rootFilename {
                        return EqualizerParseIssue(lineNumber: location.lineNumber, reason: issue.reason)
                    }
                    return EqualizerParseIssue(lineNumber: nil,
                        reason: "\(location.filename), line \(location.lineNumber): \(issue.reason)")
                }
                throw EqualizerParseError(filename: error.filename, issues: issues)
            }
        }
        private func contents(of path: String, limit: Int) throws -> Data {
            if files[path] == nil {
                guard files.count < 64 else { throw FileError(reason: "a config can reference at most 64 files") }
                files[path] = try load(path, limit)
            }
            guard let data = files[path], data.count <= limit else { throw FileError(reason: "\(path) exceeds the file size limit") }
            return data
        }
        private func addAsset(_ path: String) throws {
            guard EqualizerConvolutionAsset.supports(filename: path) else {
                throw FileError(reason: "Convolution requires a WAV impulse response")
            }
            guard assets.count < 4 else { throw FileError(reason: "a config can contain at most four Convolution commands") }
            let bytes = try contents(of: path, limit: EqualizerConvolutionAsset.maximumFileSize)
            assetBytes += bytes.count
            guard assetBytes <= EqualizerConvolutionAsset.maximumTotalFileSize else {
                throw FileError(reason: "config impulse responses exceed 16 MiB")
            }
            let lineNumber = locations.count + 1
            assets[lineNumber] = try EqualizerConvolutionAsset.decode(data: bytes, filename: path, sourceLine: lineNumber)
        }
        private func expand(_ path: String) throws {
            guard !active.contains(path) else { throw FileError(reason: "Include cycle references \(path)") }
            guard active.count < 32, visits < 256 else { throw FileError(reason: "Include nesting or expansion limit exceeded") }
            visits += 1
            active.insert(path)
            defer { active.remove(path) }
            let bytes = try contents(of: path, limit: EqualizerAPOParser.maximumDataSize)
            expandedBytes += bytes.count
            guard expandedBytes <= EqualizerAPOParser.maximumDataSize else {
                throw FileError(reason: "expanded config exceeds the 1 MiB limit")
            }
            guard var source = String(data: bytes, encoding: .utf8) else { throw FileError(reason: "\(path) is not valid UTF-8") }
            if source.first == "\u{FEFF}" { source.removeFirst() }
            let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, rawLine) in lines.enumerated() {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                let location = SourceLocation(filename: path, lineNumber: index + 1)
                if let command = EqualizerConfigProgram.CommandLine(line), ["include", "convolution"].contains(command.key) {
                    let value = command.parameters
                    let quoted = value.count >= 2 && value.first == "\"" && value.last == "\""
                    let argument = quoted ? String(value.dropFirst().dropLast()) : value
                    do {
                        let dependency = try resolve(argument, relativeTo: path)
                        if command.key == "include" {
                            output.append(.scope(locations.count + 1, entering: true))
                            try expand(dependency)
                            output.append(.scope(locations.count + 1, entering: false))
                            continue
                        }
                        try addAsset(dependency)
                    } catch {
                        if error is FolderAccessRequired || error is DependencyError { throw error }
                        throw DependencyError(location: location, reason: error.localizedDescription)
                    }
                }
                locations.append(location)
                output.append(.command(locations.count, line))
            }
        }
    }
}
