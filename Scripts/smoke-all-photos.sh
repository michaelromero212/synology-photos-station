#!/bin/bash
# All Photos (ALL-PHOTOS.md §3): every library you're in as one timeline,
# each file once, from `GET /v1/library/timeline`, `…/timeline/:bucket` and
# `…/changes`.
#
# What it checks:
#  - a file in several of your libraries shows once, as the copy in the first
#    of them (your own, then shared libraries by name, then shared albums),
#    then the oldest placement, then the lowest id; a copy you can't see
#    (deleted, reported, from someone you blocked, a Live Photo's motion, a
#    stacked RAW) neither shows nor hides another;
#  - the manifest's counts add up to its total, and each bucket's page holds
#    exactly its count, at day, month and year;
#  - each item names the other libraries of yours holding its file, and only
#    yours;
#  - changes are told as All shows them: delete your copy and the family's
#    takes its place; the family adds a file you already have and no new tile
#    comes; a library you're not in never shows up; replaying the feed over
#    the first pages gives the pages as they are now;
#  - a day spent in two places by two people is grouped as a library's own
#    day would be, and a day that's all one library's is grouped exactly as
#    that library groups it;
#  - someone outside a library never sees it, and leaving one takes it out
#    of the next answer;
#  - `/health` lists `all-libraries`;
#  - every existing timeline route answers as it did before All Photos: the
#    server as committed before it (`BASELINE_REF`, found by itself) runs
#    beside this one on the same database, and their answers are compared
#    with keys sorted, the only order JSON from either has.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-all-photos.sh
#   KEEP_DB=framestation_allphotos_sim ./Scripts/smoke-all-photos.sh
#   SCALE=1 ./Scripts/smoke-all-photos.sh   # and time it at 100,000 photos
#
# Runs its own server on port 8116 against its own database and blob store;
# the baseline runs on 8117. Photos are rows with places and times, as
# smoke-family-curation.sh makes them; changes come through the real routes.
#
# The baseline is built from `git archive` under the test directory, which
# takes a minute and a half the first time; KEEP_BASELINE=1 keeps the build
# for the next run, SKIP_BASELINE=1 leaves the comparison out.
#
# SCALE=1 then times a release build on 70,000 photos of your own, 30,000 of
# Family Shared's (8,000 of them copies of yours) and two shared albums, with
# 45,000 more in libraries you're not in, and checks rule 7: the All manifest
# within twice your library's, an ordinary day's page in 10 ms.
#
# With KEEP_DB set, a run that passes leaves a copy of the finished database
# (before the scale run) under that name, for a look in a simulator.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
REPO="$(cd "$SERVER_DIR/.." && pwd)"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_allphotos; PORT=8116; API="http://127.0.0.1:$PORT"
OLD_PORT=8117; OLD_API="http://127.0.0.1:$OLD_PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/allphotos"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
BASE="$SCRATCH/allphotos-baseline"
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
# Whatever already answers on these ports would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
curl -s -o /dev/null "$OLD_API/health" && { echo "port $OLD_PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
# serve <binary> <port> <log>: a server, and its pid in $STARTED.
serve(){
  "$1" serve --hostname 127.0.0.1 --port "$2" >> "$3" 2>&1 &
  STARTED=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "http://127.0.0.1:$2/health" && return; sleep 0.5; done
  echo "server didn't start:"; tail -20 "$3"; exit 1
}
SERVER=; OLD=
stop_servers(){
  [ -n "$SERVER" ] && { kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; }
  [ -n "$OLD" ] && { kill $OLD 2>/dev/null; wait $OLD 2>/dev/null; }
  SERVER=; OLD=
}
# The log stays for a look after a failure; the files made for the run go.
trap 'stop_servers; rm -rf "$ROOT/blobroot"; [ "${KEEP_BASELINE:-0}" = 1 ] || rm -rf "$BASE"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
serve "$BIN" $PORT "$ROOT/server.log"; SERVER=$STARTED

# ---------------------------------------------------------------------------
# Reading the answers. Ids print as the names the photos and libraries were
# given below, so each check reads as what it means.
NAMES="$ROOT/names.txt"; FILES="$ROOT/files.txt"; : > "$NAMES"; : > "$FILES"
cat > "$ROOT/t.py" <<'PY'
import sys, json, urllib.request
root, cmd, args = sys.argv[1], sys.argv[2], sys.argv[3:]
def table(name):
    out = {}
    for line in open(f"{root}/{name}"):
        key, value = line.split(None, 1)
        out[key.lower()] = value.strip()
    return out
names, files = table("names.txt"), table("files.txt")
def nm(i): return names.get(str(i).lower(), str(i).lower())
def get(url, token):
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(request) as reply:
        return json.load(reply)
def item(d, name):
    return next((i for i in d["items"] if nm(i["id"]) == name), None)

if cmd == "walk":      # walk <api> <token> <path> <zoom>: a manifest and all its pages
    api, token, path, zoom = args
    m = get(f"{api}{path}?zoom={zoom}", token)
    items, short = [], []
    for b in m["buckets"]:
        page = get(f"{api}{path}/{b['key']}?zoom={zoom}", token)
        if len(page["items"]) != b["count"]:
            short.append(f"{b['key']}:{b['count']}/{len(page['items'])}")
        items += page["items"]
    json.dump({"total": m["total"], "sum": sum(b["count"] for b in m["buckets"]),
               "buckets": m["buckets"], "short": short, "items": items,
               "cursor": m["cursor"], "spaceID": m["spaceID"]}, sys.stdout)
    sys.exit(0)

d = json.load(sys.stdin)
if cmd == "total":     # the manifest's total, and the sum of its buckets
    print(d["total"], sum(b["count"] for b in d["buckets"]))
elif cmd == "short":   # buckets whose page doesn't hold their count
    print(" ".join(d["short"]) or "none")
elif cmd == "shown":   # every item, by name, sorted
    print(" ".join(sorted(nm(i["id"]) for i in d["items"])))
elif cmd == "twice":   # files shown more than once
    seen, twice = set(), []
    for i in d["items"]:
        f = files.get(i["id"].lower(), i["id"])
        if f in seen: twice.append(f)
        seen.add(f)
    print(" ".join(twice) or "none")
elif cmd == "others":  # others <name>: its otherLibraries, by name
    hit = item(d, args[0])
    print("NOT SHOWN" if hit is None else
          ",".join(nm(x) for x in hit["otherLibraries"]) if "otherLibraries" in hit else "-")
elif cmd == "field":   # field <name> <key>
    hit = item(d, args[0])
    print("NOT SHOWN" if hit is None else nm(hit.get(args[1])))
elif cmd == "libraries":  # every library an item or its otherLibraries names
    out = set()
    for i in d["items"]:
        out.add(nm(i["spaceID"]))
        out.update(nm(x) for x in i.get("otherLibraries") or [])
    print(" ".join(sorted(out)))
elif cmd == "areas":   # areas <key>: a manifest bucket's areas
    b = next((b for b in d["buckets"] if b["key"] == args[0]), None)
    print("NONE" if b is None else
          " ".join(f"{a['name'].split(',')[0]}:{a['count']}" for a in (b.get("areas") or [])) or "-")
elif cmd == "grouped": # a page's items as name:area, in its order
    print(" ".join(f"{nm(i['id'])}:{i['area'] if i.get('area') is not None else '-'}" for i in d["items"]))
elif cmd == "changes": # a changes page as op:name
    print(" ".join(f"{c['op']}:{nm(c['entityID'])}" for c in d["changes"]) or "none")
elif cmd == "carried": # carried <name> <key>: a field of the item a change carries
    hit = next((c["item"] for c in d["changes"] if c.get("item") and nm(c["entityID"]) == args[0]), None)
    print("NO ITEM" if hit is None else
          ",".join(nm(x) for x in hit.get(args[1]) or []) or "-" if args[1] == "otherLibraries" else nm(hit.get(args[1])))
elif cmd == "page":    # cursor hasMore count
    print(d["cursor"], str(d["hasMore"]).lower(), len(d["changes"]))
elif cmd == "replay":  # replay <walk> <changes>...: the walk's items with the changes applied
    shown = {i["id"].lower() for i in json.load(open(args[0]))["items"]}
    for path in args[1:]:
        for c in json.load(open(path))["changes"]:
            if c["op"] == "delete": shown.discard(c["entityID"].lower())
            elif c.get("item"): shown.add(c["entityID"].lower())
    print(" ".join(sorted(nm(i) for i in shown)))
elif cmd == "keys":    # a manifest's bucket keys
    print(" ".join(b["key"] for b in d["buckets"]))
elif cmd == "canon":   # the same JSON with its keys sorted
    print(json.dumps(d, sort_keys=True))
PY
T="python3 $ROOT/t.py $ROOT"
# walk <token> <zoom> [path]: All (or a library's own timeline) and every page.
walk(){ $T walk "$API" "$1" "${3:-/v1/library/timeline}" "$2" > "$ROOT/walk.json"; }
W(){ $T "$@" < "$ROOT/walk.json"; }
# changes <token> <since> [limit] [path]: a page of changes in $ROOT/changes.json.
changes(){ curl -s "$API${4:-/v1/library/changes}?since=$2&limit=${3:-500}" -H "Authorization: Bearer $1" > "$ROOT/changes.json"; }
C(){ $T "$@" < "$ROOT/changes.json"; }
# day <token> <key> [path] [zoom]: one bucket's page in $ROOT/page.json.
day(){ curl -s "$API${3:-/v1/library/timeline}/$2?zoom=${4:-day}" -H "Authorization: Bearer $1" > "$ROOT/page.json"; }
P(){ $T "$@" < "$ROOT/page.json"; }
manifest(){ curl -s "$API${3:-/v1/library/timeline}?zoom=${2:-day}" -H "Authorization: Bearer $1" > "$ROOT/manifest.json"; }
M(){ $T "$@" < "$ROOT/manifest.json"; }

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
AP="Authorization: Bearer $TP"; AM="Authorization: Bearer $TM"; AL="Authorization: Bearer $TL"
[ -n "$PP" ] && [ -n "$PM" ] && [ -n "$PL" ] && [ -n "$PS" ] || { echo "setup failed: no library"; tail -20 "$ROOT/server.log"; exit 1; }
space(){ curl -s -X POST "$API/v1/spaces" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
  -d "{\"name\":\"$2\",\"memberIDs\":$3}" | jq '["id"].lower()'; }
# Family Shared (Morgan's, with Pat and Lorie) comes before Hale Cousins
# (Lorie's, with Pat) by name. Grown-ups is Morgan's and Lorie's alone.
FS=$(space "$TM" "Family Shared" "[\"$UP\",\"$UL\"]")
HC=$(space "$TL" "Hale Cousins" "[\"$UP\"]")
GU=$(space "$TM" "Grown-ups" "[\"$UL\"]")
# And a shared album with Pat, which is a library of its own, after them all.
ALBUM=$(curl -s -X POST "$API/v1/albums" -H "$AM" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Beach friends\",\"memberIDs\":[\"$UP\"],\"spaceAssetIDs\":[]}" | jq '["id"]')
ALB=$(q "SELECT space_id FROM albums WHERE id = '$ALBUM'")
[ -n "$FS" ] && [ -n "$HC" ] && [ -n "$GU" ] && [ -n "$ALB" ] || { echo "setup failed: no shared library"; tail -20 "$ROOT/server.log"; exit 1; }
for pair in "$PP Pat's" "$PM Morgan's" "$PL Lorie's" "$PS Sam's" "$FS FS" "$HC HC" "$GU GU" "$ALB ALB" \
            "$UP Pat" "$UM Morgan" "$UL Lorie" "$US Sam"; do echo "$pair" >> "$NAMES"; done

# ---------------------------------------------------------------------------
# Photos, as rows. put <name> <library> <by> <when> [option…] makes an asset
# and its placement; $A_<name> is the asset, $S_<name> the placement.
#   at=<PLACE>     where it was taken (one of the places below)
#   file=<name>    the same bytes as that photo's: a copy, its own asset row
#   up=<time>      when it was placed, which breaks ties between copies
#   id=<uuid>      its placement's id, which breaks the ties after that
#   video          a video; with live=<group>, a Live Photo's motion
#   live=<group>   half of a Live Photo
#   stack=<name>   stacked under that photo, as a RAW is under its JPEG
SQLF="$ROOT/seed.sql"; : > "$SQLF"
uid(){ uuidgen | tr 'A-Z' 'a-z'; }
RESTON="38.9586 -77.3570 Reston,_Virginia"
RICHMOND="37.5407 -77.4360 Richmond,_Virginia"
put(){
  local name=$1 space=$2 by=$3 when=$4; shift 4
  local lat=NULL lon=NULL place=NULL file=$name up="now()" media=photo mime=image/jpeg dur=NULL
  local live=NULL stack=NULL a s o where ref sha
  a=$(uid); s=$(uid)
  for o in "$@"; do case "$o" in
    at=*) ref="${o#at=}"; read -r lat lon where <<< "${!ref}"; place="'${where//_/ }'";;
    file=*) file="${o#file=}";;
    up=*) up="'${o#up=}'";;
    id=*) s="${o#id=}";;
    video) media=video; mime=video/quicktime; dur=2900;;
    live=*) live="md5('${o#live=}')::uuid";;
    stack=*) ref="A_${o#stack=}"; stack="'${!ref}'";;
  esac; done
  sha=$(printf %s "all-photos-$file" | shasum -a 256 | awk '{print $1}')
  printf -v "A_$name" %s "$a"; printf -v "S_$name" %s "$s"
  echo "$s $name" >> "$NAMES"; echo "$s $file" >> "$FILES"
  cat >> "$SQLF" <<SQL
INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, duration_ms, captured_at,
                    captured_tz_off, lat, lon, place_name, local_captured_at, live_group_id, stacked_under,
                    camera_make, derived_at)
VALUES ('$a', '$sha', 1000, '$media', '$mime', 4000, 3000, $dur, '${when/ /T}Z', 0,
        $lat, $lon, $place, '$when', $live, $stack, 'Smoke', now());
INSERT INTO space_assets (id, space_id, asset_id, uploaded_by_user_id, uploaded_at)
VALUES ('$s', '$space', '$a', '$by', $up);
SQL
}
flush(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 -f "$SQLF" >/dev/null || { echo "seeding failed"; exit 1; }; : > "$SQLF"; }
named(){ echo "$1 $2" >> "$NAMES"; echo "$1 $3" >> "$FILES"; }

echo "Setting the scene"
# Pat's own: f1 (the family has it too), f8 (Morgan has it in his own
# library), two of his alone, a Live Photo, a RAW stacked under its JPEG, and
# the morning of a two-place day.
put p_f1   "$PP" "$UP" "2025-06-01 10:00:00" at=RESTON
put p_f8   "$PP" "$UP" "2025-06-02 10:00:00" at=RESTON
put p_own1 "$PP" "$UP" "2025-06-03 10:00:00" at=RESTON
put p_own2 "$PP" "$UP" "2025-06-03 11:00:00" at=RESTON
put p_live  "$PP" "$UP" "2025-06-04 09:00:00" at=RESTON live=L1
put p_livev "$PP" "$UP" "2025-06-04 09:00:00" at=RESTON live=L1 video
put p_jpg  "$PP" "$UP" "2025-06-05 09:00:00" at=RESTON
put p_raw  "$PP" "$UP" "2025-06-05 09:00:00" at=RESTON stack=p_jpg
put p_d1   "$PP" "$UP" "2026-05-03 10:00:00" at=RESTON
put p_d2   "$PP" "$UP" "2026-05-03 11:00:00" at=RESTON
flush
# Family Shared: copies of f1, the Live Photo and the stack; f2 (also in
# Hale Cousins and the album); f5 twice, the later placed first; f6 twice,
# placed at once; one of Morgan's alone, one of Lorie's alone; the afternoon
# of that two-place day (and one with no place); and a day that's all its own.
put fs_f1   "$FS" "$UM" "2025-06-01 10:00:00" at=RESTON file=p_f1
put fs_live  "$FS" "$UM" "2025-06-04 09:00:00" at=RESTON live=L1 file=p_live
put fs_livev "$FS" "$UM" "2025-06-04 09:00:00" at=RESTON live=L1 video file=p_livev
put fs_jpg  "$FS" "$UM" "2025-06-05 09:00:00" at=RESTON file=p_jpg
put fs_raw  "$FS" "$UM" "2025-06-05 09:00:00" at=RESTON file=p_raw stack=fs_jpg
put fs_f2   "$FS" "$UM" "2025-06-10 12:00:00" at=RICHMOND
put fs_f5a  "$FS" "$UM" "2025-06-11 12:00:00" at=RICHMOND up="2025-01-02 00:00:00+00"
put fs_f5b  "$FS" "$UM" "2025-06-11 12:00:00" at=RICHMOND up="2025-01-01 00:00:00+00" file=fs_f5a
put fs_f6b  "$FS" "$UM" "2025-06-11 13:00:00" at=RICHMOND up="2025-01-01 00:00:00+00" id=00000000-0000-4000-8000-0000000000f2
put fs_f6a  "$FS" "$UM" "2025-06-11 13:00:00" at=RICHMOND up="2025-01-01 00:00:00+00" id=00000000-0000-4000-8000-0000000000f1 file=fs_f6b
put fs_m10  "$FS" "$UM" "2025-06-12 12:00:00" at=RICHMOND
put fs_l1   "$FS" "$UL" "2025-06-13 12:00:00" at=RICHMOND
put fs_d3   "$FS" "$UM" "2026-05-03 14:00:00" at=RICHMOND
put fs_d4   "$FS" "$UM" "2026-05-03 15:00:00" at=RICHMOND
put fs_dn   "$FS" "$UM" "2026-05-03 15:30:00"
put fs_d5   "$FS" "$UM" "2026-05-03 16:00:00" at=RICHMOND
put fs_e1   "$FS" "$UM" "2026-05-04 09:00:00" at=RESTON
put fs_e2   "$FS" "$UM" "2026-05-04 10:00:00" at=RESTON
put fs_en   "$FS" "$UL" "2026-05-04 13:00:00"
put fs_e3   "$FS" "$UL" "2026-05-04 14:00:00" at=RICHMOND
put fs_e4   "$FS" "$UL" "2026-05-04 15:00:00" at=RICHMOND
put fs_e5   "$FS" "$UL" "2026-05-04 16:00:00" at=RICHMOND
# Hale Cousins: f2 again, f3 (also in the album), one of Lorie's alone.
put hc_f2   "$HC" "$UL" "2025-06-10 12:00:00" at=RICHMOND file=fs_f2
put hc_f3   "$HC" "$UL" "2025-06-14 12:00:00" at=RICHMOND
put hc_l2   "$HC" "$UL" "2025-06-15 12:00:00" at=RICHMOND
# The album: f1, f2 and f3 again, and f4, only there.
put alb_f1  "$ALB" "$UM" "2025-06-01 10:00:00" at=RESTON file=p_f1
put alb_f2  "$ALB" "$UM" "2025-06-10 12:00:00" at=RICHMOND file=fs_f2
put alb_f3  "$ALB" "$UM" "2025-06-14 12:00:00" at=RICHMOND file=hc_f3
put alb_f4  "$ALB" "$UM" "2025-06-16 12:00:00" at=RICHMOND
# Where Pat isn't: Grown-ups and Sam's library hold f1 too; Morgan's own holds
# f8 and f9, which he'll share; Lorie's own holds one of hers.
put gu_f1   "$GU" "$UM" "2025-06-01 10:00:00" at=RESTON file=p_f1
put gu_g1   "$GU" "$UM" "2025-06-20 12:00:00" at=RICHMOND
put s_f1    "$PS" "$US" "2025-06-01 10:00:00" at=RESTON file=p_f1
put s_1     "$PS" "$US" "2025-06-21 12:00:00" at=RICHMOND
put s_d1    "$PS" "$US" "2025-07-01 10:00:00" at=RESTON
put s_d2    "$PS" "$US" "2025-07-01 15:00:00" at=RICHMOND
put s_dn    "$PS" "$US" "2025-07-01 15:30:00"
put s_live  "$PS" "$US" "2025-07-02 09:00:00" at=RICHMOND live=S1
put s_livev "$PS" "$US" "2025-07-02 09:00:00" at=RICHMOND live=S1 video
put m_f8    "$PM" "$UM" "2025-06-02 10:00:00" at=RESTON file=p_f8
put m_f9    "$PM" "$UM" "2025-06-22 12:00:00" at=RICHMOND
put m_g2    "$PM" "$UM" "2025-06-23 12:00:00" at=RICHMOND
put l_1     "$PL" "$UL" "2025-06-24 12:00:00" at=RICHMOND
flush

