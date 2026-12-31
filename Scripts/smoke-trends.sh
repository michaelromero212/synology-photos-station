#!/bin/bash
# What the page learns from the years (CURATED-ALBUMS.md, "Trends"): seasons,
# whose house it was, first times, the same people every year, and what the
# owner's hearts say.
#
# What it checks:
#  - a sport's games, a few weeks apart and plainly the same person's, are one
#    album that opens on the games alone; a game somebody named, or one that
#    could be a cousin's, keeps its own;
#  - a name typed on a season is the season's, and one typed on a game before
#    there were seasons is still that game's;
#  - three years of a sport are a card in Over the Years, in place of the
#    weekly one it was;
#  - Thanksgiving at Grandma's says so, by the name in People, and a park or a
#    beach house everyone rents is nobody's;
#  - a baby's first Christmas and first beach day, never those of a child who
#    joined the family later;
#  - the cousins every August, though it's a different thing each time, and a
#    yearly trip says who it's with;
#  - what stopped years ago stops saying "Every March";
#  - an album with the owner's favorites comes ahead of one its size;
#  - none of it changes when every photo is in a shared library too;
#  - turning People off puts every game and every town back.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-trends.sh
#
# Runs its own server on port 8124 against its own database, with no analyzer:
# photos, faces and what the NAS read are written straight into the tables.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_trends; PORT=8124; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/trends"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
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

# Each day is a place, the minutes between its photos, and the photos: what
# the NAS saw in each and who's in it.
cat > "$ROOT/seed.py" <<'PY'
import datetime, hashlib, json, sys, uuid
user, space, idfile = sys.argv[1:4]
people = {  # name, relation, is the owner
    "pat": ("Pat Hale", None, True), "dana": ("Dana Hale", "wife", False),
    "jack": ("Jack Hale", "son", False), "emma": ("Emma Hale", "daughter", False),
    "noah": ("Noah Hale", "son", False),
    "rose": ("Grandma Rose", "grandma", False), "sue": ("Sue Park", "aunt", False),
    "leo": ("Leo Ortiz", "nephew", False),
    "ana": ("Ana Ortiz", "cousin", False), "ben": ("Ben Ortiz", "cousin", False), "cal": ("Cal Ortiz", "cousin", False),
    "kim": ("Kim Lund", "friend", False), "max": ("Max Bell", "friend", False), "ivy": ("Ivy Moss", "friend", False),
}
tags = {
    "soccer": ["soccer"], "baseball": ["baseball"], "basketball": ["basketball"], "game": ["sports"],
    "cookout": ["cookout"], "picnic": ["picnic"], "newborn": ["new_baby"], "beach": ["beach"], "parade": ["parade"],
    "tree": ["christmas"], "table": ["gathering"], "-": [],
}
places = {"home": ("Culpeper", 38.4700, -77.9900), "field": ("Culpeper", 38.5000, -78.0100),
          "park": ("Culpeper", 38.4500, -77.9500), "grandma": ("Warrenton", 38.7100, -77.8000),
          "columbus": ("Columbus", 39.9600, -83.0000), "obx": ("Nags Head", 35.9570, -75.6240),
          "asheville": ("Asheville", 35.5951, -82.5515), "lake": ("Deep Creek Lake", 39.5100, -79.3300)}
days = {}
def day(date, place, photos, gap=5):
    days[date] = (place, photos, gap)
def weeks(start, count, step=7):
    first = datetime.date.fromisoformat(start)
    return [(first + datetime.timedelta(days=step * n)).isoformat() for n in range(count)]
def game(date, sport, who, at="field"):
    day(date, at, ["%s: %s" % (sport, who)] * 4 + [sport + ":"] + ["-: dana"])
def far(date, sport):
    day(date, "field", [sport + ":"] * 5 + ["-:"])

# The library begins well before anyone who arrived in it, mostly at home.
for n, date in enumerate(weeks("2014-02-01", 40, 60)):
    day(date, "home", ["-: pat dana jack"] * 5)
