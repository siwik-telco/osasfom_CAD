import Foundation
import osasfom_cadCore

/// Keeps a project's run history on disk between sessions.
///
/// History lives outside the project file on purpose: results are derived
/// data, often tens of megabytes across a working session, and a `.osasfomcad`
/// file is the editable *source*. Losing history should never risk the model.
public final class RunHistoryStore {

    /// Older runs are dropped once this many are stored. A far-field pattern
    /// is a few tens of kilobytes, so this bounds a project's history at a
    /// few megabytes rather than letting it grow without limit.
    public static let defaultLimit = 50

    private let directory: URL
    private let limit: Int
    private let storesUntitled: Bool
    private let fileManager: FileManager

    /// `directory` defaults to Application Support, and is injectable so a
    /// test never writes into the user's real history.
    ///
    /// Unsaved projects all map to one file, so only one open project at a
    /// time may use it. `storesUntitled: false` is for any others: their runs
    /// stay in memory until the project is saved and has a file of its own.
    public init(
        directory: URL? = nil,
        limit: Int = RunHistoryStore.defaultLimit,
        storesUntitled: Bool = true,
        fileManager: FileManager = .default
    ) {
        self.directory = directory ?? Self.defaultDirectory(fileManager: fileManager)
        self.limit = max(1, limit)
        self.storesUntitled = storesUntitled
        self.fileManager = fileManager
    }

    private static func defaultDirectory(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("osasfom_cad", isDirectory: true)
            .appendingPathComponent("RunHistory", isDirectory: true)
    }

    // MARK: - Identity

    /// One history file per project.
    ///
    /// The name carries the project's own name so the folder is legible, plus
    /// a hash of its full path so two projects called `patch` in different
    /// folders don't share — or overwrite — each other's runs.
    func fileURL(for project: URL?) -> URL {
        guard let project else {
            return directory.appendingPathComponent("untitled.json")
        }
        let standardized = project.standardizedFileURL
        let name = standardized.deletingPathExtension().lastPathComponent
        let safeName = name.isEmpty ? "project" : name.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safeName)-\(Self.digest(standardized.path)).json")
    }

    /// A short, stable, non-cryptographic digest of the path. Only needs to
    /// separate projects, not resist anything.
    private static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - Reading and writing

    private func isStored(_ project: URL?) -> Bool {
        project != nil || storesUntitled
    }

    /// Returns an empty history rather than throwing: a missing or unreadable
    /// history file must never stop a project from opening.
    ///
    /// Run numbers come back unique even if the file's are not. Numbering used
    /// to restart at 1 on every launch, so files written before that was fixed
    /// repeat them. The file itself is left alone until the next save.
    public func load(project: URL?) -> [RunRecord] {
        guard isStored(project) else { return [] }
        guard let data = try? Data(contentsOf: fileURL(for: project)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let records = try? decoder.decode([RunRecord].self, from: data) else { return [] }
        return Self.withUniqueIDs(records)
    }

    /// The first run to use a number keeps it; later ones that repeat it move
    /// to the end of the sequence, in order.
    static func withUniqueIDs(_ records: [RunRecord]) -> [RunRecord] {
        var used = Set<Int>()
        var next = (records.map(\.id).max() ?? 0) + 1
        return records.map { record in
            if used.insert(record.id).inserted { return record }
            defer { next += 1 }
            return record.renumbered(next)
        }
    }

    @discardableResult
    public func save(_ records: [RunRecord], project: URL?) -> Bool {
        guard isStored(project) else { return false }
        let trimmed = Array(records.suffix(limit))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(trimmed).write(to: fileURL(for: project), options: .atomic)
            return true
        } catch {
            // Failing to persist history is not worth interrupting a run over.
            return false
        }
    }

    public func clear(project: URL?) {
        guard isStored(project) else { return }
        try? fileManager.removeItem(at: fileURL(for: project))
    }
}
