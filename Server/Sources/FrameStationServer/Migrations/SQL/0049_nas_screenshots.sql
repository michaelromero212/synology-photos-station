-- 0049_nas_screenshots — screenshots of social posts, found by the NAS.
--
-- The Social Media album knew a screenshot only once its owner's iPhone had
-- read it, which happens while the app is open. The analyzer container now
-- reads them too (NAS-ANALYSIS.md §10). The words it finds go through the same
-- rules as the iPhone's, in memory, and are gone. What's kept is here: which
-- app the post is from, or that it isn't one.
--
-- Beside the iPhone's own reading (media_observations.social), not in place of
-- it: the album takes either, and the two can be compared.
--
-- Additive only: one new table, one new column.
CREATE TABLE nas_social (
  user_id        uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  sha256         text NOT NULL,
  -- The analyzer's reader and the server's rules. Either one moving on has the
  -- screenshot read again: its words weren't kept to ask again.
  reader_version smallint NOT NULL,
  rules_version  smallint NOT NULL,
  -- NULL is a finished read that found no post.
  platform       text,
  -- A short code when it couldn't be read ('missing-file', 'decode', …), and
  -- NULL when it was. Never a path, never a word from the screenshot.
  error          text,
  attempts       smallint NOT NULL DEFAULT 1,
  read_at        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, sha256)
);

-- The album only asks for posts, a small part of most people's screenshots.
CREATE INDEX nas_social_posts ON nas_social (user_id, sha256) WHERE platform IS NOT NULL;

-- Off until switched on from the command line, so one library can be checked
-- against what its owner's iPhone found before everyone's is read.
ALTER TABLE users ADD COLUMN nas_screenshots boolean NOT NULL DEFAULT false;
