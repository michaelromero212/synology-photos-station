import FrameStationAPI
import FrameStationKit
import Foundation

/// What the personal grid shows: your own library, or every library you're in
/// as one — your own, every shared library and every shared album, the same
/// file once. See ALL-PHOTOS.md.
///
/// Remembered on each device, as `@AppStorage(LibraryScope.storageKey)`, and
/// Personal until somebody changes it. It replaced Years / Months / All Photos
/// on the Mac, which he never used; zooming moved to a floating pill.
enum LibraryScope: String, CaseIterable, Identifiable {
    case personal
    case all

    static let storageKey = "libraryScope"

    var id: Self { self }

    /// The switch's own label for it.
    var label: String {
        switch self {
        case .personal: "Personal"
        case .all: "All"
        }
    }

    /// What a grid should show, given what was chosen and what the NAS can do.
    ///
    /// Personal on a NAS known not to serve All, which an older one doesn't:
    /// the app updates weeks before the NAS does, and there All could only
    /// fail. Not yet knowing is not the same, though. The NAS says what it can
    /// do a moment after launch, and holding the grid on Personal until then
    /// would load your own library only to swap it for All a beat later, every
    /// launch — and offline it would never say at all. A NAS that turns out not
    /// to serve it brings the grid back to Personal as soon as it has said so.
    @MainActor
    static func effective(_ chosen: LibraryScope, session: AppSession) -> LibraryScope {
        guard chosen == .all else { return .personal }
        return session.lacks(ServerCapability.allLibraries) ? .personal : .all
    }
}

extension TimelineSource {
    /// Names the grid drawing this timeline, for what the Mac grid keeps per
    /// grid: where it was left, and the layout it has worked out. A library's
    /// own id; one fixed id for All Photos, of which there's only ever one.
    var gridID: UUID {
        switch self {
        case .library(let id): id
        case .allLibraries: Self.allPhotosGridID
        }
    }

    private static let allPhotosGridID = UUID(uuidString: "A11F0705-0000-4000-8000-000000000001")!
}

extension AppSession {
    /// Whether the NAS has said it can't do something. False while it hasn't
    /// said anything yet; see `LibraryScope.effective`.
    func lacks(_ capability: String) -> Bool {
        serverCapabilities.map { !$0.contains(capability) } ?? false
    }

    /// The library a photo is in, which everything done to it — removing,
    /// turning, re-dating, tags, favorites, sharing, the viewer — is done in,
    /// with that library's rules. A grid or an album can hold photos from more
    /// than one: All Photos, and an album from the family's photos.
    ///
    /// `known` first, the library the caller is showing, so the common case
    /// asks nothing else. Then your libraries. A shared album's photos sit in
    /// a space of the album's own, which isn't among them: that one is found
    /// through the album. One this device doesn't know at all comes back as a
    /// library to look at and not to change, so nothing done to it lands in
    /// the wrong place and nothing it can't do is offered.
    func library(of item: TimelineItem, known: SpaceDTO? = nil) -> SpaceDTO {
        library(id: item.spaceID, known: known)
    }

    func library(id: UUID, known: SpaceDTO? = nil) -> SpaceDTO {
        if let known, known.id == id { return known }
        return SpaceDTO.known(id: id, libraries: spaces, albums: albumStore().albums)
            ?? SpaceDTO(id: id, kind: .shared, name: "", role: .viewer, memberCount: 0)
    }

    /// A library's name for a sentence — "It stays in Rivera Family" — or nil
    /// for one this device doesn't know by name.
    func libraryName(id: UUID) -> String? {
        if let space = spaces.first(where: { $0.id == id }) { return space.name }
        if let album = albumStore().albums.first(where: { $0.spaceID == id }) { return album.name }
        return nil
    }

    /// The libraries and albums Recently Deleted is made from, whose photos it
    /// shows as one folder. See `RecentlyDeletedFolder`.
    var recentlyDeletedLibraries: [SpaceDTO] {
        RecentlyDeletedFolder.libraries(of: spaces, albums: albumStore().albums)
    }

    /// What was deleted from each of these, asked of them all at once.
    func recentlyDeleted(
        in libraries: [SpaceDTO]
    ) async -> [UUID: Result<[TimelineItem], any Error>] {
        guard let client else { return [:] }
        return await withTaskGroup(
            of: (UUID, Result<[TimelineItem], any Error>).self
        ) { group in
            for library in libraries {
                group.addTask {
                    do {
                        return (library.id, .success(try await client.deletedItems(spaceID: library.id).items))
                    } catch FrameStationClientError.http(let status, _)
                        where library.kind == .shared && (status == 403 || status == 404) {
                        // Not shared with you anymore, whatever this device's
                        // list still says: nothing of it is yours to put back.
                        return (library.id, .success([]))
                    } catch {
                        return (library.id, .failure(error))
                    }
                }
            }
            var results: [UUID: Result<[TimelineItem], any Error>] = [:]
            for await (id, result) in group { results[id] = result }
            return results
        }
    }

    /// What removing these does beyond each one's own copy, one line each,
    /// for a confirmation to say before anything happens.
    ///
    /// A shared library's copy goes for everyone in it. And a file the family
    /// has too stays where they have it: only the copy on screen goes, and
    /// All Photos shows theirs in its place — said by name, so it doesn't read
    /// as gone for good. Nothing for a photo only in your own library.
    func removalNotes(
        for targets: [TimelineItem], libraryOf: (TimelineItem) -> SpaceDTO
    ) -> [String] {
        var notes: [String] = []
        let count = targets.count

        let shared = targets.filter { libraryOf($0).kind == .shared }
        var sharedNames: [String] = []
        var seen = Set<UUID>()
        for item in shared where seen.insert(item.spaceID).inserted {
            let name = libraryOf(item).name
            if !name.isEmpty { sharedNames.append(name) }
        }
        if !shared.isEmpty, !sharedNames.isEmpty {
            let place = sharedNames.formatted(.list(type: .and))
            if shared.count == count {
                notes.append(count == 1
                    ? "It's removed for everyone in \(place)."
                    : "They're removed for everyone in \(place).")
            } else {
                notes.append(shared.count == 1
                    ? "The one from \(place) is removed for everyone there."
                    : "The \(shared.count) from \(place) are removed for everyone there.")
            }
        }

        let kept = targets.filter { !($0.otherLibraries ?? []).isEmpty }
        var keptNames: [String] = []
        seen = []
        for id in kept.flatMap({ $0.otherLibraries ?? [] }) where seen.insert(id).inserted {
            if let name = libraryName(id: id) { keptNames.append(name) }
        }
        if !kept.isEmpty {
            // "Where the family has it" for a library this device can't name:
            // an album shared with you that the Albums page hasn't loaded yet.
            let place = keptNames.isEmpty ? nil : "in " + keptNames.formatted(.list(type: .and))
            switch (kept.count == count, kept.count == 1) {
            case (true, true):
                notes.append("It stays \(place ?? "where the family has it").")
            case (true, false):
                notes.append("They stay \(place ?? "where the family has them").")
            case (false, true):
                notes.append("One of them stays \(place ?? "where the family has it").")
            case (false, false):
                notes.append("\(kept.count) of them stay \(place ?? "where the family has them").")
            }
        }
        return notes
    }
}
