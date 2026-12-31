-- 0051_learned_names — the owner's own words, on days like the ones they
-- typed them on.
--
-- "Swim Meet" typed on three Saturdays is what the other Saturdays at that
-- pool were. Which days those are takes a look at every photo's scene, so it's
-- worked out in the background once the names change or a day has passed, and
-- kept here for the page to read. Only ever a day and the words already in
-- `occasion_names` or `albums`; the whole of a person's rows is replaced each
-- time, and a name typed on a day always wins over one here. See OwnWords.swift.
CREATE TABLE learned_names (
    user_id    uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    space_id   uuid NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
    day        text NOT NULL CHECK (day ~ '^\d{4}-\d{2}-\d{2}$'),
    name       text NOT NULL CHECK (length(btrim(name)) > 0),
    learned_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, space_id, day)
);
