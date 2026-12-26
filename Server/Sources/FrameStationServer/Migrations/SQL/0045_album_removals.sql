-- Taking a photo out of a shared album or sharing the album again removed
-- the old copy without telling other devices. All Photos kept showing it.
-- Even a purged copy needs a delete if anyone still belongs to its space.
-- Only the last change counts, since a photo can be restored and removed again.
--
-- This runs before the server takes requests, so no other writer can get
-- ahead of us and we don't need ChangeLog.append's lock.
WITH removed AS (
    SELECT sa.space_id, sa.id
    FROM space_assets sa
    JOIN spaces s ON s.id = sa.space_id
    WHERE s.kind = 'album' AND sa.deleted_at IS NOT NULL
      AND sa.space_id IN (SELECT space_id FROM space_members)
),
latest AS (
    SELECT DISTINCT ON (space_id, entity_id) space_id, entity_id, op
    FROM change_log
    WHERE entity = 'space_asset'
      AND space_id = ANY(ARRAY(SELECT DISTINCT space_id FROM removed))
    ORDER BY space_id, entity_id, seq DESC
)
INSERT INTO change_log (space_id, entity, entity_id, op)
SELECT r.space_id, 'space_asset', r.id, 'delete'
FROM removed r
LEFT JOIN latest l ON l.space_id = r.space_id AND l.entity_id = r.id
WHERE l.op IS DISTINCT FROM 'delete'
ORDER BY r.space_id, r.id;
