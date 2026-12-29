-- 0048_interrupted_uploads — what the NAS had received of a file iOS was
-- sending with the app closed, when the transfer was cut off.
--
-- iOS sends each of those files whole, in one request it can't resume. A long
-- video whose transfer dropped near the end, or that iOS was still sending when
-- the app was opened, used to start again from nothing. The bytes that arrived
-- are now kept in the staging area under `id`, and the app's own upload of the
-- same photo continues from them. See `InterruptedUploads`.
--
-- Additive only: one new table.
CREATE TABLE interrupted_uploads (
  id              uuid PRIMARY KEY,
  user_id         uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_id       uuid NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  -- Which photo on that device, as the upload named it. The file's hash isn't
  -- known until all of it has arrived, so this is what ties the two uploads
  -- together. It's only a hint about where to look: the finished file is still
  -- checked against the hash the app sends before it's kept.
  source_local_id text NOT NULL,
  -- How long the whole file was going to be, when the request said.
  byte_size       bigint,
  received_bytes  bigint NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- One per photo on a device: the longest that arrived.
CREATE UNIQUE INDEX interrupted_uploads_source
  ON interrupted_uploads (device_id, source_local_id);
CREATE INDEX interrupted_uploads_created ON interrupted_uploads (created_at);