SHOWN="alb_f4 fs_d3 fs_d4 fs_d5 fs_dn fs_e1 fs_e2 fs_e3 fs_e4 fs_e5 fs_en fs_f2 fs_f5b fs_f6a fs_l1 fs_m10 hc_f3 hc_l2 p_d1 p_d2 p_f1 p_f8 p_jpg p_live p_own1 p_own2"

echo "The capability"
health=$(curl -s "$API/health")
check "/health lists all-libraries" "True" "$(echo "$health" | jq '["capabilities"].count("all-libraries") == 1')"

echo "Each file once, the first copy shown"
walk "$TP" day
check "26 files, and the manifest's buckets add up to them" "26 26" "$(W total)"
check "every day's page holds as many as its count" "none" "$(W short)"
check "no file twice" "none" "$(W twice)"
check "the copies shown: yours, then Family Shared, Hale Cousins, the album; the older placement; the lower id" \
  "$SHOWN" "$(W shown)"
# Either copy's motion: the two halves of a copied Live Photo share a group.
motion=$(W field p_live liveVideoAssetID)
check "a Live Photo is its still, with its motion" "yes" \
  "$({ [ "$motion" = "$A_p_livev" ] || [ "$motion" = "$A_fs_livev" ]; } && echo yes || echo "$motion")"
