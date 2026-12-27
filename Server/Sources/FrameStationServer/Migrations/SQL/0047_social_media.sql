-- A download can arrive by upload, import or a copy of an already derived
-- file. All three write the same fullDump, sometimes well after the insert.
ALTER TABLE assets ADD COLUMN saved_from text CHECK (saved_from IN ('tiktok', 'facebook'));

CREATE FUNCTION social_source(kind text, dump jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE kind WHEN 'video' THEN 'tiktok' WHEN 'photo' THEN 'facebook' END
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(dump) = 'array' THEN dump END) section
    CROSS JOIN LATERAL jsonb_array_elements(
        CASE WHEN jsonb_typeof(section->'entries') = 'array' THEN section->'entries' END
    ) entry
    WHERE (kind = 'video' AND entry->>'value' LIKE 'vid:v%')
       OR (kind = 'photo' AND entry->>'value' LIKE 'FBMD%')
    LIMIT 1;
$$;

CREATE FUNCTION set_social_source() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.saved_from := social_source(NEW.media_type, NEW.exif);
    RETURN NEW;
END;
$$;

CREATE TRIGGER assets_social_source BEFORE INSERT OR UPDATE OF exif, media_type ON assets
FOR EACH ROW EXECUTE FUNCTION set_social_source();

-- Rule out most dumps before expanding any arrays. Only rewrite matches.
UPDATE assets SET saved_from = social_source(media_type, exif)
WHERE CASE WHEN exif::text LIKE CASE media_type WHEN 'video' THEN '%vid:v%' ELSE '%FBMD%' END
           THEN social_source(media_type, exif) IS NOT NULL ELSE false END;

CREATE INDEX assets_saved_from ON assets (saved_from) WHERE saved_from IS NOT NULL;

-- Keep a pending count off the wide asset rows. Match subtypeFilter(.screenshot)
-- including its fallback for imports, and TimelineController.visible.
CREATE INDEX assets_social_screenshots ON assets (id)
    INCLUDE (sha256, local_captured_at, created_at, thumb_version)
    WHERE derived_at IS NOT NULL AND stacked_under IS NULL
      AND NOT (media_type = 'video' AND live_group_id IS NOT NULL)
      AND ('screenshot' = ANY(media_subtypes) OR
           (media_subtypes = '{}' AND camera_make IS NULL AND media_type = 'photo' AND mime = 'image/png'));

-- NULL version means unread. A version with no platform means read, not social.
ALTER TABLE media_observations ADD COLUMN social text, ADD COLUMN social_version smallint;

-- The other side of the pending join. Most observation rows carry a long
-- list of labels that a screenshot count should never have to read.
CREATE INDEX observations_social_pending ON media_observations (user_id, social_version) INCLUDE (sha256);

-- The album only needs positive readings. Skip the far more numerous
-- observations of ordinary photos and screenshots without a post.
CREATE INDEX observations_social_posts ON media_observations (user_id, sha256)
    WHERE social IS NOT NULL;

-- Delete AI Data removes the readings with their observations. "Not Social
-- Media" is the person's own choice and survives it, while they hold the file.
CREATE TABLE social_exclusions (
    user_id uuid REFERENCES users ON DELETE CASCADE,
    sha256 text,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, sha256)
);
