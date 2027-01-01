import Foundation
import FrameStationAPI
import SQLKit
import Vapor
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Builds the human-readable tree people actually browse in File Station.
///
/// The blob store is named by hash — correct for storage, meaningless to
/// someone opening a folder. This mirrors every placement into the home of
/// each person entitled to see it, at a path built from when it was taken:
///
///   /volume1/homes/<dsm user>/Photos/Personal/YYYY/MM/IMG_4821.heic        personal
///   /volume1/homes/<dsm user>/Photos/Shared/<Space>/YYYY/MM/IMG_4821.heic  shared
///
/// Shared holds a folder for each shared library a person is in, and one for
/// each album somebody shared with them or they shared (`SharedFolders`).
///
/// So opening `Photos` shows two folders, Personal and Shared, and nothing
/// else of FrameStation's. Both are always there, for everyone with a home,
/// even with nothing in them yet. Synology Photos' own `MobileBackup` and
/// `PhotoLibrary` sit beside them until that library is migrated.
///
/// Entries are **reflinks**, not copies or hardlinks. Hardlinks cannot cross
/// Synology's per-shared-folder Btrfs subvolumes at all (`/volume1/FrameStation`
/// and `/volume1/homes` are different devices — see ARCHITECTURE.md §4).
/// Reflinks can, cost nothing until written, and diverge on write: someone
/// editing a photo in File Station gets their own copy instead of silently
/// corrupting the canonical blob every other member is reading.
enum BrowseTree {

    /// Where the tree goes, and whether there is one.
    ///
    /// A copy is filed under its photo's date once derivation has read it
    /// (`BrowseTreeWorker.placeMissing`), and follows that date afterward: a
    /// photo re-dated into another month, in the app or by a backfill, moves
    /// to that month's folder in every home it's in (`BrowseTreeWorker.refile`),
    /// so File Station and the app never disagree about when it was taken.
    struct Configuration {
        /// Where DSM keeps user home directories.
        var homesRoot: String
        /// Only `RebuildCommand` still reads this: it scans an existing tree to
        /// rebuild the database after a disaster. Nothing *writes* here any
        /// more — a shared space goes into each member's home, because one
        /// folder everybody could read could not tell members from
        /// non-members. A rebuild against a library written by this version
        /// wants the homes root; this stays for libraries written by an older
        /// one.
        var sharedRoot: String
        /// Off unless explicitly enabled: writing into `/volume1/homes` needs
        /// the container running as root, which is not the default.
        var enabled: Bool

        static func fromEnvironment() -> Configuration {
            Configuration(
                homesRoot: Environment.get("FRAMESTATION_HOMES_ROOT") ?? "/volume1/homes",
                sharedRoot: Environment.get("FRAMESTATION_SHARED_ROOT")
                    ?? "/volume1/FrameStation/Shared",
                enabled: (Environment.get("FRAMESTATION_BROWSE_TREE") ?? "0") == "1"
            )
        }
    }

    /// How the copy was actually made. `copy` is no longer made (see `link`),
    /// but older rows may carry it.
    enum LinkKind: String {
        case reflink, hardlink, copy
    }

    /// Somebody who may see this photograph, and the DSM account that decides
    /// where their copy goes.
    struct Recipient: Hashable {
        let userID: UUID
        let dsmUsername: String?
        let dsmUID: Int?
        /// The photo's folder in their `Photos/Shared`, by `SharedFolders`.
        /// Nil for a personal photo, and for a library or album they aren't in.
        let sharedFolder: String?
    }

    struct Placement {
        let id: UUID
        let sha256: String
        let blobExt: String
        let filename: String?
        /// When it was taken, on the clock of wherever it was taken, carried as
        /// a UTC date so its year and month in UTC are the local ones. It was
        /// the instant itself, which put a photo taken after about 8 pm Eastern
        /// on the last day of a month into the next month's folder.
        let capturedAt: Date?
        let spaceKind: String
        /// For a personal space, the owner. For a shared space, every member.
        ///
        /// Plural because that is the whole of the access model: a shared
        /// photograph appears in each member's own home, so DSM's home
        /// permissions do the enforcing and somebody who is not a member has no
        /// folder to find. One shared folder that everybody could read was the
        /// alternative, and it could not tell members from non-members at all.
        let recipients: [Recipient]
    }

    // MARK: - Path building