check "the manifest's spaceID is Pat's own library" "$PP" "$(python3 -c "import json;print(json.load(open('$ROOT/walk.json'))['spaceID'].lower())")"
WALK0="$ROOT/walk0.json"; cp "$ROOT/walk.json" "$WALK0"
CURSOR0=$(python3 -c "import json;print(json.load(open('$WALK0'))['cursor'])")

echo "Where else each file is"
check "f1: Family Shared and the album, never Grown-ups or Sam's" "FS,ALB" "$(W others p_f1)"
check "f2: Hale Cousins and the album" "HC,ALB" "$(W others fs_f2)"
check "f3: the album" "ALB" "$(W others hc_f3)"
check "f4, only in the album: nothing" "-" "$(W others alb_f4)"
check "f8: not Morgan's own library" "-" "$(W others p_f8)"
check "a second copy in the same library isn't another library" "-" "$(W others fs_f5b)"
check "the Live Photo: Family Shared" "FS" "$(W others p_live)"
check "the stack: Family Shared" "FS" "$(W others p_jpg)"
check "Pat's own photo alone: nothing" "-" "$(W others p_own1)"
check "only Pat's libraries anywhere" "ALB FS HC Pat's" "$(W libraries)"

echo "Month and year"
for zoom in month year; do
  walk "$TP" $zoom
  check "$zoom: 26, adding up" "26 26" "$(W total)"
  check "$zoom: each page holds its count" "none" "$(W short)"
  check "$zoom: the same copies" "$SHOWN" "$(W shown)"
done
manifest "$TP" month; check "month keys" "2026-05 2025-06" "$(M keys)"
manifest "$TP" year; check "year keys" "2026 2025" "$(M keys)"
check "a key that names no day is an empty page" "[]" "$(curl -s "$API/v1/library/timeline/someday?zoom=day" -H "$AP" | jq '["items"]')"

echo "Day areas"
manifest "$TP" day
check "Pat in Reston, Morgan in Richmond: two areas, the photo with no place with Morgan's" "Reston:2 Richmond:4" "$(M areas 2026-05-03)"
day "$TP" 2026-05-03
check "and the page groups them the same" "fs_d5:1 fs_dn:1 fs_d4:1 fs_d3:1 p_d2:0 p_d1:0" "$(P grouped)"
manifest "$TP" day "/v1/spaces/$PP/timeline"
check "Pat's own day is one place" "-" "$(M areas 2026-05-03)"
manifest "$TP" day; all_areas=$(M areas 2026-05-04)
manifest "$TP" day "/v1/spaces/$FS/timeline"
check "a day that's all Family Shared's has Family Shared's areas" "$(M areas 2026-05-04)" "$all_areas"
check "which are two" "Reston:2 Richmond:4" "$all_areas"
day "$TP" 2026-05-04 "/v1/spaces/$FS/timeline"; fs_grouped=$(P grouped)
day "$TP" 2026-05-04
check "and its page groups each photo the same" "$fs_grouped" "$(P grouped)"

echo "Outside a library"
check "no token, no timeline" "401" "$(code "$API/v1/library/timeline")"
check "no token, no page" "401" "$(code "$API/v1/library/timeline/2025-06-01")"
check "no token, no changes" "401" "$(code "$API/v1/library/changes?since=0")"
walk "$TS" day
check "Sam sees his own" "s_1 s_d1 s_d2 s_dn s_f1 s_live" "$(W shown)"
check "and nothing of the family's" "-" "$(W others s_f1)"
# In one library, All is that library, to the byte once keys are sorted.
for zoom in day month year; do
  all=$(curl -s "$API/v1/library/timeline?zoom=$zoom" -H "Authorization: Bearer $TS" | $T canon)
  own=$(curl -s "$API/v1/spaces/$PS/timeline?zoom=$zoom" -H "Authorization: Bearer $TS" | $T canon)
  check "Sam's All is his library's manifest, by $zoom" "$own" "$all"
done
for key in 2025-06-01 2025-07-01 2025-07-02; do
  all=$(curl -s "$API/v1/library/timeline/$key?zoom=day" -H "Authorization: Bearer $TS" | $T canon)
  own=$(curl -s "$API/v1/spaces/$PS/timeline/$key?zoom=day" -H "Authorization: Bearer $TS" | $T canon)
  check "and his page for $key" "$own" "$all"