# Soccer: three falls and a spring, one Saturday nobody could be made out, and
# one with only "a game" to go by.
for date in weeks("2021-09-11", 4): game(date, "soccer", "jack")
for date in weeks("2022-04-09", 3): game(date, "soccer", "jack")
for date in weeks("2022-09-10", 4): game(date, "soccer", "jack")
for date in weeks("2023-09-09", 7): game(date, "soccer", "jack")
far("2023-09-23", "soccer")
day("2023-10-04", "field", ["game: jack"] * 5)
day("2023-09-27", "home", ["-: jack"] * 6)      # between two games, and not one
# Basketball over New Year.
for date in ["2022-12-03", "2022-12-10", "2023-01-07", "2023-01-14"]: game(date, "basketball", "emma")
# Baseball in the same weeks as a nephew's.
for date in weeks("2023-04-15", 3, 14): game(date, "baseball", "jack")
for date in ["2023-04-16", "2023-04-30", "2023-05-21"]: game(date, "baseball", "leo")
far("2023-04-22", "baseball")
# A tournament over one weekend isn't a season.
for date in ["2019-06-07", "2019-06-08", "2019-06-09"]: game(date, "soccer", "jack")

# At Grandma's: Thanksgivings, an Easter, a cookout and a quiet week.
for date in ["2021-11-25", "2022-11-24", "2023-11-23"]:
    day(date, "grandma", ["table: rose jack dana", "table: rose emma", "table: jack dana", "table: rose", "-: emma", "table: rose dana"], 40)
day("2022-04-17", "grandma", ["-: rose jack"] * 5, 45)
day("2023-07-22", "grandma", ["cookout: rose jack", "cookout: rose", "cookout: emma dana", "cookout:", "cookout: rose"], 40)
day("2020-11-26", "home", ["table: rose dana jack"] * 3 + ["table: emma"] * 2)
# A park a friend is always at: an hour's picnic, over and over.
for date in ["2021-05-15", "2021-10-16", "2022-05-21", "2022-10-15", "2023-05-20"]:
    day(date, "park", ["picnic: kim dana", "picnic: kim", "picnic: kim jack", "picnic:", "-: dana"], 8)
# Christmas a long way off, at an aunt's, and a week there one June.
for date in ["2021-12-24", "2021-12-25", "2021-12-26", "2022-12-24", "2022-12-25", "2022-12-26"]:
    day(date, "columbus", ["tree: sue jack", "tree: sue emma", "tree: sue", "-: dana", "tree: jack emma"], 45)
for date in ["2023-06-10", "2023-06-11", "2023-06-12"]:
    day(date, "columbus", ["-: sue", "-: sue jack", "-: sue emma", "-:"], 60)
# A beach house every July, with friends who are always along.
for y in (2021, 2022, 2023):
    for d in range(10, 17):
        day("%d-07-%02d" % (y, d), "obx", ["beach: kim max", "beach: max ivy", "beach: ivy kim", "beach: kim max ivy", "beach: jack"], 50)

# A baby, and a boy who joined the family at six.
day("2019-05-10", "home", ["newborn: emma dana"] * 2 + ["newborn: emma"] * 3)
day("2019-08-03", "park", ["beach: emma"] * 4 + ["beach: dana"] * 2)
day("2020-08-01", "park", ["beach: emma"] * 4 + ["beach: dana"] * 2)
day("2019-12-25", "home", ["tree: emma"] * 3 + ["tree: jack dana"] * 3)
day("2020-03-07", "home", ["-: noah"] * 5)
day("2020-12-25", "home", ["tree: noah"] * 3 + ["tree: dana"] * 2)

# The cousins, every August: a yard, a park, a yard.
for date, place in [("2020-08-15", "home"), ("2021-08-14", "park"), ("2022-08-13", "home"), ("2023-08-19", "home")]:
    day(date, place, ["-: ana ben cal", "-: ana ben", "-: ben cal", "-: cal ana jack", "-: dana", "-: emma"])
# A parade every March, until there wasn't.
for date in ["2015-03-14", "2016-03-12", "2017-03-11", "2018-03-10"]: day(date, "park", ["parade: jack"] * 3 + ["parade:"] * 3)
# Two small trips of one size.
for date in ["2023-02-11", "2023-02-12"]: day(date, "asheville", ["-: dana"] * 7)
for date in ["2023-02-25", "2023-02-26"]: day(date, "lake", ["-: dana"] * 6)

ids = {who: str(uuid.uuid5(uuid.NAMESPACE_DNS, who + user)) for who in people}
json.dump(ids, open(idfile, "w"))
sql = []
for who, (name, relation, me) in people.items():
    sql.append("INSERT INTO people (id, user_id, name, named_at, relation, is_me) VALUES ('%s', '%s', '%s', now(), %s, %s);" % (
        ids[who], user, name, "'%s'" % relation if relation else "NULL", str(me).lower()))
