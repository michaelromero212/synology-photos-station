import FrameStationAPI
import Foundation

// MARK: - People
//
// The people the NAS found in this person's own library, and their say over
// it: names, "Is this Emma?", "Not Emma", "Same person". Names, counts, which
// photos and pictures of faces; never a face's numbers. See NAS-ANALYSIS.md §6.
//
// Every call is for the caller's own personal library. Any other library, or
// one the NAS doesn't analyze, answers 404. The one-photo calls (who's in it,
// saying who a face is, a face's picture) are for the library the photo is
// in, which can be a shared library or shared album the caller is in.
//
// Every call asks for the family's photos too (`family=1`, see
// `Self.family`): a person's count, photos and questions take in every
// library the caller is in, and a photo there can say who's in it
// (CURATED-ALBUMS.md §12). A NAS from before ignores the parameter, and a
// photo outside the caller's own library then answers 404 as it always did.

extension FrameStationClient {
    /// What every People request ends with: the family's photos too.
    static let family = "family=1"

    /// Everyone, named first and then by how many photos they're in. The
    /// Albums page carries the first few in `CollectionsResponse.people`.
    public func people(spaceID: UUID) async throws -> [PersonSummary] {
        let response: PeopleResponse = try await get("v1/spaces/\(spaceID)/people?\(Self.family)")
        return response.people
    }

    /// Names someone, renames them, or, with nil or an empty name, takes the
    /// name back.
    public func namePerson(
        spaceID: UUID, personID: UUID, name: String?
    ) async throws -> PersonSummary {
        try await put(
            "v1/spaces/\(spaceID)/people/\(personID)?\(Self.family)", body: NamePersonRequest(name: name)
        )
    }

    /// "Same person": everything of `otherID` becomes `personID`'s, and
    /// `otherID` is gone. `personID` keeps its name, or takes the other's if
    /// it has none.
    public func mergePeople(
        spaceID: UUID, personID: UUID, otherID: UUID
    ) async throws -> PersonSummary {
        try await post(
            "v1/spaces/\(spaceID)/people/\(personID)/merge?\(Self.family)",
            body: MergePeopleRequest(otherID: otherID)
        )
    }

    /// Takes people off People, or with `isHidden` false puts them back. Their
    /// photos stay in the library. Only against a NAS with
    /// `ServerCapability.hidePeople`.
    public func setPeopleHidden(spaceID: UUID, personIDs: [UUID], isHidden: Bool) async throws {
        try await sendBodyNoContent(
            .post, "v1/spaces/\(spaceID)/people/hide?\(Self.family)",
            body: HidePeopleRequest(personIDs: personIDs, isHidden: isHidden)
        )
    }

    /// The people taken off People, for Removed People: the named first.
    public func hiddenPeople(spaceID: UUID) async throws -> [PersonSummary] {
        let response: PeopleResponse = try await get("v1/spaces/\(spaceID)/people/hidden?\(Self.family)")
        return response.people
    }

    /// "Not this person", for these photos. They never join them again.
    public func removeFromPerson(
        spaceID: UUID, personID: UUID, assetIDs: [UUID]
    ) async throws -> PersonSummary {
        try await post(
            "v1/spaces/\(spaceID)/people/\(personID)/remove?\(Self.family)",
            body: PersonPhotosRequest(assetIDs: assetIDs)
        )
    }

    /// The faces the NAS would like to ask about, closest first.
    public func personSuggestions(
        spaceID: UUID, personID: UUID
    ) async throws -> PersonSuggestionsResponse {
        try await get("v1/spaces/\(spaceID)/people/\(personID)/suggestions?\(Self.family)")
    }

    /// Yes or no to one "Is this Emma?".
    @discardableResult
    public func answerSuggestion(
        spaceID: UUID, personID: UUID, _ suggestion: PersonSuggestion, isPerson: Bool
    ) async throws -> PersonSummary {
        try await post(
            "v1/spaces/\(spaceID)/people/\(personID)/suggestions?\(Self.family)",
            body: AnswerSuggestionRequest(
                assetID: suggestion.assetID, ordinal: suggestion.ordinal, isPerson: isPerson
            )
        )
    }

