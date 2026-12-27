#!/bin/bash
# The family's photos in your albums (CURATED-ALBUMS.md §12). With `family=1`
# on the Albums page, an album's items and the People pages, your albums are
# filled from the shared libraries and shared albums you're in, the family's
# own trips and occasions are found in them, and People count every library
# you're in. Without it every answer is what it always was.
#
# What it checks:
#  - old requests: no `family=1`, no `shared` row, no `spaceID` on a card,
#    and counts are your own photos alone;
#  - your trip takes in a shared library's photos the same days within 50 km
#    of its away photos, and a shared album's too; never one at home, one
#    far off, one with no place, or a copy of your own file; items come in
#    time order each with its own `spaceID`, covers stay yours, and
#    highlights come from your own photos with the whole as `total`;
#  - your occasion takes a shared photo within a kilometer and, on an event
#    day, 90 minutes, and leaves out one 5 km off, and one an evening later;
#  - the "From Family Shared" row: a trip someone else took, a wedding, a
#    Christmas that looks like one; never a pool day, a hike, a Christmas
#    with no tree, an ordinary weekend at the photographer's own home, or a
#    trip you have an album of; subtitles lead with who took the photos;
#  - a shared trip is its photos away from home, in one place: another
#    person's photos at home that week aren't in it, two places on the same
#    days are two cards, and one you were at is yours instead;
#  - you were there: a photo of yours near it, or your "This is me" face in
#    it (with People on) moves it from the row into Trips or Holidays &
#    Occasions with its library's `spaceID`, and opens with your photos too;
#  - someone outside the library sees none of it, and leaving a library
#    takes its row and its photos out on the next request;
#  - People across libraries: a person's count, page and questions include
#    the family's photos, the count and the list agree, "Who's in this
#    photo" and face pictures work in a library you're in, only on your own
#    rows, and a stranger or an older app gets a 404;
#  - shared items and highlights agree across viewers;
#  - a shared library's own page is the same with or without `family=1`.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-family-curation.sh
#   KEEP_DB=framestation_familysim ./Scripts/smoke-family-curation.sh
#
# Runs its own server on port 8114 against its own database and blob store,
# with no analyzer: what the NAS would have read in the family's photos
# (their scenes, the faces in them) is written straight into the tables, as
# smoke-people.sh does for the faces. The photos are rows with places and
# times, except three made of noise and uploaded for the face pictures.
#
# With KEEP_DB set, a run that passes leaves a copy of the finished database
# under that name, for a look in a simulator.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_familycuration; PORT=8114; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/familycuration"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs" "$ROOT/files"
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
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
start_server(){
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 &
  SERVER=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
  curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }
}
SERVER=
# The log stays for a look after a failure; the files made for the run go.
trap '[ -n "$SERVER" ] && { kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; }; rm -rf "$ROOT/files" "$ROOT/blobroot"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
start_server

# ---------------------------------------------------------------------------
# Reading the answers. One small script, so each check is a line.
cat > "$ROOT/t.py" <<'PY'
import sys, json
d = json.load(sys.stdin)
cmd = sys.argv[1]
def own(d):
    return (d.get("allTrips") or []) + (d.get("allOccasions") or [])
def row(d):
    return [c for r in (d.get("shared") or []) for c in r["cards"]]
def walk(x, f):
    if isinstance(x, dict):
        f(x)
        for v in x.values(): walk(v, f)
    elif isinstance(x, list):
        for v in x: walk(v, f)
if cmd == "card":      # card <own|row> <key> → count|spaceID|title|subtitle|covers
    cards = own(d) if sys.argv[2] == "own" else row(d)
    hit = next((c for c in cards if c["key"] == sys.argv[3]), None)
    print("NONE" if hit is None else "%s|%s|%s|%s|%s" % (
        hit["count"], (hit.get("spaceID") or "None").lower(), hit["title"], hit.get("subtitle") or "",
        ",".join(x.lower() for x in (hit.get("coverAssetIDs") or []))))
elif cmd == "christmas":
    years = [y for t in d.get("traditions") or [] if t["id"] == "holiday:Christmas" for y in t["years"]]
    for cards in (years, d.get("allOccasions") or [], d.get("wideDays") or []):
        for c in cards:
            if c["key"].startswith(("2026-12-24", "2026-12-25")):
                print(c["key"], c["title"], c["count"], c.get("spaceID"), c.get("tradition"))
elif cmd == "keys":    # keys <own|row> → every key, comma separated
    print(",".join(c["key"] for c in (own(d) if sys.argv[2] == "own" else row(d))))
elif cmd == "spaces":  # how many nodes anywhere carry a spaceID
    n = [0]
    def f(x):
        if "spaceID" in x and x["spaceID"] is not None: n[0] += 1
    walk(d, f); print(n[0])
elif cmd == "rows":    # the From rows: name:spaceID
    print(",".join("%s:%s" % (r["name"], r["spaceID"].lower()) for r in (d.get("shared") or [])))
elif cmd == "items":   # items → assetID spaceID, one a line, in answer order
    for i in d["items"]: print(i["assetID"].lower(), i["spaceID"].lower())
elif cmd == "person":  # person <name> → photoCount|questions
    p = next((p for p in d["people"] if p.get("name") == sys.argv[2]), None)
    print("NONE" if p is None else "%s|%s" % (p["photoCount"], p["questions"]))
elif cmd == "asked":   # asked → assetID spaceID, one a line
    for s in d["suggestions"]: print(s["assetID"].lower(), (s.get("spaceID") or "").lower())
elif cmd == "faces":   # faces → the names, left to right
    print(",".join(str(f.get("name")) for f in d["faces"]))
PY
T="python3 $ROOT/t.py"

# ---------------------------------------------------------------------------
# People: Pat is you. Morgan and Lorie are family; Sam isn't.
newuser(){ local c; c=$(cli invite | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"$1-phone\",\"platform\":\"ios\"}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"].lower(),d["user"]["id"].lower())'; }
read -r TP PP UP <<< "$(newuser "Pat Rivera")"
read -r TM PM UM <<< "$(newuser "Morgan Hale")"
read -r TL PL UL <<< "$(newuser "Lorie Hale")"
read -r TS PS US <<< "$(newuser "Sam Ortiz")"
AP="Authorization: Bearer $TP"; AM="Authorization: Bearer $TM"
AL="Authorization: Bearer $TL"; AS="Authorization: Bearer $TS"
# Fail loudly here rather than reporting thirty confusing 404s downstream.
[ -n "$PP" ] && [ -n "$PM" ] && [ -n "$PL" ] && [ -n "$PS" ] || { echo "setup failed: no library"; tail -20 "$ROOT/server.log"; exit 1; }
# Morgan makes Family Shared and puts Pat and Lorie in it.
FS=$(curl -s -X POST "$API/v1/spaces" -H "$AM" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$UP\",\"$UL\"]}" | jq '["id"].lower()')
# And a shared album with Pat, which is a library of its own.
ALBUM=$(curl -s -X POST "$API/v1/albums" -H "$AM" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Beach friends\",\"memberIDs\":[\"$UP\"],\"spaceAssetIDs\":[]}" | jq '["id"]')
ALB=$(q "SELECT space_id FROM albums WHERE id = '$ALBUM'")
[ -n "$FS" ] && [ -n "$ALB" ] || { echo "setup failed: no shared library"; tail -20 "$ROOT/server.log"; exit 1; }
check "Pat, Morgan and Lorie are in Family Shared" "3" "$(q "SELECT count(*) FROM space_members WHERE space_id = '$FS'")"
check "Pat is in the shared album" "1" "$(q "SELECT count(*) FROM space_members WHERE space_id = '$ALB' AND user_id = '$UP'")"

# ---------------------------------------------------------------------------
# Photos, as rows. photo <name> <library> <by> <when> [lat lon place [file]]
# makes the asset and its placement; a name's id is $A_<name>, its placement
# $S_<name>, its file's SHA-256 $H_<name>. A file given as the last word is
# the same bytes as that photo's: a copy. Written by `flush`.
SQLF="$ROOT/seed.sql"; : > "$SQLF"
uid(){ uuidgen | tr 'A-Z' 'a-z'; }
photo(){
  local name=$1 space=$2 by=$3 when=$4 lat=${5:-NULL} lon=${6:-NULL} place=${7:-} from=${8:-$1}
  local a s sha at="${4/ /T}"
  a=$(uid); s=$(uid)
  local ref="H_$from"
  if [ "$from" = "$name" ]; then sha=$(printf %s "family-curation-$name" | shasum -a 256 | awk '{print $1}')
  else sha="${!ref}"; fi
  printf -v "A_$name" %s "$a"; printf -v "S_$name" %s "$s"; printf -v "H_$name" %s "$sha"
  [ -n "$place" ] && place="'$place'" || place=NULL
  cat >> "$SQLF" <<SQL
INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off,
                    lat, lon, place_name, local_captured_at, camera_make, derived_at)