for date, (place, photos, gap) in days.items():
    town, lat, lon = places[place]
    for n, photo in enumerate(photos):
        what, _, rest = photo.partition(":")
        faces = rest.split()
        sha = hashlib.sha256(("trends %s %d" % (date, n)).encode()).hexdigest()
        asset = "%s%04d-0000-4000-8000-%012d" % (date.replace("-", "")[2:6], n, int(date.replace("-", "")))
        minutes = 10 * 60 + n * gap
        at = "%s %02d:%02d:00" % (date, minutes // 60, minutes % 60)
        # What a phone gets wrong from one photo to the next.
        off = (n % 3 - 1) * 0.0004
        sql.append("""INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, captured_at,
            captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name)
            VALUES ('%s', '%s', 1000, 'photo', 'image/jpeg', 4000, 3000, '%sZ', 0, '%s', 'Smoke', now(), %f, %f, '%s');
            INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) VALUES ('%s', '%s', '%s');
            INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status)
            VALUES ('%s', '%s', 1, 'smoke', 'done');""" % (asset, sha, at, at, lat + off, lon - off, town, space, asset, user, user, sha))
        for i, face in enumerate(faces):
            box = "{%.3f,0.2,0.2,0.2}" % (0.1 + 0.28 * i)
            sql.append("""INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
                VALUES ('%s', '%s', %d, '%s', '{0.4,0.3,0.6,0.3,0.5,0.4,0.4,0.5,0.6,0.5}', 0.95, 200, 400);
                INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
                VALUES ('%s', '%s', %d, '%s', 'auto', 0.7, '%s');""" % (user, sha, i, box, user, sha, i, ids[face], box))
        sql.append("""INSERT INTO nas_observations (user_id, sha256, labels, people_count, tags, terms, words,
            vocabulary_version, scoring) VALUES ('%s', '%s', '[]', %d, '{%s}', '{%s}', '{}', 8, 'smoke');""" % (
            user, sha, len(faces), ",".join(tags[what]), ",".join(tags[what])))
print("BEGIN;\n" + "\n".join(sql) + "\nCOMMIT;")
PY
sqlfile(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$1" >/dev/null; }
python3 "$ROOT/seed.py" "$U" "$P" "$ROOT/ids.json" > "$ROOT/seed.sql" && sqlfile "$ROOT/seed.sql" || { echo "seeding failed"; exit 1; }
PAGE="$ROOT/page.json"
load(){ curl -s "$API/v1/spaces/$P/collections?date=${1:-2024-01-20}${2:-}" -H "$A" > "$PAGE"; }
# card <list> <key, or how it starts> <field>
card(){ python3 -c '
import json, sys
kind, key, field = sys.argv[2:5]
cards = [c for c in json.load(open(sys.argv[1])).get(kind) or [] if c["key"] == key or c["key"].startswith(key + "..")]
print("no album" if not cards else cards[0].get(field))' "$PAGE" "$1" "$2" "$3"; }
album(){ card allOccasions "$1" "${2:-title}"; }
trip(){ card allTrips "$1" "${2:-title}"; }
titles(){ python3 -c 'import json,sys; print("|".join(c["title"] for c in json.load(open(sys.argv[1]))[sys.argv[2]] or []))' "$PAGE" "$1"; }
yearly(){ python3 -c '
import json, sys
t = next((t for t in json.load(open(sys.argv[1]))["traditions"] if t["id"].startswith(sys.argv[2])), None)
print("no card" if t is None else "|".join(y["title"] for y in t["years"]) if sys.argv[3] == "years" else t.get(sys.argv[3]))' "$PAGE" "$1" "$2"; }
opened(){ curl -s "$API/v1/spaces/$P/collections/items?kind=day&key=$1" -H "$A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["total"])'; }
rename(){ curl -s -o /dev/null -X PUT "$API/v1/spaces/$P/collections/name" -H "$A" -H 'Content-Type: application/json' -d "{\"day\":\"$1\",\"name\":$2,\"everyYear\":$3}"; }
# the first two things a line under a title says
two(){ python3 -c 'print(" · ".join(input().split(" · ")[:2]))'; }
who(){ python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/ids.json" "$1"; }
load

echo "A season is one album"
KEY=$(album 2023-09-09 key)
check "Jack's fall, by its games" "Jack's Soccer Season 2023" "$(album 2023-09-09)"
check "with the Saturday nobody could be made out, and the Wednesday that was only a game" "8 games · September 9 – October 21, 2023" "$(album 2023-09-09 subtitle)"
check "it opens on the games and nothing between them" "$(album 2023-09-09 count) 47" "$(opened "$KEY") $(opened 2023-09-09..2023-10-21 | python3 -c 'print(int(input()) - 6)')"
check "no game is also an album of its own" "no album" "$(album 2023-09-16)"
check "two in one year say which" "Jack's Spring Soccer Season 2022, Jack's Fall Soccer Season 2022" "$(album 2022-04-09), $(album 2022-09-10)"
check "one over New Year says both" "Emma's Basketball Season 2022–23" "$(album 2022-12-03)"
check "a nephew's is his" "Leo's Baseball Season 2023" "$(album 2023-04-16)"
check "a game that could be either's is neither's" "Baseball game in Culpeper" "$(album 2023-04-22)"
check "and not Jack's" "3 games · April 15 – May 13, 2023" "$(album 2023-04-15 subtitle)"
check "one weekend isn't a season" "Jack's Soccer Game" "$(album 2019-06-07)"
check "four of them are a card" "Jack's Soccer Seasons=3 years · 2021–2023" "$(yearly season:soccer title)=$(yearly season:soccer subtitle)"
check "each with its name" "Jack's Soccer Season 2021|Jack's Spring Soccer Season 2022|Jack's Fall Soccer Season 2022|Jack's Soccer Season 2023" "$(yearly season:soccer years)"
check "in place of a weekly one" "no card" "$(yearly event:soccer title)"

echo "A name on a season"
rename 2023-09-09 '"Tigers U10"' false; load
check "typed on its card, it's the season's" "Tigers U10 True $KEY" "$(album 2023-09-09) $(album 2023-09-09 isNamed) $(album 2023-09-09 key)"
check "and it opens on the same games" "$(album 2023-09-09 count)" "$(opened "$KEY")"
q "UPDATE occasion_names SET updated_at = now() - interval '1 year'" >/dev/null; load
check "typed before there were seasons, it's that game's" "Tigers U10 2023-09-09" "$(album 2023-09-09) $(album 2023-09-09 key)"
check "and the season begins a week later" "Jack's Soccer Season 2023, 7 games · September 16 – October 21, 2023" "$(album 2023-09-16), $(album 2023-09-16 subtitle)"
rename 2023-09-09 null false; rename 2023-09-30 '"Hat Trick Day"' false; load
check "a game somebody names is its own" "Hat Trick Day" "$(album 2023-09-30)"
check "and the season goes on without it" "7 games · September 9 – October 21, 2023" "$(album 2023-09-09 subtitle)"
rename 2023-09-30 null false; load
check "taken back, it's what it was" "Jack's Soccer Season 2023 $KEY" "$(album 2023-09-09) $(album 2023-09-09 key)"

echo "Whose house it was"
check "Thanksgiving" "Thanksgiving at Grandma's 2023" "$(album 2023-11-23)"
check "a cookout, with the town under it" "Cookout at Grandma's, July 22, 2023 · Warrenton" "$(album 2023-07-22), $(album 2023-07-22 subtitle | two)"
check "the year it was at home is Thanksgiving at home" "Hale Thanksgiving 2020" "$(album 2020-11-26 | sed 's/^Family /Hale /')"
check "three years in four, so the card says so" "Thanksgiving at Grandma's" "$(yearly holiday:Thanksgiving title)"
has "and so does each year" "Thanksgiving at Grandma's 2021|Thanksgiving at Grandma's 2022" "$(yearly holiday:Thanksgiving years)"
check "a trip over Christmas" "Christmas at Sue's 2022, December 24–26, 2022 · Columbus" "$(trip 2022-12-24), $(trip 2022-12-24 subtitle | two)"
has "any other trip there, under its name" "at Sue's" "$(trip 2023-06-10 subtitle)"
check "a friend's favorite park isn't hers" "Picnic in Culpeper" "$(album 2023-05-20)"
lacks "nor is the beach house they rent" "at " "$(trip 2023-07-10 subtitle)"

echo "The first time"
check "a baby's first Christmas" "Emma's First Christmas" "$(album 2019-12-25)"
check "and her first beach day, with the town under it" "Emma's First Beach Day, August 3, 2019 · Culpeper" "$(album 2019-08-03), $(album 2019-08-03 subtitle | two)"
check "not her second" "Beach day in Culpeper" "$(album 2020-08-01)"
lacks "nor his, who joined them at six" "First" "$(album 2020-12-25)"

echo "The same people every year"
check "the cousins" "With the Cousins=Every August · 4 years · 2020–2023" "$(yearly with:the title)=$(yearly with:the subtitle)"
check "each by its date" "August 15, 2020|August 14, 2021|August 13, 2022|August 19, 2023" "$(yearly with:the years)"
has "a yearly trip says who it's with" "Every July · 3 years · 2021–2023 · with Friends" "$(yearly trip: subtitle)"
check "one card for it, not two" "no card" "$(yearly with:friends title)"
check "what stopped doesn't say when it will be" "4 years · 2015–2018" "$(yearly event:parade subtitle)"

echo "What the owner loves"
# Which of two trips of about one size a row of three has room for, over some
# days: a day either is at the top of the page says nothing.
prefers(){ python3 -c '
import json, sys, urllib.request
api, token, one, other = sys.argv[1:5]
seen = set()
for day in range(1, 25):
    ask = urllib.request.Request("%s?date=2024-01-%02d" % (api, day), headers={"Authorization": "Bearer " + token})
    page = json.load(urllib.request.urlopen(ask))
    if any(one in c["title"] or other in c["title"] for c in page["featured"]): continue
    row = "|".join(c["title"] for c in page["trips"])
    if (one in row) != (other in row): seen.add(one if one in row else other)
print("/".join(sorted(seen)) or "neither")' "$API/v1/spaces/$P/collections" "$T" "$1" "$2"; }
check "a small trip's place on the page goes to the bigger one" "Asheville" "$(prefers Asheville "Deep Creek")"
q "INSERT INTO space_asset_favorites (space_asset_id, user_id) SELECT sa.id, '$U' FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
   WHERE a.local_captured_at::date = '2023-02-25' LIMIT 4" >/dev/null; load
check "until the other has hearts in it, and takes it" "Deep Creek" "$(prefers Asheville "Deep Creek")"
SAME=$(python3 -c 'import json,sys; print([c["key"] for c in json.load(open(sys.argv[1]))["featured"]])' "$PAGE"); load
check "the same row all day" "$SAME" "$(python3 -c 'import json,sys; print([c["key"] for c in json.load(open(sys.argv[1]))["featured"]])' "$PAGE")"

echo "Every photo in a shared library too"
load 2024-01-20 '&family=1&albumRows=1'
whole(){ python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(json.dumps([[(c["key"], c["title"], c.get("subtitle"), c["count"], c["coverAssetIDs"]) for c in d[k] or [] if not c.get("spaceID")]
  for k in ("allTrips", "allOccasions")] + [[(t["title"], t.get("subtitle"), t["count"], [y["title"] for y in t["years"]]) for t in d["traditions"]]]))' "$PAGE"; }
BEFORE=$(whole)
S=$(q "INSERT INTO spaces (kind, name, created_by) VALUES ('shared', 'Family', '$U') RETURNING id")
q "INSERT INTO space_members (space_id, user_id, role) VALUES ('$S', '$U', 'owner') ON CONFLICT DO NOTHING;
   INSERT INTO assets (sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name)
   SELECT sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name FROM assets;
   INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) SELECT '$S', a.id, '$U' FROM assets a
   WHERE NOT EXISTS (SELECT 1 FROM space_assets sa WHERE sa.asset_id = a.id)" >/dev/null
check "each file is in two libraries" "2" "$(q "SELECT max(n) FROM (SELECT count(*) n FROM assets GROUP BY sha256) x")"
load 2024-01-20 '&family=1&albumRows=1'
check "changes nothing on the page" "$BEFORE" "$(whole)"
check "and a season opens on each game once" "$(album 2023-09-09 count)" "$(curl -s "$API/v1/spaces/$P/collections/items?kind=day&key=$KEY&family=1" -H "$A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["total"])')"

echo "People off"
curl -s -o /dev/null -X PUT "$API/v1/curation/settings" -H "$A" -H 'Content-Type: application/json' -d '{"people":false}'; load
check "each game is an album again" "Soccer game in Culpeper" "$(album 2023-09-16)"
check "and Thanksgiving is Thanksgiving" "Thanksgiving 2023" "$(album 2023-11-23)"
check "a season's link from before still opens" "47" "$(opened "$KEY")"

echo
echo "smoke-trends: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