done
manifest "$TS" day
check "his two-place day has its areas" "Reston:1 Richmond:2" "$(M areas 2025-07-01)"
walk "$TL" day
check "Lorie sees Grown-ups' too, which Pat doesn't" "True" "$(python3 -c "
import json; d=json.load(open('$ROOT/walk.json')); print('$S_gu_g1' in [i['id'].lower() for i in d['items']])")"

echo "Changes, as All shows them"
changes "$TP" "$CURSOR0"
check "nothing since the manifest" "none" "$(C changes)"
check "and the cursor stays" "$CURSOR0 false 0" "$(C page)"
# Pat deletes his copy of f1: Family Shared's takes its place.
check "Pat deletes his f1" "204" "$(code -X DELETE "$API/v1/spaces/$PP/assets/$A_p_f1" -H "$AP")"
changes "$TP" "$CURSOR0"; cp "$ROOT/changes.json" "$ROOT/changes1.json"
check "his copy goes, Family Shared's comes" "delete:p_f1 delete:alb_f1 insert:fs_f1" "$(C changes)"
check "with where else it is" "ALB" "$(C carried fs_f1 otherLibraries)"
CURSOR1=$(C page | awk '{print $1}')
walk "$TP" day
check "still 26" "26 26" "$(W total)"
check "f1 shown from Family Shared" "FS" "$(W field fs_f1 spaceID)"
check "Pat's own library has one less" "7 7" "$(manifest "$TP" day "/v1/spaces/$PP/timeline"; M total)"
# Morgan shares the f8 he has, which Pat has too: no new tile.
share(){ curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/spaces/$2/assets/share" -H "Authorization: Bearer $1" \
  -H 'Content-Type: application/json' -d "{\"assetIDs\":[\"$3\"],\"destinationSpaceID\":\"$4\"}"; }
check "Morgan shares his f8 to Family Shared" "200" "$(share "$TM" "$PM" "$A_m_f8" "$FS")"
named "$(q "SELECT id FROM space_assets WHERE space_id = '$FS' AND asset_id = '$A_m_f8'")" fs_f8 p_f8
changes "$TP" "$CURSOR1"; cp "$ROOT/changes.json" "$ROOT/changes2.json"
check "Pat's copy stays the one shown: no new tile" "delete:fs_f8 insert:p_f8" "$(C changes)"
check "his copy now says Family Shared has it" "FS" "$(C carried p_f8 otherLibraries)"
CURSOR2=$(C page | awk '{print $1}')
# Morgan shares f9, which Pat hasn't got: a new tile.
check "Morgan shares f9" "200" "$(share "$TM" "$PM" "$A_m_f9" "$FS")"
named "$(q "SELECT id FROM space_assets WHERE space_id = '$FS' AND asset_id = '$A_m_f9'")" fs_f9 m_f9
changes "$TP" "$CURSOR2"; cp "$ROOT/changes.json" "$ROOT/changes3.json"
check "it comes in" "insert:fs_f9" "$(C changes)"
CURSOR3=$(C page | awk '{print $1}')
# Into a library Pat isn't in: nothing for him.
check "Morgan shares one to Grown-ups" "200" "$(share "$TM" "$PM" "$A_m_g2" "$GU")"
changes "$TP" "$CURSOR3"
check "Pat hears nothing of it" "none" "$(C changes)"
check "and his cursor stays" "$CURSOR3 false 0" "$(C page)"
named "$(q "SELECT id FROM space_assets WHERE space_id = '$GU' AND asset_id = '$A_m_g2'")" gu_g2 m_g2
changes "$TM" "$CURSOR3"
check "Morgan does, and his own copy stays the one shown" "delete:gu_g2 insert:m_g2" "$(C changes)"
walk "$TP" day
check "27 now" "27 27" "$(W total)"
check "replaying the changes over the first pages gives the pages now" "$(W shown)" \
  "$($T replay "$WALK0" "$ROOT/changes1.json" "$ROOT/changes2.json" "$ROOT/changes3.json" <<< '{}')"
check "no file twice" "none" "$(W twice)"
# A page at a time, the same as all at once.
changes "$TP" "$CURSOR0" 1
check "one change log row a page, and more to come" "true" "$(C page | awk '{print $2}')"
since=$CURSOR0; pages=0; told=""
while :; do
  changes "$TP" "$since" 1; pages=$((pages+1)); told="$told $(C changes)"
  read -r since more _ <<< "$(C page)"; [ "$more" = true ] && [ $pages -lt 20 ] || break
done
check "paged one at a time, it ends where one page does" "$CURSOR3" "$since"
check "over three rows" "3" "$pages"
check "telling the same" " delete:p_f1 delete:alb_f1 insert:fs_f1 delete:fs_f8 insert:p_f8 insert:fs_f9" "$told"

echo "Reported and blocked"
# report <library> <placement> <reason>, as Pat. The body is built first:
# macOS's bash 3.2 brace-expands a quoted JSON body inside "$(…)".
report(){ local body="{\"placementID\":\"$2\",\"reason\":\"$3\"}"
  code -X POST "$API/v1/spaces/$1/reports" -H "$AP" -H 'Content-Type: application/json' -d "$body"; }
check "Pat reports Family Shared's f2" "204" "$(report "$FS" "$S_fs_f2" other)"
check "and Morgan's m10" "204" "$(report "$FS" "$S_fs_m10" spam)"
walk "$TP" day
check "f2 shows from Hale Cousins now, m10 not at all" "26 26" "$(W total)"
check "f2 from Hale Cousins" "HC" "$(W field hc_f2 spaceID)"
check "and the copy he reported isn't somewhere else it is" "ALB" "$(W others hc_f2)"
check "m10 is gone" "NOT SHOWN" "$(W field fs_m10 spaceID)"
check "Pat blocks Lorie" "204" "$(code -X PUT "$API/v1/blocks/$UL" -H "$AP")"
walk "$TP" day
check "her photos go: f2 and f3 from the album, her own ones not at all" \
  "alb_f2 alb_f3 alb_f4 fs_d3 fs_d4 fs_d5 fs_dn fs_e1 fs_e2 fs_f1 fs_f5b fs_f6a fs_f9 p_d1 p_d2 p_f8 p_jpg p_live p_own1 p_own2" "$(W shown)"
check "adding up" "20 20" "$(W total)"
check "every page holds its count" "none" "$(W short)"
manifest "$TP" day
check "her afternoon is gone from the two-place day" "-" "$(M areas 2026-05-04)"
check "Pat unblocks her" "204" "$(code -X DELETE "$API/v1/blocks/$UL" -H "$AP")"
walk "$TP" day
check "and they're back" "26 26" "$(W total)"

echo "Leaving a library"
check "Pat leaves the album" "204" "$(code -X DELETE "$API/v1/albums/$ALBUM/people/me" -H "$AP")"
walk "$TP" day
check "f4 is gone with it" "NOT SHOWN" "$(W field alb_f4 spaceID)"
check "and f1 isn't in it any more" "-" "$(W others fs_f1)"
check "25, adding up" "25 25" "$(W total)"
check "only the libraries he's in" "FS HC Pat's" "$(W libraries)"
q "INSERT INTO space_members (space_id, user_id, role) VALUES ('$ALB', '$UP', 'contributor') ON CONFLICT DO NOTHING" >/dev/null
walk "$TP" day
check "back in, back again" "26 26" "$(W total)"

# ---------------------------------------------------------------------------
# The old routes, against the server as it was before All Photos.
if [ "${SKIP_BASELINE:-0}" = 1 ]; then
  echo "Old routes: skipped (SKIP_BASELINE=1)"
else
  echo "Old routes, as they were"
  LTC=Server/Sources/FrameStationServer/LibraryTimelineController.swift
  added=$(git -C "$REPO" log --diff-filter=A --format=%H -- "$LTC" | tail -1)
  REF="${BASELINE_REF:-${added:+$added^}}"; REF="${REF:-HEAD}"
  REF=$(git -C "$REPO" rev-parse "$REF")
  if [ "$(cat "$BASE/ref" 2>/dev/null)" != "$REF" ] || [ ! -d "$BASE/src/Server" ]; then
    rm -rf "$BASE"; mkdir -p "$BASE/src"
    git -C "$REPO" archive "$REF" Server Packages/FrameStationAPI | tar -x -C "$BASE/src"
    echo "$REF" > "$BASE/ref"
  fi
  echo "  (building ${REF:0:7} for comparison)"
  (cd "$BASE/src/Server" && swift build >/dev/null 2>&1) || { echo "baseline build failed"; exit 1; }
  OLD_BIN="$(cd "$BASE/src/Server" && swift build --show-bin-path)/FrameStationServer"
  serve "$OLD_BIN" $OLD_PORT "$ROOT/baseline.log"; OLD=$STARTED
  canon(){ curl -s "$1" -H "Authorization: Bearer $2" | $T canon; }
  differ=""; compared=0; refused=0
  same(){ # same <path> <token>
    local before after
    before=$(canon "$OLD_API$1" "$2"); after=$(canon "$API$1" "$2")
    compared=$((compared+1))
    case "$before" in *'"error": true'*) refused=$((refused+1));; esac
    [ -n "$after" ] && [ "$before" = "$after" ] || differ="$differ $1"
  }
  for who in "$TP" "$TM"; do
    for lib in $( [ "$who" = "$TP" ] && echo "$PP $FS $HC $ALB" || echo "$PM $FS $GU $ALB"); do
      for zoom in day month year; do same "/v1/spaces/$lib/timeline?zoom=$zoom" "$who"; done
      for key in 2025-06-01 2025-06-04 2025-06-05 2025-06-11 2026-05-03 2026-05-04 nonsense; do
        same "/v1/spaces/$lib/timeline/$key?zoom=day" "$who"
      done
      same "/v1/spaces/$lib/timeline/2025-06?zoom=month" "$who"
      same "/v1/spaces/$lib/timeline/2026?zoom=year" "$who"
      for since in 0 "$CURSOR0" "$CURSOR2"; do same "/v1/spaces/$lib/changes?since=$since&limit=500" "$who"; done
      same "/v1/spaces/$lib/changes?since=0&limit=2" "$who"
    done
  done
  for name in p_f8 p_live p_jpg fs_f2 fs_d3 hc_f3 alb_f4; do
    a="A_$name"; s=$(q "SELECT space_id FROM space_assets WHERE asset_id = '${!a}' LIMIT 1")
    same "/v1/spaces/$s/assets/${!a}/detail" "$TP"
  done
  same "/v1/spaces/$PS/timeline?zoom=day" "$TP"   # not his: refused as before
  check "$compared answers the same as before" "" "$differ"
  check "all of them answers, but the one that's refused" "1" "$refused"
  check "no item on an old route names other libraries" "0" \
    "$(curl -s "$API/v1/spaces/$FS/timeline/2025-06-01?zoom=day" -H "$AP" | grep -c otherLibraries)"
  old_health=$(curl -s "$OLD_API/health" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d['status'],d['database'],d['migrationsApplied'],d['capabilities'])")
  new_health=$(curl -s "$API/health" | python3 -c "import sys,json;d=json.load(sys.stdin);c=d['capabilities'];c.remove('all-libraries');print(d['status'],d['database'],d['migrationsApplied'],c)")
  check "/health the same but for all-libraries" "$old_health" "$new_health"
  kill $OLD 2>/dev/null; wait $OLD 2>/dev/null; OLD=
