-- 0043_placement_names — photos shared or linked into a library without
-- their file's name. See `PlacementName`.
--
-- Sharing a photo into a library and the phone's `.have` path made the new
-- placement without `filename`, so the app's Info showed no name and its File
-- Station copy in every member's home was named by content hash
-- (`b7c5d883394f082c.jpg`). Each such placement takes the name the photo has
-- where the person who shared or linked it can see it: the same photo first,
-- then the same bytes, from a library they're in (or this one), never one they
-- can't see. One with nowhere to take a name from keeps none. The browse tree
-- then renames the File Station copies (`BrowseTreeWorker.refile`), and every
-- library holding one is told, so Info shows the name.
--
-- Runs before the server takes requests, so writing change_log directly here
-- needs none of ChangeLog.append's locking.
WITH named AS (
    UPDATE space_assets sa
    SET filename = (
        SELECT p.filename
        FROM space_assets p
        JOIN assets a ON a.id = p.asset_id
        WHERE p.filename IS NOT NULL AND p.id <> sa.id
          AND (p.asset_id = sa.asset_id
               OR a.sha256 = (SELECT sha256 FROM assets WHERE id = sa.asset_id))
          AND (p.space_id = sa.space_id
               OR EXISTS (SELECT 1 FROM space_members m
                          WHERE m.space_id = p.space_id AND m.user_id = sa.uploaded_by_user_id))
        ORDER BY (p.asset_id = sa.asset_id) DESC, (p.deleted_at IS NULL) DESC, p.uploaded_at
        LIMIT 1
    )
    WHERE sa.filename IS NULL
    RETURNING sa.id, sa.space_id, sa.filename, sa.deleted_at
)
INSERT INTO change_log (space_id, entity, entity_id, op)
SELECT space_id, 'space_asset', id, 'update'
FROM named
WHERE filename IS NOT NULL AND deleted_at IS NULL
ORDER BY space_id, id;
