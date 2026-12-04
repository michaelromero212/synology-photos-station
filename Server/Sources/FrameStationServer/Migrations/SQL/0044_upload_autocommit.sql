-- 0044_upload_autocommit — the NAS commits a file itself when its last chunk
-- lands, and keeps a record of when each chunk arrived.
--
-- A phone on cellular hands a whole file's chunks to iOS at once, so they keep
-- going at full speed after the app is suspended, and the app may be asleep
-- when the last one lands. On 11-26 a 1.74 GB video took five hours because
-- the app had to be woken for every step. The probe now carries what the
-- commit will say (`commit_request`), and the upload that completes the file
-- commits it.
--
-- Additive only: nullable columns, which Postgres adds without rewriting the
-- table, and one new table.

-- What the probe said the commit would be. NULL from an older app, which
-- commits for itself as it always has.
ALTER TABLE upload_sessions ADD COLUMN commit_request jsonb;

-- Set while one request is finishing the upload, so the NAS's own commit and
-- the phone's can't both put the file together: the first takes it, the other
-- waits for its result. Cleared when the finish ends either way.
ALTER TABLE upload_sessions ADD COLUMN commit_claimed_at timestamptz;

-- What the commit made, so a second commit of the same upload (the phone's,
-- after the NAS already did it) answers with the same result instead of a
-- refusal. A record, not a reference: no foreign keys, since a photo can be
-- purged long after its upload finished.
ALTER TABLE upload_sessions ADD COLUMN asset_id uuid;
ALTER TABLE upload_sessions ADD COLUMN space_asset_id uuid;
ALTER TABLE upload_sessions ADD COLUMN change_seq bigint;
ALTER TABLE upload_sessions ADD COLUMN deduplicated boolean;

-- When each chunk arrived. Until now the only lasting record of a past upload
-- was when its session started, when its last chunk came and when it was
-- committed, which can't say whether a phone sent steadily or in bursts with
-- long gaps between. One row per arrival and no primary key, so a chunk sent
-- twice shows up twice. Kept 90 days (`RetentionWorker`).
CREATE TABLE upload_chunk_arrivals (
  upload_id   uuid NOT NULL REFERENCES upload_sessions(id) ON DELETE CASCADE,
  idx         int NOT NULL,
  bytes       int NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX upload_chunk_arrivals_upload ON upload_chunk_arrivals (upload_id);
CREATE INDEX upload_chunk_arrivals_received ON upload_chunk_arrivals (received_at);
