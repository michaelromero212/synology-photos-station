#!/bin/bash
# Albums that look after themselves (CURATED-ALBUMS.md, "Hands off"): what the
# NAS finds where no phone has looked, the occasions only it can read, names
# that hold, ages from the cakes of several years, who it was with, and covers
# that show both.
#
# What it checks:
#  - a day no phone has looked at gets its event from the NAS, a birthday only
#    with its moment, a holiday stays the holiday, and what a phone has looked
#    at stays the phone's;
#  - a recital, a first day of school or a pumpkin patch, in its season on
#    either side of the equator, and ahead of what the phone made of it;
#  - a phone that looks later and finds nothing doesn't take an album away,
#    and one that finds something else changes it;
#  - a name typed on a trip is the trip's; one for a date every year isn't;
#  - an age takes cakes that agree over the years, needs no relationship, and
#    outweighs one odd cake; never for anyone grown;
#  - three cousins are "the Cousins", with the household left out;
#  - a cover shows the event and somebody the owner knows, in focus;
#  - whose day it was holds steady until the owner says it isn't them;
#  - an event the NAS keeps getting wrong in this library is left out;
#  - turning People off forgets whose day each was, and deleting the AI data
#    forgets the rest.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-hands-off.sh
#
# Runs its own server on port 8122 against its own database, with no analyzer:
# photos, faces and what the NAS read are written straight into the tables, and
# what the phone read is sent as the phone sends it.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_handsoff; PORT=8122; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/hands-off"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/blobroot"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

CODE=$(cli invite | grep "Invite code:" | awk '{print $3}')
read -r T P U <<< "$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
  -d "{\"code\":\"$CODE\",\"displayName\":\"Pat Rivera\",\"deviceName\":\"phone\",\"platform\":\"ios\"}" \
  | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"].lower(),d["user"]["id"].lower())')"
[ -n "$P" ] || { echo "setup failed: no library"; tail -20 "$ROOT/server.log"; exit 1; }
A="Authorization: Bearer $T"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$U'"

# Each day is a list of photos five minutes apart: what it shows, who's in it,
# and what else is so of it. "nas-zoo" is what only the NAS saw, on a photo no
# phone has looked at; "read+nas-zoo" on one the phone looked at and saw
# nothing in; "beach+nas-picnic" is one reading each. After the people, "=5"
# is a 5 written on the cake, "good" a photo the phone rated well, "soft" one
# out of focus. "?" is a face the NAS has no one for.
cat > "$ROOT/seed.py" <<'PY'
import hashlib, json, sys, uuid
user, space, observations, idfile = sys.argv[1:5]
people = {  # name, relation, is the owner
    "emma": ("Emma Hale", "daughter", False), "jack": ("Jack Hale", "son", False),
    "noah": ("Noah Hale", "son", False), "dana": ("Dana Hale", "wife", False),
    "pat": ("Pat Hale", None, True), "mia": ("Mia Lund", None, False),
    "leo": ("Leo Ortiz", "nephew", False), "kim": ("Kim Park", "friend", False),
    "ana": ("Ana Ortiz", "cousin", False), "ben": ("Ben Ortiz", "cousin", False),
    "cal": ("Cal Ortiz", "cousin", False),
}
phone = {
    "candles": {"birthday_cake": 0.92, "candle": 0.6}, "cake": {"birthday_cake": 0.92}, "beach": {"beach": 0.9},
    "concert": {"concert": 0.9}, "wedding": {"wedding": 0.5}, "costume": {"costume": 0.8}, "museum": {"museum": 0.9},
}
nas = {  # what the NAS tagged it, and how surely there's a cake in it
    "nas-candles": ["birthday", "birthday_moment"], "nas-cake": ["birthday"], "nas-soccer": ["soccer"],
    "nas-zoo": ["zoo"], "nas-bowling": ["bowling"], "nas-school": ["first_day_of_school"],
    "nas-recital": ["recital"], "nas-pumpkins": ["pumpkin_patch"], "nas-cookout": ["cookout"],
    "nas-baptism": ["baptism"], "nas-newborn": ["new_baby"], "nas-nothing": [],
}
places = {"home": ("Culpeper", 38.47, -77.99), "sydney": ("Sydney", -33.87, 151.21),
          "lake": ("Deep Creek Lake", 39.51, -79.33), "town": ("Asheville", 35.59, -82.55)}
