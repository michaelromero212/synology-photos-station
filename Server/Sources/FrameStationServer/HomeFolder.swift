import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Which folder in the homes root is a person's, however they typed their name.
///
/// DSM signs `gavin rivera` in as `Gavin Rivera`, but the NAS's disk keeps the
/// two apart. The name used to be saved as it was typed, so the tree made a
/// second home beside the real one and filed 4,139 copies there, where their
/// person never looks (found 2026-12-30). The folder DSM made says how the
/// name is spelled, so the spelling is taken from there: at sign-in
/// (`DSMAuth`), and for accounts saved before that by each sweep
/// (`BrowseTreeWorker.adoptRealHomes`).
enum HomeFolder {
    enum Match {
        /// No home by that name, in any capitalization.
        case none
        /// The person's home, spelled as it is on disk.
        case one(String)
        /// More than one, and no telling which is theirs. Nothing is changed.
        case unclear([String])
    }

    static func find(_ username: String, in homesRoot: String) -> Match {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: homesRoot)) ?? []
        return find(username, among: names, in: homesRoot)
    }

    /// The same, for a caller that has already listed the homes.
    static func find(_ username: String, among names: [String], in homesRoot: String) -> Match {
        let folders = spellings(of: username, among: names, in: homesRoot)
        if folders.count < 2 { return folders.first.map(Match.one) ?? .none }
        let real = folders.filter { !madeHere("\(homesRoot)/\($0)") }
        return real.count == 1 ? .one(real[0]) : .unclear(folders)
    }

    /// Every home folder with this name, in any capitalization.
    static func spellings(of username: String, among names: [String], in homesRoot: String) -> [String] {
        let wanted = username.lowercased()
        guard !wanted.isEmpty else { return [] }
        return names.filter { $0.lowercased() == wanted && isFolder("\(homesRoot)/\($0)") }.sorted()
    }

    /// Whether this server made a home folder, rather than DSM.
    ///
    /// Both have to hold. DSM gives a home to its person, and the tree's
    /// belongs to the account the server runs as. And the tree puts nothing in
    /// a home but `Photos`, with only its own two folders inside, so a home
    /// holding anything else is somebody's whoever owns it.
    static func madeHere(_ home: String) -> Bool {
        let manager = FileManager.default
        guard status(home)?.st_uid == geteuid(),
              let inside = try? manager.contentsOfDirectory(atPath: home),
              inside.contains("Photos"),
              inside.allSatisfy({ $0 == "Photos" || leftovers.contains($0) }),
              let photos = try? manager.contentsOfDirectory(atPath: "\(home)/Photos")
        else { return false }
        return photos.allSatisfy { ["Personal", "Shared"].contains($0) || leftovers.contains($0) }
    }

    /// What Synology's indexing and macOS leave in a folder, which don't make
    /// it anybody's.
    static let leftovers: Set<String> = ["@eaDir", ".DS_Store"]

    /// Two spellings that are one folder, on a disk that ignores case, such as
    /// a Mac's. Moving a file from one to the other would delete it.
    static func isSameFolder(_ one: String, _ other: String) -> Bool {
        guard let first = status(one), let second = status(other) else { return false }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// A folder itself, not a link to one.
    private static func isFolder(_ path: String) -> Bool {
        guard let found = status(path) else { return false }
        return found.st_mode & S_IFMT == S_IFDIR
    }

    /// What the disk says about a path itself, without following a link.
    private static func status(_ path: String) -> stat? {
        var found = stat()
        return lstat(path, &found) == 0 ? found : nil
    }
}
