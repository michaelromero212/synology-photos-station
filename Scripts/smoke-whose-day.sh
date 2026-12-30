#!/bin/bash
# Whose day it was (NAS-ANALYSIS.md, "Named for who it was"): a birthday party
# is named for whoever's behind the cake, a graduation for whoever's in the
# cap and gown, a wedding for the couple, and nothing is guessed at.
#
# What it checks:
#  - someone alone at the candles outweighs someone beside them, and a parent
#    whose face is twice a child's isn't nearer the camera than the child;
#  - twins, a friend with no name behind the cake, a stranger's party, and an
#    owner leaning in leave a party unnamed; the owner's own is named;
#  - a birthday known from other years settles a party that isn't plain, and
#    keeps a child off their grandfather's;
#  - a party only the NAS recognized is one when it saw the moment, and its
#    album holds what its card counts; a cake on a table isn't one;
#  - graduations, weddings and games by the photos that show them;
#  - covers show the moment, and a moment isn't something to search for.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-whose-day.sh
#
# Runs its own server on port 8116 against its own database, with no analyzer:
# photos, faces and what the NAS read are written straight into the tables, and
# what the phone read is sent as the phone sends it.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_whoseday; PORT=8116; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/whoseday"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs"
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

# Each day is a list of photos five minutes apart. A photo is what it shows
# and who's in it: "candles: emma jack" is the cake with its candles lit and
# both of them, as near as each other; "dana*2" takes up twice as much of the
# photo; "?" is a face the NAS has no one for, and "jack?" one it would ask
# about. What only the NAS saw is
# "nas-candles".
cat > "$ROOT/seed.py" <<'PY'
import hashlib, json, sys, uuid
user, space, observations = sys.argv[1:4]
people = {  # name, relation, is the owner
    "emma": ("Emma Hale", "daughter", False), "jack": ("Jack Hale", "son", False),
    "finn": ("Finn Hale", "son", False), "owen": ("Owen Hale", "son", False),
    "dana": ("Dana Hale", "wife", False), "walt": ("Walt Hale", "grandpa", False),
    "rose": ("Rose Hale", "grandma", False), "pat": ("Pat Rivera", None, True),
    "sam": ("Sam Ortiz", "friend", False), "alex": ("Alex Kim", "friend", False),
    "kid": (None, None, False),  # known again from photo to photo, never named
}
phone = {
    "candles": {"birthday_cake": 0.92, "candle": 0.6}, "cake": {"birthday_cake": 0.92},
    "gown": {"graduation": 0.9}, "ceremony": {"graduation": 0.4},
    "dress": {"wedding_dress": 0.9}, "wedding": {"wedding": 0.45},
    "soccer": {"soccer": 0.8},
}
nas = {  # what the NAS tagged it, and whether there's surely a cake in it
    "nas-candles": (["birthday", "birthday_moment"], 0.9), "nas-cake": (["birthday"], 0.9),
    "nas-presents": (["birthday", "birthday_moment"], 0.1),
}
days = {
    # Whose cake
    "2020-01-11": ["candles: emma jack"] * 3 + ["candles: jack", "party: emma", "party: dana"],
    "2020-01-18": ["candles: finn owen"] * 3 + ["party: finn", "party: owen"],
    "2020-01-25": ["candles: finn owen"] * 3 + ["candles: finn"] * 2 + ["candles: owen"],
    "2020-02-08": ["candles: jack dana*2"] * 4 + ["party: dana"] * 3,
    "2020-02-15": ["candles: rose"] * 2 + ["candles: rose emma"] * 2 + ["party: emma"] * 3,
    "2020-02-22": ["candles: kid"] * 3 + ["cake: kid emma"] * 2 + ["party: emma"],
    "2020-03-07": ["candles: kid pat"] * 3 + ["party: kid", "party: pat"],
    "2020-03-14": ["candles: ? pat"] * 3 + ["party: pat"] * 2,
    "2020-03-21": ["candles: sam", "party: sam", "party: sam", "party: dana", "cake:"],
    "2020-03-28": ["candles: sam", "party: dana", "party: dana", "party: sam", "cake:"],
    "2022-03-05": ["candles: ?"] * 3 + ["candles: ? owen"] * 2 + ["party: owen"] * 4,
    "2022-04-02": ["candles: jack?"] * 3 + ["candles: jack"] * 2 + ["party: dana"] * 2,
    # The owner's own, every August
    "2019-08-02": ["candles: pat"] * 2 + ["party: dana"] * 3,
    "2020-08-01": ["candles: pat dana"] * 2 + ["candles: pat"] + ["party: dana"] * 3,
    "2021-07-31": ["candles: pat"] * 2 + ["party: dana"] * 3,
    # Emma's, every May, and then a year that isn't plain
    "2021-05-08": ["candles: emma"] * 3 + ["party: jack"],
    "2022-05-14": ["candles: emma"] * 3 + ["party: jack"],
    "2023-05-13": ["candles: emma jack"] * 3 + ["party: jack"] * 2,
    # So this one, with her on his lap, is Walt's; and the last one, where
    # nobody's in a photo of the cake, isn't hers though she's in the rest
    "2023-11-04": ["candles: walt emma"] * 3 + ["cake: emma"] + ["party: emma"] * 2,
    "2023-11-18": ["cake:"] * 2 + ["party: emma"] * 4,
    # Side by side at one of theirs; and photos of her, him in two of them
    "2022-08-20": ["candles: emma jack"] * 3 + ["party: emma"] * 2,
    "2022-10-01": ["candles: emma jack"] * 2 + ["candles: emma"] * 2 + ["party: dana"] * 2,
    # What the phone missed
    "2023-06-03": ["nas-candles: jack"] * 3 + ["party: dana"] * 3,
    "2023-06-10": ["nas-cake: jack"] * 3 + ["party: dana"] * 3,
    "2022-12-28": ["nas-presents: jack"] * 3 + ["party: dana"] * 3,
    # Graduations
    "2023-06-17": ["gown: emma"] * 2 + ["ceremony: emma dana", "party: dana", "party: dana", "party: dana"],
    "2023-06-24": ["gown: emma jack"] * 3 + ["party: dana"],
    "2022-06-11": ["gown: ?"] * 2 + ["ceremony: emma", "party: emma", "party: emma", "party: emma"],
    # Weddings
    "2023-09-02": ["dress: sam alex"] * 2 + ["dress: alex", "wedding: dana", "wedding: dana jack", "party: jack"],
    "2023-09-16": ["wedding: dana jack"] * 3 + ["dress: ? ?", "party: jack"],
    "2022-09-10": ["dress: ? ?"] * 3 + ["dress: dana sam"] * 2,
    # A game
    "2023-10-07": ["soccer: jack"] * 3 + ["soccer:"] + ["party: dana"] * 4,
}
ids = {who: str(uuid.uuid4()) for who in people}
sql, sent = [], []
for who, (name, relation, me) in people.items():
    sql.append("INSERT INTO people (id, user_id, name, named_at, relation, is_me) VALUES ('%s', '%s', %s, %s, %s, %s);" % (
        ids[who], user, "'%s'" % name if name else "NULL", "now()" if name else "NULL",
        "'%s'" % relation if relation else "NULL", str(me).lower()))