H = "home"
days = {
    # Before anyone was born, so whoever turns up later arrived
    "2014-02-01": (H, ["read: pat", "read: dana", "read: emma", "read: jack"]),
    # What no phone has looked at
    "2015-05-09": (H, ["nas-soccer: jack"] * 4 + ["nas-soccer:"] + ["nas-nothing: dana"] * 2),
    "2015-06-06": (H, ["nas-cake: jack"] * 3 + ["nas-nothing: dana"] * 3),
    "2015-06-13": (H, ["nas-candles: jack"] * 3 + ["nas-nothing: dana"] * 3),
    "2015-12-25": (H, ["nas-soccer: jack"] * 5),
    "2015-07-11": (H, ["beach:"] * 3 + ["nas-zoo: ? good", "nas-zoo: emma soft", "nas-zoo: emma", "nas-zoo:"] + ["nas-zoo: ?"] * 3),
    "2015-08-08": (H, ["nas-zoo: emma"] * 5),
    "2016-08-13": (H, ["read+nas-bowling: dana"] * 4 + ["read: dana"] * 2),
    # What only the NAS can read
    "2016-08-24": (H, ["read+nas-school: emma"] * 3 + ["read: dana"] * 2),
    "2016-03-09": (H, ["read+nas-school: emma"] * 3 + ["read: dana"] * 2),
    "2019-01-29": ("sydney", ["read+nas-school: ?"] * 3 + ["read:"] * 2),
    "2016-05-21": (H, ["concert+nas-recital: emma"] * 4 + ["concert: dana"] * 2),
    "2016-10-08": (H, ["read+nas-pumpkins: dana"] * 4 + ["read:"] * 2),
    "2016-10-22": (H, ["costume:"] * 5),
    "2016-07-30": (H, ["beach+nas-cookout:"] * 4 + ["read:"] * 2),
    "2016-09-17": (H, ["read+nas-cookout:"] * 4 + ["read:"] * 2),
    "2016-09-10": (H, ["wedding+nas-baptism: ?"] * 3 + ["read+nas-baptism: ?"] * 2 + ["read:"]),
    "2017-02-03": (H, ["read+nas-newborn: noah dana"] * 2 + ["read+nas-newborn: noah"] * 2 + ["read: dana"] * 2),
    # A number that goes up by one each year, in a single photo of each cake
    "2018-04-14": (H, ["candles: mia =4"] + ["candles: mia"] * 2 + ["read: dana"]),
    "2019-04-13": (H, ["candles: mia =5"] + ["candles: mia"] * 2 + ["read: dana"]),
    "2021-04-17": (H, ["candles: mia =7"] + ["candles: mia"] * 2 + ["read: dana"]),
    "2022-04-16": (H, ["candles: mia"] * 3 + ["read: dana"]),
    # Two years aren't enough for a friend
    "2018-06-16": (H, ["candles: kim =6"] + ["candles: kim"] * 2 + ["read: dana"]),
    "2019-06-15": (H, ["candles: kim =7"] + ["candles: kim"] * 2 + ["read: dana"]),
    # Three agree on a nephew, against one year's street number
    "2018-09-08": (H, ["candles: leo =3"] + ["candles: leo"] * 2 + ["read: dana"]),
    "2019-09-07": (H, ["candles: leo =4"] + ["candles: leo"] * 2 + ["read: dana"]),
    "2020-09-12": (H, ["candles: leo =12"] * 2 + ["candles: leo"] + ["read: jack"]),
    "2021-09-11": (H, ["candles: leo =6"] + ["candles: leo"] * 2 + ["read: dana"]),
    # Never a wife's, whatever is on them
    "2018-11-10": (H, ["candles: dana =8"] * 2 + ["candles: dana"] + ["read: emma"]),
    "2019-11-09": (H, ["candles: dana =9"] * 2 + ["candles: dana"] + ["read: emma"]),
    "2020-11-14": (H, ["candles: dana =10"] * 2 + ["candles: dana"] + ["read: emma"]),
    # Trips
    "2020-07-10": ("lake", ["read: emma ana", "read: ana ben", "read: ben cal", "read: cal emma", "read: dana ana", "read: dana ben"]),
    "2020-07-11": ("lake", ["read: emma cal", "read: ana ben", "read: ben cal", "read: cal jack", "read: dana ana", "read: emma"]),
    "2020-07-12": ("lake", ["read: good", "read:"]),
    "2021-06-19": ("town", ["read: jack", "read: jack good", "read:", "read:", "read:", "read:"]),
    "2021-06-20": ("town", ["read:"] * 6),
    # Whose, held to
    "2022-01-15": (H, ["candles: jack"] * 2 + ["candles: jack emma"] + ["read: dana"]),
}
ids = {who: str(uuid.uuid5(uuid.NAMESPACE_DNS, who + user)) for who in people}
json.dump(ids, open(idfile, "w"))
sql, sent, written = [], [], []
for who, (name, relation, me) in people.items():
    sql.append("INSERT INTO people (id, user_id, name, named_at, relation, is_me) VALUES ('%s', '%s', '%s', now(), %s, %s);" % (
        ids[who], user, name, "'%s'" % relation if relation else "NULL", str(me).lower()))