fi

echo
echo "smoke-all-photos: $PASS passed, $FAIL failed"
if [ "$FAIL" -eq 0 ] && [ -n "${KEEP_DB:-}" ]; then
  # A copy needs the database to itself.
  stop_servers
  admin "DROP DATABASE IF EXISTS $KEEP_DB" >/dev/null 2>&1
  admin "CREATE DATABASE $KEEP_DB TEMPLATE $DB" >/dev/null && echo "kept a copy as $KEEP_DB"
fi
[ "$FAIL" -eq 0 ] || exit 1
[ "${SCALE:-0}" = 1 ] || exit 0

# ---------------------------------------------------------------------------
# Rule 7, at scale, in a release build: 70,000 photos of Pat's, 30,000 in
# Family Shared (8,000 of them copies of his), two shared albums overlapping
# both, and 45,000 in libraries he isn't in. A third of each library's photos
# are Live Photos, whose motion halves are rows too; one in twelve has no
# place, as photos with no location come in.
echo
echo "At scale"
stop_servers
(cd "$SERVER_DIR" && swift build -c release >/dev/null 2>&1) || { echo "release build failed"; exit 1; }
RBIN="$(cd "$SERVER_DIR" && swift build -c release --show-bin-path)/FrameStationServer"
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
serve "$RBIN" $PORT "$ROOT/scale.log"; SERVER=$STARTED
psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -q -v ON_ERROR_STOP=1 >/dev/null <<'SQL' || { echo "scale seeding failed"; exit 1; }
SELECT setseed(0.42);
INSERT INTO users (id, display_name) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'Pat'), ('00000000-0000-0000-0000-00000000000b', 'Morgan'),
  ('00000000-0000-0000-0000-00000000000c', 'Lorie'), ('00000000-0000-0000-0000-00000000000d', 'Sam');
