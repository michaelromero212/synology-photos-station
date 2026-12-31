import Foundation
import SQLKit
import Vapor

/// What each shared library and each album shared with people is called in
/// `Photos/Shared`, in the home of everyone in it.
///
/// A library's folder is its name. An album's is too, unless something else
/// that person can see has it already, and then it's `Beach Trip (2)`. That's
/// worked out home by home, from what its own person is in and nothing else:
/// numbered across the whole household, a `(2)` would tell somebody about an
/// album nobody shared with them.
///
/// An album nobody else is in is its owner's alone and has no folder: its
/// photos are already in the libraries they came from.
struct SharedFolders: Sendable {
    /// Whether a space `s` is one with folders under `Photos/Shared`.
    static let isShared = """
        (s.kind = 'shared' OR (s.kind = 'album' AND \(hasPeople)))
        """

    /// Whether an album's space `s` has anyone in it but its owner. Sharing an
    /// album with nobody keeps its space, with only the owner left in it.
    static let hasPeople = """
        (SELECT count(*) FROM space_members others WHERE others.space_id = s.id) > 1
        """

    /// Someone in a shared library or album, and the folder it has in their home.
    struct Member: Sendable {
        let spaceID: UUID
        let userID: UUID
        let isAlbum: Bool
        /// Their DSM name, as a folder.
        let home: String
        let folder: String

        /// Below the homes root: `gavin rivera/Photos/Shared/Beach Trip`.
        var path: String { "\(home)/Photos/Shared/\(folder)" }
    }

    let members: [Member]
    private let folders: [UUID: [UUID: String]]

    init(_ members: [Member] = []) {
        self.members = members
        folders = Dictionary(grouping: members, by: \.userID).mapValues { theirs in
            Dictionary(theirs.map { ($0.spaceID, $0.folder) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// The folder's name in this person's `Photos/Shared`, or nil when they
    /// aren't in it.
    func folder(for spaceID: UUID, of userID: UUID) -> String? { folders[userID]?[spaceID] }

    /// Everyone's folders as they should be now. `record` settles which of two
    /// albums with one name keeps the plain one: the one that has it already,
    /// so renaming one album never moves another's folder. After that, the
    /// older album comes first.
    static func current(record: AlbumFolderRecord, on sql: any SQLDatabase) async throws -> SharedFolders {
        struct Row: Decodable {
            let spaceID: UUID
            let userID: UUID
            let kind: String
            let name: String
            let dsmUsername: String
        }
        let rows = try await sql.raw("""
            SELECT m.space_id AS "spaceID", m.user_id AS "userID", s.kind, s.name,
                   u.dsm_username AS "dsmUsername"
            FROM space_members m
            JOIN spaces s ON s.id = m.space_id
            JOIN users u ON u.id = m.user_id
            WHERE u.dsm_username <> '' AND \(unsafeRaw: isShared)
            ORDER BY s.created_at, s.id
            """).all(decoding: Row.self)

        var members: [Member] = []
        for theirs in Dictionary(grouping: rows, by: \.userID).values {
            var taken: Set<String> = []
            func add(_ row: Row, _ folder: String) {
                taken.insert(sameName(folder))
                members.append(Member(
                    spaceID: row.spaceID, userID: row.userID, isAlbum: row.kind == "album",
                    home: BrowseTree.sanitise(row.dsmUsername), folder: folder
                ))
            }
            // Libraries first, so no album ever moves one.
            for row in theirs where row.kind == "shared" { add(row, BrowseTree.folderName(row.name)) }

            let albums = theirs.filter { $0.kind == "album" }.map { row in
                let plain = BrowseTree.folderName(row.name)
                let home = BrowseTree.sanitise(row.dsmUsername)
                return (row: row, plain: plain,
                        hasIt: record.folders["\(home)/Photos/Shared/\(plain)"] == row.spaceID)
            }
            for album in albums.filter(\.hasIt) + albums.filter({ !$0.hasIt }) {
                var folder = album.plain
                var number = 2
                while taken.contains(sameName(folder)) {
                    folder = "\(album.plain) (\(number))"
                    number += 1
                }
                add(album.row, folder)
            }
        }
        return SharedFolders(members)
    }

    /// Two names a Mac or a PC would take for one folder.
    private static func sameName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }
}

/// Which folders under `Photos/Shared` are albums, kept in a file beside the
/// photos the server stores.
///
/// `rebuild` reads the library back from its folders after the database is
/// lost, and on disk an album's folder looks exactly like a library's. Without
/// this it would bring every shared album back as a shared library. It's kept
/// out of the homes, where people would find a file they never made.
struct AlbumFolderRecord: Codable, Equatable {
    /// Each folder below the homes root, and the album space it belongs to.
    var folders: [String: UUID] = [:]

    static func url(in blobRoot: URL) -> URL { blobRoot.appendingPathComponent("album-folders.json") }

    /// Empty when there isn't one, as on a server that has never made one.
    static func read(from blobRoot: URL) throws -> AlbumFolderRecord {
        let url = url(in: blobRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return AlbumFolderRecord() }
        return try JSONDecoder().decode(AlbumFolderRecord.self, from: Data(contentsOf: url))
    }

    /// Album names are the family's, so the file is the server's alone.
    func write(to blobRoot: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = Self.url(in: blobRoot)
        try encoder.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// This record brought up to `current`. A folder that's no longer an
    /// album's stays in it for as long as it's on disk, unless a library has
    /// taken it: its photos may not all be out of it yet, or it may hold
    /// something of its person's own.
    func updated(for current: SharedFolders, homesRoot: String) -> AlbumFolderRecord {
        let libraries = Set(current.members.filter { !$0.isAlbum }.map(\.path))
        var next = folders.filter { path, _ in
            !libraries.contains(path) && FileManager.default.fileExists(atPath: "\(homesRoot)/\(path)")
        }
        for album in current.members where album.isAlbum { next[album.path] = album.spaceID }
        return AlbumFolderRecord(folders: next)
    }
}
