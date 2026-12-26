-- Refresh cached grids that omitted a reported photo or a blocked member's
-- contributions. UNION gives each live placement one update across all viewers.
-- This runs before requests start, so no change log lock is needed.
WITH affected AS (
    SELECT sa.space_id, sa.id
    FROM content_reports r
    JOIN space_assets sa ON sa.id = r.space_asset_id
    JOIN space_members m ON m.space_id = sa.space_id AND m.user_id = r.reporter_id
    WHERE sa.deleted_at IS NULL
    UNION
    SELECT sa.space_id, sa.id
    FROM user_blocks b
    JOIN space_members m ON m.user_id = b.blocker_id
    JOIN spaces s ON s.id = m.space_id AND s.kind <> 'personal'
    JOIN space_assets sa ON sa.space_id = s.id
    WHERE sa.deleted_at IS NULL
      AND COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id) = b.blocked_id
)
INSERT INTO change_log (space_id, entity, entity_id, op)
SELECT space_id, 'space_asset', id, 'update'
FROM affected
ORDER BY space_id, id;
