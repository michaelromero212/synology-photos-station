import Foundation
import SQLKit

/// The name a photo goes by in a library it's shared or linked into.
///
/// A placement carries the file's own name (`space_assets.filename`): the app
/// shows it in Info, and the File Station copy is called by it
/// (`BrowseTree.fileName`). Without one the copy is named by its content hash,
/// `b7c5d883394f082c.jpg`, and Info shows no name at all. Sharing into a library
/// (`MediaEditController.shareIn`) and the phone's `.have` path
/// (`UploadController.place`) make a placement from a photo the person can
/// already see, and that photo has its name, so it comes from there: the
/// photo's own placement first, in the library it was shared from if one is
/// given, then any of the same bytes.
///
/// Only from a library the person is in, so a name is never learned from a
/// library they can't see. Migration 0043 gave the placements made before this
/// their names by the same rule, with their uploader as the person.
enum PlacementName {
    /// A parenthesized subquery for the name, NULL when there's none to take.
    static func from(asset assetID: UUID, seenBy userID: UUID, preferring spaceID: UUID?) -> SQLQueryString {
        """
        (SELECT p.filename
         FROM space_assets p
         JOIN assets a ON a.id = p.asset_id
         JOIN space_members m ON m.space_id = p.space_id AND m.user_id = \(bind: userID)
         WHERE p.filename IS NOT NULL
           AND (p.asset_id = \(bind: assetID)
                OR a.sha256 = (SELECT sha256 FROM assets WHERE id = \(bind: assetID)))
         ORDER BY (p.asset_id = \(bind: assetID)) DESC,
                  (p.space_id IS NOT DISTINCT FROM \(bind: spaceID)) DESC,
                  (p.deleted_at IS NULL) DESC,
                  p.uploaded_at
         LIMIT 1)
        """
    }
}