INSERT INTO devices (user_id, name, platform, token_hash) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'pat', 'ios', encode(sha256('scale-pat'), 'hex'));
INSERT INTO spaces (id, kind, name, created_by) VALUES
  ('10000000-0000-0000-0000-00000000000a', 'personal', 'Personal Space', '00000000-0000-0000-0000-00000000000a'),
  ('10000000-0000-0000-0000-00000000000b', 'personal', 'Personal Space', '00000000-0000-0000-0000-00000000000b'),
  ('10000000-0000-0000-0000-00000000000c', 'personal', 'Personal Space', '00000000-0000-0000-0000-00000000000c'),
  ('10000000-0000-0000-0000-00000000000d', 'personal', 'Personal Space', '00000000-0000-0000-0000-00000000000d'),
  ('20000000-0000-0000-0000-000000000001', 'shared', 'Romero Family', '00000000-0000-0000-0000-00000000000b'),
  ('30000000-0000-0000-0000-000000000001', 'album', 'Beach Week', '00000000-0000-0000-0000-00000000000b'),
  ('30000000-0000-0000-0000-000000000002', 'album', 'Cousins', '00000000-0000-0000-0000-00000000000c');
INSERT INTO space_members (space_id, user_id, role) VALUES
  ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000a', 'owner'),
  ('10000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-00000000000b', 'owner'),
  ('10000000-0000-0000-0000-00000000000c', '00000000-0000-0000-0000-00000000000c', 'owner'),
  ('10000000-0000-0000-0000-00000000000d', '00000000-0000-0000-0000-00000000000d', 'owner'),
  ('20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000b', 'owner'),
  ('20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'contributor'),
  ('20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c', 'contributor'),
  ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000b', 'owner'),
  ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'contributor'),
  ('30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000c', 'owner'),
  ('30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000a', 'contributor');
-- 400 places; a day's photos are mostly in one, every tenth day wanders.
CREATE TEMP TABLE places AS
SELECT p, 25 + random() * 20 AS lat, -120 + random() * 50 AS lon, 'Town ' || p || ', State' AS name
FROM generate_series(0, 399) p;
CREATE TEMP TABLE originals (n int, owner uuid, space uuid, sha text, at timestamp, place int, live boolean);
INSERT INTO originals
SELECT i, '00000000-0000-0000-0000-00000000000a', '10000000-0000-0000-0000-00000000000a',
       md5('pat' || i) || md5('pat2' || i),
       timestamp '2012-01-01' + ((i * 4000 / 70000) * 1.35) * interval '1 day' + (random() * 14 + 7) * interval '1 hour',
       CASE WHEN (i * 4000 / 70000) % 10 = 0 AND random() < 0.5
            THEN ((i * 4000 / 70000) * 7 + 1) % 400 ELSE ((i * 4000 / 70000) * 7) % 400 END,
       random() < 0.3
FROM generate_series(1, 70000) i;
INSERT INTO originals
SELECT 100000 + i, CASE WHEN i % 2 = 0 THEN '00000000-0000-0000-0000-00000000000b'::uuid ELSE '00000000-0000-0000-0000-00000000000c'::uuid END,
       '20000000-0000-0000-0000-000000000001', md5('fs' || i) || md5('fs2' || i),
       timestamp '2014-01-01' + ((i * 2500 / 22000) * 1.9) * interval '1 day' + (random() * 14 + 7) * interval '1 hour',
       ((i * 2500 / 22000) * 11) % 400, random() < 0.3
FROM generate_series(1, 22000) i;
INSERT INTO originals
SELECT 200000 + i, '00000000-0000-0000-0000-00000000000b', '30000000-0000-0000-0000-000000000001',
       md5('a1' || i) || md5('a12' || i),
       timestamp '2019-07-01' + (i / 100) * interval '1 day' + (random() * 10 + 8) * interval '1 hour', 17, false
FROM generate_series(1, 1000) i;
INSERT INTO originals
SELECT 300000 + i, '00000000-0000-0000-0000-00000000000c', '30000000-0000-0000-0000-000000000002',
       md5('a2' || i) || md5('a22' || i),
       timestamp '2016-01-01' + (i / 20) * interval '7 day' + (random() * 10 + 8) * interval '1 hour', (i / 20) % 400, false
FROM generate_series(1, 1500) i;
INSERT INTO originals
SELECT 400000 + i, '00000000-0000-0000-0000-00000000000b', '10000000-0000-0000-0000-00000000000b',
       md5('m' || i) || md5('m2' || i),
       timestamp '2013-01-01' + (i / 8) * interval '1 day' + (random() * 14 + 7) * interval '1 hour', ((i / 8) * 3) % 400, random() < 0.3
FROM generate_series(1, 25000) i;
INSERT INTO originals
SELECT 500000 + i, '00000000-0000-0000-0000-00000000000c', '10000000-0000-0000-0000-00000000000c',
       md5('l' || i) || md5('l2' || i),
       timestamp '2015-01-01' + (i / 6) * interval '1 day' + (random() * 14 + 7) * interval '1 hour', ((i / 6) * 5) % 400, random() < 0.3
FROM generate_series(1, 15000) i;
INSERT INTO originals
SELECT 600000 + i, '00000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000d',
       md5('s' || i) || md5('s2' || i),
       timestamp '2018-01-01' + (i / 5) * interval '1 day' + (random() * 14 + 7) * interval '1 hour', ((i / 5) * 13) % 400, false
FROM generate_series(1, 5000) i;
-- Copies, each its own asset row, as sharing makes them.
CREATE TEMP TABLE copies (n int, space uuid, by uuid);
INSERT INTO copies SELECT n, '20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a'
  FROM originals WHERE space = '10000000-0000-0000-0000-00000000000a' AND n % 9 = 0 LIMIT 8000;
INSERT INTO copies SELECT n, '30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000b'
  FROM (SELECT n FROM copies WHERE space = '20000000-0000-0000-0000-000000000001' LIMIT 500) x;
INSERT INTO copies SELECT n, '30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a'
  FROM originals WHERE space = '10000000-0000-0000-0000-00000000000a' AND n % 9 = 4 LIMIT 500;
INSERT INTO copies SELECT n, '30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000b'
  FROM originals WHERE space = '20000000-0000-0000-0000-000000000001' AND n % 22 = 3 LIMIT 1000;
INSERT INTO copies SELECT n, '30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000c'
  FROM originals WHERE space = '10000000-0000-0000-0000-00000000000a' AND n % 9 = 7 LIMIT 500;
CREATE TEMP TABLE rows_ AS
SELECT gen_random_uuid() AS asset, gen_random_uuid() AS placement, o.n, o.space, o.owner AS by,
       o.sha, o.at, o.place, o.live, false AS copy