    /// `IMG_4821.heic`, or the hash when the original name never arrived.
    static func fileName(for placement: Placement) -> String {
        if let raw = placement.filename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return sanitise(raw)
        }
        return "\(placement.sha256.prefix(16)).\(placement.blobExt)"
    }

    /// Strips anything that would let a filename escape its directory or upset
    /// SMB. A name arrives from a phone and is not to be trusted with a path.
    static func sanitise(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        let cleaned = base.unicodeScalars.map { scalar -> Character in
            let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
            return bad.contains(scalar) ? "_" : Character(scalar)
        }
        let result = String(cleaned).trimmingCharacters(in: .whitespaces)
        if result.isEmpty || result == "." || result == ".." { return "untitled" }
        return String(result.prefix(200))
    }

    /// A shared library's or album's name, as a folder.
    ///
    /// Not `sanitise` alone, which reads a name as a path and keeps only what
    /// follows the last slash: an album called "7/4 Party" would be filed under
    /// "4 Party". Nor may it be one Synology or a Mac keeps for itself, or start
    /// with the dot that hides a folder. And a folder's name is limited by its
    /// bytes, which a long one with accents or emoji runs through quickly;
    /// there's room left here for the number `SharedFolders` may add.
    static func folderName(_ name: String) -> String {
        var folder = sanitise(name.replacingOccurrences(of: "/", with: "-"))
        if folder.hasPrefix(".") || LibraryScanner.excludedDirectories.contains(folder) {
            folder = "_" + folder
        }
        while folder.utf8.count > 240 { folder.removeLast() }
        return folder.trimmingCharacters(in: .whitespaces)
    }

    /// The two folders everyone's `Photos` holds.
    static let halves = ["Personal", "Shared"]

    /// Where this photograph belongs, once per person entitled to see it.
    ///
    /// A shared space used to resolve to a single folder under the media share.
    /// It now resolves to one folder inside each member's home, which is the
    /// only arrangement where File Station tells members from non-members
    /// without anybody configuring an ACL — a home is already private, and a
    /// person who is not a member simply has no such folder.
    ///
    /// Personal photographs go under `Photos/Personal` and shared ones under
    /// `Photos/Shared/<Space>`, so one person opening their home sees
    /// everything they are entitled to in one tree, in two clearly named
    /// halves. Personal used to sit loose at the root of `Photos`;
    /// `BrowseTreeWorker.relocatePersonal` moves what was placed that way.
    static func destinations(
        for placement: Placement, configuration: Configuration
    ) -> [(path: String, recipient: Recipient)] {
        guard configuration.enabled else { return [] }

        let (year, month) = monthFolder(for: placement.capturedAt ?? Date())
        let file = fileName(for: placement)

        return placement.recipients.compactMap { recipient in
            // An invite-only account has no DSM home to write into, so there is
            // nowhere to put their copy. The others still get theirs.
            guard let user = recipient.dsmUsername, !user.isEmpty else { return nil }

            var parts = [configuration.homesRoot, sanitise(user), "Photos"]
            if placement.spaceKind == "personal" {
                parts.append("Personal")
            } else {
                // Shared with them since this sweep worked the folders out.
                // The next one files it.
                guard let folder = recipient.sharedFolder else { return nil }
                parts.append("Shared")
                parts.append(folder)
            }
            parts.append(contentsOf: [year, month, file])
            return (parts.joined(separator: "/"), recipient)
        }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }()

    /// The `YYYY` and `MM` folders a photo's date files it under, read in UTC
    /// because the date is carried that way (see `Placement.capturedAt`).
    static func monthFolder(for date: Date) -> (year: String, month: String) {
        let parts = utc.dateComponents([.year, .month], from: date)
        return (String(format: "%04d", parts.year ?? 0), String(format: "%02d", parts.month ?? 0))
    }

    /// Where a File Station copy belongs now, with the `Photos` folder it is
    /// under; nil when it's where it belongs already, or isn't a copy this
    /// layout filed.
    ///
    /// Its month follows its photo's date. Its name follows the photo's name
    /// only from a hash: a copy made while its placement had no name
    /// (`b7c5d883394f082c.jpg`, or with the `-<sha6>` a clash adds) takes the
    /// name once there is one (`PlacementName`). Any other name is left as it
    /// is, even one that differs: it may be a clash's suffix, or one a person
    /// gave it.
    ///
    /// Only `<homes>/<user>/Photos/Personal/YYYY/MM/<file>` and
    /// `<homes>/<user>/Photos/Shared/<library or album>/YYYY/MM/<file>` move. A
    /// personal copy still loose under `Photos` waits for `relocatePersonal`
    /// to put it under `Personal` first, and anything anywhere else is
    /// somewhere a person put it, so it stays exactly where it is.
    static func refiledPath(
        for path: String, capturedAt: Date?, filename: String? = nil, sha256: String = "",
        homesRoot: String
    ) -> (path: String, photos: String)? {
        let homes = homesRoot.hasSuffix("/") ? homesRoot : homesRoot + "/"
        guard path.hasPrefix(homes) else { return nil }
        let parts = path.dropFirst(homes.count)
            .split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let filed: Bool
        switch parts.count {
        case 6: filed = parts[1] == "Photos" && parts[2] == "Personal"
        case 7: filed = parts[1] == "Photos" && parts[2] == "Shared" && !parts[3].isEmpty
        default: filed = false
        }
        guard filed, !parts[0].isEmpty, let file = parts.last, !file.isEmpty else { return nil }

        let year = parts[parts.count - 3], month = parts[parts.count - 2]
        let digits = { (text: String) in text.allSatisfy { $0.isASCII && $0.isNumber } }
        guard year.count == 4, digits(year),
              month.count == 2, digits(month), let number = Int(month), (1...12).contains(number)
        else { return nil }

        var moved = parts
        if let capturedAt {
            let wanted = monthFolder(for: capturedAt)
            moved[parts.count - 3] = wanted.year
            moved[parts.count - 2] = wanted.month
        }
        if let named = filename, isHashName(file, sha256: sha256) {
            let name = sanitise(named)
            if name != "untitled" { moved[parts.count - 1] = name }
        }
        guard moved != parts else { return nil }
        return (homes + moved.joined(separator: "/"), "\(homes)\(parts[0])/Photos")
    }

    /// Whether a copy's file name is the one `fileName(for:)` gives a photo
    /// with no name, `<sha16>.<ext>`, or that with the `-<sha6>` a clash adds.
    static func isHashName(_ file: String, sha256: String) -> Bool {
        guard sha256.count >= 16 else { return false }
        let stem = (file as NSString).deletingPathExtension
        let hash = String(sha256.prefix(16))
        return stem == hash || stem == "\(hash)-\(sha256.prefix(6))"
    }

    // MARK: - Linking

    /// Why a File Station copy couldn't be made.
    enum LinkError: Error, CustomStringConvertible {
        /// Neither a clone nor a hardlink is possible between the two.
        case unavailable(String)
        case rename(String, Int32)

        var description: String {
            switch self {
            case .unavailable(let path):
                return "can't clone or hardlink into \(path)"
            case .rename(let path, let code):
                return "can't move a new copy into place at \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    /// Reflink, or hardlink where that's all the filesystem allows, and never a
    /// full copy.
    ///
    /// The file is made under a temporary name beside the destination, then
    /// renamed into place, so a failure leaves nothing at the real path. It
    /// used to leave an empty file: GNU `cp --reflink=always` creates its
    /// destination before cloning into it, the clone failed on the NAS (see
    /// `CloneRoute`), and the empty file was then counted as placed. Every
    /// File Station copy there was empty while `browse_entries` called it a
    /// reflink.
    ///
    /// There's no full-copy fallback. A copy of every shared photograph per
    /// member is hundreds of gigabytes nobody chose, and now that a failed
    /// clone no longer leaves an empty file behind, that fallback would have
    /// started running. A missing File Station copy is logged, and made once
    /// cloning works.
    @discardableResult
    static func link(
        from source: String, to destination: String,
        route: CloneRoute = CloneRoute(), logger: Logger
    ) async throws -> LinkKind {
        let manager = FileManager.default
        let folder = (destination as NSString).deletingLastPathComponent
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)

        // Something already there was placed earlier or is somebody's edit in
        // File Station, and stays. The exception is an empty file standing in
        // for a photo that isn't empty, which only a failed clone ever made.
        let hollow = isHollow(destination, source: source)
        if !hollow, manager.fileExists(atPath: destination) { return .reflink }

        let temporary = "\(folder)/.framestation-\(UUID().uuidString).tmp"
        defer { try? manager.removeItem(atPath: temporary) }

        let kind: LinkKind
        if await route.clone(source, to: temporary) {
            kind = .reflink
        } else {
            // Whatever `cp` created before the clone failed.
            try? manager.removeItem(atPath: temporary)
            // Same subvolume after all, or a filesystem without CoW.
            guard (try? manager.linkItem(atPath: source, toPath: temporary)) != nil else {
                throw LinkError.unavailable(destination)
            }
            logger.notice("browse tree: hardlinked \(destination) — no reflink support")
            kind = .hardlink
        }

        if hollow {
            // Over the empty file in one step.
            guard rename(temporary, destination) == 0 else {
                throw LinkError.rename(destination, errno)
            }
        } else {
            do {
                try manager.moveItem(atPath: temporary, toPath: destination)
            } catch let error as NSError
                where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                // Something arrived at the path in the meantime, and it stays.
                return .reflink
            }
        }
        return kind
    }

    /// An empty file at `path` standing in for a photo that isn't empty.
    static func isHollow(_ path: String, source: String) -> Bool {
        let manager = FileManager.default
        guard let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber,
              size.int64Value == 0,
              let sourceSize = (try? manager.attributesOfItem(atPath: source))?[.size] as? NSNumber
        else { return false }
        return sourceSize.int64Value > 0
    }

    /// Hands the file to its DSM owner so it is theirs in File Station, not
    /// root's. Without this the tree appears but nobody can edit it.
    static func chown(_ path: String, uid: Int, logger: Logger) async {
        guard uid > 0 else { return }
        guard let result = try? await Shell.run("chown", ["\(uid):users", path]),
              result.status == 0
        else {
            logger.warning("browse tree: could not chown \(path) — needs the container as root")
            return
        }
    }
}

