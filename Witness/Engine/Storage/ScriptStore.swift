import Darwin
import Foundation

final class ScriptStore: @unchecked Sendable {
    static let folderName = "Scripts"
    let rootURL: URL

    // Shortcuts, the library and the local server can use different instances.
    private static let lock = NSLock()
    private static let textExtensions = ["md", "markdown", "txt"]
    private static let limit = ScriptDocumentParser.maxFileBytes
    private static let ioError = ScriptError.ioFailed("Could not access the script files.")

    convenience init(documentsRoot: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) {
        self.init(scriptsDirectory: documentsRoot.appending(path: Self.folderName, directoryHint: .isDirectory))
    }

    init(scriptsDirectory: URL) {
        rootURL = scriptsDirectory
    }

    func refresh() -> [ScriptProject] {
        do {
            return try withRoot { root in
                let names = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
                var projects: [String: ScriptProject] = [:]
                var jsonDrops: [URL] = []
                var textDrops: [URL] = []
                for name in names where !name.hasPrefix(".") {
                    let url = root.appending(path: name, directoryHint: .notDirectory)
                    let ext = url.pathExtension.lowercased()
                    guard ext == "json" || Self.textExtensions.contains(ext),
                          let info = try? Self.attributes(url), info.st_mode & S_IFMT == S_IFREG,
                          info.st_size <= Self.limit else { continue }
                    if ext != "json" {
                        textDrops.append(url)
                    } else if let project = Self.loadCanonical(url) {
                        projects[project.id] = project
                    } else {
                        jsonDrops.append(url)
                    }
                }

                // A drop can replace a file already seen in this scan, including itself.
                for source in jsonDrops + textDrops {
                    do {
                        try importDropLocked(source, in: root)
                    } catch {
                        AppLogger.warn("scripts", "Skipped a script import. The source was left in place.")
                    }
                }
                if !jsonDrops.isEmpty || !textDrops.isEmpty {
                    projects.removeAll(keepingCapacity: true)
                    for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
                        where !name.hasPrefix(".") && name.lowercased().hasSuffix(".json") {
                        let file = root.appending(path: name, directoryHint: .notDirectory)
                        if let project = Self.loadCanonical(file) { projects[project.id] = project }
                    }
                }
                return projects.values.sorted {
                    if $0.isArchived != $1.isArchived { return !$0.isArchived }
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                    let order = $0.title.localizedStandardCompare($1.title)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }
            }
        } catch {
            AppLogger.warn("scripts", "Could not read the scripts folder.")
            return []
        }
    }

    func list() -> [ScriptProject] { refresh() }

    func script(id: String) -> ScriptProject? {
        guard ScriptDocumentParser.isValidScriptID(id) else { return nil }
        return try? withRoot { root in
            Self.loadCanonical(try Self.target(id, in: root))
        }
    }

    @discardableResult
    func save(_ script: ScriptProject) throws -> ScriptProject {
        try Self.validateID(script.id)
        return try withRoot { root in
            let project = try Self.normalized(script)
            try Self.write([project], in: root)
            return project
        }
    }

    @discardableResult
    func upsert(_ draft: ScriptDraft, allowEmptyBody: Bool = false) throws -> ScriptProject {
        try upsertBatch([draft], allowEmptyBody: allowEmptyBody)[0]
    }

    @discardableResult
    func upsertBatch(_ drafts: [ScriptDraft], allowEmptyBody: Bool = false) throws -> [ScriptProject] {
        try withRoot { root in
            try upsertBatchLocked(drafts, allowEmptyBody: allowEmptyBody, in: root)
        }
    }

    @discardableResult
    func setArchived(id: String, archived: Bool) throws -> ScriptProject {
        try Self.validateID(id)
        return try withRoot { root in
            let url = try Self.target(id, in: root)
            guard var project = Self.loadCanonical(url) else { throw ScriptError.notFound(id) }
            project.isArchived = archived
            project.updatedAt = .now
            try Self.write([project], in: root)
            return project
        }
    }

    func delete(id: String) throws {
        try Self.validateID(id)
        try withRoot { root in
            let url = try Self.target(id, in: root)
            guard let file = try Self.attributes(url), file.st_mode & S_IFMT == S_IFREG else {
                throw ScriptError.notFound(id)
            }
            guard unlink(url.path) == 0 else { throw Self.ioError }
        }
    }