    /// Yes or no to "Is this Emma?" for a whole unnamed group, as
    /// `PersonSummary.maybe` asked it. Yes merges the group into the named
    /// person and answers with them; no answers with the group, now without
    /// the question. 404 is a NAS from before these questions, 409 a group
    /// that was named in the meantime.
    @discardableResult
    public func answerMaybe(
        spaceID: UUID, groupID: UUID, _ maybe: PersonMaybe, isPerson: Bool
    ) async throws -> PersonSummary {
        try await post(
            "v1/spaces/\(spaceID)/people/\(groupID)/maybe?\(Self.family)",
            body: PersonMaybeAnswer(personID: maybe.id, isPerson: isPerson)
        )
    }

    /// Who someone is to the owner, or nil to take it back.
    public func setRelationship(
        spaceID: UUID, personID: UUID, _ relationship: Relationship?
    ) async throws -> PersonSummary {
        try await put(
            "v1/spaces/\(spaceID)/people/\(personID)/relation?\(Self.family)",
            body: PersonRelationRequest(relation: relationship)
        )
    }

    /// "This is me", or not. Saying it of someone moves it to them.
    public func setIsMe(spaceID: UUID, personID: UUID, _ isMe: Bool) async throws -> PersonSummary {
        try await put("v1/spaces/\(spaceID)/people/\(personID)/me?\(Self.family)", body: PersonIsMeRequest(isMe: isMe))
    }

    // MARK: The people in one photo

    /// Who the NAS found in one photo or video, asked of the library the
    /// photo is in. Nil where there's no People: a library the caller isn't
    /// in, People off, a server from before, or one from before the family's
    /// photos asked about a photo outside the caller's own library.
    public func photoPeople(spaceID: UUID, assetID: UUID) async throws -> PhotoPeopleResponse? {
        do {
            return try await get("v1/spaces/\(spaceID)/assets/\(assetID)/people?\(Self.family)")
        } catch FrameStationClientError.http(status: 404, reason: _) {
            return nil
        }
    }

    /// Says who a face is: someone in People, someone new by name, or
    /// nobody (`AssignFaceRequest()`). Answers with who's in the photo now.
    public func assignFace(
        spaceID: UUID, assetID: UUID, ordinal: Int, _ request: AssignFaceRequest
    ) async throws -> PhotoPeopleResponse {
        try await put("v1/spaces/\(spaceID)/assets/\(assetID)/faces/\(ordinal)/person?\(Self.family)", body: request)
    }

    // MARK: Faces

    /// The face that stands for someone. `face` is only there to change the
    /// URL when the face does; the NAS picks it.
    ///
    /// `size` asks for the NAS's large face (see `ServerCapability.largeFaces`);
    /// nil is the small one. Someone found only in the family's photos has a
    /// face from there.
    public func personFaceURL(spaceID: UUID, person: PersonSummary, size: Int? = nil) -> URL? {
        URL(
            string: "v1/spaces/\(spaceID)/people/\(person.id)/face?f=\(person.face)&\(Self.family)"
                + (size.map { "&size=\($0)" } ?? ""),
            relativeTo: baseURL
        )
    }

    /// One face in one photo, for "Is this Emma?" and a photo's people, asked
    /// of the library the photo is in (`PersonSuggestion.spaceID`, where the
    /// NAS says). `size` as above.
    public func assetFaceURL(spaceID: UUID, assetID: UUID, ordinal: Int, size: Int? = nil) -> URL? {
        URL(
            string: "v1/spaces/\(spaceID)/assets/\(assetID)/faces/\(ordinal)?\(Self.family)"
                + (size.map { "&size=\($0)" } ?? ""),
            relativeTo: baseURL
        )
    }
}