/// Walks placements that have no tree entry yet and makes one.
///
/// Runs after derivation rather than at commit: the capture date decides the
/// YYYY/MM folder, and for a file whose EXIF the client never sent, that date
/// only exists once the media probe has read it.
actor BrowseTreeWorker {
    private let app: Application
    private let configuration: BrowseTree.Configuration
    private var task: Task<Void, Never>?
    /// Personal copies `relocatePersonal` found it couldn't move, such as one
    /// filed under a home the person's DSM name no longer matches. Left where
    /// they are, and not asked about again until the server restarts, so a
    /// few of them can't hold up the rest.
    private var unmovable: Set<UUID> = []
    private let route: CloneRoute
    /// Whether a File Station copy can be made here at all. Nil until checked.
    private var canLink: Bool?
    /// How far `refillHollow` has got through `browse_entries`, by id.
    private var refillCursor: UUID?
    /// Empty copies `refillHollow` couldn't refill, left until the server
    /// restarts so one failure doesn't repeat every sweep.
    private var unrefillable: Set<UUID> = []
    /// How far `refileMisfiled` has got through `browse_entries`, by id.
    private var redateCursor: UUID?
    /// Copies `refile` couldn't move to their new month, left where they are
    /// until the server restarts, as `unmovable` is.
    private var unrefileable: Set<UUID> = []
    /// People with nothing filed under another spelling of their name, so
    /// `rehome` asks once a start rather than every sweep.
    private var settledHomes: Set<UUID> = []
    /// Copies `rehome` couldn't move, left as `unmovable` is.
    private var unrehomeable: Set<UUID> = []
    /// Copies `removeStale` couldn't take away, logged once each. Unlike the
    /// sets above they're tried again every sweep: these are photos someone
    /// may no longer be entitled to.
    private var unremovable: Set<UUID> = []
    /// Home folders already logged as left alone.
    private var notedHomes: Set<String> = []
    /// Folders `keepHalves` couldn't make, logged once.
    private var unmakeable: Set<String> = []
    /// Which of the shared folders are albums, as last written down. Nil until
    /// it has been read.
    private var record: AlbumFolderRecord?

    init(app: Application, configuration: BrowseTree.Configuration) {
        self.app = app
        self.configuration = configuration
        self.route = CloneRoute.fromEnvironment(
            blobRoot: app.blobStore.root.path, homesRoot: configuration.homesRoot
        )
    }

    func start() {
        guard configuration.enabled, task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sweep()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private struct Row: Decodable {
        let id: UUID
        let sha256: String
        let blobExt: String
        let filename: String?
        let capturedAt: Date?
        let spaceID: UUID
        let spaceKind: String
    }

    private struct RecipientRow: Decodable {
        let userID: UUID
        let dsmUsername: String?
        let dsmUID: Int?
    }

    /// Brings the tree back in line with the database.
    ///
    /// Deliberately a reconciler rather than a queue of things to do. A shared
    /// photograph belongs in one folder per member, and that set changes when
    /// people join and leave a space — so "what should exist" is a question
    /// with a current answer, and the only safe way to keep N trees correct is
    /// to ask it rather than to remember every event that ever changed it.
    ///
    /// It matters most in the direction nobody watches. A missed *addition* is
    /// a photograph somebody cannot see in File Station, which they will
    /// mention. A missed *removal* is a photograph somebody can still see after
    /// leaving the space, which nobody will mention at all. Recomputing catches
    /// both; an event queue only ever catches the first.
    ///
    /// Neither half throws: each logs its own failures and leaves what it
    /// couldn't do for the next sweep.
    ///
    /// Copies nobody should have anymore go before anything is moved or made.
    /// An album shared again after being shared with nobody is a new one with
    /// the old one's name, and its folder has to be clear of the old copies or
    /// every photo would land beside its twin under a second name.
    private func sweep() async {
        let sql = app.sql
        let homes = await adoptRealHomes(on: sql)
        keepHalves(in: homes)
        let linking = await linkingWorks()
        if linking { await rehome(homes, on: sql) }
        await removeStale(on: sql)
        let shared = await sharedFolders(on: sql)
        await relocatePersonal(on: sql)
        if let shared { await relocateRenamed(shared, on: sql) }
        await refileMisfiled(on: sql)
        if linking {
            await refillHollow(on: sql)
            if let shared { await placeMissing(shared, on: sql) }
        }
    }

    /// Makes Personal and Shared in everyone's `Photos`, so both are there
    /// from the first sweep after somebody signs in rather than from their
    /// first photo, and come back if they're deleted.
    ///
    /// Only in a home that's already on disk and certainly theirs. One the
    /// tree made up itself would be the wrong place (`HomeFolder`).
    private func keepHalves(in homes: [Home]) {
        let manager = FileManager.default
        for home in homes {
            for half in BrowseTree.halves {
                let path = "\(configuration.homesRoot)/\(home.name)/Photos/\(half)"
                guard !manager.fileExists(atPath: path) else { continue }
                do {
                    try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
                    app.logger.info("browse tree: made \(path)")
                } catch {
                    if unmakeable.insert(path).inserted {
                        app.logger.warning("browse tree: could not make \(path): \(error)")
                    }
                }
            }
        }
    }

    /// Every shared folder as it should be now, with the albums among them
    /// written down for a rebuild before a photo goes into one. Nil when that
    /// can't be worked out, and then nothing is filed until it can.
    private func sharedFolders(on sql: any SQLDatabase) async -> SharedFolders? {
        let root = app.blobStore.root
        do {
            let known: AlbumFolderRecord
            if let record {
                known = record
            } else {
                do {
                    known = try AlbumFolderRecord.read(from: root)
                } catch {
                    // Written over by the next one: it only settles which of
                    // two albums keeps a name, and names folders still here.
                    app.logger.warning("browse tree: could not read which folders are albums: \(error)")
                    known = AlbumFolderRecord()
                }
            }
            let shared = try await SharedFolders.current(record: known, on: sql)
            let next = known.updated(for: shared, homesRoot: configuration.homesRoot)
            if next != known { try next.write(to: root) }
            record = next
            return shared
        } catch {
            app.logger.error("browse tree shared folders failed: \(String(reflecting: error))")
            return nil
        }
    }

    /// Proves one File Station copy can be made before trying hundreds.
    ///
    /// A small file in the blob store is linked into the homes root the way a
    /// photo would be, then both are removed. Until that works, nothing is
    /// placed or refilled, and one line in the log says why, instead of a
    /// failure per photo every sweep. It's checked each sweep until it works,
    /// then trusted, because what decides it (the mounts and the route) only
    /// changes with a restart. Relocation and withdrawal carry on regardless:
    /// a rename needs no clone, and removing a copy someone is no longer
    /// entitled to can't wait.
    private func linkingWorks() async -> Bool {
        if canLink == true { return true }

        let manager = FileManager.default
        let probe = app.blobStore.root
            .appendingPathComponent(".link-check-\(UUID().uuidString)").path
        let target = "\(configuration.homesRoot)/.framestation-link-check-\(UUID().uuidString)"
        defer {
            try? manager.removeItem(atPath: probe)
            try? manager.removeItem(atPath: target)
        }
        var works = false
        if manager.createFile(atPath: probe, contents: Data("FrameStation link check\n".utf8)) {
            works = (try? await BrowseTree.link(
                from: probe, to: target, route: route, logger: app.logger
            )) != nil
        }

        if works {
            app.logger.notice(canLink == false
                ? "browse tree: File Station copies can be made again"
                : "browse tree: File Station copies can be made here")
        } else if canLink != false {
            app.logger.error("""
                browse tree: can't clone or hardlink from the blob store into \
                \(configuration.homesRoot), so File Station copies are paused rather \
                than made as full copies. On a Synology, compose mounts the volume once \
                and sets FRAMESTATION_CLONE_BLOB_ROOT and FRAMESTATION_CLONE_HOMES_ROOT; \
                see DEPLOY.md.
                """)
        }
        canLink = works
        return works
    }

    /// Re-makes File Station copies that are empty files.
    ///
    /// Every copy on the NAS was one until clones went through a single mount
    /// (see `BrowseTree.link`). This walks every entry, 500 a sweep and then
    /// round again, and clones the photo over any empty file standing in for
    /// one that isn't. It keeps the same path and the same row. A copy
    /// somebody deleted stays deleted, and one with content is never touched.
    private func refillHollow(on sql: any SQLDatabase) async {
        struct Row: Decodable {
            let id: UUID
            let path: String
            let sha256: String
            let blobExt: String
            let dsmUID: Int?
        }
        do {
            let rows = try await sql.raw("""
                SELECT be.id, be.path, a.sha256, a.blob_ext AS "blobExt",
                       u.dsm_uid AS "dsmUID"
                FROM browse_entries be
                JOIN space_assets sa ON sa.id = be.space_asset_id
                JOIN assets a ON a.id = sa.asset_id
                JOIN users u ON u.id = be.user_id
                WHERE be.id > \(bind: refillCursor ?? Self.beforeEveryID)
                  AND sa.deleted_at IS NULL
                ORDER BY be.id
                LIMIT 500
                """).all(decoding: Row.self)
            refillCursor = rows.count < 500 ? nil : rows.last?.id

            var refilled = 0
            for row in rows where !unrefillable.contains(row.id) {
                let source = app.blobStore.blobPath(
                    sha256: row.sha256, fileExtension: row.blobExt
                ).path
                guard BrowseTree.isHollow(row.path, source: source) else { continue }
                do {
                    let kind = try await BrowseTree.link(
                        from: source, to: row.path, route: route, logger: app.logger
                    )
                    if let uid = row.dsmUID {
                        await BrowseTree.chown(row.path, uid: uid, logger: app.logger)
                    }
                    try await sql.raw("""
                        UPDATE browse_entries SET link_kind = \(bind: kind.rawValue)
                        WHERE id = \(bind: row.id)
                        """).run()
                    refilled += 1
                } catch {
                    unrefillable.insert(row.id)
                    app.logger.warning("browse tree: could not refill \(row.path): \(error)")
                }
            }
            if refilled > 0 {
                app.logger.info("browse tree: refilled \(refilled) empty File Station copies")
            }
        } catch {
            app.logger.error("browse tree refill failed: \(String(reflecting: error))")
        }
    }

    /// Sorts before every real id, to start a walk of `browse_entries`.
    private static let beforeEveryID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    // MARK: - Homes filed under another spelling

    /// Somebody whose saved name is certainly their home folder's.
    private struct Home {
        let userID: UUID
        let name: String
        let uid: Int?
        /// Other folders with the same name in another capitalization.
        let others: [String]
    }

    /// Saves each person's name as their home folder spells it.
    ///
    /// Signing in does this now, but an account made before it kept whatever
    /// was typed (`HomeFolder`). Where two folders could be theirs and neither
    /// is clearly DSM's, nothing changes, and it's logged once. The name shown
    /// in the app follows only while it is still the one that was typed.
    private func adoptRealHomes(on sql: any SQLDatabase) async -> [Home] {
        struct Row: Decodable {
            let id: UUID
            let dsmUsername: String
            let dsmUID: Int?
        }
        let root = configuration.homesRoot
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { return [] }
        var homes: [Home] = []
        do {
            let users = try await sql.raw("""
                SELECT id, dsm_username AS "dsmUsername", dsm_uid AS "dsmUID" FROM users
                WHERE dsm_username IS NOT NULL AND deleted_at IS NULL
                """).all(decoding: Row.self)
            for user in users {
                switch HomeFolder.find(user.dsmUsername, among: names, in: root) {
                case .none:
                    continue
                case .unclear(let folders):
                    if notedHomes.insert(user.dsmUsername).inserted {
                        app.logger.warning("""
                            browse tree: \(folders.joined(separator: ", ")) are all homes for \
                            \(user.dsmUsername), and which is theirs isn't clear. Nothing was moved.
                            """)
                    }
                case .one(let name):
                    if name != user.dsmUsername {
                        try await sql.raw("""
                            UPDATE users
                            SET dsm_username = \(bind: name), dsm_home = \(bind: "\(root)/\(name)"),
                                display_name = CASE WHEN display_name = dsm_username
                                                    THEN \(bind: name) ELSE display_name END
                            WHERE id = \(bind: user.id) AND dsm_username = \(bind: user.dsmUsername)
                            """).run()
                        settledHomes.remove(user.id)
                        app.logger.notice("browse tree: \(user.dsmUsername) is \(name) on this NAS")
                    }
                    let others = HomeFolder.spellings(of: name, among: names, in: root).filter { $0 != name }
                    homes.append(Home(userID: user.id, name: name, uid: user.dsmUID, others: others))
                }
            }
        } catch {
            app.logger.error("browse tree home check failed: \(String(reflecting: error))")
        }
        return homes
    }

    /// Moves copies filed in a home the tree made under another spelling of
    /// its person's name into their real one.
    ///
    /// Each is cloned across rather than renamed, because a file keeps the
    /// permissions of the folder it was made in, and the wrong home had only
    /// the homes root's, with none of its person's own. The clone is of the
    /// copy, not the original, so an edit comes along.
    ///
    /// The new copy is in place before the old one goes, and the row is
    /// written last. Stopped between any two of those, the next sweep finds
    /// the new copy by its bytes and carries on. 100 a sweep, as for new ones.
    private func rehome(_ homes: [Home], on sql: any SQLDatabase) async {
        struct Row: Decodable {
            let id: UUID
            let path: String
            let sha256: String
            let blobExt: String
        }
        let root = configuration.homesRoot
        var moved = 0
        for home in homes where !settledHomes.contains(home.userID) {
            let folder = "\(root)/\(home.name)"
            do {
                // Not a photo's only file, which after a rebuild can be a copy
                // in somebody's home (`RebuildCommand`): that's where its row
                // says it is, so it stays.
                let rows = try await sql.raw("""
                    SELECT be.id, be.path, a.sha256, a.blob_ext AS "blobExt"
                    FROM browse_entries be
                    JOIN space_assets sa ON sa.id = be.space_asset_id
                    JOIN assets a ON a.id = sa.asset_id
                    WHERE be.user_id = \(bind: home.userID) AND sa.deleted_at IS NULL
                      AND starts_with(lower(be.path), lower(\(bind: folder + "/")))
                      AND NOT starts_with(be.path, \(bind: folder + "/"))
                      AND NOT (be.id = ANY(\(bind: Array(unrehomeable))::uuid[]))
                      AND NOT EXISTS (SELECT 1 FROM assets c WHERE c.storage_path = be.path)
                    ORDER BY be.id
                    LIMIT 100
                    """).all(decoding: Row.self)
                guard !rows.isEmpty else {
                    tidyHomes(home)
                    settledHomes.insert(home.userID)
                    continue
                }

                // Each folder a copy left, with the `Photos` folder it is under.
                var emptied: [String: String] = [:]
                for row in rows {
                    let rest = row.path.dropFirst(root.count + 1).drop { $0 != "/" }
                    let old = String(row.path.dropLast(rest.count))
                    let target = folder + rest
                    do {
                        let landed: String
                        if HomeFolder.isSameFolder(old, folder) {
                            landed = target
                        } else {
                            guard let made = try await remake(
                                row.path, at: target, id: row.id, sha256: row.sha256,
                                blob: app.blobStore.blobPath(
                                    sha256: row.sha256, fileExtension: row.blobExt
                                ).path,
                                uid: home.uid, on: sql
                            ) else { continue }
                            landed = made
                            emptied[(row.path as NSString).deletingLastPathComponent] = "\(old)/Photos"
                        }
                        try await sql.raw("""
                            UPDATE browse_entries SET path = \(bind: landed) WHERE id = \(bind: row.id)
                            """).run()
                        // `relocateRenamed` sets aside what isn't in the home
                        // it expects. It is now.
                        unmovable.remove(row.id)
                        moved += 1
                    } catch {
                        unrehomeable.insert(row.id)
                        app.logger.warning("browse tree: could not move \(row.path) to \(home.name)'s home: \(error)")
                    }
                }
                // Deepest first, so a month goes before its year.
                for (left, photos) in emptied.sorted(by: { $0.key.count > $1.key.count }) {
                    Self.removeEmptied(left, under: photos)
                }
            } catch {
                app.logger.error("browse tree rehome failed: \(String(reflecting: error))")
            }
        }
        if moved > 0 {
            app.logger.info("browse tree: moved \(moved) copies to their person's own home folder")
        }
    }

    private enum RehomeError: Error, CustomStringConvertible {
        case missing(String)
        case taken(String)
        case short(String)

        var description: String {
            switch self {
            case .missing(let path): return "there is nothing to copy at \(path)"
            case .taken(let path): return "other files already have its name at \(path)"
            case .short(let path): return "the copy at \(path) came out the wrong size"
            }
        }
    }

    /// Puts one copy at `target`, or beside whatever has that name, and takes
    /// the old one away. Returns where it is now, or nil if an edit moved the
    /// old one in the meantime, for the next sweep to look at again.
    private func remake(
        _ old: String, at target: String, id: UUID, sha256: String, blob: String,
        uid: Int?, on sql: any SQLDatabase
    ) async throws -> String? {
        struct Taken: Decodable { let taken: Bool }
        let manager = FileManager.default
        func size(_ path: String) -> Int64? {
            ((try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value
        }

        let before = try? manager.attributesOfItem(atPath: old)
        // The original, where the copy is gone or was only ever an empty file.
        let source = before == nil || BrowseTree.isHollow(old, source: blob) ? blob : old
        guard let wanted = size(source) else { throw RehomeError.missing(source) }

        // The first name that's free, or that an earlier sweep already gave
        // this very photo before it was stopped.
        var landed: String?
        var there = false
        for candidate in [target, Self.suffixed(target, sha256: sha256)] {
            if !manager.fileExists(atPath: candidate) {
                landed = candidate
                break
            }
            guard size(candidate) == wanted,
                  manager.contentsEqual(atPath: source, andPath: candidate) else { continue }
            let other = try await sql.raw("""
                SELECT EXISTS (SELECT 1 FROM browse_entries
                               WHERE path = \(bind: candidate) AND id <> \(bind: id)) AS taken
                """).first(decoding: Taken.self)
            if other?.taken == false {
                landed = candidate
                there = true
                break
            }
        }
        guard let landed else { throw RehomeError.taken(target) }

        // Deleted by its person. The row follows, and it stays deleted, as
        // `refillHollow` leaves it.
        guard let before else { return landed }

        if !there {
            try await BrowseTree.link(from: source, to: landed, route: route, logger: app.logger)
            if let uid { await BrowseTree.chown(landed, uid: uid, logger: app.logger) }
            // The date File Station shows for it.
            if let changed = before[.modificationDate] {
                try? manager.setAttributes([.modificationDate: changed], ofItemAtPath: landed)
            }
        }
        // Nothing waits between these, so an edit's `refile` can't slip in.
        guard size(landed) == wanted else { throw RehomeError.short(landed) }
        guard manager.fileExists(atPath: old) else {
            if !there { try? manager.removeItem(atPath: landed) }
            return nil
        }
        try manager.removeItem(atPath: old)
        return landed
    }

    /// Takes away the homes the tree made under another spelling, once they
    /// hold nothing. One that still holds anything stays, and is logged once.
    private func tidyHomes(_ home: Home) {
        for name in home.others {
            let path = "\(configuration.homesRoot)/\(name)"
            if HomeFolder.madeHere(path) {
                for half in BrowseTree.halves {
                    Self.removeEmptied("\(path)/Photos/\(half)", under: configuration.homesRoot)
                }
                Self.removeEmptied("\(path)/Photos", under: configuration.homesRoot)
            }
            guard FileManager.default.fileExists(atPath: path) else {
                app.logger.notice("browse tree: removed the empty home folder \(name)")
                continue
            }
            if notedHomes.insert(name).inserted {
                app.logger.warning("""
                    browse tree: \(name) is another folder for \(home.name), and it still holds \
                    something, so it was left.
                    """)
            }
        }
    }

    /// Moves personal copies placed loose in `Photos/YYYY/MM` into
    /// `Photos/Personal/YYYY/MM`, where `destinations` now puts them.
    ///
    /// A rename, not a delete and re-link. It's instant on the same volume,
    /// keeps anything somebody edited in File Station (a reflink they wrote to
    /// is their own copy now), and there is never a moment when the photo
    /// isn't in the person's home. The canonical file in the blob store isn't
    /// touched.
    ///
    /// Safe to stop at any point. Each move is one rename and then one row,
    /// and a move whose row didn't get written is finished next sweep: the
    /// file is already at its new path, so only the row changes. A copy the
    /// person deleted themselves just has its row pointed at the new path,
    /// exactly as before, rather than being put back.
    ///
    /// Once a month's folder is empty it goes, then its year's, so `Photos`
    /// ends up holding Personal and Shared and nothing loose. See
    /// `removeEmptied`: a person's own files are never at risk. Nothing to do
    /// costs one indexed query a sweep.
    private func relocatePersonal(on sql: any SQLDatabase) async {
        struct Row: Decodable {
            let id: UUID
            let path: String
            let sha256: String
            let dsmUsername: String?
        }
        do {
            let rows = try await sql.raw("""
                SELECT be.id, be.path, a.sha256, u.dsm_username AS "dsmUsername"
                FROM browse_entries be
                JOIN space_assets sa ON sa.id = be.space_asset_id
                JOIN spaces s ON s.id = sa.space_id
                JOIN assets a ON a.id = sa.asset_id
                JOIN users u ON u.id = be.user_id
                WHERE s.kind = 'personal'
                  AND be.path NOT LIKE '%/Photos/Personal/%'
                  AND NOT (be.id = ANY(\(bind: Array(unmovable))::uuid[]))
                LIMIT 500
                """).all(decoding: Row.self)
            guard !rows.isEmpty else { return }

            let manager = FileManager.default
            var moved = 0
            // Each folder a copy left, with the `Photos` folder it is under.
            var emptied: [String: String] = [:]
            for row in rows {
                guard let user = row.dsmUsername, !user.isEmpty else {
                    unmovable.insert(row.id)
                    continue
                }
                let photos = "\(configuration.homesRoot)/\(BrowseTree.sanitise(user))/Photos"
                // Only a copy this layout put there: loose under the person's
                // own `Photos`. Anything else is left exactly where it is.
                guard row.path.hasPrefix(photos + "/") else {
                    unmovable.insert(row.id)
                    continue
                }
                let rest = String(row.path.dropFirst(photos.count + 1))
                guard !rest.hasPrefix("Shared/"), !rest.hasPrefix("Personal/") else {
                    unmovable.insert(row.id)
                    continue
                }
                var target = "\(photos)/Personal/\(rest)"

                if manager.fileExists(atPath: row.path) {
                    if manager.fileExists(atPath: target) {
                        target = Self.deduplicated(target, sha256: row.sha256)
                    }
                    try manager.createDirectory(
                        atPath: (target as NSString).deletingLastPathComponent,
                        withIntermediateDirectories: true
                    )
                    try manager.moveItem(atPath: row.path, toPath: target)
                    moved += 1
                    emptied[(row.path as NSString).deletingLastPathComponent] = photos
                }
                try await sql.raw("""
                    UPDATE browse_entries SET path = \(bind: target) WHERE id = \(bind: row.id)
                    """).run()
            }

            // Deepest first, so a month goes before its year.
            for (folder, photos) in emptied.sorted(by: { $0.key.count > $1.key.count }) {
                Self.removeEmptied(folder, under: photos)
            }
            if moved > 0 {
                app.logger.info("browse tree: moved \(moved) personal photos into Photos/Personal")
            }
        } catch {
            app.logger.error("browse tree relocation failed: \(String(reflecting: error))")
        }
    }

    /// Copies filed under a name their shared library or album no longer has.
    ///
    /// Its folder is named for it, in every member's home, and renaming a
    /// library used to change only the database: the old folder stayed, and
    /// every photo added afterward went into a second one under the new name.
    /// So each sweep moves what's filed under an old name. The whole folder in
    /// one rename where it holds nothing of any other's, which is instant
    /// however many photos it holds and keeps anything a member added or
    /// edited in it; photo by photo where the new name is already a folder.
    /// A sweep, like everything here, so a rename the NAS restarted in the
    /// middle of is finished by the next one.
    ///
    /// One person's home at a time, so trouble in one of them doesn't stop
    /// everyone else's, and a photo that won't move is left where it is
    /// rather than stopping the rest of its folder.
    private func relocateRenamed(_ shared: SharedFolders, on sql: any SQLDatabase) async {
        struct Misfiled: Decodable, Hashable {
            let spaceID: UUID
            let userID: UUID
        }
        // Asked once for everyone, as nearly every sweep finds nothing to do.
        let misfiled: Set<Misfiled>
        do {
            let members = shared.members
            misfiled = Set(try await sql.raw("""
                SELECT DISTINCT sa.space_id AS "spaceID", be.user_id AS "userID"
                FROM unnest(\(bind: members.map(\.spaceID))::uuid[], \(bind: members.map(\.userID))::uuid[],
                            \(bind: members.map { "\(configuration.homesRoot)/\($0.path)/" })::text[])
                     AS f(space_id, user_id, folder)
                JOIN space_assets sa ON sa.space_id = f.space_id
                JOIN browse_entries be ON be.space_asset_id = sa.id AND be.user_id = f.user_id
                WHERE NOT starts_with(be.path, f.folder)
                  AND NOT (be.id = ANY(\(bind: Array(unmovable))::uuid[]))
                """).all(decoding: Misfiled.self))
        } catch {
            app.logger.error("browse tree rename check failed: \(String(reflecting: error))")
            return
        }

        var moved = 0
        for member in shared.members
        where misfiled.contains(Misfiled(spaceID: member.spaceID, userID: member.userID)) {
            do {
                moved += try await relocateRenamed(member, on: sql)
            } catch {
                app.logger.error("browse tree rename failed: \(String(reflecting: error))")
            }
        }
        if moved > 0 {
            app.logger.info("browse tree: moved \(moved) photos to their library's or album's new name")
        }
    }

    /// The same for one person's folder. Returns how many photos moved.
    private func relocateRenamed(
        _ member: SharedFolders.Member, on sql: any SQLDatabase
    ) async throws -> Int {
        struct Entry: Decodable {
            let id: UUID
            let path: String
            let sha256: String
        }
        struct CountRow: Decodable { let count: Int }
        let shared = "\(configuration.homesRoot)/\(member.home)/Photos/Shared"
        let folder = "\(shared)/\(member.folder)"
        let misfiled = try await sql.raw("""
            SELECT be.id, be.path, a.sha256
            FROM browse_entries be
            JOIN space_assets sa ON sa.id = be.space_asset_id
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: member.spaceID) AND be.user_id = \(bind: member.userID)
              AND NOT starts_with(be.path, \(bind: folder + "/"))
              AND NOT (be.id = ANY(\(bind: Array(unmovable))::uuid[]))
            LIMIT 500
            """).all(decoding: Entry.self)
        guard !misfiled.isEmpty else { return 0 }

        // By the folder each is in now: the old name, normally just one.
        var byFolder: [String: [Entry]] = [:]
        for entry in misfiled {
            guard entry.path.hasPrefix(shared + "/") else {
                // Not this layout's, such as one under the old shared
                // root. Left exactly where it is.
                unmovable.insert(entry.id)
                continue
            }
            let name = entry.path.dropFirst(shared.count + 1).prefix { $0 != "/" }
            byFolder["\(shared)/\(name)", default: []].append(entry)
        }

        let manager = FileManager.default
        var moved = 0
        for (old, entries) in byFolder {
            let others = try await sql.raw("""
                SELECT count(*)::int AS count FROM browse_entries be
                JOIN space_assets sa ON sa.id = be.space_asset_id
                WHERE be.user_id = \(bind: member.userID) AND sa.space_id <> \(bind: member.spaceID)
                  AND starts_with(be.path, \(bind: old + "/"))
                """).first(decoding: CountRow.self)?.count ?? 0
            // A rebuilt library's photo can be the file itself, in a
            // member's home (`RebuildCommand`), and if it moved with the
            // folder its row would point at nothing. A folder holding
            // one moves photo by photo: the copies go, and it stays
            // where its row says.
            let canonical = try await sql.raw("""
                SELECT count(*)::int AS count FROM assets
                WHERE starts_with(storage_path, \(bind: old + "/"))
                """).first(decoding: CountRow.self)?.count ?? 1

            if others == 0, canonical == 0,
               manager.fileExists(atPath: old), !manager.fileExists(atPath: folder),
               rename(old, folder) == 0 {
                try await sql.raw("""
                    UPDATE browse_entries be
                    SET path = \(bind: folder) || substr(be.path, length(\(bind: old)) + 1)
                    FROM space_assets sa
                    WHERE sa.id = be.space_asset_id AND sa.space_id = \(bind: member.spaceID)
                      AND be.user_id = \(bind: member.userID)
                      AND starts_with(be.path, \(bind: old + "/"))
                    """).run()
                moved += entries.count
                continue
            }

            var emptied: [String: String] = [:]
            for entry in entries {
                var target = folder + entry.path.dropFirst(old.count)
                if manager.fileExists(atPath: entry.path) {
                    if manager.fileExists(atPath: target) {
                        target = Self.deduplicated(target, sha256: entry.sha256)
                    }
                    do {
                        try manager.createDirectory(
                            atPath: (target as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true
                        )
                        try manager.moveItem(atPath: entry.path, toPath: target)
                    } catch {
                        unmovable.insert(entry.id)
                        app.logger.warning("browse tree: could not move \(entry.path) to its library's new name: \(error)")
                        continue
                    }
                    moved += 1
                    let photos = (shared as NSString).deletingLastPathComponent
                    emptied[(entry.path as NSString).deletingLastPathComponent] = photos
                }
                try await sql.raw("""
                    UPDATE browse_entries SET path = \(bind: target) WHERE id = \(bind: entry.id)
                    """).run()
            }
            for (emptiedFolder, photos) in emptied.sorted(by: { $0.key.count > $1.key.count }) {
                Self.removeEmptied(emptiedFolder, under: photos)
            }
        }
        return moved
    }

    // MARK: - Re-dated and re-named photos

    /// A File Station copy, and the date and name its photo has now: the
    /// `capturedAt` and `filename` that `placeMissing` files by.
    struct FiledCopy: Decodable, Sendable {
        let id: UUID
        let path: String
        let sha256: String
        let byteSize: Int64
        let capturedAt: Date?
        let filename: String?
        /// False for a removed photo's copy, which `removeStale` takes away,
        /// and for a photo's only file: after a rebuild that can be a
        /// member's copy (`RebuildCommand`), and it moves with `storage_path`
        /// (`MediaEditController.relocationTarget`), not here.
        let movable: Bool
    }

    /// Selects `FiledCopy` from `browse_entries be` joined to `space_assets sa`
    /// and `assets a`. What can't move is marked rather than left out, so a
    /// sweep of the walk reads 500 rows however many it has to step over.
    private static let filedCopies = """
        SELECT be.id, be.path, a.sha256, a.byte_size AS "byteSize",
               (a.captured_at
                  + COALESCE(a.captured_tz_off, a.tz_off_fallback, 0) * interval '1 second')
                  AT TIME ZONE 'UTC' AS "capturedAt",
               sa.filename,
               (sa.deleted_at IS NULL AND be.path IS DISTINCT FROM a.storage_path) AS "movable"
        FROM browse_entries be
        JOIN space_assets sa ON sa.id = be.space_asset_id
        JOIN assets a ON a.id = sa.asset_id
        """

    /// The File Station copies of these photos, in every library and home.
    static func copies(ofAssets assetIDs: [UUID], on sql: any SQLDatabase) async throws -> [FiledCopy] {
        guard !assetIDs.isEmpty else { return [] }
        return try await sql.raw("""
            \(unsafeRaw: filedCopies) WHERE sa.asset_id = ANY(\(bind: assetIDs)::uuid[])
            """).all(decoding: FiledCopy.self)
    }

    /// Walks every File Station copy, 500 a sweep and then round again, and
    /// moves any whose photo's date now says another month, or renames one
    /// still called by its hash once its photo has a name.
    ///
    /// A date edited in the app is refiled straight away (`refile(assets:)`);
    /// this catches every other way a date changes, such as a backfill, the
    /// `redate` command, or a fix run by hand, an edit whose refile the
    /// server restarted in the middle of, and the names migration 0043 gave
    /// photos shared without one. It reads 500 rows by id, so it costs the
    /// same each sweep however big the library is.
    private func refileMisfiled(on sql: any SQLDatabase) async {
        do {
            let rows = try await sql.raw("""
                \(unsafeRaw: Self.filedCopies) WHERE be.id > \(bind: redateCursor ?? Self.beforeEveryID)
                ORDER BY be.id
                LIMIT 500
                """).all(decoding: FiledCopy.self)
            redateCursor = rows.count < 500 ? nil : rows.last?.id
            await refile(rows.filter { !unrefileable.contains($0.id) }, on: sql)
        } catch {
            app.logger.error("browse tree refile walk failed: \(String(reflecting: error))")
        }
    }

    /// Refiles these photos' copies now, rather than when the walk next gets
    /// to them: called once a date edited in the app is committed.
    func refile(assets assetIDs: [UUID]) async {
        guard configuration.enabled, !assetIDs.isEmpty else { return }
        do {
            let rows = try await Self.copies(ofAssets: assetIDs, on: app.sql)
            await refile(rows.filter { !unrefileable.contains($0.id) }, on: app.sql)
        } catch {
            app.logger.error("browse tree refile failed: \(String(reflecting: error))")
        }
    }

    private func refile(_ copies: [FiledCopy], on sql: any SQLDatabase) async {
        let (moved, failed) = await Self.refile(
            copies, configuration: configuration, on: sql, logger: app.logger
        )
        unrefileable.formUnion(failed)
        if moved > 0 {
            app.logger.info("browse tree: moved \(moved) copies to their photo's month and name")
        }
    }

    /// Moves each copy whose photo's date now belongs to another month into
    /// that month's folder, or whose hash name now has a real one to take
    /// (`BrowseTree.refiledPath`), then its row: the order `relocatePersonal`
    /// uses, so a move whose row didn't get written is finished next time. A
    /// name already taken there by a different photo gets the hash suffix, as
    /// a new copy would. Folders a move empties go, as when a library is
    /// renamed. Returns how many files moved and the copies it couldn't move.
    ///
    /// Static so the `redate` command, which runs without the worker, files
    /// its photos the same way.
    static func refile(
        _ copies: [FiledCopy], configuration: BrowseTree.Configuration,
        on sql: any SQLDatabase, logger: Logger
    ) async -> (moved: Int, failed: [UUID]) {
        guard configuration.enabled else { return (0, []) }
        let manager = FileManager.default
        var moved = 0
        var failed: [UUID] = []
        // Each folder a copy left, with the `Photos` folder it is under.
        var emptied: [String: String] = [:]
        for copy in copies {
            guard copy.movable,
                  let refiled = BrowseTree.refiledPath(
                      for: copy.path, capturedAt: copy.capturedAt, filename: copy.filename,
                      sha256: copy.sha256, homesRoot: configuration.homesRoot
                  )
            else { continue }
            do {
                var landed: String
                if manager.fileExists(atPath: copy.path) {
                    landed = deduplicated(refiled.path, sha256: copy.sha256)
                    do {
                        try manager.createDirectory(
                            atPath: (landed as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true
                        )
                        try manager.moveItem(atPath: copy.path, toPath: landed)
                        moved += 1
                        emptied[(copy.path as NSString).deletingLastPathComponent] = refiled.photos
                    } catch where !manager.fileExists(atPath: copy.path) {
                        // Moved in the meantime: an edit's refile and the walk
                        // can reach the same copy at once. Not a failure, so
                        // it isn't set aside; its row goes where the move put it.
                        guard let found = movedEarlier(copy, to: refiled.path) else { continue }
                        landed = found
                    }
                } else if let found = movedEarlier(copy, to: refiled.path) {
                    landed = found
                } else if !manager.fileExists(atPath: refiled.path) {
                    // Deleted by its person. The row follows the month, and
                    // the copy stays deleted, as `refillHollow` leaves it.
                    landed = refiled.path
                } else {
                    // A different photo has the name there, and this one's
                    // copy is nowhere to be found: nothing to point the row at.
                    continue
                }
                try await sql.raw("""
                    UPDATE browse_entries SET path = \(bind: landed)
                    WHERE id = \(bind: copy.id) AND path = \(bind: copy.path)
                    """).run()
            } catch {
                failed.append(copy.id)
                logger.warning("browse tree: could not move \(copy.path) to its new month: \(error)")
            }
        }
        // Deepest first, so a month goes before its year.
        for (folder, photos) in emptied.sorted(by: { $0.key.count > $1.key.count }) {
            removeEmptied(folder, under: photos)
        }
        return (moved, failed)
    }

    /// Where an earlier move put this copy, if its row never heard: at the
    /// new path, or at the hash-suffixed one when the name was taken. Only a
    /// file of the photo's size counts, so a different photo with the same
    /// name is never taken for this one.
    private static func movedEarlier(_ copy: FiledCopy, to path: String) -> String? {
        [path, suffixed(path, sha256: copy.sha256)].first { candidate in
            let size = (try? FileManager.default.attributesOfItem(atPath: candidate))?[.size] as? NSNumber
            return size?.int64Value == copy.byteSize
        }
    }

    /// The `Photos` folder a copy is under, in its person's home.
    private func photosFolder(of path: String) -> String? {
        let homes = configuration.homesRoot + "/"
        guard path.hasPrefix(homes) else { return nil }
        let user = path.dropFirst(homes.count).prefix { $0 != "/" }
        guard !user.isEmpty else { return nil }
        return "\(homes)\(user)/Photos"
    }

    /// Removes a folder the move left empty, then its parent, and so on up
    /// to, but never including, the person's `Photos` folder and the Personal
    /// and Shared in it, which are there whether or not they hold anything
    /// (`keepHalves`).
    ///
    /// "Empty" allows for what Synology leaves behind: its indexing writes an
    /// `@eaDir` thumbnail cache into every folder it has seen, describing
    /// files that are no longer there once they've moved. Anything else in a
    /// folder (a person's own file, a folder of their own) means it stays,
    /// and `rmdir` refuses a folder that still holds anything.
    static func removeEmptied(_ folder: String, under photos: String) {
        let manager = FileManager.default
        let kept = photos.hasSuffix("/Photos") ? BrowseTree.halves.map { "\(photos)/\($0)" } : []
        var current = folder
        while current.hasPrefix(photos + "/"), !kept.contains(current) {
            guard let contents = try? manager.contentsOfDirectory(atPath: current),
                  contents.allSatisfy(HomeFolder.leftovers.contains)
            else { return }
            for item in contents {
                try? manager.removeItem(atPath: "\(current)/\(item)")
            }
            guard rmdir(current) == 0 else { return }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    /// Placements that somebody entitled to see them has no copy of.
    ///
    /// Somebody with a DSM account, that is. An account made with an invite
    /// has no home on the NAS to put one in. Such a photo used to be marked as
    /// done with, for good, so anyone who joined its library afterward got no
    /// copy of it, nor did the same person once they had a DSM account. Those
    /// marks no longer count.
    private func placeMissing(_ shared: SharedFolders, on sql: any SQLDatabase) async {
        do {
            let rows = try await sql.raw("""
                SELECT sa.id, a.sha256, a.blob_ext AS "blobExt", sa.filename,
                       -- On the clock where it was taken, as a UTC date: see
                       -- `Placement.capturedAt`. The file's own offset if the
                       -- metadata job has read it, else the one the phone sent
                       -- for that date. `local_captured_at` isn't used because
                       -- an upload stores it as UTC until that job runs, and in
                       -- a busy queue this sweep gets there first.
                       (a.captured_at
                          + COALESCE(a.captured_tz_off, a.tz_off_fallback, 0) * interval '1 second')
                          AT TIME ZONE 'UTC' AS "capturedAt",
                       s.id AS "spaceID", s.kind AS "spaceKind"
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                JOIN spaces s ON s.id = sa.space_id
                WHERE (sa.browse_error IS NULL OR sa.browse_error LIKE 'no DSM account linked%')
                  AND sa.deleted_at IS NULL
                  AND a.derived_at IS NOT NULL
                  -- Never placed, so never waited on: left in, they'd come
                  -- back first on every pass.
                  AND (s.kind <> 'album' OR \(unsafeRaw: SharedFolders.hasPeople))
                  AND EXISTS (
                      -- Somebody who should have a copy and hasn't got one.
                      SELECT 1 FROM space_members m
                      JOIN users u ON u.id = m.user_id
                      WHERE m.space_id = sa.space_id AND u.dsm_username <> ''
                        AND NOT EXISTS (
                            SELECT 1 FROM browse_entries be
                            WHERE be.space_asset_id = sa.id AND be.user_id = m.user_id
                        )
                  )
                ORDER BY sa.uploaded_at
                LIMIT 100
                """).all(decoding: Row.self)

            for row in rows { await place(row, in: shared, on: sql) }
        } catch {
            app.logger.error("browse tree placement failed: \(String(reflecting: error))")
        }
    }

    /// Copies belonging to people who are no longer entitled to them.
    ///
    /// This is the half that makes the whole arrangement a permission boundary
    /// rather than a convenience. Removing somebody from a shared space has to
    /// take the photographs out of their home, or they keep reading a library
    /// they were removed from and the app's membership list becomes decorative.
    ///
    /// An album shared with nobody anymore goes from its owner's Shared folder
    /// too: it's theirs alone, and its photos are in the libraries they came
    /// from.
    ///
    /// 200 at a time until there are none, unless one can't be forgotten: then
    /// the rest wait for the next sweep, as asking again would only return it.
    ///
    /// A copy that won't go keeps its row and is stepped over until the next
    /// sweep. Its row used to go anyway, and then nothing knew the file was
    /// still in that person's home.
    private func removeStale(on sql: any SQLDatabase) async {
        var left: Set<UUID> = []
        while await removeSomeStale(leaving: &left, on: sql) {}
        unremovable.formIntersection(left)
    }

    /// Returns whether there may be more to remove now.
    private func removeSomeStale(leaving left: inout Set<UUID>, on sql: any SQLDatabase) async -> Bool {
        struct StaleRow: Decodable {
            let id: UUID
            let path: String
        }
        do {
            let rows = try await sql.raw("""
                SELECT be.id, be.path
                FROM browse_entries be
                JOIN space_assets sa ON sa.id = be.space_asset_id
                WHERE (sa.deleted_at IS NOT NULL
                   OR NOT EXISTS (
                       SELECT 1 FROM space_members m
                       WHERE m.space_id = sa.space_id AND m.user_id = be.user_id
                   )
                   OR sa.space_id IN (
                       SELECT s.id FROM spaces s
                       WHERE s.kind = 'album' AND NOT (\(unsafeRaw: SharedFolders.hasPeople))
                   ))
                  AND NOT (be.id = ANY(\(bind: Array(left))::uuid[]))
                LIMIT 200
                """).all(decoding: StaleRow.self)

            var forgotten = 0
            var kept = 0
            var emptied: [String: String] = [:]
            for row in rows {
                // Unlinked rather than recycled. It is one of several names for
                // the same extents — the blob store still holds the file, and
                // the person's own recycle bin is the wrong place for something
                // they were never entitled to keep.
                do {
                    try FileManager.default.removeItem(atPath: row.path)
                } catch where FileManager.default.fileExists(atPath: row.path) {
                    left.insert(row.id)
                    kept += 1
                    if unremovable.insert(row.id).inserted {
                        app.logger.warning("browse tree: could not remove \(row.path), will keep trying: \(error)")
                    }
                    continue
                } catch {
                    // Already gone, which is what was wanted.
                }
                do {
                    try await sql.raw("""
                        DELETE FROM browse_entries WHERE id = \(bind: row.id)
                        """).run()
                    forgotten += 1
                } catch {
                    app.logger.warning("browse tree: could not forget \(row.path): \(error)")
                }
                if let photos = photosFolder(of: row.path) {
                    emptied[(row.path as NSString).deletingLastPathComponent] = photos
                }
            }
            // And the folders that leaves empty: someone who left a shared
            // library shouldn't keep a skeleton of it, year by month.
            for (folder, photos) in emptied.sorted(by: { $0.key.count > $1.key.count }) {
                Self.removeEmptied(folder, under: photos)
            }
            if forgotten > 0 {
                app.logger.info("browse tree: withdrew \(forgotten) entries")
            }
            return rows.count == 200 && forgotten + kept == rows.count
        } catch {
            app.logger.error("browse tree withdrawal failed: \(String(reflecting: error))")
            return false
        }
    }

    private func place(_ row: Row, in shared: SharedFolders, on sql: any SQLDatabase) async {
        let recipients: [BrowseTree.Recipient]
        do {
            recipients = try await sql.raw("""
                SELECT m.user_id AS "userID",
                       u.dsm_username AS "dsmUsername", u.dsm_uid AS "dsmUID"
                FROM space_members m
                JOIN users u ON u.id = m.user_id
                JOIN space_assets sa ON sa.space_id = m.space_id
                WHERE sa.id = \(bind: row.id)
                  AND NOT EXISTS (
                      SELECT 1 FROM browse_entries be
                      WHERE be.space_asset_id = sa.id AND be.user_id = m.user_id
                  )
                """).all(decoding: RecipientRow.self).map {
                    BrowseTree.Recipient(
                        userID: $0.userID, dsmUsername: $0.dsmUsername, dsmUID: $0.dsmUID,
                        sharedFolder: shared.folder(for: row.spaceID, of: $0.userID)
                    )
                }
        } catch {
            try? await note(error: error.localizedDescription, for: row.id, on: sql)
            return
        }

        let placement = BrowseTree.Placement(
            id: row.id, sha256: row.sha256, blobExt: row.blobExt, filename: row.filename,
            capturedAt: row.capturedAt, spaceKind: row.spaceKind, recipients: recipients
        )
        let wanted = BrowseTree.destinations(for: placement, configuration: configuration)
        let source = app.blobStore.blobPath(sha256: row.sha256, fileExtension: row.blobExt)

        for (intended, recipient) in wanted {
            do {
                // Two different photos can share a filename — every phone starts
                // at IMG_0001. Suffix rather than overwrite.
                let destination = Self.deduplicated(intended, sha256: row.sha256)
                let kind = try await BrowseTree.link(
                    from: source.path, to: destination, route: route, logger: app.logger
                )
                if let uid = recipient.dsmUID {
                    await BrowseTree.chown(destination, uid: uid, logger: app.logger)
                }
                try await sql.raw("""
                    INSERT INTO browse_entries (space_asset_id, user_id, path, link_kind)
                    VALUES (\(bind: row.id), \(bind: recipient.userID),
                            \(bind: destination), \(bind: kind.rawValue))
                    ON CONFLICT (space_asset_id, user_id) DO NOTHING
                    """).run()
                app.logger.debug("browse tree: \(kind.rawValue) \(destination)")
            } catch {
                // One recipient failing must not cost the others theirs.
                app.logger.warning(
                    "browse tree: could not place for \(recipient.dsmUsername ?? "?"): \(error)"
                )
            }
        }
    }

    /// `IMG_0001.jpg` → `IMG_0001-3f2a1c.jpg` when the name is already taken by
    /// different bytes.
    static func deduplicated(_ path: String, sha256: String) -> String {
        FileManager.default.fileExists(atPath: path) ? suffixed(path, sha256: sha256) : path
    }

    private static func suffixed(_ path: String, sha256: String) -> String {
        let base = (path as NSString).deletingPathExtension
        let ext = (path as NSString).pathExtension
        let suffix = sha256.prefix(6)
        return ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
    }

    private func note(error: String, for id: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE space_assets SET browse_error = \(bind: error) WHERE id = \(bind: id)
            """).run()
    }
}

struct BrowseTreeWorkerKey: StorageKey {
    typealias Value = BrowseTreeWorker
}
