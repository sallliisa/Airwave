import Darwin
import Foundation

nonisolated enum EqualizerConfigFiles {
    static let archiveExtension = "apo"
    private static let maximumImpulseSize = 8 * 1_024 * 1_024, maximumImpulseTotal = 16 * 1_024 * 1_024
    static let maximumArchiveSize = 3 * EqualizerAPOParser.maximumDataSize + 2 * maximumImpulseTotal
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

    struct FolderAccessRequired: LocalizedError {
        let config: URL
        var errorDescription: String? {
            if config.lastPathComponent == "config.txt" {
                return "Choose the folder containing config.txt so Airwave can read its companion files."
            }
            return "Put this config and its companion files in one folder with config.txt as the entry file, then import the folder."
        }
    }

    private struct DependencyError: LocalizedError {
        let location: SourceLocation, reason: String
        var errorDescription: String? { "\(location.filename), line \(location.lineNumber): \(reason)" }
    }

    static func prepareImport(_ source: URL) throws -> Import {
        if source.pathExtension.caseInsensitiveCompare(archiveExtension) == .orderedSame {
            let data = try readFile(at: source, limit: maximumArchiveSize)
            let filename = source.lastPathComponent
            return try Import(filename: filename, data: data, definition: parseManagedDefinition(data: data, filename: filename))
        }
        let metadata = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        try requireEQ(metadata.isSymbolicLink != true, "symbolic links cannot be imported")
        let isFolder = metadata.isDirectory == true
        let rootFilename = isFolder ? "config.txt" : source.lastPathComponent
        let folder = isFolder ? source : source.deletingLastPathComponent()
        try requireEQ(isFolder || source.pathExtension.lowercased() == "txt", "choose a .txt preset or a folder containing config.txt")
        let (parser, files) = try expand(rootFilename, allowStandalone: !isFolder) { path, limit in
            if !isFolder && path == rootFilename { return try readFile(at: source, limit: limit) }
            return try readFile(path, inside: folder, limit: limit, config: isFolder ? nil : source)
        }
        if !isFolder, files.count == 1, let original = files[rootFilename] {
            return try Import(filename: rootFilename, data: original, definition: parser.parse())
        }
        let title = (isFolder ? source : source.deletingPathExtension()).lastPathComponent, encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Snapshot(rootFilename: rootFilename, files: files))
        try checkArchiveSize(data)
        return try Import(filename: "\(title).\(archiveExtension)", data: data, definition: parser.parse())
    }

    private static func checkArchiveSize(_ data: Data) throws {
        try requireEQ(data.count <= maximumArchiveSize, "the managed config exceeds the archive size limit")
    }
    static func parseManagedDefinition(data: Data, filename: String) throws -> EqualizerDefinition {
        guard (filename as NSString).pathExtension.lowercased() == archiveExtension else {
            return try EqualizerAPOParser.parse(data: data, filename: filename)
        }
        try checkArchiveSize(data)
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        return try expand(snapshot.rootFilename) { path, _ in
            guard let bytes = snapshot.files[path] else { throw EqualizerProblem("\(path) is missing from the managed config") }
            return bytes
        }.parser.parse()
    }

    static func readFile(at url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        try requireEQ(descriptor >= 0, "\(url.lastPathComponent) could not be opened")
        return try readFile(descriptor, named: url.lastPathComponent, limit: limit)
    }

    private static func readFile(_ path: String, inside folder: URL, limit: Int, config: URL?) throws -> Data {
        func opening(_ name: String, _ code: Int32) -> any Error {
            if let config, code == EACCES || code == EPERM { return FolderAccessRequired(config: config) }
            return EqualizerProblem(code == ENOENT ? "\(name) was not found" : "\(name) could not be opened")
        }
        var directory = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw opening("The config folder", errno) }
        defer { close(directory) }
        // A nested include can resolve to more than PATH_MAX bytes. Open each component relative to its parent.
        let parts = path.split(separator: "/")
        guard let file = parts.last else { throw EqualizerProblem("empty config file path") }
        for name in parts.dropLast() {
            let next = openat(directory, String(name), O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard next >= 0 else { throw opening(path, errno) }
            close(directory)
            directory = next
        }
        let descriptor = openat(directory, String(file), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw opening(path, errno) }
        return try readFile(descriptor, named: path, limit: limit)
    }

    private static func readFile(_ descriptor: Int32, named name: String, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        try requireEQ(fstat(descriptor, &attributes) == 0 && attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      "\(name) is not a regular file")
        try requireEQ(attributes.st_size <= off_t(limit), "\(name) exceeds the file size limit")
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        try requireEQ(data.count <= limit, "\(name) exceeds the file size limit")
        return data
    }

    private static func resolve(_ value: String, relativeTo parent: String) throws -> String {
        let quoted = value.count >= 2 && value.first == "\"" && value.last == "\""
        let argument = quoted ? String(value.dropFirst().dropLast()) : value
        let path = argument.replacingOccurrences(of: "\\", with: "/"), parts = path.split(separator: "/")
        try requireEQ(!parts.isEmpty && path.utf8.count <= 1_024 && !path.hasPrefix("/") && !path.contains(":") && !path.utf8.contains(0),
                       "expected a relative path inside the config folder")
        var resolved = Array(parent.split(separator: "/").dropLast())
        for part in parts where part != "." {
            if part == ".." {
                guard resolved.popLast() != nil else { throw EqualizerProblem("path is outside the config folder") }
            } else { resolved.append(part) }
        }
        try requireEQ(!resolved.isEmpty, "path does not name a file")
        return resolved.joined(separator: "/")
    }

    private static func expand(_ root: String, allowStandalone: Bool = false, load: (String, Int) throws -> Data) throws
        -> (parser: EqualizerAPOParser, files: [String: Data]) {
        try requireEQ(!root.isEmpty && !root.contains("/") && !root.utf8.contains(0) && root != "." && root != "..",
                      "invalid config root filename")
        var parser = EqualizerAPOParser(filename: root)
        var files = [String: Data](), active = Set<String>()
        var expandedBytes = 0, assetCount = 0, assetBytes = 0, visits = 0
        func contents(of path: String, limit: Int) throws -> Data {
            if files[path] == nil {
                try requireEQ(files.count < 64, "a config can reference at most 64 files")
                files[path] = try load(path, limit)
            }
            guard let data = files[path], data.count <= limit else { throw EqualizerProblem("\(path) exceeds the file size limit") }
            return data
        }
        func asset(_ path: String) throws -> EqualizerConvolutionAsset {
            try requireEQ((path as NSString).pathExtension.caseInsensitiveCompare("wav") == .orderedSame, "Convolution requires a WAV impulse response")
            try requireEQ(assetCount < 4, "a config can contain at most four Convolution commands")
            let bytes = try contents(of: path, limit: maximumImpulseSize)
            assetBytes += bytes.count
            try requireEQ(assetBytes <= maximumImpulseTotal, "config impulse responses exceed 16 MiB")
            try requireEQ(bytes.starts(with: "RIFF".utf8) && bytes.dropFirst(8).starts(with: "WAVE".utf8),
                          "Convolution requires a WAV impulse response.")
            let wav = try WAVLoader.load(data: bytes)
            assetCount += 1
            return .init(sourceLine: parser.locations.count + 1, filename: path, sampleRate: wav.sampleRate, channels: wav.audioData)
        }
        func readCommands(_ path: String) throws -> [EqualizerAPOParser.Line] {
            try requireEQ(active.insert(path).inserted, "Include cycle references \(path)")
            try requireEQ(active.count <= 32 && visits < 256, "Include nesting or expansion limit exceeded")
            visits += 1
            defer { active.remove(path) }
            let bytes = try contents(of: path, limit: EqualizerAPOParser.maximumDataSize)
            expandedBytes += bytes.count
            try requireEQ(expandedBytes <= EqualizerAPOParser.maximumDataSize, "expanded config exceeds the 1 MiB limit")
            guard let source = String(data: bytes, encoding: .utf8) else { throw EqualizerProblem("\(path) is not valid UTF-8") }
            let input = EqualizerAPOParser.read(source, filename: path)
            if allowStandalone && path == root && !input.lines.contains(where: { $0.dependency != nil }) {
                parser.lineCount = input.lineCount
                return input.lines
            }
            return try input.lines.map { line in
                var result = line
                let location = SourceLocation(filename: path, lineNumber: line.number)
                if let value = line.dependency {
                    do {
                        let dependency = try resolve(value, relativeTo: path)
                        if line.key == "include" {
                            result.attachment = .include(try readCommands(dependency))
                            return result
                        }
                        result.attachment = .impulse(try asset(dependency))
                    } catch {
                        if error is FolderAccessRequired || error is DependencyError { throw error }
                        throw DependencyError(location: location, reason: error.localizedDescription)
                    }
                }
                parser.locations.append(location)
                result.number = parser.locations.count
                return result
            }
        }
        parser.lines = try readCommands(root)
        if !parser.locations.isEmpty { parser.lineCount = parser.locations.count }
        return (parser, files)
    }
}
