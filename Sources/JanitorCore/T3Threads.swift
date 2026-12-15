import Foundation

/// T3 Code threads that are neither archived nor deleted, by the folder each one works in.
/// T3 refuses to run a thread whose folder is gone, however long it sat idle.
enum T3Threads {
    static let database = Paths.home.path + "/.t3/userdata/statev2.sqlite"

    static let liveFoldersQuery = """
        SELECT title, json_extract(payload_json, '$.worktreePath') AS folder
        FROM orchestration_v2_projection_threads
        WHERE archived_at IS NULL AND deleted_at IS NULL AND json_valid(payload_json) AND folder IS NOT NULL
        """

    /// The title of the live thread working in each folder; empty when T3 is not installed.
    static func liveFolders(database: String = database) throws -> [String: String] {
        guard FS.exists(database) else { return [:] }
        let r = Shell.run(["sqlite3", "-readonly", "-json", database, liveFoldersQuery], timeout: 30)
        guard r.ok else {
            throw JanitorError("cannot read T3 threads from \(database): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return try parse(r.stdout)
    }

    /// sqlite3 prints nothing at all when no row matches.
    static func parse(_ output: String) throws -> [String: String] {
        struct Row: Decodable {
            var title: String
            var folder: String
        }
        let json = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !json.isEmpty else { return [:] }
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.utf8))
        return Dictionary(rows.map { (FS.canonical($0.folder), $0.title) }, uniquingKeysWith: { first, _ in first })
    }
}