    static func parseFile(at url: URL) throws -> [ScriptDraft] {
        let ext = url.pathExtension.lowercased()
        guard ext == "json" || textExtensions.contains(ext) else { throw ScriptError.unsupportedFile(ext) }
        let data = try readFile(url)
        if ext == "json" { return try ScriptDocumentParser.parseJSON(data, allowEmptyBody: false) }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ScriptError.invalidPayload("Expected UTF-8 text.")
        }
        let stem = url.deletingPathExtension().lastPathComponent
        let draft = ScriptDocumentParser.parseMarkdown(
            text, fallbackTitle: ScriptDocumentParser.titleFromFilenameStem(stem), fallbackID: nil
        )
        if let id = draft.scriptID { try validateID(id) }
        guard !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScriptError.emptyScript
        }
        return [draft]
    }

    // MARK: - Imports and mutations (caller holds the lock)

    private func importDropLocked(_ source: URL, in root: URL) throws {
        guard let original = try Self.attributes(source), original.st_mode & S_IFMT == S_IFREG else { return }
        let stem = source.deletingPathExtension().lastPathComponent
        var drafts: [ScriptDraft]
        let batch: Bool
        if source.pathExtension.lowercased() == "json" {
            let data = try Self.readFile(source)
            let object = try JSONSerialization.jsonObject(with: data)
            let dict = object as? [String: Any]
            batch = object is [Any] || dict?["scripts"] != nil
            // An earlier drop may just have written this canonical file.
            if !batch, dict?["id"] as? String == stem, ScriptDocumentParser.isValidScriptID(stem) { return }
            drafts = try ScriptDocumentParser.parseJSON(data, allowEmptyBody: false)
        } else {
            batch = false
            drafts = try Self.parseFile(at: source)
        }
        if !batch, drafts[0].scriptID == nil { drafts[0].scriptID = ScriptDocumentParser.slugify(stem) }
        let saved = try upsertBatchLocked(drafts, allowEmptyBody: false, in: root)
        for project in saved {
            let destination = try Self.target(project.id, in: root)
            if destination.standardizedFileURL == source.standardizedFileURL ||
                destination.lastPathComponent.lowercased() == source.lastPathComponent.lowercased() { return }
        }
        // Never consume a replacement that arrived during the import.
        guard let current = try Self.attributes(source), current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == original.st_dev, current.st_ino == original.st_ino else { return }
        guard unlink(source.path) == 0 else { throw Self.ioError }
    }

    private func upsertBatchLocked(
        _ drafts: [ScriptDraft], allowEmptyBody: Bool, in root: URL
    ) throws -> [ScriptProject] {
        guard !drafts.isEmpty else { throw ScriptError.emptyScript }
        guard drafts.count <= ScriptDocumentParser.maxBatchCount else {
            throw ScriptError.tooManyScripts(max: ScriptDocumentParser.maxBatchCount)
        }
        var reserved = Set<String>()
        var explicitIDs: [String: String] = [:]
        for draft in drafts {
            if let id = draft.scriptID {
                try Self.validateID(id)
                if let seen = explicitIDs[id.lowercased()], seen != id {
                    throw ScriptError.invalidPayload("Script IDs cannot differ only by letter case.")
                }
                explicitIDs[id.lowercased()] = id
                reserved.insert(id.lowercased())
            }
            if !allowEmptyBody && draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ScriptError.emptyScript
            }
        }

        // Existing files reserve their names in any letter case for generated IDs, and a canonical
        // script rejects an explicit ID that matches it only by case. Pending drops stay importable.
        var jsonFiles: [(stem: String, url: URL)] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
            where !name.hasPrefix(".") && name.lowercased().hasSuffix(".json") {
            let url = root.appending(path: name, directoryHint: .notDirectory)
            let stem = url.deletingPathExtension().lastPathComponent
            jsonFiles.append((stem, url))
            reserved.insert(stem.lowercased())
        }
        for id in explicitIDs.values {
            let sameName = jsonFiles.filter { $0.stem.lowercased() == id.lowercased() }
            let exists = sameName.contains { $0.stem == id && Self.loadCanonical($0.url) != nil }
            let otherCase = sameName.contains { $0.stem != id && Self.loadCanonical($0.url) != nil }
            if !exists && otherCase {
                throw ScriptError.invalidPayload("Script IDs cannot differ only by letter case.")
            }
        }

        // Plan every destination before writing, including collisions within this batch.
        var planned: [String: ScriptProject] = [:]
        var projects: [ScriptProject] = []
        for draft in drafts {
            let id: String
            if let explicit = draft.scriptID {
                id = explicit
            } else {
                let base = ScriptDocumentParser.slugify(draft.title)
                var candidate = base
                var suffix = 2
                while try reserved.contains(candidate) || Self.attributes(Self.target(candidate, in: root)) != nil {
                    let tail = suffix <= 999 ? String(suffix) : UUID().uuidString.prefix(8).lowercased()
                    candidate = "\(base)-\(tail)"
                    suffix += 1
                }
                id = candidate
                reserved.insert(id)
            }
            let url = try Self.target(id, in: root)
            try Self.checkWritable(url, id: id)
            let existing = planned[id] ?? Self.loadCanonical(url)
            // Match the precision a subsequent read will see for generated dates.
            let now = ScriptJSON.parseDate(ScriptJSON.formatDate(.now)) ?? .now
            let project = try Self.normalized(ScriptProject(
                id: id, title: draft.title, body: draft.body, notes: draft.notes, camera: draft.camera,
                wpm: draft.wpm, beats: draft.beats, createdAt: existing?.createdAt ?? draft.createdAt ?? now,
                updatedAt: draft.updatedAt ?? now, isArchived: draft.isArchived ?? existing?.isArchived ?? false
            ))
            planned[id] = project
            projects.append(project)
        }
        try Self.write(projects, in: root)
        return projects
    }

    private static func normalized(_ input: ScriptProject) throws -> ScriptProject {
        var project = input
        let title = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        project.title = title.isEmpty ? "Untitled Script" : String(title.prefix(ScriptProject.maxTitleLength))
        project.notes = project.trimmedNotes.map { String($0.prefix(ScriptProject.maxNotesLength)) }
        project.body = ScriptDocumentParser.normalizeText(project.body)
        guard project.body.utf8.count <= limit else { throw ScriptError.payloadTooLarge(maxBytes: limit) }
        project.wpm = project.wpm.map(ScriptProject.clampWPM)
        return project
    }

    // MARK: - Filesystem boundary

    private func withRoot<T>(_ action: (URL) throws -> T) throws -> T {
        try Self.lock.withLock {
            do {
                guard rootURL.isFileURL else { throw Self.ioError }
                if try Self.attributes(rootURL) == nil {
                    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                }
                guard let info = try Self.attributes(rootURL), info.st_mode & S_IFMT == S_IFDIR else {
                    throw Self.ioError
                }
                let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
                guard root.deletingLastPathComponent().path == rootURL.deletingLastPathComponent()
                    .standardizedFileURL.resolvingSymlinksInPath().path else { throw Self.ioError }
                return try action(root)
            } catch let error as ScriptError {
                throw error
            } catch {
                throw Self.ioError
            }
        }
    }

    private static func validateID(_ id: String) throws {
        guard ScriptDocumentParser.isValidScriptID(id) else { throw ScriptError.invalidID(id) }
    }

    private static func target(_ id: String, in root: URL) throws -> URL {
        try validateID(id)
        let url = root.appending(path: "\(id).json", directoryHint: .notDirectory)
        guard url.deletingLastPathComponent().standardizedFileURL.path == root.path else {
            throw ScriptError.invalidID(id)
        }
        return url
    }

    private static func attributes(_ url: URL) throws -> stat? {
        var info = stat()
        if Darwin.lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw ioError
    }

    private static func readFile(_ url: URL) throws -> Data {
        guard url.isFileURL, let info = try attributes(url), info.st_mode & S_IFMT == S_IFREG else {
            throw ioError
        }
        guard info.st_size <= limit else { throw ScriptError.payloadTooLarge(maxBytes: limit) }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ioError }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == info.st_dev, current.st_ino == info.st_ino else { throw ioError }
        var data = Data()
        do {
            while data.count <= limit, let chunk = try handle.read(upToCount: limit + 1 - data.count),
                  !chunk.isEmpty {
                data.append(chunk)
            }
        } catch {
            throw ioError
        }
        guard data.count <= limit else { throw ScriptError.payloadTooLarge(maxBytes: limit) }
        return data
    }

    private static func loadCanonical(_ url: URL) -> ScriptProject? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard ScriptDocumentParser.isValidScriptID(stem), let data = try? readFile(url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["scripts"] == nil, object["id"] as? String == stem else { return nil }
        return try? ScriptJSON.decode(ScriptProject.self, from: data)
    }

    private static func checkWritable(_ url: URL, id: String) throws {
        if let info = try attributes(url), info.st_mode & S_IFMT != S_IFREG {
            throw ScriptError.invalidID(id)
        }
    }

    private static func write(_ projects: [ScriptProject], in root: URL) throws {
        // Escaping can expand a body. Check every encoded size before committing any file.
        let payloads = try projects.map { project in
            let data = try ScriptJSON.encode(project, pretty: true)
            guard data.count <= limit else { throw ScriptError.payloadTooLarge(maxBytes: limit) }
            return data
        }
        var names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        for (project, data) in zip(projects, payloads) {
            let url = try target(project.id, in: root)
            try checkWritable(url, id: project.id)
            // A case-insensitive volume keeps the name of an existing entry. Rename it to the
            // canonical ID first so the file written can be read back as `<id>.json`.
            if !names.contains(url.lastPathComponent),
               let targetInfo = try attributes(url),
               let index = names.firstIndex(where: { $0.lowercased() == url.lastPathComponent.lowercased() }) {
                let existing = root.appending(path: names[index], directoryHint: .notDirectory)
                if let existingInfo = try attributes(existing),
                   existingInfo.st_dev == targetInfo.st_dev,
                   existingInfo.st_ino == targetInfo.st_ino {
                    try checkWritable(existing, id: project.id)
                    guard rename(existing.path, url.path) == 0 else { throw ioError }
                    names[index] = url.lastPathComponent
                }
            }
            try data.write(to: url, options: .atomic)
        }
    }
}