for day, photos in days.items():
    for n, photo in enumerate(photos):
        what, _, who = photo.partition(":")
        sha = hashlib.sha256(("whose-day %s %d" % (day, n)).encode()).hexdigest()
        # The id says which photo of its day it is, so a cover can be asked
        # what it shows.
        asset = "%s%04d-0000-4000-8000-%012d" % (day.replace("-", "")[2:6], n, int(day.replace("-", "")))
        at = "%s 1%d:%02d:00" % (day, 4 + n * 5 // 60, n * 5 % 60)
        sql.append("""INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, captured_at,
            captured_tz_off, local_captured_at, camera_make, derived_at)
            VALUES ('%s', '%s', 1000, 'photo', 'image/jpeg', 4000, 3000, '%sZ', 0, '%s', 'Smoke', now());
            INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) VALUES ('%s', '%s', '%s');
            INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status)
            VALUES ('%s', '%s', 1, 'smoke', 'done');""" % (asset, sha, at, at, space, asset, user, user, sha))
        faces = who.split()
        for i, face in enumerate(faces):
            face, _, size = face.partition("*")
            side = 0.2 * float(size or 1) ** 0.5
            box = "{%.3f,0.2,%.3f,%.3f}" % (0.05 + 0.45 * i, side, side)
            sql.append("""INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
                VALUES ('%s', '%s', %d, '%s', '{0.4,0.3,0.6,0.3,0.5,0.4,0.4,0.5,0.6,0.5}', 0.95, 200, 100);""" % (user, sha, i, box))
            if face != "?":
                sql.append("""INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
                    VALUES ('%s', '%s', %d, '%s', '%s', 0.45, '%s');""" % (
                    user, sha, i, ids[face.rstrip("?")], "suggested" if face.endswith("?") else "auto", box))
        if what in nas:
            tags, cake = "{%s}" % ",".join(nas[what][0]), nas[what][1]
            sql.append("""INSERT INTO nas_observations (user_id, sha256, labels, people_count, tags, terms, words,
                vocabulary_version, scoring) VALUES ('%s', '%s', '[{"id": "birthday_cake", "confidence": %.1f}]', %d,
                '%s', '{birthday}', '{birthday}', 7, 'smoke');""" % (user, sha, cake, len(faces), tags))
        labels = phone.get(what, {"people": 0.8} if faces else {"table": 0.5})
        # The day's other photos are the better ones, so a cover that shows
        # the moment was chosen for it.
        sent.append({"assetID": asset, "labels": [{"id": k, "confidence": v} for k, v in labels.items()],
                     "aesthetic": 0.6 if what == "party" else 0.2, "isUtility": False,
                     "peopleCount": len(faces), "animalCount": 0})
json.dump({"analysisVersion": 1, "modelVersion": "smoke", "observations": sent}, open(observations, "w"))
print("BEGIN;\n" + "\n".join(sql) + "\nCOMMIT;")
PY
python3 "$ROOT/seed.py" "$U" "$P" "$ROOT/observations.json" > "$ROOT/seed.sql" \
  && psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$ROOT/seed.sql" >/dev/null \
  || { echo "seeding failed"; exit 1; }
curl -s -o /dev/null -X POST "$API/v1/spaces/$P/curation/observations" -H "$A" -H 'Content-Type: application/json' -d "@$ROOT/observations.json"
check "the phone's reading is in" "$(q "SELECT count(*) FROM assets")" "$(q "SELECT count(*) FROM media_observations")"
PAGE="$ROOT/page.json"; curl -s "$API/v1/spaces/$P/collections?date=2024-01-10" -H "$A" > "$PAGE"
# album <day> <field> → the day's album: its title, count, or the number of
# the photo that leads its cover, in the order they're listed above
album(){ python3 -c '
import json, sys
day, field = sys.argv[2:4]
card = next((c for c in json.load(open(sys.argv[1])).get("allOccasions") or [] if c["key"] == day), None)
print("no album" if card is None else int(card["coverAssetIDs"][0][4:8]) if field == "cover" else card[field])' "$PAGE" "$1" "${2:-title}"; }

echo "Whose cake it was"
check "alone behind the candles once, and beside his sister the rest: his" "Jack's Birthday" "$(album 2020-01-11)"
check "always side by side: nobody's, rather than a guess" "Birthday party" "$(album 2020-01-18)"
check "twins, each with candles of their own: nobody's" "Birthday party" "$(album 2020-01-25)"
check "a mother's face twice as big as his doesn't make it hers" "Jack's Birthday" "$(album 2020-02-08)"
check "a grandmother alone at her cake, a grandchild beside her in half" "Rose's Birthday" "$(album 2020-02-15)"
check "someone the owner hasn't named behind it: not whoever looks on" "Birthday party" "$(album 2020-02-22)"
check "a friend's party: not the owner's child, in most of the day's photos" "Birthday party" "$(album 2022-03-05)"
check "looking down at the candles, he's no stranger" "Jack's Birthday" "$(album 2022-04-02)"
check "one photo at the candles, of whoever the day's photos are most of" "Sam's Birthday" "$(album 2020-03-21)"
check "but not where they aren't" "Birthday party" "$(album 2020-03-28)"

echo "The owner's own"
check "alone at the cake" "Pat's Birthday" "$(album 2019-08-02)"
check "beside a child with no name, it isn't the owner's" "Birthday party" "$(album 2020-03-07)"
check "nor beside a face the NAS doesn't know" "Birthday party" "$(album 2020-03-14)"
yearly(){ python3 -c '
import json, sys
print(",".join(t["title"] for t in json.load(open(sys.argv[1])).get("traditions") or [] if sys.argv[2] in t["title"]))' "$PAGE" "$1"; }
check "and comes round Over the Years" "Pat's Birthday" "$(yearly Pat)"

echo "When their birthday is"
check "plainly hers, two years running" "Emma's Birthday Emma's Birthday" "$(album 2021-05-08) $(album 2022-05-14)"
check "so hers a third, when it isn't plain" "Emma's Birthday" "$(album 2023-05-13)"
check "and not hers in November, on her grandfather's lap" "Walt's Birthday" "$(album 2023-11-04)"
check "beside her brother at a cake in August: his" "Jack's Birthday" "$(album 2022-08-20)"
check "but where most of its photos are of her, nobody's" "Birthday party" "$(album 2022-10-01)"
check "nor where the cake was photographed alone and she's in the rest" "Birthday party" "$(album 2023-11-18)"

echo "What only the NAS saw"
check "the candles, three times: a birthday, and whose" "Jack's Birthday" "$(album 2023-06-03)"
check "opened, the album holds what its card counts" "$(album 2023-06-03 count)" \
  "$(curl -s "$API/v1/spaces/$P/collections/items?kind=day&key=2023-06-03" -H "$A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["total"])')"
check "a cake, and never the moment: not one" "0" "$(album 2023-06-10 | grep -c irthday)"
check "presents and no cake, three days after Christmas: not one" "0" "$(album 2022-12-28 | grep -c irthday)"

echo "Graduations, weddings and games"
check "whoever's in the cap and gown, not whoever's in the most photos" "Emma's Graduation" "$(album 2023-06-17)"
check "two of them together: nobody's" "Graduation" "$(album 2023-06-24)"
check "nor at a stranger's, whoever's in the rest" "Graduation" "$(album 2022-06-11)"
check "the two alone together in the photos of the dress" "Alex & Sam's Wedding" "$(album 2023-09-02)"
check "never two guests" "Wedding" "$(album 2023-09-16)"
check "nor two guests in front of a stranger's dress" "Wedding" "$(album 2022-09-10)"
check "whose game, by the photos of it" "Jack's Soccer Game" "$(album 2023-10-07)"

echo "What a cover shows"
check "him at the candles, over better photos" "3" "$(album 2020-01-11 cover)"
check "her in the cap and gown" "yes" "$([ "$(album 2023-06-17 cover)" -le 1 ] && echo yes || echo no)"
check "the candles, when it names nobody" "yes" "$([ "$(album 2020-01-18 cover)" -le 2 ] && echo yes || echo no)"

echo "A moment is the server's own word"
check "it's kept beside the day's tags" "yes" "$(q "SELECT CASE WHEN count(*) > 0 THEN 'yes' ELSE 'no' END FROM media_observations WHERE 'birthday_moment' = ANY(tags)")"
check "and never searched for" "0" "$(q "SELECT count(*) FROM media_observations WHERE array_to_string(terms || words, ' ') LIKE '%moment%'")"

echo
echo "smoke-whose-day: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
