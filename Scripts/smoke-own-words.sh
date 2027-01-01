#!/bin/bash
# What the page learns from the owner's own words (CURATED-ALBUMS.md, "Your own
# words"): the names they type, and the albums they make.
#
# What it checks:
#  - "Swim Meet" typed on three Saturdays is what the other days like them are
#    called, by how they look, where they were and what day of the week; a day
#    that only shares one of those keeps its own;
#  - typed on one day, or on evenings at home, it says nothing of any other;
#    nor does a name that's only ever one day's;
#  - a name with somebody in it is only for days they're in, and then it can be
#    anywhere;
#  - another name typed on a day it got wrong wins at once, and days more like
#    that one are left alone; names taken back off take the rest with them;
#  - "Beach Week" typed on two trips is the others to the same place, with the
#    year, and the card of them all;
#  - the same words three years running are a card in Over the Years;
#  - an album made of one day's photos names that day, and one made for
#    somebody or of many days doesn't;
#  - none of it changes when every photo is in a shared library too;
#  - deleting what the NAS read deletes what was learned from it.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-own-words.sh
#
# Runs its own server on port 8125 against its own database, with no analyzer:
# photos, how each one looks and who's in it are written straight in.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_own_words; PORT=8125; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/own-words"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
# The nightly look, every other second. There's no analyzer behind the socket:
# what it would have read is written straight into the tables.
export FRAMESTATION_ANALYZER_SOCKET="$ROOT/none.sock" FRAMESTATION_ANALYSIS_START_DELAY=3600 FRAMESTATION_PEOPLE_START_DELAY=3600
export FRAMESTATION_SELF_CHECK_DELAY=1 FRAMESTATION_SELF_CHECK_INTERVAL=2
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac; }
lacks(){ case "$3" in *"$2"*) bad "$1" "no '$2'" "$3";; *) ok "$1";; esac; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/blobroot"; [ -n "${KEEP_DB:-}" ] || admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

CODE=$(cli invite | grep "Invite code:" | awk '{print $3}')
read -r T P U <<< "$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
  -d "{\"code\":\"$CODE\",\"displayName\":\"Pat Rivera\",\"deviceName\":\"phone\",\"platform\":\"ios\"}" \
  | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"].lower(),d["user"]["id"].lower())')"
[ -n "$P" ] || { echo "setup failed: no library"; tail -20 "$ROOT/server.log"; exit 1; }
A="Authorization: Bearer $T"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$U'"

# Each day is a place and a few looks, by how much of each: a photo is all of
# them together, the look every photo has, and what's its own.
cat > "$ROOT/seed.py" <<'PY'
import array, datetime, hashlib, json, math, random, sys, uuid
user, space, idfile = sys.argv[1:4]
random.seed(20261231)
SIZE = 768
def unit(v):
    n = math.sqrt(sum(x * x for x in v)); return [x / n for x in v]
def direction(): return unit([random.gauss(0, 1) for _ in range(SIZE)])
ALL = direction()
looks = {}
def look(name): return looks.setdefault(name, direction())
people = {"emma": ("Emma Hale", "daughter"), "jack": ("Jack Hale", "son"), "dana": ("Dana Hale", "wife")}
places = {"home": ("Culpeper", 38.4700, -77.9900), "pool": ("Culpeper", 38.5100, -78.0200),
          "otherpool": ("Fredericksburg", 38.3000, -77.4600), "hall": ("Culpeper", 38.4400, -77.9400),
          "farm": ("Culpeper", 38.5600, -77.9000), "park": ("Culpeper", 38.4500, -77.9600),
          "duck": ("Duck", 36.1696, -75.7552)}
days = {}
def day(date, place, mix, count=8, who="", tags=()):
    days[date] = (place, mix, count, who.split(), tags)
def dates(start, step, count):
    first = datetime.date.fromisoformat(start)
    return [(first + datetime.timedelta(days=step * n)).isoformat() for n in range(count)]