FROM originals o
UNION ALL
SELECT gen_random_uuid(), gen_random_uuid(), c.n, c.space, c.by, o.sha, o.at, o.place, o.live, true
FROM copies c JOIN originals o ON o.n = c.n;
INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, captured_at, captured_tz_off,
                    lat, lon, place_name, local_captured_at, derived_at, thumbhash, exif, live_group_id, created_at)
SELECT r.asset, r.sha, 2500000, 'photo', 'image/heic', 4032, 3024, r.at AT TIME ZONE 'UTC', 0,
       p.lat, p.lon, p.name, r.at, now(), decode(repeat('ab', 25), 'hex'), '[]'::jsonb,
       CASE WHEN r.live THEN md5(r.sha)::uuid END, r.at AT TIME ZONE 'UTC'
FROM rows_ r JOIN places p ON p.p = r.place;
CREATE TEMP TABLE halves AS
SELECT gen_random_uuid() AS asset, gen_random_uuid() AS placement, r.space, r.by, r.sha, r.at, r.place
FROM rows_ r WHERE r.live;
INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height, duration_ms, captured_at,
                    captured_tz_off, lat, lon, place_name, local_captured_at, derived_at, thumbhash, exif,
                    live_group_id, created_at)
SELECT h.asset, md5('mov' || h.sha) || md5('mov2' || h.sha), 3000000, 'video', 'video/quicktime', 1920, 1440, 2900,
       h.at AT TIME ZONE 'UTC', 0, p.lat, p.lon, p.name, h.at, now(), decode(repeat('ab', 25), 'hex'),
       '[]'::jsonb, md5(h.sha)::uuid, h.at AT TIME ZONE 'UTC'
FROM halves h JOIN places p ON p.p = h.place;
INSERT INTO space_assets (id, space_id, asset_id, uploaded_by_user_id, uploaded_at, on_device, filename)
SELECT placement, space, asset, by, at AT TIME ZONE 'UTC' + CASE WHEN copy THEN interval '30 day' ELSE interval '1 hour' END,
       false, 'IMG_' || n || '.HEIC'
FROM rows_
UNION ALL
SELECT placement, space, asset, by, at AT TIME ZONE 'UTC' + interval '1 hour', false, 'IMG_' || 'mov' || '.MOV'
FROM halves;
-- Photos with no location.
UPDATE assets SET lat = NULL, lon = NULL, place_name = NULL WHERE get_byte(decode(substr(sha256, 1, 2), 'hex'), 0) < 21;
-- The change log those writes made: an insert, then an update when the
-- thumbnail was ready.
INSERT INTO change_log (space_id, entity, entity_id, op, at)
SELECT space_id, 'space_asset', id, op, at FROM (
  SELECT sa.space_id, sa.id, 'insert' AS op, sa.uploaded_at AS at FROM space_assets sa
  UNION ALL
  SELECT sa.space_id, sa.id, 'update', sa.uploaded_at + interval '1 minute' FROM space_assets sa
) x ORDER BY at;
INSERT INTO content_reports (space_asset_id, reporter_id, reason)
SELECT sa.id, '00000000-0000-0000-0000-00000000000a', 'other'
FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
WHERE sa.space_id = '20000000-0000-0000-0000-000000000001' AND a.media_type = 'photo'
ORDER BY sa.id LIMIT 40;
INSERT INTO space_asset_favorites (space_asset_id, user_id)
SELECT sa.id, '00000000-0000-0000-0000-00000000000a' FROM space_assets sa
WHERE sa.space_id = '10000000-0000-0000-0000-00000000000a' ORDER BY sa.id LIMIT 2000;
ANALYZE;
SQL
# The server's own passes over 190,000 new rows would be timed too: let them
# finish, and drop the thumbnails it would make of files that don't exist.
for _ in $(seq 1 60); do sleep 2; c=$(ps -o pcpu= -p $SERVER | tr -d ' '); [ "${c%.*}" -lt 2 ] && break; done
q "DELETE FROM derivation_jobs" >/dev/null 2>&1
cat > "$ROOT/time.py" <<'PY'
import http.client, json, statistics, sys, time
port, token, runs = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
connection = http.client.HTTPConnection("127.0.0.1", port)
for path in sys.argv[4:]:
    times = []
    for _ in range(runs):
        start = time.perf_counter()
        connection.request("GET", path, headers={"Authorization": "Bearer " + token})
        reply = connection.getresponse(); body = reply.read()
        times.append((time.perf_counter() - start) * 1000)
        if reply.status != 200: sys.exit(f"{path}: {reply.status}")
    print(f"{path} {times[0]:.1f} {statistics.median(times[1:]):.1f}")
PY
PAT=10000000-0000-0000-0000-00000000000a; FAM=20000000-0000-0000-0000-000000000001
curl -s "$API/v1/library/timeline?zoom=day" -H "Authorization: Bearer scale-pat" > "$ROOT/scale.json"
read -r busiest ordinary <<< "$(python3 -c "
import json; b = json.load(open('$ROOT/scale.json'))['buckets']
s = sorted(b, key=lambda x: x['count']); print(s[-1]['key'], s[len(s)//2]['key'])")"
python3 "$ROOT/time.py" $PORT scale-pat 6 \
  "/v1/library/timeline?zoom=day" "/v1/spaces/$PAT/timeline?zoom=day" \
  "/v1/library/timeline?zoom=month" "/v1/spaces/$PAT/timeline?zoom=month" \
  "/v1/library/timeline?zoom=year" "/v1/spaces/$PAT/timeline?zoom=year" \
  "/v1/library/timeline/$ordinary?zoom=day" "/v1/spaces/$PAT/timeline/$ordinary?zoom=day" \
  "/v1/library/timeline/$busiest?zoom=day" "/v1/spaces/$PAT/timeline/$busiest?zoom=day" \
  "/v1/library/changes?since=0&limit=500" "/v1/spaces/$PAT/changes?since=0&limit=500" \
  "/v1/spaces/$FAM/changes?since=0&limit=500" > "$ROOT/times.txt" || { echo "timing failed"; exit 1; }
echo "  route  first  median (ms), release build"
sed 's/^/    /' "$ROOT/times.txt"
ms(){ grep -F "$1 " "$ROOT/times.txt" | awk '{print $3}'; }
within(){ python3 -c "print('yes' if $1 <= $2 else 'no: %s against %s' % ($1, $2))"; }
for zoom in day month year; do
  check "the $zoom manifest within twice your library's" "yes" \
    "$(within "$(ms "/v1/library/timeline?zoom=$zoom")" "2 * $(ms "/v1/spaces/$PAT/timeline?zoom=$zoom")")"
done
check "an ordinary day's page ($ordinary) in 10 ms" "yes" "$(within "$(ms "/v1/library/timeline/$ordinary?zoom=day")" 10)"
echo
echo "smoke-all-photos at scale: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