VALUES ('$a', '$sha', 1000, 'photo', 'image/jpeg', 4000, 3000, '${at}Z', 0,
        $lat, $lon, $place, '$when', 'Smoke', now());
INSERT INTO space_assets (id, space_id, asset_id, uploaded_by_user_id)
VALUES ('$s', '$space', '$a', '$by');
SQL
}
flush(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$SQLF" >/dev/null || { echo "seeding failed"; exit 1; }; : > "$SQLF"; }
id(){ local v="A_$1"; echo "${!v}"; }
sha(){ local v="H_$1"; echo "${!v}"; }
# The NAS's reading of a photo, for Pat: tags as the viewer's analysis of a
# file in the family's library. see <name> <tag…>
# analyzed <user> <name>: the NAS has looked at the file for them, which every
# reading of it hangs on.
analyzed(){ echo "INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status)
        VALUES ('$1', '$(sha "$2")', 1, 'smoke', 'done') ON CONFLICT DO NOTHING;" >> "$SQLF"; }
see(){ local name=$1 tags; shift; tags=$(printf '"%s",' "$@"); tags="{${tags%,}}"
  analyzed "$UP" "$name"
  echo "INSERT INTO nas_observations (user_id, sha256, labels, tags, vocabulary_version, scoring)
        VALUES ('$UP', '$(sha "$name")', '[]', '$tags', 6, 'smoke') ON CONFLICT DO NOTHING;" >> "$SQLF"; }
# A face the NAS found, and whose it is: face <user> <name> <ordinal> [person state]
face(){ local who=$1 name=$2 ord=$3
  analyzed "$who" "$name"
  echo "INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
        VALUES ('$who', '$(sha "$name")', $ord, '{0.4,0.3,0.15,0.2}',
                '{0.43,0.36,0.47,0.36,0.45,0.4,0.43,0.43,0.47,0.43}', 0.95, 120, 50)
        ON CONFLICT DO NOTHING;" >> "$SQLF"
  if [ -n "${4:-}" ]; then
    echo "INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
          VALUES ('$who', '$(sha "$name")', $ord, '$4', '${5:-auto}', $([ "${5:-auto}" = suggested ] && echo 0.45 || echo NULL),
                  '{0.4,0.3,0.15,0.2}');" >> "$SQLF"
  fi; }

CUL="38.4716 -77.9967 Culpeper,_Virginia"     # Pat's home
WAR="38.7135 -77.7953 Warrenton,_Virginia"    # Morgan's
TUC="32.2226 -110.9747 Tucson,_Arizona"       # Lorie's, far away
DUCK="36.1668 -75.7518 Duck,_North_Carolina"
BAR="44.3876 -68.2039 Bar_Harbor,_Maine"
# "Culpeper,_Virginia" → "Culpeper, Virginia"
plain(){ echo "${1//_/ }"; }
# putc <name> <library> <by> <when> "<lat> <lon> <place>" [file]: a photo at one of
# the places above, a copy of another photo's file where one is named.
putc(){ local name=$1 space=$2 by=$3 when=$4 place=$5 copy=${6:-$1}; set -- $place; photo "$name" "$space" "$by" "$when" "$1" "$2" "$(plain "$3")" "$copy"; }

# Every home has a busiest place: where most of someone's own library is.
for d in $(seq 1 28); do putc "ph$d" "$PP" "$UP" "2024-02-$(printf %02d $d) 12:00:00" "$CUL"; done
putc ph29 "$PP" "$UP" "2024-04-02 12:00:00" "$CUL"; putc ph30 "$PP" "$UP" "2024-04-03 12:00:00" "$CUL"
for d in $(seq 1 8); do putc "mh$d" "$PM" "$UM" "2024-02-$(printf %02d $d) 12:00:00" "$WAR"; done
for d in $(seq 1 8); do putc "lh$d" "$PL" "$UL" "2024-02-$(printf %02d $d) 12:00:00" "$TUC"; done
for d in $(seq 1 15); do putc "sh$d" "$PS" "$US" "2024-02-$(printf %02d $d) 12:00:00" "$CUL"; done

echo "Setting the scene"
# 1. Pat's beach week at Duck, July 10-14, three photos a day.
for d in 10 11 12 13 14; do
  putc "pd_${d}_a" "$PP" "$UP" "2025-07-$d 09:00:00" "$DUCK"
  putc "pd_${d}_b" "$PP" "$UP" "2025-07-$d 14:00:00" "$DUCK"
  putc "pd_${d}_c" "$PP" "$UP" "2025-07-$d 18:00:00" "$DUCK"
done
# Sam went the same week, and is in nothing of the family's.
for d in 10 11 12 13 14; do
  putc "sd_${d}_a" "$PS" "$US" "2025-07-$d 09:00:00" "$DUCK"
  putc "sd_${d}_b" "$PS" "$US" "2025-07-$d 14:00:00" "$DUCK"
done
# What Morgan put in Family Shared those days: four within 50 km, one at home,
# one far off, one with no place, a copy of Pat's own file.
putc m_k1 "$FS" "$UM" "2025-07-11 10:15:00" "36.0646 -75.7054 Kitty_Hawk,_North_Carolina"
putc m_k2 "$FS" "$UM" "2025-07-12 11:20:00" "35.9574 -75.6241 Nags_Head,_North_Carolina"
putc m_k3 "$FS" "$UM" "2025-07-12 16:40:00" "36.0646 -75.7054 Kitty_Hawk,_North_Carolina"
putc m_k4 "$FS" "$UM" "2025-07-13 09:05:00" "$DUCK"
putc m_home "$FS" "$UM" "2025-07-12 08:00:00" "$WAR"
putc m_far "$FS" "$UM" "2025-07-11 13:00:00" "37.6 -77.0 Tappahannock,_Virginia"
photo m_noloc "$FS" "$UM" "2025-07-12 12:00:00"
putc m_dup "$FS" "$UM" "2025-07-12 14:00:00" "$DUCK" pd_12_b
# And one in a shared album, taken the same afternoon at the beach.
putc a_alb "$ALB" "$UM" "2025-07-13 15:30:00" "36.17 -75.75 Duck,_North_Carolina"

# 2. Pat's daughter's birthday at home, March 16 2024, and what Morgan took.
for t in 1400 1420 1435 1450 1510; do putc "pt$t" "$PP" "$UP" "2024-03-16 ${t:0:2}:${t:2:2}:00" "$CUL"; done
putc m_party_ok "$FS" "$UM" "2024-03-16 15:40:00" "38.4720 -77.9970 Culpeper,_Virginia"
putc m_party_far "$FS" "$UM" "2024-03-16 14:30:00" "38.5166 -77.9967 Culpeper,_Virginia"
putc m_party_late "$FS" "$UM" "2024-03-16 19:10:00" "38.4780 -77.9967 Culpeper,_Virginia"

# 3. Lorie's week in Maine, August 5-10, ten photos; and Morgan at home.
i=0; for d in 05 06 07 09 10; do for h in 10 15; do i=$((i+1))
  putc "l_m$i" "$FS" "$UL" "2025-08-$d $h:0$((i % 10)):00" "$BAR"; done; done
for d in 05 06 07 08 09 10; do putc "m_aug$d" "$FS" "$UM" "2025-08-$d 12:30:00" "$WAR"; done
# Lorie's ordinary weekend at home, a pool day and a hike, a wedding, two
# Christmases, a Thanksgiving.
for h in 10 12 15; do putc "l_w1_$h" "$FS" "$UL" "2025-09-06 $h:05:00" "$TUC"; putc "l_w2_$h" "$FS" "$UL" "2025-09-07 $h:05:00" "$TUC"; done
for i in 1 2 3 4 5 6; do putc "m_pool$i" "$FS" "$UM" "2025-06-14 1$i:00:00" "$WAR"; done
for i in 1 2 3 4 5 6; do putc "l_hike$i" "$FS" "$UL" "2025-06-21 0$((i+5)):30:00" "$TUC"; done
for i in 1 2 3 4 5; do putc "m_wed$i" "$FS" "$UM" "2025-10-11 1$((i+4)):00:00" "32.7765 -79.9311 Charleston,_South_Carolina"; done
for i in 1 2 3; do putc "l_wed$i" "$FS" "$UL" "2025-10-11 1$((i+4)):30:00" "32.7765 -79.9311 Charleston,_South_Carolina"; done
for i in 1 2 3 4; do putc "m_xm23_$i" "$FS" "$UM" "2023-12-25 1$i:00:00" "$WAR"; putc "m_xm24_$i" "$FS" "$UM" "2024-12-25 1$i:00:00" "$WAR"; done
for i in 1 2 3 4 5; do putc "m_tg$i" "$FS" "$UM" "2025-11-27 1$i:00:00" "$WAR"; done

# 4. Morgan in North Carolina and Lorie in Maine the same five days in November.
i=0; for d in 20 21 22 23 24; do for h in 10 15; do i=$((i+1))
  putc "m_nc$i" "$FS" "$UM" "2025-11-$d $h:0$((i % 10)):00" "$DUCK"
  putc "l_me$i" "$FS" "$UL" "2025-11-$d $h:1$((i % 10)):00" "$BAR"; done; done

# 5. Faces: Emma in three of Pat's own photos.
for i in 1 2 3; do putc "pe$i" "$PP" "$UP" "2024-05-1$i 12:00:00" "$CUL"; done
# Morgan's own people, whom Pat's answers must never touch.
flush

# What the NAS read of the family's photos, for Pat.
for i in 1 2 3 4 5 6; do see "m_pool$i" pool outdoor; see "l_hike$i" hiking outdoor; done
for i in 1 2 3 4 5; do see "m_wed$i" wedding; done; for i in 1 2 3; do see "l_wed$i" wedding; done
for i in 1 2 3 4; do see "m_xm23_$i" christmas indoor; see "m_xm24_$i" indoor; done
for i in 1 2 3 4 5; do see "m_tg$i" gathering meal; done
flush

# Pat's party, as his phone saw it: a cake in the middle three.
CAKE='[{"id":"birthday_cake","confidence":0.92},{"id":"candle","confidence":0.6},{"id":"outdoor","confidence":0.7}]'
SKY='[{"id":"sky","confidence":0.9},{"id":"outdoor","confidence":0.8}]'
observe(){ curl -s -X POST "$API/v1/spaces/$PP/curation/observations" -H "$AP" -H 'Content-Type: application/json' \
    -d "{\"analysisVersion\":1,\"modelVersion\":\"smoke\",\"observations\":[{\"assetID\":\"$(id $1)\",\"labels\":$2,\"aesthetic\":0.4,\"isUtility\":false,\"peopleCount\":0,\"animalCount\":0}]}" | jq '["accepted"]'; }
for n in pt1400 pt1510; do observe $n "$SKY" >/dev/null; done
for n in pt1420 pt1435 pt1450; do observe $n "$CAKE" >/dev/null; done
# The beach week's, so its highlights can be chosen: a collection is chosen
# from only once half of it has been seen.
for d in 10 11 12 13 14; do for x in a b c; do observe "pd_${d}_$x" "$SKY" >/dev/null; done; done
check "the party's and the beach week's photos are seen" "20" "$(q "SELECT count(*) FROM media_observations WHERE user_id = '$UP'")"

# Three photos Morgan really uploaded, for the faces' pictures: Emma in two,
# and a face only like hers.
upload(){
  local f="$ROOT/files/$1.jpg" SHA SZ UPL
  vips gaussnoise "$ROOT/files/n.v" "$2" 480 >/dev/null 2>&1; vips copy "$ROOT/files/n.v" "$f" >/dev/null 2>&1
  SHA=$(shasum -a 256 "$f" | awk '{print $1}'); SZ=$(stat -f%z "$f")
  UPL=$(curl -s -X POST "$API/v1/uploads/probe" -H "$AM" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$FS\",\"sha256\":\"$SHA\",\"byteSize\":$SZ,\"filename\":\"$1.jpg\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$UPL/chunk/0" -H "$AM" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$UPL/commit" -H "$AM" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$FS\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$2,\"height\":480,\"capturedAt\":\"$3\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false,\"latitude\":38.7135,\"longitude\":-77.7953}" | jq '["assetID"]'
}
for n in e1:641:2025-09-20 e2:642:2025-09-21 q1:643:2025-09-22; do
  IFS=: read -r name w day <<< "$n"
  a=$(upload "$name" "$w" "${day}T12:00:00Z")
  [ -n "$a" ] && [ "$a" != None ] || { echo "setup failed: upload"; tail -20 "$ROOT/server.log"; exit 1; }
  a=$(echo "$a" | tr A-Z a-z)
  printf -v "A_$name" %s "$a"
  printf -v "S_$name" %s "$(q "SELECT id FROM space_assets WHERE asset_id = '$a' AND space_id = '$FS'")"
  printf -v "H_$name" %s "$(q "SELECT sha256 FROM assets WHERE id = '$a'")"
done
q "UPDATE assets SET place_name = 'Warrenton, Virginia' WHERE id IN ('$A_e1', '$A_e2', '$A_q1')" >/dev/null

# Emma, named in Pat's library; her faces in her own photos and in two of
# Morgan's, and a question about her in a third. Morgan's own "Mom" is in the
# same photos.
EMMA=$(uid); MOMP=$(uid); PATP=$(uid)
cat >> "$SQLF" <<SQL
INSERT INTO people (id, user_id, name, named_at) VALUES ('$EMMA', '$UP', 'Emma', now());
INSERT INTO people (id, user_id, name, named_at) VALUES ('$MOMP', '$UM', 'Mom', now());
INSERT INTO people (id, user_id, is_me) VALUES ('$PATP', '$UP', true);
SQL
for n in pe1 pe2 pe3 e1 e2; do face "$UP" $n 0 "$EMMA"; done
face "$UP" q1 0 "$EMMA" suggested
for n in e1 e2 q1; do face "$UM" $n 0 "$MOMP"; done
# Pat's own face in two of the Thanksgiving photos.
for n in m_tg1 m_tg2; do face "$UP" $n 0 "$PATP"; done
# A face no one has said who it is, in a photo of the family's.
face "$UP" m_pool1 0
flush
MORGANS=$(q "SELECT count(*) || ':' || count(DISTINCT sha256) FROM person_faces WHERE user_id = '$UM'")
check "Morgan has three faces of his own" "3:3" "$MORGANS"

# ---------------------------------------------------------------------------
# Asking. page <auth> <space> [family] → the Albums page in $ROOT/page.json.
page(){ curl -s "$API/v1/spaces/$2/collections?date=2026-12-17${3:+&family=1}" -H "$1" > "$ROOT/page.json"; }
own_card(){ $T card own "$1" < "$ROOT/page.json"; }
row_card(){ $T card row "$1" < "$ROOT/page.json"; }
field(){ echo "$1" | awk -F'|' -v n="$2" '{print $n}'; }
# opened <auth> <space> <kind> <key> [more query] → the album's answer, in $ROOT/items.json
opened(){ curl -s -G "$API/v1/spaces/$2/collections/items" -H "$1" --data-urlencode "kind=$3" --data-urlencode "key=$4" ${5:+--data-urlencode "$5"} ${6:+--data-urlencode "$6"} > "$ROOT/items.json"; }
item_ids(){ $T items < "$ROOT/items.json" | awk '{print $1}'; }
# names of the items, by the photos above, in answer order
item_names(){ local out="" id n; for id in $(item_ids); do
    for v in $(compgen -A variable A_); do [ "${!v}" = "$id" ] && { n=${v#A_}; break; }; done
    out="$out ${n:-?}"; n=""; done; echo "${out# }"; }
item_names_in(){ local out="" id n; for id in $($T items < "$ROOT/items.json" | awk -v s="$1" '$2 == s {print $1}'); do
    for v in $(compgen -A variable A_); do [ "${!v}" = "$id" ] && { n=${v#A_}; break; }; done
    out="$out ${n:-?}"; n=""; done; echo "${out# }"; }
space_of(){ $T items < "$ROOT/items.json" | awk -v a="$1" '$1 == a {print $2}'; }
total(){ jq '["total"]' < "$ROOT/items.json"; }
# inside <ids, comma separated> <ids, space separated> → yes if every one is among them
inside(){ python3 -c "import sys; a={x.lower() for x in sys.argv[1].split(',') if x}; b=set(sys.argv[2].lower().split()); print('yes' if a and a <= b else 'no')" "$1" "$2"; }
DUCKKEY=2025-07-10..2025-07-14
MAINEKEY="2025-08-05..2025-08-10@44.39,-68.20"
NOVNC="2025-11-20..2025-11-24@36.17,-75.75"
NOVME="2025-11-20..2025-11-24@44.39,-68.20"

# ---------------------------------------------------------------------------
echo "Old requests are unchanged"
page "$AP" "$PP"
check "the page has no shared row" "None" "$(jq '.get("shared")' < "$ROOT/page.json")"
check "no card says where its photos are" "0" "$($T spaces < "$ROOT/page.json")"
check "the beach week is Pat's fifteen photos" "15" "$(field "$(own_card $DUCKKEY)" 1)"
check "and the party his five" "5" "$(field "$(own_card 2024-03-16)" 1)"
opened "$AP" "$PP" trip $DUCKKEY
check "opening the week gives those fifteen" "15" "$(total)"
check "all in his own library" "15" "$($T items < "$ROOT/items.json" | awk -v p="$PP" '$2 == p' | wc -l | tr -d ' ')"
opened "$AP" "$PP" day 2024-03-16
check "the party opens on its five" "5" "$(total)"
opened "$AP" "$PP" trip $DUCKKEY "highlights=10"
check "highlights are ten of his own fifteen" "10:15" "$($T items < "$ROOT/items.json" | wc -l | tr -d ' '):$(total)"

# ---------------------------------------------------------------------------
echo "Your trip takes in the family's photos"
page "$AP" "$PP" 1
BEACH=$(own_card $DUCKKEY)
check "the beach week counts Pat's fifteen and the five near it" "20" "$(field "$BEACH" 1)"
check "it's still Pat's own card" "none" "$(field "$BEACH" 2)"
COVERS=$(field "$BEACH" 5)
MINEIDS=""; for d in 10 11 12 13 14; do MINEIDS="$MINEIDS $(id pd_${d}_a) $(id pd_${d}_b) $(id pd_${d}_c)"; done
check "its covers are his own photos" "yes" "$(inside "$COVERS" "$MINEIDS")"
opened "$AP" "$PP" trip $DUCKKEY "family=1"
check "opened, it holds the fifteen and the five" "20" "$(total)"
check "in the order they were taken, and each file once" \
  "pd_10_a pd_10_b pd_10_c pd_11_a m_k1 pd_11_b pd_11_c pd_12_a m_k2 pd_12_b m_k3 pd_12_c pd_13_a m_k4 pd_13_b a_alb pd_13_c pd_14_a pd_14_b pd_14_c" "$(item_names)"
check "his own come from his library" "$PP" "$(space_of "$(id pd_11_a)")"
check "Morgan's from Family Shared" "$FS" "$(space_of "$(id m_k2)")"
check "the one from the shared album says so" "$ALB" "$(space_of "$(id a_alb)")"
ITEMS=$(item_ids | tr '\n' ' ')
lacks "not his photo at home that day" "$(id m_home)" "$ITEMS"
lacks "not the one 200 km away" "$(id m_far)" "$ITEMS"
lacks "not the one with no place" "$(id m_noloc)" "$ITEMS"
lacks "nor Family Shared's copy of Pat's own photo" "$(id m_dup)" "$ITEMS"
has "his copy of it is there once" "$(id pd_12_b)" "$ITEMS"
opened "$AP" "$PP" trip $DUCKKEY "family=1" "highlights=10"
check "highlights are ten of his own, out of the whole twenty" "10:20" "$($T items < "$ROOT/items.json" | wc -l | tr -d ' '):$(total)"
check "all of them his" "10" "$($T items < "$ROOT/items.json" | awk -v p="$PP" '$2 == p' | wc -l | tr -d ' ')"
page "$AP" "$PP"
check "without family=1 it's the fifteen again" "15" "$(field "$(own_card $DUCKKEY)" 1)"
opened "$AP" "$PP" trip $DUCKKEY
check "and opens on the fifteen" "15" "$(total)"

# ---------------------------------------------------------------------------
echo "Your occasion takes in the party's photos"
page "$AP" "$PP" 1
check "the birthday party is five and the one nearby" "6" "$(field "$(own_card 2024-03-16)" 1)"
has "and is a birthday party" "Birthday" "$(field "$(own_card 2024-03-16)" 3)"
opened "$AP" "$PP" day 2024-03-16 "family=1"
check "opened, it holds six" "6" "$(total)"
IDS=$(item_ids | tr '\n' ' ')
has "with the photo a few steps away, half an hour on" "$(id m_party_ok)" "$IDS"
lacks "not the one 5 km away" "$(id m_party_far)" "$IDS"
lacks "nor the one a kilometer off, hours later" "$(id m_party_late)" "$IDS"
check "that one is Morgan's, in Family Shared" "$FS" "$(space_of "$(id m_party_ok)")"
check "last, as it was taken last" "m_party_ok" "$(item_names | awk '{print $NF}')"
opened "$AP" "$PP" day 2024-03-16
check "without family=1 the party is five" "5" "$(total)"

# ---------------------------------------------------------------------------
echo "From Family Shared"
page "$AP" "$PP" 1
check "one row, named for the library" "Family Shared:$FS" "$($T rows < "$ROOT/page.json")"
ROWKEYS=$($T keys row < "$ROOT/page.json")
MAINE=$(row_card "$MAINEKEY")
check "Lorie's week in Maine is in it" "10" "$(field "$MAINE" 1)"
check "with its library for a spaceID" "$FS" "$(field "$MAINE" 2)"
check "its subtitle leads with her" "Lorie" "$(field "$MAINE" 4 | awk -F' · ' '{print $1}')"
has "and it's named for where she went" "Bar Harbor" "$(field "$MAINE" 3)"
WED=$(row_card 2025-10-11)
has "the wedding you weren't at is in it" "Wedding" "$(field "$WED" 3)"
check "led by the two who took its photos" "Morgan and Lorie" "$(field "$WED" 4 | awk -F' · ' '{print $1}')"
check "all eight photos" "8" "$(field "$WED" 1)"
XMAS=$(row_card 2023-12-25)
has "a Christmas with a tree is in it" "Christmas" "$(field "$XMAS" 3)"
has "titled with its place" "Warrenton" "$(field "$XMAS" 3)"
lacks "a Christmas with no tree isn't" "2024-12-25" "$ROWKEYS"
lacks "nor a pool day" "2025-06-14" "$ROWKEYS"
lacks "nor a hike" "2025-06-21" "$ROWKEYS"
lacks "nor Lorie's weekend at her own home" "2025-09-0" "$ROWKEYS"
lacks "nor Morgan's weeks at home, which aren't trips" "2025-08-05..2025-08-10," "$ROWKEYS,"
lacks "nor the beach week Pat has an album of" "2025-07-1" "$ROWKEYS"
check "none of those is one of Pat's own albums either" "NONE" "$(own_card 2025-06-14)"
check "no pool day among his own" "NONE" "$(own_card 2025-06-21)"
has "Thanksgiving, with people at a table, is in it" "Thanksgiving" "$(field "$(row_card 2025-11-27)" 3)"
check "led by Morgan" "Morgan" "$(field "$(row_card 2025-11-27)" 4 | awk -F' · ' '{print $1}')"
check "none of the row is in Pat's own list" "NONE" "$(own_card "$MAINEKEY")"

echo "Only the photos away from home"
check "Morgan's week at home isn't in Lorie's card" "10" "$(field "$MAINE" 1)"
LORIES=""; for i in 1 2 3 4 5 6 7 8 9 10; do LORIES="$LORIES $(id l_m$i)"; done
check "its covers are hers" "yes" "$(inside "$(field "$MAINE" 5)" "$LORIES")"
opened "$AP" "$FS" trip "$MAINEKEY" "family=1"
check "opened, it's her ten photos" "10" "$(total)"
check "all hers, in order" "l_m1 l_m2 l_m3 l_m4 l_m5 l_m6 l_m7 l_m8 l_m9 l_m10" "$(item_names)"
check "each in Family Shared" "10" "$($T items < "$ROOT/items.json" | awk -v f="$FS" '$2 == f' | wc -l | tr -d ' ')"
lacks "none of Morgan's at home" "$(id m_aug07)" "$(item_ids | tr '\n' ' ')"

echo "Two places on the same days"
check "Morgan in North Carolina is a card" "10" "$(field "$(row_card "$NOVNC")" 1)"
check "Lorie in Maine is another" "10" "$(field "$(row_card "$NOVME")" 1)"
check "led by each of them" "Morgan:Lorie" "$(field "$(row_card "$NOVNC")" 4 | awk -F' · ' '{print $1}'):$(field "$(row_card "$NOVME")" 4 | awk -F' · ' '{print $1}')"
opened "$AP" "$FS" trip "$NOVNC" "family=1"
check "his opens on his ten" "10:m_nc1" "$(total):$(item_names | awk '{print $1}')"
check "and none of hers" "0" "$(item_names | tr ' ' '\n' | grep -c '^l_me')"
# Pat was in North Carolina that week after all.
for d in 20 21 22 23 24; do
  putc "pn_${d}_a" "$PP" "$UP" "2025-11-$d 09:00:00" "$DUCK"; putc "pn_${d}_b" "$PP" "$UP" "2025-11-$d 14:00:00" "$DUCK"; done
flush
page "$AP" "$PP" 1
NOVKEY=2025-11-20..2025-11-24
check "Morgan's North Carolina is no longer a card of its own" "NONE" "$(row_card "$NOVNC")"
check "Lorie's Maine still is" "10" "$(field "$(row_card "$NOVME")" 1)"
check "Pat's own week there takes in Morgan's ten" "20" "$(field "$(own_card $NOVKEY)" 1)"
opened "$AP" "$PP" trip $NOVKEY "family=1"
check "and opens on all twenty" "20" "$(total)"
check "ten of them Morgan's" "10" "$($T items < "$ROOT/items.json" | awk -v f="$FS" '$2 == f' | wc -l | tr -d ' ')"

# ---------------------------------------------------------------------------
echo "You were there"
check "before, Lorie's August is in the row" "10" "$(field "$(row_card "$MAINEKEY")" 1)"
# One photo of Pat's, at Bar Harbor, on the third day.
putc p_maine "$PP" "$UP" "2025-08-07 12:30:00" "$BAR"; flush
page "$AP" "$PP" 1
check "its card has left the row" "NONE" "$(row_card "$MAINEKEY")"
JOINED=$(own_card "$MAINEKEY")
check "it's among Pat's trips, with Lorie's ten and his one" "11" "$(field "$JOINED" 1)"
check "and says where it was found" "$FS" "$(field "$JOINED" 2)"
opened "$AP" "$FS" trip "$MAINEKEY" "family=1"
check "it opens on hers and his" "11" "$(total)"
check "in order, his in the middle" "yes" "$(item_names | tr ' ' '\n' | grep -n p_maine | cut -d: -f1 | awk '{print ($1 > 1 && $1 < 11) ? "yes" : "no"}')"
check "his photo is in his own library" "$PP" "$(space_of "$(id p_maine)")"
check "hers in Family Shared" "$FS" "$(space_of "$(id l_m3)")"
check "Pat's own list doesn't count his one photo as a trip" "NONE" "$(own_card 2025-08-07)"

echo "Your face in the family's photos"
page "$AP" "$PP" 1
check "Thanksgiving is in the row with People off" "5" "$(field "$(row_card 2025-11-27)" 1)"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$UP'" >/dev/null
page "$AP" "$PP" 1
check "with People on, your face makes it one of your occasions" "5" "$(field "$(own_card 2025-11-27)" 1)"
check "with its library's spaceID" "$FS" "$(field "$(own_card 2025-11-27)" 2)"
check "and it's left the row" "NONE" "$(row_card 2025-11-27)"
opened "$AP" "$FS" day 2025-11-27 "family=1"
check "opened, it's the five photos" "5" "$(total)"
q "UPDATE users SET people_enabled = false WHERE id = '$UP'" >/dev/null
page "$AP" "$PP" 1
check "with People off it's back in the row" "5" "$(field "$(row_card 2025-11-27)" 1)"
check "and not one of his" "NONE" "$(own_card 2025-11-27)"
q "UPDATE users SET people_enabled = true WHERE id = '$UP'" >/dev/null

# ---------------------------------------------------------------------------
echo "A library's own page"
page "$AP" "$FS"; cp "$ROOT/page.json" "$ROOT/fs-plain.json"
page "$AP" "$FS" 1
check "Family Shared's own page is the same with family=1" "same" \
  "$(python3 -c "import json,sys; print('same' if json.load(open('$ROOT/fs-plain.json')) == json.load(open('$ROOT/page.json')) else 'different')")"
check "with no shared row" "None" "$(jq '.get("shared")' < "$ROOT/page.json")"
check "and no card with a spaceID of its own to say" "0" "$($T spaces < "$ROOT/page.json")"
FSKEYS=$($T keys own < "$ROOT/page.json")
has "it finds Morgan's week at the coast, the trip Pat's own album covers" "2025-07-11.." "$FSKEYS"
FSTRIP=$($T keys own < "$ROOT/page.json" | tr ',' '\n' | grep '^2025-08-05\.\.' | head -1)
has "it has Lorie's August as a trip, by its days alone" "2025-08-05.." "$FSTRIP"
case "$FSTRIP" in *@*) bad "its key names no place" "no @" "$FSTRIP";; *) ok "its key names no place";; esac
opened "$AP" "$FS" trip "$FSTRIP" "family=1"
WHOLE=$(q "SELECT count(*) FROM space_assets sa JOIN assets a ON a.id = sa.asset_id WHERE sa.space_id = '$FS' AND sa.deleted_at IS NULL AND a.local_captured_at >= '2025-08-05' AND a.local_captured_at < '2025-08-11'")
check "opened with family=1 it's the library's own photos, all of them" "$WHOLE" "$(total)"
check "every one in Family Shared" "$WHOLE" "$($T items < "$ROOT/items.json" | awk -v f="$FS" '$2 == f' | wc -l | tr -d ' ')"
lacks "not the photo Pat took there" "$(id p_maine)" "$(item_ids | tr '\n' ' ')"
opened "$AP" "$FS" trip "$FSTRIP"
check "and without it the same" "$WHOLE" "$(total)"

# ---------------------------------------------------------------------------
echo "People across libraries"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$UP'" >/dev/null
EV="spaces/$PP/people"
curl -s "$API/v1/$EV" -H "$AP" > "$ROOT/people.json"
check "without family=1, Emma is in her three photos" "3|0" "$($T person Emma < "$ROOT/people.json")"
curl -s "$API/v1/$EV?family=1" -H "$AP" > "$ROOT/people.json"
check "with it, two more of Morgan's, and the question about a third" "5|1" "$($T person Emma < "$ROOT/people.json")"
opened "$AP" "$PP" person "$EMMA"
check "her page without it is her three" "3" "$(total)"
opened "$AP" "$PP" person "$EMMA" "family=1"
check "with it, all five" "5" "$(total)"
check "two of them in Family Shared" "2" "$($T items < "$ROOT/items.json" | awk -v f="$FS" '$2 == f' | wc -l | tr -d ' ')"
check "and they're Morgan's e2 and e1, newest first" "e2 e1" "$(item_names_in "$FS")"
check "each file once" "5" "$($T items < "$ROOT/items.json" | awk '{print $1}' | sort -u | wc -l | tr -d ' ')"
curl -s "$API/v1/$EV/$EMMA/suggestions" -H "$AP" > "$ROOT/asked.json"
check "without it there's nothing to ask" "0" "$($T asked < "$ROOT/asked.json" | wc -l | tr -d ' ')"
curl -s "$API/v1/$EV/$EMMA/suggestions?family=1" -H "$AP" > "$ROOT/asked.json"
check "with it, one question" "1" "$($T asked < "$ROOT/asked.json" | wc -l | tr -d ' ')"
check "about Morgan's third photo, in Family Shared" "$(id q1) $FS" "$($T asked < "$ROOT/asked.json")"
check "the count and the list agree" "1" "$($T person Emma < "$ROOT/people.json" | awk -F'|' '{print $2}')"

echo "Who's in a photo of the family's"
curl -s "$API/v1/spaces/$FS/assets/$(id e1)/people?family=1" -H "$AP" > "$ROOT/who.json"
check "the family's copy names Emma" "Emma" "$($T faces < "$ROOT/who.json")"
check "an older app, asking in that library, is told 404" "404" "$(code "$API/v1/spaces/$FS/assets/$(id e1)/people" -H "$AP")"
check "someone who isn't in it is told 404" "404" "$(code "$API/v1/spaces/$FS/assets/$(id e1)/people?family=1" -H "$AS")"
check "even in their own library, the family's photo isn't there" "404" "$(code "$API/v1/spaces/$PS/assets/$(id e1)/people?family=1" -H "$AS")"
check "a face's picture is served" "200 image/jpeg" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$API/v1/spaces/$FS/assets/$(id e1)/faces/0?family=1" -H "$AP")"
check "not to an older app" "404" "$(code "$API/v1/spaces/$FS/assets/$(id e1)/faces/0" -H "$AP")"
check "nor to a stranger" "404" "$(code "$API/v1/spaces/$FS/assets/$(id e1)/faces/0?family=1" -H "$AS")"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$UM'" >/dev/null
check "Morgan's own view of that photo names his own person, not Pat's" "Mom" "$(curl -s "$API/v1/spaces/$FS/assets/$(id e1)/people?family=1" -H "$AM" | $T faces)"
q "UPDATE users SET nas_analysis = 'off' WHERE id = '$UM'" >/dev/null
# Pat says the third photo is Emma, and only Pat's rows change.
BEFORE=$(q "SELECT count(*) || ':' || count(DISTINCT sha256) || ':' || string_agg(person_id::text, ',' ORDER BY sha256) FROM person_faces WHERE user_id = '$UM'")
ANSWER=$(curl -s -X POST "$API/v1/$EV/$EMMA/suggestions?family=1" -H "$AP" -H 'Content-Type: application/json' \
  -d "{\"assetID\":\"$(id q1)\",\"ordinal\":0,\"isPerson\":true}")
check "answering yes to the question" "6|0" "$(echo "$ANSWER" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("%s|%s" % (d["photoCount"], d["questions"]))' 2>/dev/null)"
check "it's hers now, confirmed, for Pat" "confirmed" "$(q "SELECT state FROM person_faces WHERE user_id = '$UP' AND sha256 = '$(sha q1)' AND person_id = '$EMMA'")"
check "Morgan's faces are as they were" "$BEFORE" "$(q "SELECT count(*) || ':' || count(DISTINCT sha256) || ':' || string_agg(person_id::text, ',' ORDER BY sha256) FROM person_faces WHERE user_id = '$UM'")"
check "naming a face in Family Shared's photo, for Pat alone" "Emma" "$(curl -s -X PUT "$API/v1/spaces/$FS/assets/$(id m_pool1)/faces/0/person?family=1" -H "$AP" -H 'Content-Type: application/json' -d "{\"personID\":\"$EMMA\"}" | $T faces)"
check "Morgan's rows are still as they were" "$BEFORE" "$(q "SELECT count(*) || ':' || count(DISTINCT sha256) || ':' || string_agg(person_id::text, ',' ORDER BY sha256) FROM person_faces WHERE user_id = '$UM'")"
check "a stranger can't name it" "404" "$(code -X PUT "$API/v1/spaces/$FS/assets/$(id m_pool1)/faces/0/person?family=1" -H "$AS" -H 'Content-Type: application/json' -d '{}')"
check "and an older app can't" "404" "$(code -X PUT "$API/v1/spaces/$FS/assets/$(id m_pool1)/faces/0/person" -H "$AP" -H 'Content-Type: application/json' -d '{}')"
q "UPDATE users SET nas_analysis = 'off' WHERE id = '$UP'" >/dev/null

# ---------------------------------------------------------------------------
echo "Who doesn't see it"
page "$AS" "$PS" 1
check "Sam, in no shared library, has no row" "" "$($T rows < "$ROOT/page.json")"
check "his beach week is his ten, whatever Morgan took" "10" "$(field "$(own_card $DUCKKEY)" 1)"
check "and no card says where its photos are" "0" "$($T spaces < "$ROOT/page.json")"
opened "$AS" "$PS" trip $DUCKKEY "family=1"
check "opened, it's his ten" "10" "$(total)"
check "Family Shared's items are a 404 to him" "404" "$(code -G "$API/v1/spaces/$FS/collections/items" -H "$AS" --data-urlencode "kind=trip" --data-urlencode "key=$MAINEKEY" --data-urlencode "family=1")"
check "so is its page" "404" "$(code "$API/v1/spaces/$FS/collections?date=2026-12-17&family=1" -H "$AS")"
check "and Pat's page" "404" "$(code "$API/v1/spaces/$PP/collections?date=2026-12-17&family=1" -H "$AS")"

echo "Leaving"
page "$AP" "$PP" 1
check "before, Pat has the row" "Family Shared:$FS" "$($T rows < "$ROOT/page.json")"
check "and the twenty" "20" "$(field "$(own_card $DUCKKEY)" 1)"
check "Pat leaves Family Shared" "204" "$(code -X DELETE "$API/v1/spaces/$FS/members/$UP" -H "$AP")"
page "$AP" "$PP" 1
check "the row is gone on the next request" "" "$($T rows < "$ROOT/page.json")"
check "and Lorie's week isn't among his trips" "NONE" "$(own_card "$MAINEKEY")"
check "his beach week keeps the shared album's photo" "16" "$(field "$(own_card $DUCKKEY)" 1)"
check "Family Shared's items are a 404 to him now" "404" "$(code -G "$API/v1/spaces/$FS/collections/items" -H "$AP" --data-urlencode "kind=trip" --data-urlencode "key=$MAINEKEY" --data-urlencode "family=1")"
check "its people are too" "404" "$(code "$API/v1/spaces/$FS/assets/$(id e1)/people?family=1" -H "$AP")"
check "Pat leaves the shared album" "204" "$(code -X DELETE "$API/v1/albums/$ALBUM/people/me" -H "$AP")"
page "$AP" "$PP" 1
check "and his beach week is his fifteen again" "15" "$(field "$(own_card $DUCKKEY)" 1)"
opened "$AP" "$PP" trip $DUCKKEY "family=1"
check "opened, the same" "15" "$(total)"
# Back in, as Morgan would put him, so the finished library is whole.
check "Morgan puts him back in Family Shared" "204" "$(code -X PUT "$API/v1/spaces/$FS/members/$UP" -H "$AM" -H 'Content-Type: application/json' -d '{}')"
q "INSERT INTO space_members (space_id, user_id, role) VALUES ('$ALB', '$UP', 'contributor') ON CONFLICT DO NOTHING" >/dev/null
page "$AP" "$PP" 1
check "and the row and the fill are back" "Family Shared:$FS 20" "$($T rows < "$ROOT/page.json") $(field "$(own_card $DUCKKEY)" 1)"

echo "Old requests, once more"
page "$AP" "$PP"
check "no shared row" "None" "$(jq '.get("shared")' < "$ROOT/page.json")"
check "no card with a spaceID" "0" "$($T spaces < "$ROOT/page.json")"
check "the beach week is still his fifteen" "15" "$(field "$(own_card $DUCKKEY)" 1)"
check "Lorie's August isn't there" "NONE" "$(own_card "$MAINEKEY")"

# ---------------------------------------------------------------------------
echo "Items and highlights in opened albums"
# Two by Morgan, then eleven by Lorie. Equal scores and separate moments keep the picks predictable.
seed_album(){
  local album=$1 day=$2 i name by
  for i in $(seq 1 13); do
    name="${album}_$i"
    by=$UL; [ "$i" -le 2 ] && by=$UM
    if [ "$album" = trip ]; then day="2022-08-0$((1 + (i-1)/3))"; fi
    putc "$name" "$FS" "$by" "$day 12:$(printf %02d $((i*4))):00" "$BAR"
    [ "$album" = trip ] || see "$name" "$album"
    cat >> "$SQLF" <<SQL
INSERT INTO media_observations (user_id, sha256, analysis_version, model_version, labels, aesthetic)
SELECT id, '$(sha "$name")', 1, 'smoke', '[]', 0.5 FROM users WHERE id IN ('$UP', '$UM', '$UL');
SQL
  done
}
seed_album trip 2022-08-01
seed_album wedding 2022-10-15
seed_album christmas 2022-12-25
flush
opened "$AP" "$PP" trip "$DUCKKEY"
personal=$(item_names)

check_albums(){
  local auth=$1 who=$2 album kind key family names i label
  for album in trip wedding christmas; do
    names=()
    for i in $(seq 1 13); do names+=("${album}_$i"); done
    for family in "" family=1; do
      case "$album" in
        trip) kind=trip; key=2022-08-01..2022-08-05
              [ -z "$family" ] || key="$key@44.39,-68.20" ;;
        wedding) kind=day; key=2022-10-15 ;;
        christmas) kind=day; key=2022-12-25 ;;
      esac
      label="$who, $album, ${family:-plain}"
      opened "$auth" "$FS" "$kind" "$key" "$family"
      check "$label items" "${#names[@]}:${names[*]}" "$(total):$(item_names)"
      opened "$auth" "$FS" "$kind" "$key" "$family" highlights=10
      check "$label highlights" "${#names[@]}:${names[*]:0:10}" "$(total):$(item_names)"
    done
  done
  if [ "$auth" = "$AP" ]; then
    opened "$AP" "$PP" trip "$DUCKKEY"
    check "$who, personal trip unchanged" "15:$personal" "$(total):$(item_names)"
  fi
}
check_albums "$AP" "Pat"
check_albums "$AM" "Morgan"
check_albums "$AL" "Lorie"

# ---------------------------------------------------------------------------
echo "Rows for albums shared with people"
make_row_album(){
  curl -s -X POST "$API/v1/albums" -H "$AM" -H 'Content-Type: application/json' \
    -d "{\"name\":\"$1\",\"memberIDs\":[\"$UP\"],\"spaceAssetIDs\":[]}" | jq '["id"].lower()'
}
inside_library(){
  curl -s -X POST "$API/v1/albums" -H "$AM" -H 'Content-Type: application/json' \
    -d "{\"name\":\"Inside\",\"spaceID\":\"$FS\",\"spaceAssetIDs\":[]}" | jq '["id"].lower()'
}
rename_row(){
  code -X PATCH "$API/v1/albums/$1" -H "$AM" -H 'Content-Type: application/json' -d '{"name":"April"}'
}
set_people(){
  curl -s -X PUT "$API/v1/albums/$1/people" -H "$AM" -H 'Content-Type: application/json' \
    -d "{\"memberIDs\":[$2]}" | jq '["id"].lower()'
}
row_page(){
  curl -s "$API/v1/spaces/$2/collections?date=2026-12-17&family=1&albumRows=1" -H "$1" > "$ROOT/page.json"
}
row_space(){ q "SELECT space_id FROM albums WHERE id = '$1'"; }
row_info(){
  python3 "$ROOT/rows.py" "$@" < "$ROOT/page.json"
}
cat > "$ROOT/rows.py" <<'PY'
import json, sys
page = json.load(sys.stdin)
rows = page.get("shared") or []
albums = {r["albumID"].lower(): r for r in rows if "albumID" in r}
own = (page.get("allTrips") or []) + (page.get("allOccasions") or [])
cmd, *args = sys.argv[1:]
if cmd == "same":
    print("same" if page == json.load(open(args[0])) else "different")
elif cmd == "order":
    print(",".join(r["name"] + ":" + r.get("albumID", r["spaceID"]).lower() for r in rows))
elif cmd == "size":
    print(len(albums[args[0]]["cards"]) if args[0] in albums else "gone")
elif cmd == "open":
    for r in albums.values():
        for c in r["cards"]:
            print(c.get("spaceID", args[0]).lower(), c["kind"], c["key"], c["count"])
elif cmd == "legacy":
    def contains(x):
        if isinstance(x, list): return any(map(contains, x))
        if isinstance(x, dict):
            return (x.get("spaceID") or "").lower() in args or any(map(contains, x.values()))
        return False
    print("leak" if contains(page) else "clean")
else:
    album, key = args
    cards = [c for c in albums[album]["cards"] if c["key"] == key]
    matches = [c for c in own if c["key"] == key]
    if not cards:
        print("missing")
    elif cmd == "match":
        print(len(cards), len(matches), cards == matches, (cards[0].get("spaceID") or "personal").lower())
    elif cmd == "found":
        print(len(matches), cards[0]["count"], cards[0]["spaceID"].lower(), cards[0]["title"], cards[0].get("subtitle"))
    elif cmd == "covers":
        print(" ".join(i.lower() for i in cards[0]["coverAssetIDs"]))
    elif cmd == "count":
        print(cards[0]["count"])
PY

ALBUM=$(echo "$ALBUM" | tr A-Z a-z)
# Leaving as the last guest detached Beach friends. Restore the link as
# well as both memberships for the row tests.
q "UPDATE albums SET space_id = '$ALB' WHERE id = '$ALBUM';
   INSERT INTO space_members (space_id, user_id, role)
   VALUES ('$ALB', '$UM', 'owner'), ('$ALB', '$UP', 'contributor')
   ON CONFLICT (space_id, user_id) DO NOTHING"
SECOND=$(make_row_album "Twins"); THIRD=$(make_row_album "Twins")
B=$(row_space "$SECOND"); C=$(row_space "$THIRD")
INNER=$(inside_library)
check "Inside belongs to the shared library" "$FS" "$(row_space "$INNER")"
for i in 1 2 3 4 5 6; do
  putc "rowpool$i" "$B" "$UM" "2023-06-14 1$i:00:00" "$WAR"
  see "rowpool$i" pool outdoor
done
flush
row_page "$AP" "$PP"
ordered=$(printf '%s\n' "$SECOND" "$THIRD" | LC_ALL=C sort | sed 's/^/Twins:/' | paste -sd, -)
check "library then three album ids by name and id, never Inside" \
  "Family Shared:$FS,Beach friends:$ALBUM,$ordered" "$(row_info order)"
check "one stray photo still gets a row" 0 "$(row_info size "$ALBUM")"
check "only everyday outings still gets a row" 0 "$(row_info size "$SECOND")"
check "empty album still gets a row" 0 "$(row_info size "$THIRD")"

# Pat's own beach trip, one nobody in Pat's library photographed, and
# the same attended Maine trip in Family Shared and both Twins.
for d in 10 11 12 13 14; do
  for h in 10 16; do
    putc "rowduck$d$h" "$ALB" "$UM" "2025-07-$d $h:10:00" "$DUCK"
    putc "rowaway$d$h" "$B" "$UM" "2023-09-$d $h:10:00" "$BAR"
    putc "rowface$d$h" "$B" "$UM" "2023-04-$d $h:10:00" "$DUCK"
  done
done
face "$UP" rowface1010 0 "$PATP"
for d in 05 06 07 09 10; do
  for h in 11 16; do
    putc "roweast$d$h" "$B" "$UL" "2025-08-$d $h:10:00" "$BAR"
    putc "rowwest$d$h" "$C" "$UL" "2025-08-$d $h:20:00" "$BAR"
  done
done
for i in 1 2 3 4 5 6 7 8; do
  putc "rowwed$i" "$B" "$UM" "2023-03-11 15:0$i:00" "$WAR"
  see "rowwed$i" wedding
done
# Another stretch that day is not part of the wedding.
putc rowearly "$B" "$UM" "2023-03-11 06:00:00" "$CUL"
for i in 1 2 3 4 5 6; do
  putc "rowtree$i" "$B" "$UM" "2023-12-25 14:0$i:00" "$WAR"
  if [ "$i" -le 2 ]; then see "rowtree$i" christmas; else see "rowtree$i" outdoor; fi
  # The same date as Pat's own party, but another place and event.
  putc "rowseparate$i" "$B" "$UM" "2024-03-16 16:0$i:00" "$WAR"
  see "rowseparate$i" wedding
done
face "$UP" rowseparate1 0 "$PATP"
flush
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$UP'"
# Keep every placement and membership (including fill and People) identical
# in the reference answers. Only the live album links differ.
q "UPDATE albums SET space_id = NULL WHERE id IN ('$ALBUM','$SECOND','$THIRD')"
page "$AP" "$PP"; cp "$ROOT/page.json" "$ROOT/old-plain.json"
page "$AP" "$PP" 1; cp "$ROOT/page.json" "$ROOT/old-family.json"
q "UPDATE albums SET space_id = CASE id WHEN '$ALBUM' THEN '$ALB'::uuid WHEN '$SECOND' THEN '$B'::uuid ELSE '$C'::uuid END
   WHERE id IN ('$ALBUM','$SECOND','$THIRD')"
page "$AP" "$PP"
check "plain answer unchanged in full" same "$(row_info same "$ROOT/old-plain.json")"
curl -s "$API/v1/spaces/$PP/collections?date=2026-12-17&albumRows=1" -H "$AP" > "$ROOT/page.json"
check "albumRows alone unchanged in full" same "$(row_info same "$ROOT/old-plain.json")"
page "$AP" "$PP" 1
check "family alone unchanged in full" same "$(row_info same "$ROOT/old-family.json")"
check "no album space anywhere for older builds" clean "$(row_info legacy "$ALB" "$B" "$C")"
page "$AP" "$FS"; cp "$ROOT/page.json" "$ROOT/library.json"
row_page "$AP" "$FS"
check "both flags leave the library's own page alone" same "$(row_info same "$ROOT/library.json")"

row_page "$AP" "$PP"
AWAY="2023-09-10..2023-09-14@44.39,-68.20"
ATTENDED="2023-04-10..2023-04-14@36.17,-75.75"
check "Pat's complete beach card appears once" "1 1 True personal" "$(row_info match "$ALBUM" "$DUCKKEY")"
check "Pat's face alone promotes the trip once and the row agrees" "1 1 True $B" "$(row_info match "$SECOND" "$ATTENDED")"
for twin in "$SECOND" "$THIRD"; do
  check "Maine in $twin reuses Family Shared's one promotion" "1 1 True $FS" "$(row_info match "$twin" "$MAINEKEY")"
done
has "unattended trip stays in the album" "0 10 $B" "$(row_info found "$SECOND" "$AWAY")"
has "unattended trip names the photographer" Morgan "$(row_info found "$SECOND" "$AWAY")"
has "unattended wedding, only the event" "0 8 $B" "$(row_info found "$SECOND" 2023-03-11)"
has "wedding is recognized" Wedding "$(row_info found "$SECOND" 2023-03-11)"
has "different event on Pat's birthday date stays in its row" "1 6 $B" "$(row_info found "$SECOND" 2024-03-16)"
check "the occasion already there is still Pat's" none "$(field "$(own_card 2024-03-16)" 2)"
has "evidenced holiday" Christmas "$(row_info found "$SECOND" 2023-12-25)"
while read -r space kind key count; do
  opened "$AP" "$space" "$kind" "$key" family=1
  check "opens as counted $space $kind $key" "$count:$count" "$(total):$(jq "['items'].__len__()" < "$ROOT/items.json")"
done < <(row_info open "$PP")
album_status(){ code -G "$API/v1/spaces/$2/collections/items" -H "$1" --data-urlencode "kind=trip" --data-urlencode "key=$AWAY" --data-urlencode "family=1"; }
check "stranger cannot open an album find" 404 "$(album_status "$AS" "$B")"
check "random space looks the same" 404 "$(album_status "$AP" "$(uid)")"

echo "Warm album rows"
wedding_covers(){ row_info covers "$SECOND" 2023-03-11; }
first=$(wedding_covers | awk '{print $1}')
placement=$(q "SELECT id FROM space_assets WHERE space_id = '$B' AND asset_id = '$first'")
q "INSERT INTO album_assets (album_id, space_asset_id, added_by) VALUES ('$SECOND','$placement','$UM')"
check "take the leading cover out" 204 "$(code -X DELETE "$API/v1/albums/$SECOND/assets/$placement" -H "$AM")"
row_page "$AP" "$PP"
check "removed photo leaves the event count" 7 "$(row_info count "$SECOND" 2023-03-11)"
lacks "removed cover gone" "$first" "$(wedding_covers)"
check "rename" 200 "$(rename_row "$SECOND")"
row_page "$AP" "$PP"
check "renamed and reordered" "Family Shared:$FS,April:$SECOND,Beach friends:$ALBUM,Twins:$THIRD" "$(row_info order)"
check "leave" 204 "$(code -X DELETE "$API/v1/albums/$THIRD/people/me" -H "$AP")"
row_page "$AP" "$PP"
check "left row gone" gone "$(row_info size "$THIRD")"
check "removed while another member stays" "$SECOND" "$(set_people "$SECOND" "\"$UL\"")"
row_page "$AP" "$PP"
check "removed member loses row" gone "$(row_info size "$SECOND")"
check "removed member loses items" 404 "$(album_status "$AP" "$B")"
row_page "$AM" "$PM"
has "owner has the shared row" "April:$SECOND" "$(row_info order)"
check "unshare" "$SECOND" "$(set_people "$SECOND" '')"
row_page "$AM" "$PM"
check "owner's old space has no row" gone "$(row_info size "$SECOND")"
check "share again" "$SECOND" "$(set_people "$SECOND" "\"$UP\"")"
row_page "$AP" "$PP"
check "shared again in a fresh space" 0 "$(row_info size "$SECOND")"
check "delete" 204 "$(code -X DELETE "$API/v1/albums/$SECOND" -H "$AM")"
row_page "$AP" "$PP"
check "deleted row gone" gone "$(row_info size "$SECOND")"

# Pat's August 7 photo promotes Maine. On its last day Pat photographed
# a party in Duck. A copy in Family Shared is at that other stop, far
# outside Maine's reach, but the legacy page matches files across the day.
for i in 1 2 3 4 5; do
  putc "duckparty$i" "$PP" "$UP" "2025-08-10 14:0$i:00" "$DUCK"
done
putc duckcopy "$FS" "$UP" "2025-08-10 14:01:00" "$DUCK" duckparty1
flush
for i in 1 2 3 4 5; do observe "duckparty$i" "$CAKE" >/dev/null; done
page "$AP" "$PP"
party=$(field "$(own_card 2025-08-10)" 1)
page "$AP" "$PP" 1
check "family alone folds the party into promoted Maine through a copy at another stop" \
  "5:$FS:NONE" "$party:$(field "$(own_card "$MAINEKEY")" 2):$(own_card 2025-08-10)"

echo "The phone sees Christmas Eve and the NAS sees both days"
# Two Christmases at home. The family has copies of all three from Eve
# and one more taken alongside them.
for i in 1 2 3 4; do putc "prior$i" "$PP" "$UP" "2025-12-25 12:0$i:00" "$CUL"; done
for i in 1 2 3; do
  putc "eve$i" "$PP" "$UP" "2026-12-24 18:0$i:00" "$CUL"
  putc "copyeve$i" "$FS" "$UP" "2026-12-24 18:0$i:00" "$CUL" "eve$i"
done
putc extraeve "$FS" "$UM" "2026-12-24 18:04:00" "$CUL"
for i in $(seq 1 28); do
  when="2026-12-25 12:$(printf '%02d' "$i"):00"
  putc "day$i" "$PP" "$UP" "$when" "$CUL"
  putc "copyday$i" "$ALB" "$UP" "$when" "$CUL" "day$i"
  if [ "$i" -le 4 ]; then see "day$i" christmas; else see "day$i" indoor; fi
done
see eve1 christmas; see eve2 christmas; see eve3 indoor; see extraeve christmas
flush
TREE='[{"id":"christmas_tree","confidence":0.9}]'
for n in prior1 prior2 prior3 prior4 eve1 eve2 day1; do observe "$n" "$TREE" >/dev/null; done
observe eve3 "$SKY" >/dev/null
for i in $(seq 2 28); do observe "day$i" "$SKY" >/dev/null; done
BOTH=2026-12-24..2026-12-25
christmas_page(){ curl -s "$API/v1/spaces/$PP/collections?date=2026-12-26$1" -H "$AP" | $T christmas; }
check "one personal year and its marked occasion, nothing in wideDays" \
  "$BOTH Christmas 2026 31 None None
$BOTH Christmas 2026 31 None holiday:Christmas" "$(christmas_page '')"
check "one extra photo and no shared card for either day" \
  "$BOTH Christmas 2026 32 None None
$BOTH Christmas 2026 32 None holiday:Christmas" "$(christmas_page '&family=1')"
check "showing shared album rows still leaves only the personal cards" \
  "$BOTH Christmas 2026 32 None None
$BOTH Christmas 2026 32 None holiday:Christmas" "$(christmas_page '&family=1&albumRows=1')"
opened "$AP" "$PP" day "$BOTH" family=1
check "both days open with the extra photo once" 32 "$(total)"
check "the extra photo is from Family Shared" "$FS" "$(space_of "$(id extraeve)")"

echo
echo "smoke-family-curation: $PASS passed, $FAIL failed"
if [ "$FAIL" -eq 0 ] && [ -n "${KEEP_DB:-}" ]; then
  # With People on for Pat, as a phone looking at it would want.
  q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$UP'" >/dev/null
  # A copy needs the database to itself.
  kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; SERVER=
  admin "DROP DATABASE IF EXISTS $KEEP_DB" >/dev/null 2>&1
  admin "CREATE DATABASE $KEEP_DB TEMPLATE $DB" >/dev/null && echo "kept a copy as $KEEP_DB"
fi
[ "$FAIL" -eq 0 ]