# Ordinary days at home, each a little of a few things.
ordinary = ["kitchen", "yard", "dog", "sofa", "street", "garden", "car", "toys", "snow", "books"]
for date in dates("2018-01-06", 23, 95):
    a, b, c = random.sample(ordinary, 3)
    day(date, "home", {a: 1.0, b: 0.7, c: 0.4}, 6)

# Swim meets: Saturdays and a Sunday at one pool.
for date in ["2022-06-11", "2022-06-18", "2022-07-02", "2022-07-16", "2023-06-10", "2023-06-24"]:
    day(date, "pool", {"lanes": 1.0, random.choice(ordinary): 0.3})
day("2023-07-09", "pool", {"lanes": 1.0, "yard": 0.2})
# One the photos already said something of.
day("2023-07-22", "pool", {"lanes": 1.0, "car": 0.2}, tags=("pool",))
day("2023-07-12", "pool", {"lanes": 1.0, "dog": 0.2})                 # a Wednesday
day("2023-08-05", "pool", {"cake": 1.0, "balloons": 0.8})             # a party there
day("2023-07-15", "otherpool", {"lanes": 1.0, "street": 0.2})         # somewhere else
# Dive nights: much like a meet, and not one.
day("2022-08-06", "pool", {"lanes": 1.0, "divers": 0.75})
day("2022-08-13", "pool", {"lanes": 1.0, "divers": 0.75})

# Recitals, and one that wasn't hers.
for date in ["2021-05-08", "2022-05-07", "2023-05-06"]: day(date, "hall", {"stage": 1.0, "dresses": 0.6}, who="emma dana")
day("2023-03-04", "hall", {"stage": 1.0, "dresses": 0.6}, who="jack")
# Races, each somewhere else, and one he wasn't in.
for date, place in [("2019-03-02", "park"), ("2019-05-11", "farm"), ("2019-06-22", "otherpool"), ("2019-09-14", "hall")]:
    day(date, place, {"runners": 1.0, "road": 0.8}, who="jack")
day("2019-10-05", "park", {"runners": 1.0, "road": 0.8}, who="dana")
# Game nights at home.
for date in ["2021-01-16", "2021-02-13", "2021-03-13", "2021-04-17"]: day(date, "home", {"board": 1.0, "lamp": 0.7, "sofa": 0.2})
# A farm every fall.
for date in ["2020-10-17", "2021-10-16", "2022-10-15", "2023-10-14"]: day(date, "farm", {"pumpkins": 1.0, "hay": 0.6})
# Days somebody made an album of, or part of one.
day("2023-04-15", "park", {"grass": 1.0, "kites": 1.0}, 10, tags=("picnic",))
day("2023-04-29", "park", {"grass": 1.0, "ribbons": 1.0}, 10, tags=("picnic",))
day("2023-05-20", "park", {"grass": 1.0, "blanket": 1.0}, 10, tags=("picnic",))
# A week in Duck every July, and a cold weekend there once.
for y in (2020, 2021, 2022, 2023):
    for d in range(10, 17): day("%d-07-%02d" % (y, d) if y != 2022 else "2022-07-%02d" % (d + 10), "duck", {"sea": 1.0, "sand": 0.8}, 5)
for date in ["2023-01-28", "2023-01-29"]: day(date, "duck", {"sea": 0.7, "coats": 1.0}, 7)

ids = {who: str(uuid.uuid5(uuid.NAMESPACE_DNS, who + user)) for who in people}
json.dump(ids, open(idfile, "w"))
sql = []
for who, (name, relation) in people.items():
    sql.append("INSERT INTO people (id, user_id, name, named_at, relation) VALUES ('%s', '%s', '%s', now(), '%s');" % (ids[who], user, name, relation))