for day, (place, photos) in days.items():
    town, lat, lon = places[place]
    for n, photo in enumerate(photos):
        what, _, rest = photo.partition(":")
        words = rest.split()
        faces = [w for w in words if w in people or w == "?"]
        numbers = [int(w[1:]) for w in words if w.startswith("=")]
        sha = hashlib.sha256(("hands-off %s %d" % (day, n)).encode()).hexdigest()
        asset = "%s%04d-0000-4000-8000-%012d" % (day.replace("-", "")[2:6], n, int(day.replace("-", "")))
        at = "%s 1%d:%02d:00" % (day, 2 + n * 5 // 60, n * 5 % 60)
        sql.append("""INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, captured_at,
            captured_tz_off, local_captured_at, camera_make, derived_at, lat, lon, place_name)
            VALUES ('%s', '%s', 1000, 'photo', 'image/jpeg', 4000, 3000, '%sZ', 0, '%s', 'Smoke', now(), %f, %f, '%s');
            INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) VALUES ('%s', '%s', '%s');
            INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status)
            VALUES ('%s', '%s', 1, 'smoke', 'done');""" % (asset, sha, at, at, lat, lon, town, space, asset, user, user, sha))
        for i, face in enumerate(faces):
            box = "{%.3f,0.2,0.2,0.2}" % (0.2 + 0.35 * i)
            sql.append("""INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
                VALUES ('%s', '%s', %d, '%s', '{0.4,0.3,0.6,0.3,0.5,0.4,0.4,0.5,0.6,0.5}', 0.95, 200, %d);""" % (
                user, sha, i, box, 10 if "soft" in words else 400))
            if face != "?":
                sql.append("""INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
                    VALUES ('%s', '%s', %d, '%s', 'auto', 0.7, '%s');""" % (user, sha, i, ids[face], box))
        seen = [part for part in what.split("+")]
        tags = [t for part in seen for t in nas.get(part, [])]
        sql.append("""INSERT INTO nas_observations (user_id, sha256, labels, people_count, tags, terms, words,
            vocabulary_version, scoring) VALUES ('%s', '%s', '[{"id": "birthday_cake", "confidence": %.1f}]', %d,
            '{%s}', '{%s}', '{}', 8, 'smoke');""" % (
            user, sha, 0.9 if "birthday" in tags else 0.0, len(faces), ",".join(tags), ",".join(t for t in tags if "moment" not in t)))
        byPhone = [part for part in seen if not part.startswith("nas-")]
        if byPhone:
            sent.append({"assetID": asset, "isUtility": False, "aesthetic": 0.8 if "good" in words else 0.0,
                         "labels": [{"id": k, "confidence": v} for k, v in phone.get(byPhone[0], {"table": 0.5}).items()],
                         "peopleCount": min(len(faces), 2), "animalCount": 0})
        if numbers:
            written.append("UPDATE media_observations SET written = '{%s}', written_version = 1 WHERE sha256 = '%s';" % (
                ",".join(map(str, numbers)), sha))
json.dump({"analysisVersion": 1, "modelVersion": "smoke", "observations": sent}, open(observations, "w"))
open(observations + ".sql", "w").write("\n".join(written))
print("BEGIN;\n" + "\n".join(sql) + "\nCOMMIT;")
PY
sqlfile(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$1" >/dev/null; }
python3 "$ROOT/seed.py" "$U" "$P" "$ROOT/observations.json" "$ROOT/ids.json" > "$ROOT/seed.sql" && sqlfile "$ROOT/seed.sql" \
  || { echo "seeding failed"; exit 1; }
curl -s -o /dev/null -X POST "$API/v1/spaces/$P/curation/observations" -H "$A" -H 'Content-Type: application/json' -d "@$ROOT/observations.json"
sqlfile "$ROOT/observations.json.sql"
who(){ python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/ids.json" "$1"; }
PAGE="$ROOT/page.json"
load(){ curl -s "$API/v1/spaces/$P/collections?date=2024-01-10" -H "$A" > "$PAGE"; }
# card <list> <key> <field> → an album or a trip: its title, its subtitle, or
# the number of the photo that leads its cover, counted from its day's first
card(){ python3 -c '
import json, sys
kind, key, field = sys.argv[2:5]
card = next((c for c in json.load(open(sys.argv[1])).get(kind) or [] if c["key"] == key or c["key"].startswith(key + "..")), None)
cover = card and card["coverAssetIDs"][0]
print("no album" if card is None else "%s #%d" % (cover[-8:], int(cover[4:8])) if field == "cover" else card.get(field))' "$PAGE" "$1" "$2" "$3"; }
album(){ card allOccasions "$1" "${2:-title}"; }
trip(){ card allTrips "$1" "${2:-title}"; }
opened(){ curl -s "$API/v1/spaces/$P/collections/items?kind=day&key=$1" -H "$A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["total"])'; }
rename(){ curl -s -o /dev/null -X PUT "$API/v1/spaces/$P/collections/name" -H "$A" -H 'Content-Type: application/json' -d "{\"day\":\"$1\",\"name\":$2,\"everyYear\":$3}"; }
# looks <day> <label>: the phone gets to a day it hadn't, and sees that
looks(){ python3 - "$1" "$2" "$ROOT/seed.sql" <<'PY' > "$ROOT/later.json"
import json, re, sys
day, label, seed = sys.argv[1:4]
ids = sorted(set(re.findall(r"INSERT INTO assets[^;]*?VALUES \('([0-9a-f-]{36})'[^;]*?'%s " % day, open(seed).read(), re.S)))
print(json.dumps({"analysisVersion": 1, "modelVersion": "smoke", "observations": [
    {"assetID": i, "labels": [{"id": label, "confidence": 0.9}], "aesthetic": 0.0, "isUtility": False,
     "peopleCount": 1, "animalCount": 0} for i in ids]}))
PY
curl -s -o /dev/null -X POST "$API/v1/spaces/$P/curation/observations" -H "$A" -H 'Content-Type: application/json' -d "@$ROOT/later.json"; }
load

echo "Where no phone has looked"
check "the NAS saw a game, and whose" "Jack's Soccer Game" "$(album 2015-05-09)"
check "opened, it holds what its card counts" "$(album 2015-05-09 count)" "$(opened 2015-05-09)"
check "a cake alone isn't a birthday" "no album" "$(album 2015-06-06)"
check "the candles are" "Jack's Birthday" "$(album 2015-06-13)"
check "Christmas is Christmas, whatever was played" "Hale Christmas 2015" "$(album 2015-12-25 | sed 's/^Christmas/Hale Christmas/')"
check "a day the phone barely started is the NAS's" "A day at the zoo in Culpeper" "$(album 2015-07-11)"
check "one the phone has looked at is the phone's" "no album" "$(album 2016-08-13)"

echo "What only the NAS can read"
check "the first day of school, hers" "Emma's First Day of School" "$(album 2016-08-24)"
check "not in March" "no album" "$(album 2016-03-09)"
check "in January, in Sydney" "First day of school in Sydney" "$(album 2019-01-29)"
check "a recital, not the concert the phone called it" "Emma's Recital" "$(album 2016-05-21)"
check "a pumpkin patch" "Pumpkin patch in Culpeper" "$(album 2016-10-08)"
check "costumes the week before Halloween" "Halloween fun in Culpeper" "$(album 2016-10-22)"
check "lunch on the beach is a beach day" "Beach day in Culpeper" "$(album 2016-07-30)"
check "and a cookout where it was nothing else" "Cookout in Culpeper" "$(album 2016-09-17)"
check "a baptism, not the wedding it looked like" "Baptism in Culpeper" "$(album 2016-09-10)"
check "a new baby, by the name the owner gave" "Welcoming Noah" "$(album 2017-02-03)"

echo "How old, by the cakes of several years"
check "a 4, a 5 and a 7, a year apart each: born in 2014" "Celebrating Mia's 4th Birthday, Celebrating Mia's 5th Birthday, Celebrating Mia's 7th Birthday" \
  "$(album 2018-04-14), $(album 2019-04-13), $(album 2021-04-17)"
check "so she turned 8 the year nobody photographed it" "Celebrating Mia's 8th Birthday" "$(album 2022-04-16)"
check "two years aren't enough for a friend" "Kim's Birthday" "$(album 2019-06-15)"
check "three years outweigh one odd number" "Celebrating Leo's 5th Birthday" "$(album 2020-09-12)"
check "never for someone grown" "Dana's Birthday" "$(album 2020-11-14)"

echo "Who it was with"
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac; }
has "three cousins, with the household left out" "with the Cousins" "$(trip 2020-07-10 subtitle)"

echo "What a cover shows"
check "the zoo, somebody the owner knows, and in focus" "20150711 #5" "$(album 2015-07-11 cover)"
check "a trip's own people, not the drive home" "20210619 #1" "$(trip 2021-06-19 cover)"

echo "A trip keeps the name it's given"
WAS=$(trip 2020-07-10); rename 2020-07-10 '"Cousins Week"' false; rename 2021-06-19 '"Dad'"'"'s birthday"' true; load
check "typed on its card" "Cousins Week True" "$(trip 2020-07-10) $(trip 2020-07-10 isNamed)"
check "a date named for every year isn't the trip's name" "False" "$(trip 2021-06-19 isNamed)"
rename 2020-07-10 null false; load
check "taken back, it's what it was" "$WAS False" "$(trip 2020-07-10) $(trip 2020-07-10 isNamed)"

echo "When the phone gets to it"
looks 2015-05-09 table; looks 2015-08-08 museum; load
check "it finds nothing, and the album stays" "Jack's Soccer Game" "$(album 2015-05-09)"
check "whole" "$(album 2015-05-09 count)" "$(opened 2015-05-09)"
check "it finds something else, and that's what it was" "Museum visit in Culpeper" "$(album 2015-08-08)"

echo "Whose it was holds steady"
check "plainly his" "Jack's Birthday" "$(album 2022-01-15)"
q "INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
   SELECT '$U', sha256, 7, '{0.6,0.2,0.2,0.2}', '{0.4,0.3,0.6,0.3,0.5,0.4,0.4,0.5,0.6,0.5}', 0.95, 200, 400 FROM assets
   WHERE local_captured_at::date = '2022-01-15' AND EXTRACT(minute FROM local_captured_at) <= 5;
   INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
   SELECT '$U', sha256, 7, '$(who emma)', 'auto', 0.6, '{0.6,0.2,0.2,0.2}' FROM assets
   WHERE local_captured_at::date = '2022-01-15' AND EXTRACT(minute FROM local_captured_at) <= 5" >/dev/null
load
check "his sister found beside him in two more changes nothing" "Jack's Birthday" "$(album 2022-01-15)"
q "UPDATE person_faces SET state = 'rejected' WHERE person_id = '$(who jack)' AND sha256 IN (SELECT sha256 FROM assets WHERE local_captured_at::date = '2022-01-15')" >/dev/null
load
check "the owner says it isn't him: it's hers" "Emma's Birthday" "$(album 2022-01-15)"

echo "What it keeps getting wrong"
CHECKS=$(cli analysis self-check "Pat Rivera")
has "the check says how each event did" "Bowling: 1, 1, on" "$CHECKS"
q "UPDATE users SET self_checks = '{\"event:zoo\": {\"state\": \"off\", \"checked\": 9, \"wrong\": 9, \"at\": \"2024-01-01T00:00:00Z\"},
   \"event:first_day_of_school\": {\"state\": \"strict\", \"checked\": 40, \"wrong\": 0, \"at\": \"2024-01-01T00:00:00Z\"}}'" >/dev/null
load
check "an event that's off isn't found by the NAS alone" "no album" "$(album 2015-07-11)"
check "a strict one needs twice as much" "no album" "$(album 2016-08-24)"
check "what the phone sees is untouched" "Museum visit in Culpeper" "$(album 2015-08-08)"

echo "Forgetting"
q "UPDATE users SET self_checks = self_checks || '{\"ages\": {\"state\": \"on\", \"checked\": 40, \"wrong\": 0, \"at\": \"2024-01-01T00:00:00Z\"}}'" >/dev/null
kept(){ q "SELECT (SELECT count(*) > 0 FROM curated_albums WHERE user_id = '$U' AND whose <> '{}') || ' ' ||
  (SELECT self_checks ? 'ages' FROM users WHERE id = '$U') || ' ' || (SELECT self_checks ? 'event:zoo' FROM users WHERE id = '$U')"; }
check "whose day it was, and how each rule did" "true true true" "$(kept)"
curl -s -o /dev/null -X PUT "$API/v1/curation/settings" -H "$A" -H 'Content-Type: application/json' -d '{"people":false}'; load
check "People off forgets who, and not what the days were" "false false true" "$(kept)"
check "a birthday is a birthday, and nobody's" "Birthday party in Culpeper" "$(album 2022-01-15)"
curl -s -o /dev/null -X DELETE "$API/v1/curation/data" -H "$A"
check "Delete AI Data forgets it all" "false false false" "$(kept)"

echo
echo "smoke-hands-off: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
