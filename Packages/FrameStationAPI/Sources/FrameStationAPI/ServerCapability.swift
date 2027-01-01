/// Features advertised by `/health`. The app checks these before offering
/// actions that an older server might not support.
public enum ServerCapability {
    /// Albums shared with the people you pick, rather than with a library.
    public static let peopleAlbums = "people-albums"
    /// A photo or video in Recently Deleted can be opened: its full-size
    /// preview and its stream are served until it's purged, not only its
    /// thumbnail.
    public static let deletedPreview = "recently-deleted-preview"
    /// Search suggests a few searches before anything is typed. See
    /// `SearchSuggestionsResponse`.
    public static let searchSuggestions = "search-suggestions"
    /// A face comes in a large size too, for the big circles, with
    /// `?size=768`. A NAS without it sends its small one whatever is asked,
    /// which a device would otherwise keep as the large one.
    public static let largeFaces = "large-faces"
    /// Edit Date & Time can send the photo's own clock rather than a moment
    /// (`EditCaptureTimeRequest.Item.isWallClock`), and the NAS applies each
    /// photo's own UTC offset.
    public static let wallClockDates = "capture-time-wall-clock"
    /// A file whose probe carried `UploadProbeRequest.commit` is committed by
    /// the NAS the moment its last chunk lands, so a phone that iOS has
    /// suspended needn't be woken to finish it. A second commit of the same
    /// upload, the phone's own included, answers with the first one's result,
    /// and a chunk sent to a finished upload is accepted rather than refused.
    public static let uploadAutoCommit = "upload-autocommit"
    /// People can be taken off People and put back (`HidePeopleRequest`),
    /// and those taken off are listed (`GET people/hidden`).
    public static let hidePeople = "hide-people"
    /// Every library the person is in as one timeline, the same file once:
    /// `GET library/timeline`, `library/timeline/:bucket` and
    /// `library/changes`. See ALL-PHOTOS.md.
    public static let allLibraries = "all-libraries"
    /// Where the account is signed in, and ending any of it: `GET devices`,
    /// `DELETE devices/:deviceID`, `devices/others` and `devices/current`.
    public static let signedInDevices = "signed-in-devices"
}