for date, (place, mix, count, who, tags) in sorted(days.items()):
    town, lat, lon = places[place]
    for n in range(count):
        own = direction()
        v = [ALL[i] * 1.6 + own[i] * 1.0 for i in range(SIZE)]
        for name, much in mix.items():
            d = look(name); v = [a + much * b for a, b in zip(v, d)]
        scene = array.array("f", unit(v)).tobytes().hex()
        sha = hashlib.sha256(("words %s %d" % (date, n)).encode()).hexdigest()
        at = "%s %02d:%02d:00" % (date, 10 + n // 6, n % 6 * 9)
        sql.append("""WITH a AS (INSERT INTO assets (sha256, byte_size, media_type, mime, width, height, captured_at,
            captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name)
            VALUES ('%s', 1000, 'photo', 'image/jpeg', 4000, 3000, '%sZ', 0, '%s', 'Smoke', now(), %f, %f, '%s') RETURNING id)
            INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) SELECT '%s', id, '%s' FROM a;
            INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status, frames, scene)
            VALUES ('%s', '%s', 1, 'smoke', 'done', 1, '\\x%s');
            INSERT INTO nas_observations (user_id, sha256, labels, people_count, tags, terms, words, vocabulary_version, scoring)
            VALUES ('%s', '%s', '[]', %d, '{%s}', '{%s}', '{}', 8, 'smoke');""" % (
            sha, at, at, lat + (n % 3 - 1) * 0.0004, lon, town, space, user, user, sha, scene,
            user, sha, len(who), ",".join(tags), ",".join(tags)))
        for i, face in enumerate(who if n < 4 else []):
            box = "{%.3f,0.2,0.2,0.2}" % (0.1 + 0.28 * i)
            sql.append("""INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
                VALUES ('%s', '%s', %d, '%s', '{0.4,0.3,0.6,0.3,0.5,0.4,0.4,0.5,0.6,0.5}', 0.95, 200, 400);
                INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
                VALUES ('%s', '%s', %d, '%s', 'auto', 0.7, '%s');""" % (user, sha, i, box, user, sha, i, ids[face], box))
print("BEGIN;\n" + "\n".join(sql) + "\nCOMMIT;")
PY
sqlfile(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$1" >/dev/null; }
python3 "$ROOT/seed.py" "$U" "$P" "$ROOT/ids.json" > "$ROOT/seed.sql" && sqlfile "$ROOT/seed.sql" || { echo "seeding failed"; exit 1; }
PAGE="$ROOT/page.json"
load(){ curl -s "$API/v1/spaces/$P/collections?date=2024-01-20${1:-}" -H "$A" > "$PAGE"; }
card(){ python3 -c '
import json, sys
kind, key, field = sys.argv[2:5]
cards = [c for c in json.load(open(sys.argv[1])).get(kind) or [] if c["key"] == key or c["key"].startswith(key + "..")]
print("no album" if not cards else cards[0].get(field))' "$PAGE" "$1" "$2" "$3"; }
album(){ card allOccasions "$1" "${2:-title}"; }
trip(){ card allTrips "$1" "${2:-title}"; }
yearly(){ python3 -c '
import json, sys
t = next((t for t in json.load(open(sys.argv[1]))["traditions"] if t["id"].startswith(sys.argv[2])), None)
print("no card" if t is None else "|".join(y["title"] for y in t["years"]) if sys.argv[3] == "years" else t.get(sys.argv[3]))' "$PAGE" "$1" "$2"; }
opened(){ curl -s "$API/v1/spaces/$P/collections/items?kind=day&key=$1" -H "$A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["total"])'; }
# rename <day> <name, quoted, or "">
rename(){ curl -s -o /dev/null -X PUT "$API/v1/spaces/$P/collections/name" -H "$A" -H 'Content-Type: application/json' -d "{\"day\":\"$1\",\"name\":$2,\"everyYear\":false}"; }
make(){ # make <name> <day> <how many> [<day> <how many>]: an album of a day's photos
  local ids; ids=$(q "SELECT string_agg('\"' || sa.id || '\"', ',') FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
    WHERE sa.space_id = '$P' AND ((a.local_captured_at::date = '$2' AND a.local_captured_at < '$2 10:00'::timestamp + ($3 / 6 * 60 + $3 % 6 * 9) * interval '1 minute')
      OR (a.local_captured_at::date = '${4:-1900-01-01}'))")
  curl -s -o /dev/null -X POST "$API/v1/albums" -H "$A" -H 'Content-Type: application/json' -d "{\"name\":\"$1\",\"spaceAssetIDs\":[$ids]}"
}
# Waits for the nightly look to have seen what's typed and made as it is now.
settle(){
  local now; now=$(q "SELECT md5(concat(
    (SELECT string_agg(concat_ws('|', year, month, day, name), ',' ORDER BY year, month, day, name) FROM occasion_names WHERE user_id = '$U' AND space_id = '$P'), '#',
    (SELECT string_agg(concat_ws('|', id, updated_at, name), ',' ORDER BY id) FROM albums WHERE owner_user_id = '$U')))")
  for _ in $(seq 1 80); do [ "$(q "SELECT self_checks->'words'->>'of' FROM users WHERE id = '$U'")" = "$now" ] && { load; return; }; sleep 0.5; done
  bad "the nightly look sees what's typed" "$now" "$(q "SELECT self_checks->'words' FROM users WHERE id = '$U'")"
}
settle

echo "Nothing typed, nothing learned"
check "an ordinary day at the pool is no album" "no album" "$(album 2022-07-16)"
check "nothing's kept" "0" "$(q "SELECT count(*) FROM learned_names")"
rename 2022-06-11 '"Swim Meet"'; settle
check "one day named is one day" "Swim Meet no album" "$(album 2022-06-11) $(album 2022-07-16)"

echo "Typed on a third"
rename 2022-06-18 '"Swim meet"'; rename 2022-07-02 '"Swim Meet"'; settle
check "it's the other Saturdays there" "Swim Meet, Swim Meet, Swim Meet" "$(album 2022-07-16), $(album 2023-06-10), $(album 2023-06-24)"
check "and a Sunday" "Swim Meet" "$(album 2023-07-09)"
check "each a card like any other" "8 False" "$(album 2023-06-10 count) $(album 2023-06-10 isNamed)"
has "that says where" "Culpeper" "$(album 2023-06-10 subtitle)"
check "and opens on its day" "8" "$(opened 2023-06-10)"
check "one the photos called a pool day" "Swim Meet" "$(album 2023-07-22)"
check "not a Wednesday" "no album" "$(album 2023-07-12)"
check "not a party at the same pool" "no album" "$(album 2023-08-05)"
check "not a pool somewhere else" "no album" "$(album 2023-07-15)"
check "nor a day at home" "0" "$(q "SELECT count(*) FROM learned_names l JOIN assets a ON a.local_captured_at::date::text = l.day WHERE a.lat BETWEEN 38.469 AND 38.471")"
check "the owner's own are still theirs" "True Swim meet" "$(album 2022-06-18 isNamed) $(album 2022-06-18)"

echo "Put right"
rename 2022-08-06 '"Dive Night"'; load
check "a name typed over one wins at once" "Dive Night" "$(album 2022-08-06)"
rename 2022-08-06 '"Dive  Night"'; settle
check "and the day most like it is left alone" "no album" "$(album 2022-08-13)"
check "the meets are still meets" "Swim Meet Swim Meet" "$(album 2022-07-16) $(album 2023-06-10)"

echo "Two are enough with something to go by"
rename 2021-05-08 "\"Emma's Recital\""; rename 2022-05-07 "\"Emma's Recital\""
rename 2021-01-16 '"Game Night"'; rename 2021-02-13 '"Game Night"'; settle
check "a day at the hall with Emma in it" "Emma's Recital" "$(album 2023-05-06)"
check "not one with only Jack" "no album" "$(album 2023-03-04)"
rename 2021-03-13 '"Game Night"'; settle
check "an evening at home could be anything, however often it's typed" "no album" "$(album 2021-04-17)"
rename 2019-03-02 "\"Jack's Race\""; rename 2019-05-11 "\"Jack's Race\""; settle
check "nor are two at different places" "no album" "$(album 2019-09-14)"
rename 2019-06-22 "\"Jack's Race\""; settle
check "until there's a third, with him in it" "Jack's Race" "$(album 2019-09-14)"
check "and not one without him" "no album" "$(album 2019-10-05)"
rename 2018-01-06 "\"Jack's 5th Birthday\""; rename 2018-01-29 "\"Jack's 5th Birthday\""; rename 2018-02-21 "\"Jack's 5th Birthday\""; settle
check "a birthday is one day's, however often it's typed" "0" "$(q "SELECT count(*) FROM learned_names WHERE name LIKE '%Birthday%'")"

echo "Every year"
rename 2020-10-17 '"Fall Festival 2020"'; rename 2021-10-16 '"Fall Festival 2021"'; rename 2022-10-15 '"Fall Festival 2022"'; settle
check "with the year, where theirs have it" "Fall Festival 2023" "$(album 2023-10-14)"
check "a card in Over the Years" "Fall Festival=Every October · 4 years · 2020–2023" "$(yearly event:own:fall title)=$(yearly event:own:fall subtitle)"
check "each year by its name" "Fall Festival 2020|Fall Festival 2021|Fall Festival 2022|Fall Festival 2023" "$(yearly event:own:fall years)"
TRIP=$(trip 2023-07-10)
has "a week in Duck is a beach trip" "Duck" "$TRIP"
rename 2020-07-10 '"Beach Week 2020"'; rename 2021-07-10 '"Beach Week 2021"'; load
check "two named are what the others are" "Beach Week 2022, Beach Week 2023" "$(trip 2022-07-20), $(trip 2023-07-10)"
check "not named by the owner, all the same" "True False" "$(trip 2021-07-10 isNamed) $(trip 2023-07-10 isNamed)"
has "a cold weekend there isn't one" "Duck" "$(trip 2023-01-28)"
check "the card of them all" "Beach Week=Beach Week 2020|Beach Week 2021|Beach Week 2022|Beach Week 2023" "$(yearly trip: title)=$(yearly trip: years)"

echo "Albums they make"
check "a picnic, to the photos" "Picnic in Culpeper, Picnic in Culpeper" "$(album 2023-04-15), $(album 2023-04-29)"
make "Kite Day" 2023-04-15 6; make "For Grandma" 2023-04-29 6; make "Spring" 2023-05-20 6 2023-05-06; load
check "one of a day's photos says what the day was" "Kite Day False" "$(album 2023-04-15) $(album 2023-04-15 isNamed)"
check "one made for somebody doesn't" "Picnic in Culpeper" "$(album 2023-04-29)"
check "nor one of two days" "Picnic in Culpeper" "$(album 2023-05-20)"
rename 2023-04-15 '"Windy Picnic"'; load
check "a name typed on it still wins" "Windy Picnic" "$(album 2023-04-15)"

echo "Every photo in a shared library too"
whole(){ python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(json.dumps([[(c["key"], c["title"], c.get("subtitle"), c["count"], c["coverAssetIDs"][0][:8]) for c in d[k] or [] if not c.get("spaceID")]
  for k in ("allTrips", "allOccasions")] + [[(t["title"], t.get("subtitle"), t["count"], [y["title"] for y in t["years"]]) for t in d["traditions"]]]))' "$PAGE"; }
names(){ q "SELECT string_agg(day || name, ',' ORDER BY day) FROM learned_names"; }
load '&family=1&albumRows=1'; BEFORE=$(whole); NAMES=$(names)
S=$(q "INSERT INTO spaces (kind, name, created_by) VALUES ('shared', 'Family', '$U') RETURNING id")
q "INSERT INTO space_members (space_id, user_id, role) VALUES ('$S', '$U', 'owner') ON CONFLICT DO NOTHING;
   INSERT INTO assets (sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name)
   SELECT sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name FROM assets;
   INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) SELECT '$S', a.id, '$U' FROM assets a
   WHERE NOT EXISTS (SELECT 1 FROM space_assets sa WHERE sa.asset_id = a.id);
   UPDATE users SET self_checks = self_checks - 'words'" >/dev/null
settle; load '&family=1&albumRows=1'
check "each file is in two libraries" "2" "$(q "SELECT max(n) FROM (SELECT count(*) n FROM assets GROUP BY sha256) x")"
check "learns the same" "$NAMES" "$(names)"
check "and changes nothing on the page" "$BEFORE" "$(whole)"

echo "Taken back"
has "the check says how it did" "Of " "$(cli analysis self-check "Pat Rivera" | grep "named days asked again")"
rename 2022-06-18 '""'; rename 2022-07-02 '""'; load
check "names taken off take the rest with them at once" "no album" "$(album 2022-07-16)"
check "and the photos have their say again" "Pool day in Culpeper" "$(album 2023-07-22)"
check "a name still typed stays" "Swim Meet" "$(album 2022-06-11)"
# Deleted while the nightly look is saving: held at the person's row until
# it's all gone, as Delete AI Data leaves it, then put back for what follows.
# Made due in the same breath as it's held, or the look is over before the hold.
q "CREATE TABLE kept AS SELECT * FROM nas_analysis; CREATE TABLE kept_seen AS SELECT * FROM nas_observations" >/dev/null
WAITED=$(psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAq 2>&1 <<SQL
UPDATE users SET self_checks = self_checks - 'words' WHERE id = '$U';
BEGIN;
SELECT NULL FROM users WHERE id = '$U' FOR UPDATE;
DO \$\$ BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock') THEN
      RAISE NOTICE 'waiting'; EXIT;
    END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
END \$\$;
DELETE FROM nas_analysis WHERE user_id = '$U';
UPDATE users SET self_checks = '{}' WHERE id = '$U';
DELETE FROM learned_names WHERE user_id = '$U';
COMMIT;
SQL
)
sleep 1
check "deleted while it was looking, what it learned isn't saved" "yes 0" \
  "$(grep -q waiting <<< "$WAITED" && echo yes) $(q "SELECT count(*) FROM learned_names")"
q "INSERT INTO nas_analysis SELECT * FROM kept ON CONFLICT DO NOTHING; INSERT INTO nas_observations SELECT * FROM kept_seen ON CONFLICT DO NOTHING;
   DROP TABLE kept, kept_seen" >/dev/null
# A look at the empty library may have come and gone meanwhile.
q "UPDATE users SET self_checks = self_checks - 'words'" >/dev/null
settle
check "and the next look starts over from what's there" "yes" "$([ "$(q "SELECT count(*) FROM learned_names")" -gt 0 ] && echo yes)"
curl -s -o /dev/null -X DELETE "$API/v1/curation/data" -H "$A"
check "deleting what was read deletes what was learned" "0" "$(q "SELECT count(*) FROM learned_names")"
load
check "and leaves what was typed" "Emma's Recital, no album" "$(album 2022-05-07), $(album 2023-05-06)"
check "nothing went wrong on the way" "" "$(grep -i "error" "$ROOT/server.log" | grep -v analyzer | head -3)"
check "a link nobody made opens on nothing" "0" "$(opened "2023-06-10..2023-06-24~0,9223372036854775807,-9223372036854775808" | grep -c "[^0-9]")"
q "DROP TABLE learned_names" >/dev/null; load
check "a database from before still has a page to show" "Emma's Recital" "$(album 2022-05-07)"

echo
echo "smoke-own-words: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
