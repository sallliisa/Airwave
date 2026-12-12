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
        try requireEQ(metadata.isSymbolicLink != true, "symbolic links cannot be imported")
        let isFolder = metadata.isDirectory == true
        let rootFilename = isFolder ? "config.txt" : source.lastPathComponent
        let folder = isFolder ? source : source.deletingLastPathComponent()
        try requireEQ(isFolder || source.pathExtension.lowercased() == "txt", "choose a .txt preset or a folder containing config.txt")
        let (parser, files) = try expand(rootFilename, allowStandalone: !isFolder) { path, limit in
            if !isFolder && path == rootFilename { return try readFile(at: source, limit: limit) }
            do {
                return try readFile(path, inside: folder, limit: limit)
            } catch let error as FileError where !isFolder && error.accessDenied {
                throw FolderAccessRequired(config: source)
            }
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

    private static func readFile(_ path: String, inside folder: URL, limit: Int) throws -> Data {
        var directory = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw FileError.opening("The config folder", code: errno) }
        defer { close(directory) }
        // A nested include can resolve to more than PATH_MAX bytes. Open each component relative to its parent.
        let parts = path.split(separator: "/")
        guard let file = parts.last else { throw EqualizerProblem("empty config file path") }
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
        try requireEQ(fstat(descriptor, &attributes) == 0 && attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      "\(name) is not a regular file")
        try requireEQ(attributes.st_size <= off_t(limit), "\(name) exceeds the file size limit")
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        try requireEQ(data.count <= limit, "\(name) exceeds the file size limit")
        return data
    }

    private static func resolve(_ argument: String, relativeTo parent: String) throws -> String {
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
        var expandedBytes = 0, assetBytes = 0, visits = 0
        func contents(of path: String, limit: Int) throws -> Data {
            if files[path] == nil {
                try requireEQ(files.count < 64, "a config can reference at most 64 files")
                files[path] = try load(path, limit)
            }
            guard let data = files[path], data.count <= limit else { throw EqualizerProblem("\(path) exceeds the file size limit") }
            return data
        }
        func addAsset(_ path: String) throws {
            try requireEQ(EqualizerConvolutionAsset.supports(filename: path), "Convolution requires a WAV impulse response")
            try requireEQ(parser.assets.count < 4, "a config can contain at most four Convolution commands")
            let bytes = try contents(of: path, limit: EqualizerConvolutionAsset.maximumFileSize)
            assetBytes += bytes.count
            try requireEQ(assetBytes <= EqualizerConvolutionAsset.maximumTotalFileSize, "config impulse responses exceed 16 MiB")
            let lineNumber = parser.locations.count + 1
            parser.assets[lineNumber] = try EqualizerConvolutionAsset.decode(data: bytes, filename: path, sourceLine: lineNumber)
        }
        func expand(_ path: String) throws {
            try requireEQ(!active.contains(path), "Include cycle references \(path)")
            try requireEQ(active.count < 32 && visits < 256, "Include nesting or expansion limit exceeded")
            visits += 1
            active.insert(path)
            defer { active.remove(path) }
            let bytes = try contents(of: path, limit: EqualizerAPOParser.maximumDataSize)
            expandedBytes += bytes.count
            try requireEQ(expandedBytes <= EqualizerAPOParser.maximumDataSize, "expanded config exceeds the 1 MiB limit")
            guard let source = String(data: bytes, encoding: .utf8) else { throw EqualizerProblem("\(path) is not valid UTF-8") }
            let input = EqualizerAPOParser.read(source, filename: path)
            if allowStandalone && path == root && !input.lines.contains(where: {
                if case .command(_, let command) = $0 { return command.dependency != nil }
                return false
            }) {
                parser = input
                return
            }
            for case let .command(number, command) in input.lines {
                let location = SourceLocation(filename: path, lineNumber: number)
                if let value = command.dependency {
                    let quoted = value.count >= 2 && value.first == "\"" && value.last == "\""
                    let argument = quoted ? String(value.dropFirst().dropLast()) : value
                    do {
                        let dependency = try resolve(argument, relativeTo: path)
                        if command.key == "include" {
                            parser.lines.append(.scope(parser.locations.count + 1, entering: true))
                            try expand(dependency)
                            parser.lines.append(.scope(parser.locations.count + 1, entering: false))
                            continue
                        }
                        try addAsset(dependency)
                    } catch {
                        if error is FolderAccessRequired || error is DependencyError { throw error }
                        throw DependencyError(location: location, reason: error.localizedDescription)
                    }
                }
                parser.locations.append(location)
                parser.lines.append(.command(parser.locations.count, command))
            }
        }
        try expand(root)
        if !parser.locations.isEmpty { parser.lineCount = parser.locations.count }
        return (parser, files)
    }
}
