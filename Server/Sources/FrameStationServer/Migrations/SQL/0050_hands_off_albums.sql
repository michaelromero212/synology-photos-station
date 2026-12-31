-- The concept set each threshold was measured with, so the words an update
-- adds are measured on a library both the phones and the NAS finished long
-- ago. Null for what's there now, which measures everything again once.
ALTER TABLE nas_calibration ADD COLUMN concepts text;

-- An event album shown on the NAS's word, on a day no phone had looked at. A
-- phone that looks later and finds nothing doesn't take it away.
ALTER TABLE curated_albums ADD COLUMN by_nas boolean NOT NULL DEFAULT false;

-- Whose event the page last said an album was, and the vocabulary it was
-- worked out under, so a name holds steady while nothing says otherwise. Ids
-- only: what they're called stays in `people`.
ALTER TABLE curated_albums ADD COLUMN whose uuid[] NOT NULL DEFAULT '{}';
ALTER TABLE curated_albums ADD COLUMN whose_version smallint;

-- What the nightly check found of each rule that works things out by itself,
-- by rule: whether it's used for this person, how much was asked again and
-- how much of that it got wrong. Counts, never photos. See SelfCheck.swift.
ALTER TABLE users ADD COLUMN self_checks jsonb NOT NULL DEFAULT '{}';
