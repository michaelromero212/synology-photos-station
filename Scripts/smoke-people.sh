#!/bin/bash
# People: the NAS groups the faces in an owner's library into the people in
# it, the owner names them, and their word is final. See NAS-ANALYSIS.md §6
# and PeopleClusterer.
#
# What it checks:
#  - two people are found, and strangers in one photo each aren't anyone;
#  - two faces in one photo stay two people;
#  - a name sticks;
#  - a borderline face becomes "Is this …?", and yes and no both stick;
#  - "Not this person" sticks, and merging joins two people;
#  - someone's photos come newest first, a page at a time;
#  - relationships and "This is me", one of them at most;
#  - no Together row, though an album of two saved by an older app opens;
#  - a photo's people, and correcting them: someone else, someone new, nobody;
#  - a face lying on its side is stood up in its picture, and an upright one
#    isn't turned;
#  - a face from HDR video moves to crop version 7 once its clip is measured,
#    and its v6 circles go; a face from SDR video stays at 6;
#  - a face is cut inside the black bars an app saved around its picture, and
#    a dark part of the picture itself stays in;
#  - a circle is a clean headshot, from a photo with pixels enough for the big
#    face on someone's own page over one the app would enlarge;
#  - who was there, under a day's title; a birthday named for whose it was,
#    with the age a child turned, from the cake where two photos of it say so
#    and from first appearance otherwise; a family's Christmas under their
#    name, and Over the Years knowing whose birthday comes round;
#  - a card shows whoever it names, a featured photo's too, and a featured
#    photo from a party too short to be an album still says whose it was;
#  - a face in a family library's photo joins someone the owner named, or
#    is asked about, but never starts anyone: strangers there who look alike
#    are no one until a face in his own photos makes them someone and he
#    names them;
#  - People off forgets everyone and keeps no face templates; on, it's back;
#  - face pictures are served, only to the owner;
#  - Delete AI data takes it all.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-people.sh
#
# Runs its own server and database. The analyzer is a stand-in: each photo's
# faces are made-up vectors around one of two people, or a stranger, so who
# is who is known in advance. No one's real face is involved. The photos are
# noise images made for the run.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_people; PORT=8103; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/people"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
mkdir -p "$HOME/.framestation-dev/sock"; SOCK="$HOME/.framestation-dev/sock/people-smoke.sock"
export FRAMESTATION_ANALYZER_SOCKET="$SOCK" FRAMESTATION_ANALYSIS_START_DELAY=1 FRAMESTATION_ANALYSIS_IDLE=2
export FRAMESTATION_PEOPLE_START_DELAY=2 FRAMESTATION_PEOPLE_INTERVAL=3 FRAMESTATION_PEOPLE_SETTLE=0
# Five to a page, so Emma's eight photos are two pages.
export FRAMESTATION_PERSON_PAGE=5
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
until_true(){ local n=$1; shift; for _ in $(seq 1 "$n"); do eval "$@" && return 0; sleep 1; done; return 1; }

"$SERVER_DIR/../Analyzer/dev.sh" setup >/dev/null || { echo "analyzer setup failed"; exit 1; }
PY="$HOME/.framestation-dev/analyzer/venv/bin/python"
(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

# The stand-in analyzer. $ROOT/plan.json maps a file's SHA-256 to its faces,
# each "emma", "jack", "kid", "cousin", "near-emma" (about as like Emma as a
# sibling) or "stranger". A face is its person's direction at cosine 0.95 plus noise of
# its own, so each person's faces are a tight group. A sibling-close face is
# at 0.46, which lands 0.457 ± 0.009 from Emma's faces: always inside the
# 0.40–0.50 band where the NAS asks rather than decides. At 0.8 the group's
# own noise moved that by ± 0.02, and one run in a few put a face outside.
cat > "$ROOT/fake.py" <<'PY'
import base64, hashlib, http.server, json, os, socketserver, sys
import numpy as np
sock, plan_path = sys.argv[1:3]
def unit(v): return v / np.linalg.norm(v)
people = {name: unit(np.random.default_rng(seed).standard_normal(128)) for name, seed in (("emma", 1), ("jack", 2), ("kid", 3), ("cousin", 4))}
def face_vector(who, seed):
    rng = np.random.default_rng(seed)
    noise = rng.standard_normal(128)
    if who == "stranger":
        return unit(noise)
    target = people["emma" if who == "near-emma" else who]
    noise = unit(noise - (noise @ target) * target)
    c = 0.46 if who == "near-emma" else 0.95
    return unit(c * target + np.sqrt(1 - c * c) * noise)
def b64(v): return base64.b64encode(np.asarray(v, dtype="<f4").tobytes()).decode()
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def address_string(self): return "local"
    def log_message(self, *a): pass
    def reply(self, body):
        data = json.dumps(body).encode(); self.send_response(200)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        self.reply({"status": "ok", "protocol": 1, "analyzer": 1, "threads": 1,
                    "models": {"scene": "siglip2-base-patch32-256@0ddb7507cfcb"}})
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        sha = os.path.basename(request["path"]).split(".")[0]
        plan = json.load(open(plan_path)) if os.path.exists(plan_path) else {}
        faces = []
        for i, entry in enumerate(plan.get(sha, [])):
            # "stranger@90": a face turned a quarter clockwise in the picture,
            # so its eyes are one above the other. "kid@clean": a headshot,
            # level, facing the camera, sharp, with room around it; "@soft"
            # the same but blurry and bigger; "@side" sharp and bigger but
            # turned away; "@edge" sharp and bigger but at the photo's edge;
            # "@low" a headshot low in its photo, its circle reaching past the
            # picture's bottom; "@far" a headshot that looks smaller in the
            # analyzer's render than "@clean", as a face in a big photo does
            # beside one filling a small photo.
            who, _, turn = entry.partition("@")
            x = 0.1 + 0.45 * i
            cx, cy = x + .15, .4
            box, size, sharp = [x, 0.2, 0.3, 0.4], 120, 50.0
            if turn == "90":
                marks = [cx, cy - .06, cx, cy + .06, cx - .04, cy, cx - .1, cy - .05, cx - .1, cy + .05]
            elif turn in ("clean", "soft", "side", "edge", "low", "far"):
                bx = 0.0 if turn == "edge" else 0.4
                by = 0.55 if turn == "low" else 0.3
                box, cx, cy = [bx, by, 0.15, 0.2], bx + .075, by + .1
                nose = cx - .028 if turn == "side" else cx
                marks = [cx - .03, cy - .03, cx + .03, cy - .03, nose, cy + .01, cx - .02, cy + .05, cx + .02, cy + .05]
                size = {"clean": 120, "soft": 200, "side": 300, "edge": 300, "low": 120, "far": 100}[turn]
                sharp = {"clean": 300.0, "soft": 5.0, "side": 400.0, "edge": 400.0, "low": 300.0, "far": 300.0}[turn]
            else:
                marks = [x + .08, .3, x + .2, .3, x + .14, .38, x + .1, .46, x + .2, .46]
            faces.append({"box": box,
                          "landmarks": marks,
                          "score": 0.95, "size": size, "sharpness": sharp,
                          "embedding": b64(face_vector(who, int(hashlib.sha256((sha + str(i)).encode()).hexdigest()[:8], 16)))})
        scene = b64(unit(np.random.default_rng(int(sha[:8], 16)).standard_normal(768)))
        # A video's faces are in the frame a second in.
        ms = 1000 if request.get("kind") == "video" else None
        self.reply({"protocol": 1, "analyzer": 1, "timings": {"totalMS": 1},
                    "models": {"scene": "siglip2-base-patch32-256@0ddb7507cfcb"},
                    "frames": [{"ms": ms, "width": 640, "height": 480, "scene": scene, "faces": faces}]})
socketserver.UnixStreamServer(sock, H).serve_forever()
PY
rm -f "$SOCK"; "$PY" "$ROOT/fake.py" "$SOCK" "$ROOT/plan.json" > "$ROOT/analyzer.log" 2>&1 & ANALYZER=$!
until_true 20 '[ -S "$SOCK" ]'
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER $ANALYZER 2>/dev/null; wait $SERVER $ANALYZER 2>/dev/null; rm -rf "$ROOT/files" "$ROOT/blobroot" "$SOCK"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
until_true 60 'curl -s -o /dev/null "$API/health"' || { echo "server didn't start"; tail -20 "$ROOT/server.log"; exit 1; }

newuser(){ local c; c=$(cli invite | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"$1-phone\",\"platform\":\"ios\"}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"],d["user"]["id"])'; }
read -r T1 P1 U1 <<< "$(newuser Owner)"
read -r T2 P2 U2 <<< "$(newuser Neighbor)"
A1="Authorization: Bearer $T1"; A2="Authorization: Bearer $T2"

# photo <name> <width> <day> <faces…> → asset id, with the plan recorded. The
# day is MM-DD in 2025, or a whole YYYY-MM-DD; the minute comes from the width,
# so photos of one day are moments apart, as at a real party. 480 tall, or
# PHOTO_HEIGHT (a multiple of 8, as is the width then). Into the owner's own
# library, or PHOTO_SPACE as whoever PHOTO_AUTH is.
# Noise, except a "grad…" photo: red runs with x and green with y, so a face
# cut from it says which way it was turned. A "bar…" or "dusk…" photo is
# noise over its top 380 rows and a band under them: black, as an app saves a
# picture into a taller frame, or a dark gray that's part of the picture.
photo(){
  local name=$1 width=$2 day=$3; shift 3
  local height=${PHOTO_HEIGHT:-480} space=${PHOTO_SPACE:-$P1} auth=${PHOTO_AUTH:-$A1}
  local f="$ROOT/files/$name.jpg" sha size up w="$ROOT/files"
  if [[ $name == grad* ]]; then
    vips xyz "$w/xyz.v" "$width" 480 >/dev/null 2>&1
    vips extract_band "$w/xyz.v" "$w/x.v" 0 >/dev/null 2>&1; vips extract_band "$w/xyz.v" "$w/y.v" 1 >/dev/null 2>&1
    vips linear "$w/x.v" "$w/r.v" "$(python3 -c "print(255 / ($width - 1))")" 0 --uchar >/dev/null 2>&1
    vips linear "$w/y.v" "$w/g.v" "$(python3 -c "print(255 / 479)")" 0 --uchar >/dev/null 2>&1
    vips black "$w/z0.v" "$width" 480 >/dev/null 2>&1; vips cast "$w/z0.v" "$w/z.v" uchar >/dev/null 2>&1
    vips bandjoin "$w/r.v $w/g.v $w/z.v" "$w/rgb.v" >/dev/null 2>&1; vips copy "$w/rgb.v" "$f[Q=95]" >/dev/null 2>&1
  elif [[ $name == bar* || $name == dusk* ]]; then
    vips gaussnoise "$w/n.v" "$width" 380 >/dev/null 2>&1
    vips embed "$w/n.v" "$w/e.v" 0 0 "$width" 480 --extend background \
      --background "$([[ $name == bar* ]] && echo 0 || echo 12)" >/dev/null 2>&1
    vips copy "$w/e.v" "$f" >/dev/null 2>&1
  elif [ "$height" -gt 480 ]; then
    # Smooth, so a big photo is a small file.
    vips gaussnoise "$w/s.v" $((width / 8)) $((height / 8)) >/dev/null 2>&1
    vips resize "$w/s.v" "$w/n.v" 8 >/dev/null 2>&1; vips copy "$w/n.v" "$f" >/dev/null 2>&1
  else
    vips gaussnoise "$w/n.v" "$width" 480 >/dev/null 2>&1; vips copy "$w/n.v" "$f" >/dev/null 2>&1
  fi
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  python3 -c "import json,os,sys; p=sys.argv[1]; d=json.load(open(p)) if os.path.exists(p) else {}; d[sys.argv[2]]=sys.argv[3:]; json.dump(d, open(p,'w'))" "$ROOT/plan.json" "$sha" "$@"
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "$auth" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$space\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$name.jpg\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "$auth" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$auth" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$space\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$width,\"height\":$height,\"capturedAt\":\"$([ ${#day} -eq 10 ] && echo "$day" || echo "2025-$day")T12:$(printf %02d $((width % 60))):00Z\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}

echo "A library: Emma, Jack, both together, and strangers"
EMMA=(); for i in 1 2 3 4 5 6; do EMMA+=("$(photo "emma$i" $((600 + i)) "03-0${i}" emma)"); done
JACK=(); for i in 1 2 3 4 5; do JACK+=("$(photo "jack$i" $((620 + i)) "04-0${i}" jack)"); done
BOTH=(); for i in 1 2; do BOTH+=("$(photo "both$i" $((640 + i)) "05-0${i}" emma jack)"); done
for i in 1 2 3; do photo "stranger$i" $((660 + i)) "06-0${i}" stranger >/dev/null; done
until_true 60 '[ "$(q "SELECT count(*) FROM assets WHERE derived_at IS NOT NULL")" = "16" ]'
cli analysis enroll Owner >/dev/null
until_true 90 '[ "$(q "SELECT count(*) FROM nas_analysis WHERE user_id = '"'$U1'"'")" = "16" ]'
until_true 60 '[ "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | jq '"'"'["people"].__len__()'"'"')" = "2" ]'
PEOPLE=$(curl -s "$API/v1/spaces/$P1/people" -H "$A1")
check "two people found" "2" "$(echo "$PEOPLE" | jq '["people"].__len__()')"
# Nothing has asked for a face yet: each person's circle is cut after the
# grouping pass, so scrolling People finds them all made. See FaceCropWarmer.
# A face key is "<first 12 of the file's SHA-256>-<ordinal>-v<crop version>".
is_cut(){ local sha=${1%%-*} rest=${1#*-}; local ordinal=${rest%%-*}
  find "$ROOT/blobroot/derivatives" -type f -path "*/$sha*/face${rest##*-v}-$ordinal-*.jpg" | grep -q .; }
FACES=$(echo "$PEOPLE" | python3 -c 'import sys,json; print(" ".join(p["face"] for p in json.load(sys.stdin)["people"]))')
all_cut(){ for f in $FACES; do is_cut "$f" || return 1; done; }
until_true 30 all_cut
check "each person's circle is cut before anyone asks" "yes" "$(all_cut && echo yes || echo no)"
# And large, for the top of their own page, after the small ones.
is_cut_large(){ local sha=${1%%-*} rest=${1#*-}; local ordinal=${rest%%-*}
  find "$ROOT/blobroot/derivatives" -type f -path "*/$sha*/face${rest##*-v}-$ordinal-*-768px.jpg" | grep -q .; }
all_cut_large(){ for f in $FACES; do is_cut_large "$f" || return 1; done; }
until_true 30 all_cut_large
check "and each one's large circle" "yes" "$(all_cut_large && echo yes || echo no)"
has "and the server says so" "of 2 face circles" "$(cat "$ROOT/server.log")"
check "in 8 and 7 photos" "8,7" "$(echo "$PEOPLE" | python3 -c 'import sys,json; print(",".join(str(p["photoCount"]) for p in json.load(sys.stdin)["people"]))')"
tiers(){ python3 -c 'import sys,json; print(",".join(str(p.get("tier")) for p in json.load(sys.stdin)["people"]))'; }
# 20+ photos over 5+ days to be suggested for a name; fewer, over 2+ days,
# waits behind More People. See PeopleController.Tier.
check "seen on 8 and 7 days, but in under 20 photos: behind More People" "more,more" "$(echo "$PEOPLE" | tiers)"
check "and so not on the page's People row" "0" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | jq '["people"].__len__()')"
check "a stranger in one photo isn't anyone" "0" "$(q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.width IN (661, 662, 663)")"
check "two faces in one photo are two people" "2" "$(q "SELECT count(DISTINCT person_id) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${BOTH[0]}' AND pf.state = 'auto'")"
E=$(q "SELECT pf.person_id FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${EMMA[0]}' LIMIT 1")
J=$(q "SELECT pf.person_id FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${JACK[0]}' LIMIT 1")

echo "Naming"
check "naming answers with the person" "Emma" "$(curl -s -X PUT "$API/v1/spaces/$P1/people/$E" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"  Emma "}' | jq '["name"]')"
has "the page's People row starts with her" "Emma" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | python3 -c 'import sys,json; print([p.get("name") for p in json.load(sys.stdin)["people"]][0])')"
BEFORE=$(q "SELECT count(*) || '/' || count(DISTINCT person_id) FROM person_faces")
MATCHES=$(cli analysis people-matches Owner 2>&1)
has "the matches report counts the library" "1 named, 0 suggested, 1 under More People" "$MATCHES"
has "Jack looks like no one named, so he's left alone" "Would fold in 0, ask about 0, leave 1" "$MATCHES"
has "and it lists the named people" "Named people and the other named person" "$MATCHES"
check "the report changes nothing" "$BEFORE" "$(q "SELECT count(*) || '/' || count(DISTINCT person_id) FROM person_faces")"
check "named, she's on top; Jack still waits behind More People" "named,more" "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | tiers)"
check "and the row is just her" "1" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | jq '["people"].__len__()')"
check "her photos are a collection" "8" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=person&key=$E" -H "$A1" | jq '["total"]')"
ITEMS=$(curl -s "$API/v1/spaces/$P1/collections/items?kind=person&key=$E" -H "$A1")
check "newest first" "${BOTH[1]}" "$(echo "$ITEMS" | jq '["items"][0]["assetID"]')"
check "a page at a time" "5 5" "$(echo "$ITEMS" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(len(d["items"]), d.get("nextOffset"))')"
check "and the next page is the rest" "3 None ${EMMA[0]}" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=person&key=$E&offset=5" -H "$A1" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(len(d["items"]), d.get("nextOffset"), d["items"][-1]["assetID"])')"
check "other collections still come whole, oldest first" "None" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=recentlyAdded&key=30" -H "$A1" | jq '.get("nextOffset")')"
check "her face is a picture" "200 image/jpeg" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$API/v1/spaces/$P1/people/$E/face" -H "$A1")"
check "so is one face in a photo" "200" "$(code "$API/v1/spaces/$P1/assets/${BOTH[0]}/faces/0" -H "$A1")"
# Two sizes: small for the rows, large for the big circles. See FaceCrop.
face_width(){ curl -s "$1" -H "$A1" -o "$ROOT/face.jpg" && vipsheader -f width "$ROOT/face.jpg"; }
check "a face is small unless asked" "256" "$(face_width "$API/v1/spaces/$P1/people/$E/face")"
check "and large for a big circle" "768" "$(face_width "$API/v1/spaces/$P1/people/$E/face?size=768")"
check "one face in a photo too" "768" "$(face_width "$API/v1/spaces/$P1/assets/${BOTH[0]}/faces/0?size=768")"
check "any other size gets one of the two: large over the small one" "768 256" "$(face_width "$API/v1/spaces/$P1/people/$E/face?size=5000") $(face_width "$API/v1/spaces/$P1/people/$E/face?size=100")"
has "and the NAS says it makes them" "large-faces" "$(curl -s "$API/health")"
check "an unnamed person can't be asked about" "0" "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; print([p["questions"] for p in json.load(sys.stdin)["people"] if p.get("name") is None][0])')"

echo "Is this Emma?"
NEAR1=$(photo "near1" 680 "07-01" near-emma); NEAR2=$(photo "near2" 681 "07-02" near-emma)
until_true 60 '[ "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '"'"'["suggestions"].__len__()'"'"')" = "2" ]'
S=$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1")
check "a sibling-close face is a question, not a member" "2" "$(echo "$S" | jq '["suggestions"].__len__()')"
check "the question count is on her card" "2" "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; print([p["questions"] for p in json.load(sys.stdin)["people"] if p.get("name") == "Emma"][0])')"
# Cut large by the pass that asked them, so the questions open with their
# faces, sharp, rather than gray. See FaceCropWarmer.
QFACES="$(q "SELECT left(sha256, 12) FROM assets WHERE id = '$NEAR1'")-0-v6 $(q "SELECT left(sha256, 12) FROM assets WHERE id = '$NEAR2'")-0-v6"
questions_cut(){ for f in $QFACES; do is_cut_large "$f" || return 1; done; }
until_true 30 questions_cut
check "the faces she's asked about are cut before anyone asks" "yes" "$(questions_cut && echo yes || echo no)"
has "and the server counts them" "of 2 question faces" "$(cat "$ROOT/server.log")"
# Bodies made first: inside "$( … )", bash brace-expands a JSON object's
# commas and sends three words instead of one body.
YES=$(printf '{"assetID":"%s","ordinal":0,"isPerson":true}' "$NEAR1")
NO=$(printf '{"assetID":"%s","ordinal":0,"isPerson":false}' "$NEAR2")
check "yes makes it hers" "9" "$(curl -s -X POST "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" -H 'Content-Type: application/json' -d "$YES" | jq '["photoCount"]')"
curl -s -X POST "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" -H 'Content-Type: application/json' -d "$NO" >/dev/null
sleep 8
check "no stays no, and yes stays yes" "rejected confirmed" "$(q "SELECT string_agg(state, ' ' ORDER BY a.width DESC) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id IN ('$NEAR1', '$NEAR2') AND pf.person_id = '$E'")"
check "nothing left to ask" "0" "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '["suggestions"].__len__()')"

echo "Who people are to the owner"
check "Jack has a name too" "Jack" "$(curl -s -X PUT "$API/v1/spaces/$P1/people/$J" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Jack"}' | jq '["name"]')"
check "Emma is a daughter" "daughter" "$(curl -s -X PUT "$API/v1/spaces/$P1/people/$E/relation" -H "$A1" -H 'Content-Type: application/json' -d '{"relation":"daughter"}' | jq '["relation"]')"
check "a word the server doesn't know is refused" "400" "$(code -X PUT "$API/v1/spaces/$P1/people/$E/relation" -H "$A1" -H 'Content-Type: application/json' -d '{"relation":"dragon"}')"
check "this is me" "True" "$(curl -s -X PUT "$API/v1/spaces/$P1/people/$J/me" -H "$A1" -H 'Content-Type: application/json' -d '{"isMe":true}' | jq '["isMe"]')"
curl -s -X PUT "$API/v1/spaces/$P1/people/$E/me" -H "$A1" -H 'Content-Type: application/json' -d '{"isMe":true}' >/dev/null
check "only one me, and me isn't my own daughter" "False True None" "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; p={x.get("name"): x for x in json.load(sys.stdin)["people"]}; print(p["Jack"]["isMe"], p["Emma"]["isMe"], p["Emma"].get("relation"))')"
curl -s -X PUT "$API/v1/spaces/$P1/people/$E/me" -H "$A1" -H 'Content-Type: application/json' -d '{"isMe":false}' >/dev/null
curl -s -X PUT "$API/v1/spaces/$P1/people/$E/relation" -H "$A1" -H 'Content-Type: application/json' -d '{"relation":"daughter"}' >/dev/null

echo "No Together"
check "the page has no Together row" "None" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | jq '.get("together")')"
check "an album of two an older app saved still opens" "2" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=together&key=$E,$J" -H "$A1" | jq '["total"]')"
check "someone else's album of them finds nothing" "0" "$(curl -s "$API/v1/spaces/$P2/collections/items?kind=together&key=$E,$J" -H "$A2" | jq '["total"]')"

echo "The people in a photo"
names(){ python3 -c 'import sys,json; print(",".join(str(f.get("name")) for f in json.load(sys.stdin)["faces"]))'; }
check "a photo lists who's in it, left to right" "Emma,Jack" "$(curl -s "$API/v1/spaces/$P1/assets/${BOTH[0]}/people" -H "$A1" | names)"
check "a face can be someone new" "Emma,Jake" "$(curl -s -X PUT "$API/v1/spaces/$P1/assets/${BOTH[0]}/faces/1/person" -H "$A1" -H 'Content-Type: application/json' -d '{"newName":"Jake"}' | names)"
check "and Jack never gets it back" "rejected" "$(q "SELECT pf.state FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${BOTH[0]}' AND pf.ordinal = 1 AND pf.person_id = '$J'")"
check "or nobody: Not Jake" "Emma,None" "$(curl -s -X PUT "$API/v1/spaces/$P1/assets/${BOTH[0]}/faces/1/person" -H "$A1" -H 'Content-Type: application/json' -d '{}' | names)"
sleep 8
check "and it stays nobody's" "Emma,None" "$(curl -s "$API/v1/spaces/$P1/assets/${BOTH[0]}/people" -H "$A1" | names)"
check "someone else can't see who's in it" "404" "$(code "$API/v1/spaces/$P1/assets/${BOTH[0]}/people" -H "$A2")"
check "nor say who it is" "404" "$(code -X PUT "$API/v1/spaces/$P1/assets/${BOTH[0]}/faces/0/person" -H "$A2" -H 'Content-Type: application/json' -d '{}')"

echo "Faces stood up"
TILTED=$(photo "grad1" 730 "06-10" "stranger@90"); UPRIGHT=$(photo "grad2" 731 "06-11" stranger)
until_true 90 '[ "$(q "SELECT count(*) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256 WHERE a.id IN ('"'$TILTED'"', '"'$UPRIGHT'"')")" = "2" ]'
# Along the crop's top row: red grows when it's as it was, green when it was
# turned a quarter back, which is what a face lying on its side needs.
along(){ curl -s "$API/v1/spaces/$P1/assets/$1/faces/0" -H "$A1" -o "$ROOT/files/along.jpg"
  python3 -c "import sys; l=list(map(float,sys.argv[1].split())); r=list(map(float,sys.argv[2].split())); print('red' if r[0]-l[0] > 30 and abs(r[1]-l[1]) < 20 else 'green' if r[1]-l[1] > 30 and abs(r[0]-l[0]) < 20 else 'neither %s %s' % (l, r))" \
    "$(vips getpoint "$ROOT/files/along.jpg" 8 8)" "$(vips getpoint "$ROOT/files/along.jpg" 247 8)"; }
check "a face lying on its side is stood up" "green" "$(along "$TILTED")"
check "an upright face isn't turned" "red" "$(along "$UPRIGHT")"

echo "Faces inside the picture"
# A selfie saved into a taller frame, its face low in it: cut square across the
# black bar, its circle had a black band along the bottom (a screenshot,
# 2026-12-16). A dark gray band, a night sky, is part of the picture and stays.
BAR=$(photo "bar1" 700 "06-12" "stranger@low"); DUSK=$(photo "dusk1" 701 "06-13" "stranger@low")
until_true 90 '[ "$(q "SELECT count(*) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256 WHERE a.id IN ('"'$BAR'"', '"'$DUSK'"')")" = "2" ]'
# What the bottom three rows of a face's large circle are: the picture's noise,
# the dark gray or the black bar. And its shape.
bottom(){ local face="$ROOT/files/low.jpg" wd ht
  curl -s "$API/v1/spaces/$P1/assets/$1/faces/0?size=768" -H "$A1" -o "$face"
  wd=$(vipsheader -f width "$face"); ht=$(vipsheader -f height "$face")
  vips extract_area "$face" "$ROOT/files/low-edge.v" 0 $((ht - 3)) "$wd" 3 >/dev/null 2>&1
  python3 -c "import sys; a=float(sys.argv[1]); print('black' if a < 3 else 'dark' if a < 40 else 'picture', 'square' if sys.argv[2] == sys.argv[3] else 'not square')" \
    "$(vips avg "$ROOT/files/low-edge.v")" "$wd" "$ht"; }
check "a face is cut inside the black bar an app saved under its picture" "picture square" "$(bottom "$BAR")"
check "a dark part of the picture itself stays in" "dark square" "$(bottom "$DUSK")"

echo "Faces from HDR video"
# An iPhone records HLG, and a face cut from its frame as it was came out gray
# and flat. Such a face is cut from the frame tone-mapped, and only those faces
# move to crop version 7, going by the clip's measured range: one the NAS
# hasn't measured yet stays at 6 until it is. Homebrew's ffmpeg has no zscale,
# so here the frame is taken the plain way, and the v7 circle is still made;
# how it looks is for the NAS's own ffmpeg to show.
#
# clip <name> <day> <transfer, or sdr> <faces…> → asset id, with the plan
# recorded. HDR as an iPhone records it: 10-bit, BT.2020, HLG (arib-std-b67),
# in HEVC where there's an encoder for it. Tagged on the frames as well as the
# output: ffmpeg 8 takes the colors from the frames, and the test pattern's
# have none.
case "$(ffmpeg -hide_banner -encoders 2>/dev/null)" in
  *libx265*) HEVC="-c:v libx265 -preset ultrafast -x265-params log-level=error -tag:v hvc1" ;;
  *) HEVC="-c:v libx264 -profile:v high10" ;;
esac
clip(){
  local name=$1 day=$2 trc=$3; shift 3
  local f="$ROOT/files/$name.mov" sha size up
  if [ "$trc" = sdr ]; then
    ffmpeg -v error -y -f lavfi -i "testsrc2=size=640x360:rate=30:duration=2" -c:v libx264 -pix_fmt yuv420p "$f"
  else
    ffmpeg -v error -y -f lavfi -i "testsrc2=size=640x360:rate=30:duration=2" \
      -vf "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=$trc:colorspace=bt2020nc:range=tv" \
      $HEVC -color_primaries bt2020 -color_trc "$trc" -colorspace bt2020nc -color_range tv "$f"
  fi
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  python3 -c "import json,os,sys; p=sys.argv[1]; d=json.load(open(p)) if os.path.exists(p) else {}; d[sys.argv[2]]=sys.argv[3:]; json.dump(d, open(p,'w'))" "$ROOT/plan.json" "$sha" "$@"
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$name.mov\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "$A1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"mediaType\":\"video\",\"mime\":\"video/quicktime\",\"width\":640,\"height\":360,\"durationMs\":2000,\"capturedAt\":\"2025-${day}T12:00:00Z\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}
# The circles cut from a file, by version and size: "face6 face6-768px".
circles(){ (cd "$ROOT/blobroot/derivatives/${1:0:2}/${1:2:2}/$1" 2>/dev/null && ls face*.jpg 2>/dev/null) \
  | sed -E 's/^(face[0-9]+)-[0-9]+(-[0-9]+){4}(-768px)?\.jpg$/\1\3/' | sort | tr '\n' ' ' | sed 's/ $//'; }
face_key(){ curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; print([p["face"] for p in json.load(sys.stdin)["people"] if p.get("name") == sys.argv[1]][0])' "$1"; }
HDRV=$(clip hlg "06-20" arib-std-b67 stranger); SDRV=$(clip sdr "06-21" sdr stranger)
# Each clip's face found, and every job of theirs over: the ladder job reads
# the range again, and mustn't once it's set by hand below.
clips_settled(){
  [ "$(q "SELECT count(*) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256
          WHERE a.id IN ('$HDRV', '$SDRV') AND f.frame_ms = 1000")" = "2" ] &&
  [ "$(q "SELECT count(*) FROM derivation_jobs WHERE asset_id IN ('$HDRV', '$SDRV')
          AND (state IN ('pending', 'running') OR (state = 'failed' AND attempts < 3))")" = "0" ]
}
until_true 120 clips_settled
HSHA=$(q "SELECT sha256 FROM assets WHERE id = '$HDRV'"); SSHA=$(q "SELECT sha256 FROM assets WHERE id = '$SDRV'")
check "each clip's range is measured as its poster is made" "hdr standard" \
  "$(q "SELECT dynamic_range FROM assets WHERE id = '$HDRV'") $(q "SELECT dynamic_range FROM assets WHERE id = '$SDRV'")"
# As the NAS has the clips its background pass hasn't measured yet. Then each
# face is someone new, so each is a person's circle.
q "UPDATE assets SET dynamic_range = NULL WHERE id = '$HDRV'" >/dev/null
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/assets/$HDRV/faces/0/person" -H "$A1" -H 'Content-Type: application/json' -d '{"newName":"Hana"}'
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/assets/$SDRV/faces/0/person" -H "$A1" -H 'Content-Type: application/json' -d '{"newName":"Sid"}'
check "not yet measured, an HDR clip's face is still at v6" "${HSHA:0:12}-0-v6" "$(face_key Hana)"
check "an SDR clip's face is at v6" "${SSHA:0:12}-0-v6" "$(face_key Sid)"
until_true 30 '[ "$(circles "$HSHA")|$(circles "$SSHA")" = "face6 face6-768px|face6 face6-768px" ]'
check "and both are cut ahead, small and large" "face6 face6-768px|face6 face6-768px" "$(circles "$HSHA")|$(circles "$SSHA")"
# Then its poster or ladder job measures it.
q "UPDATE assets SET dynamic_range = 'hdr' WHERE id = '$HDRV'" >/dev/null
check "measured HDR, its face's key moves to v7" "${HSHA:0:12}-0-v7" "$(face_key Hana)"
check "the SDR clip's stays at v6" "${SSHA:0:12}-0-v6" "$(face_key Sid)"
HANA=$(q "SELECT id FROM people WHERE user_id = '$U1' AND name = 'Hana'")
check "its circle is served, small and large" "200 200" \
  "$(code "$API/v1/spaces/$P1/people/$HANA/face" -H "$A1") $(code "$API/v1/spaces/$P1/people/$HANA/face?size=768" -H "$A1")"
check "cut at v7, and its v6 circles from the gray frame are gone" "face7 face7-768px" "$(circles "$HSHA")"
check "the SDR clip's v6 circles stay" "face6 face6-768px" "$(circles "$SSHA")"
has "here the frame is taken the plain way, and the log says which face and why" \
  "people: face ${HSHA:0:12}-0 from an HDR clip not tone-mapped, cut as before: this ffmpeg can't tone-map (No such filter: 'zscale')" \
  "$(cat "$ROOT/server.log")"

echo "Not this person, and the same person"
check "not Emma takes the photo out" "8" "$(curl -s -X POST "$API/v1/spaces/$P1/people/$E/remove" -H "$A1" -H 'Content-Type: application/json' -d "{\"assetIDs\":[\"${EMMA[5]}\"]}" | jq '["photoCount"]')"
sleep 8
check "and it doesn't come back" "8" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=person&key=$E" -H "$A1" | jq '["total"]')"
check "the same person: merging joins them (the two together count once)" "Emma:13" "$(curl -s -X POST "$API/v1/spaces/$P1/people/$E/merge" -H "$A1" -H 'Content-Type: application/json' -d "{\"otherID\":\"$J\"}" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("%s:%d" % (d["name"], d["photoCount"]))')"
check "and the other is gone" "0" "$(q "SELECT count(*) FROM people WHERE id = '$J'")"

echo "Only the owner"
check "someone else's library is a 404" "404" "$(code "$API/v1/spaces/$P1/people" -H "$A2")"
check "their own isn't analyzed: 404" "404" "$(code "$API/v1/spaces/$P2/people" -H "$A2")"
check "nor can they name someone" "404" "$(code -X PUT "$API/v1/spaces/$P2/people/$E" -H "$A2" -H 'Content-Type: application/json' -d '{"name":"x"}')"
check "nor see a face" "404" "$(code "$API/v1/spaces/$P1/people/$E/face" -H "$A2")"
check "nor find her photos" "0" "$(curl -s "$API/v1/spaces/$P2/collections/items?kind=person&key=$E" -H "$A2" | jq '["total"]')"
check "their page has no People row" "None" "$(curl -s "$API/v1/spaces/$P2/collections?date=2026-10-12" -H "$A2" | jq '.get("people")')"
lacks "no face numbers in any answer" "embedding" "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1")$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1")"

echo "Who was there"
emma_count(){ curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; print([p["photoCount"] for p in json.load(sys.stdin)["people"] if p.get("name") == "Emma"][0])'; }
# A day needs four photos to be a card: Emma in two, nobody in the others.
PIC=(); for i in 1 2; do PIC+=("$(photo "picnic$i" $((740 + i)) "09-20" emma)"); done
for i in 3 4; do PIC+=("$(photo "picnic$i" $((740 + i)) "09-20")"); done
BD=(); for i in 1 2 3; do BD+=("$(photo "bday$i" $((750 + i)) "08-09" emma)"); done
BD+=("$(photo "bday4" 754 "08-09" stranger)")
until_true 120 '[ "$(emma_count)" = "18" ]'
check "Emma is in the new photos" "18" "$(emma_count)"
NAMEDAY=$(printf '{"day":"2025-09-20","name":"Picnic","everyYear":false}')
curl -s -X PUT "$API/v1/spaces/$P1/collections/name" -H "$A1" -H 'Content-Type: application/json' -d "$NAMEDAY" >/dev/null
OBS=$(python3 -c 'import json,sys; cake=[{"id":"birthday_cake","confidence":0.92},{"id":"candle","confidence":0.6}]; print(json.dumps({"analysisVersion":1,"modelVersion":"smoke","observations":[{"assetID":a,"labels":cake,"aesthetic":0.4,"isUtility":False,"peopleCount":1,"animalCount":0} for a in sys.argv[1:]]}))' "${BD[0]}" "${BD[1]}" "${BD[2]}")
curl -s -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' -d "$OBS" >/dev/null
PAGE=$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1")
has "a named day says who was there" "with Emma" "$(echo "$PAGE" | python3 -c 'import sys,json; print([c.get("subtitle") for c in (json.load(sys.stdin).get("allOccasions") or []) if c["title"] == "Picnic"])')"
has "a birthday is named for whose it plainly was" "Emma's Birthday" "$(echo "$PAGE" | python3 -c 'import sys,json; print([c["title"] for c in (json.load(sys.stdin).get("allOccasions") or [])])')"
lacks "without saying how old, when that isn't plain" "Celebrating Emma" "$(echo "$PAGE" | python3 -c 'import sys,json; print([c["title"] for c in (json.load(sys.stdin).get("allOccasions") or [])])')"

echo "The age written on the cake"
# What the phone sends after reading a birthday photo's writing: a number,
# never the writing. Emma has been in the library since it began, so first
# appearance can't say how old she turned; her cake can.
written(){ curl -s "$API/v1/spaces/$P1/curation/written/pending?limit=50" -H "$A1"; }
# wrote <version> <number, or empty for none> <asset…> → accepted
wrote(){ local body
  body=$(python3 -c 'import json,sys; v, n, *ids = sys.argv[1:]; print(json.dumps({"readingVersion": int(v), "photos": [{"assetID": a, "numbers": [int(n)] if n else []} for a in ids]}))' "$@")
  curl -s -X POST "$API/v1/spaces/$P1/curation/written" -H "$A1" -H 'Content-Type: application/json' -d "$body" | jq '["accepted"]'; }
party(){ curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | python3 -c 'import sys,json; print(" ".join(c["title"] for c in (json.load(sys.stdin).get("allOccasions") or []) if c["key"] == sys.argv[1]))' "$1"; }
has "her cake photos are listed for reading" "${BD[0]}" "$(written)"
check "one photo of the cake says 2" "1" "$(wrote 1 2 "${BD[0]}")"
check "one photo alone never says how old" "Emma's Birthday" "$(party 2025-08-09)"
check "a second says the same" "1" "$(wrote 1 2 "${BD[1]}")"
check "two photos of the cake say how old she turned" "Celebrating Emma's 2nd Birthday" "$(party 2025-08-09)"
lacks "and once read, they aren't listed again" "${BD[1]}" "$(written)"

echo "Named for who it was"
# The library begins in January 2022; Thomas first appears that May, which is
# when he arrived. His birthday party every May 12 after, and a Christmas with
# Emma, both of them Deems.
photo "dawn" 770 "2022-01-05" >/dev/null
KB=(); for i in 1 2 3 4; do KB+=("$(photo "born$i" $((770 + i)) "2022-05-1$i" kid)"); done
for y in 2023 2024 2025; do
  for i in 1 2 3; do photo "party$y-$i" $(( 780 + (y - 2023) * 10 + i )) "$y-05-12" kid >/dev/null; done
  photo "party$y-4" $(( 784 + (y - 2023) * 10 )) "$y-05-12" stranger >/dev/null
done
XM=(); for i in 1 2 3 4; do XM+=("$(photo "xmas$i" $((810 + i)) "2024-12-25" emma kid)"); done
kid_count(){ q "SELECT count(DISTINCT pf.sha256) FROM person_faces pf WHERE pf.person_id = (SELECT pf2.person_id FROM person_faces pf2 JOIN assets a ON a.sha256 = pf2.sha256 WHERE a.id = '${KB[0]}' AND pf2.state IN ('auto', 'confirmed') LIMIT 1) AND pf.state IN ('auto', 'confirmed')"; }
until_true 180 '[ "$(kid_count)" = "17" ]'
check "Thomas is in his photos" "17" "$(kid_count)"
K=$(q "SELECT pf.person_id FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${KB[0]}' AND pf.state IN ('auto', 'confirmed') LIMIT 1")
curl -s -X PUT "$API/v1/spaces/$P1/people/$K" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Thomas Deem"}' >/dev/null
curl -s -X PUT "$API/v1/spaces/$P1/people/$K/relation" -H "$A1" -H 'Content-Type: application/json' -d '{"relation":"son"}' >/dev/null
curl -s -X PUT "$API/v1/spaces/$P1/people/$E" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Emma Deem"}' >/dev/null
PARTIES=$(q "SELECT string_agg(a.id::text, ' ') FROM assets a JOIN person_faces pf ON pf.sha256 = a.sha256 AND pf.person_id = '$K' WHERE to_char(a.local_captured_at, 'MM-DD') = '05-12'")
CAKES=$(python3 -c 'import json,sys; cake=[{"id":"birthday_cake","confidence":0.92},{"id":"candle","confidence":0.6}]; print(json.dumps({"analysisVersion":1,"modelVersion":"smoke","observations":[{"assetID":a.upper(),"labels":cake,"aesthetic":0.4,"isUtility":False,"peopleCount":1,"animalCount":0} for a in sys.argv[1].split()]}))' "$PARTIES")
curl -s -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' -d "$CAKES" >/dev/null
TREES=$(python3 -c 'import json,sys; tree=[{"id":"christmas_tree","confidence":0.88},{"id":"gift","confidence":0.5}]; print(json.dumps({"analysisVersion":1,"modelVersion":"smoke","observations":[{"assetID":a,"labels":tree,"aesthetic":0.4,"isUtility":False,"peopleCount":2,"animalCount":0} for a in sys.argv[1:]]}))' "${XM[@]}")
curl -s -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' -d "$TREES" >/dev/null
PAGE=$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1")
OCCASIONS=$(echo "$PAGE" | python3 -c 'import sys,json; print([c["title"] for c in (json.load(sys.stdin).get("allOccasions") or [])])')
has "a child's birthday says how old he turned" "Celebrating Thomas's 3rd Birthday" "$OCCASIONS"
has "every year of it" "Celebrating Thomas's 1st Birthday" "$OCCASIONS"
has "a family's Christmas takes their name" "Deem Christmas 2024" "$OCCASIONS"
lacks "and no list of names under it" "with Emma and Thomas" "$(echo "$PAGE" | python3 -c 'import sys,json; print([c.get("subtitle") for c in (json.load(sys.stdin).get("allOccasions") or []) if "Christmas" in c["title"]])')"
has "Over the Years knows whose birthday comes round" "Thomas's Birthday" "$(echo "$PAGE" | python3 -c 'import sys,json; print([t["title"] for t in (json.load(sys.stdin).get("traditions") or [])])')"

echo "At the cake"
# A party where his mother is in more of the day's photos than he is, and he
# is in every photo of the cake: whose birthday it is goes by the cake, and he
# turned four (his question, 2026-11-10).
AC=(); for i in 1 2; do AC+=("$(photo "cake$i" $((820 + i)) "2026-05-14" kid)"); done
for i in 3 4; do AC+=("$(photo "cake$i" $((820 + i)) "2026-05-14" kid emma)"); done
MOM=(); for i in 1 2 3 4 5 6; do MOM+=("$(photo "mom$i" $((830 + i)) "2026-05-14" emma)"); done
until_true 180 '[ "$(kid_count)" = "21" ]'
# The whole day seen by his phone: the cake in four, his mother in the rest.
CAKED=$(python3 -c 'import json,sys; cake=[{"id":"birthday_cake","confidence":0.92},{"id":"candle","confidence":0.6}]; mom=[{"id":"people","confidence":0.8}]; print(json.dumps({"analysisVersion":1,"modelVersion":"smoke","observations":[{"assetID":a,"labels":cake if n < 4 else mom,"aesthetic":0.4,"isUtility":False,"peopleCount":1,"animalCount":0} for n, a in enumerate(sys.argv[1:])]}))' "${AC[@]}" "${MOM[@]}")
curl -s -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' -d "$CAKED" >/dev/null
until_true 60 '[ "$(q "SELECT count(*) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256 WHERE a.local_captured_at::date = '"'2026-05-14'"'")" = "12" ]'
PAGE=$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1")
check "whose birthday is whoever's at the cake, and how old he turned" "Celebrating Thomas's 4th Birthday" \
  "$(echo "$PAGE" | python3 -c 'import sys,json; print(" ".join(c["title"] for c in (json.load(sys.stdin).get("allOccasions") or []) if c["key"] == "2026-05-14"))')"
# His cake says 5 where first appearance says 4: the family's own word wins
# (decided 2026-11-10). Read again as 2, younger than the four years he's
# been in the photos, it can't be right, and first appearance stands.
check "two of his cake photos say 5" "2" "$(wrote 1 5 "${AC[0]}" "${AC[1]}")"
check "where the cake and first appearance disagree, the cake wins" "Celebrating Thomas's 5th Birthday" "$(party 2026-05-14)"
check "read again, they say 2" "2" "$(wrote 2 2 "${AC[0]}" "${AC[1]}")"
check "never younger than he's been in the photos" "Celebrating Thomas's 4th Birthday" "$(party 2026-05-14)"
echo "A clean face in each circle"
# Four new photos of Thomas: a headshot, and three that the biggest face used
# to win with but that aren't one: blurry, turned away, at the photo's edge.
n=860; for kind in side edge soft clean; do
  n=$((n + 1)); HEAD=$(photo "head-$kind" $n "2026-06-01" "kid@$kind")
  [ "$kind" = clean ] && CLEAN=$HEAD
done
until_true 180 '[ "$(kid_count)" = "25" ]'
kid_face(){ curl -s "$API/v1/spaces/$P1/people" -H "$A1" | python3 -c 'import sys,json; print([p["face"] for p in json.load(sys.stdin)["people"] if p.get("name") == "Thomas Deem"][0])'; }
check "his circle is the headshot" "$(q "SELECT left(sha256, 12) FROM assets WHERE id = '$CLEAN'")-0-v6" "$(kid_face)"
check "and its picture is served" "200 image/jpeg" \
  "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$API/v1/spaces/$P1/people/$K/face" -H "$A1")"
# A headshot in a bigger photo: smaller in the analyzer's render than the
# first, which used to win it, but with pixels enough for the big face at the
# top of his page, where the first one's 233 would be enlarged three times
# over (2026-12-16: 59 of 121 big faces on the NAS were under 600 pixels).
ROOMY=$(PHOTO_HEIGHT=2200 photo "head-roomy" 2936 "2026-06-01" "kid@far")
until_true 180 '[ "$(kid_count)" = "26" ]'
check "a headshot with pixels enough for his page beats one the app would enlarge" \
  "$(q "SELECT left(sha256, 12) FROM assets WHERE id = '$ROOMY'")-0-v6" "$(kid_face)"
check "and his big face is as big as it's asked for" "768" "$(face_width "$API/v1/spaces/$P1/people/$K/face?size=768")"
# Her own birthday, were she the owner: hers, and without how old, since an
# owner isn't a child of the family's (decided 2026-12-30; until then the
# owner's own was left unnamed).
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/people/$E/me" -H "$A1" -H 'Content-Type: application/json' -d '{"isMe":true}'
check "the owner's own birthday is the owner's" "Emma's Birthday" \
  "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | python3 -c 'import sys,json; print(" ".join(c["title"] for c in (json.load(sys.stdin).get("allOccasions") or []) if c["key"] == "2025-08-09"))')"
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/people/$E/me" -H "$A1" -H 'Content-Type: application/json' -d '{"isMe":false}'

echo "A card shows whoever it names"
# His report (2026-12-14): "Greg's Birthday" was a photo of two other people
# and a dog, and Greg at his cake was "September 25, 2013 · with Greg". Two
# of Thomas's birthdays, each with his cake photographed badly and two good
# photos of Emma: the photos the page used to put first. One is four photos
# in one minute, too short to be an album, so it can only be a featured
# photo, and that photo can only be one of hers.
# Both are a month or so after his birthday in May: far enough not to say how
# old he turned, and not so far that it couldn't be his party.
shows_kid(){ q "SELECT CASE WHEN EXISTS (SELECT 1 FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '$1' AND pf.person_id = '$K' AND pf.state IN ('auto', 'confirmed')) THEN 'yes' ELSE 'no' END"; }
SHORT=(); n=0; for who in kid kid emma emma; do
  n=$((n + 1)); SHORT+=("$(photo "short$n" $((540 + n * 60)) "2024-06-12" $who)")
done
LONG=(); n=0; for who in kid kid emma emma; do
  n=$((n + 1)); LONG+=("$(photo "long$n" $((900 + n)) "2024-06-20" $who)")
done
until_true 180 '[ "$(kid_count)" = "30" ]'
check "he's in his new photos" "30" "$(kid_count)"
until_true 60 '[ "$(q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE pf.person_id = '"'$E'"' AND a.id IN ('"'${SHORT[2]}', '${SHORT[3]}', '${LONG[2]}', '${LONG[3]}'"')")" = "4" ]'
SEEN=$(python3 -c 'import json,sys; cake=[{"id":"birthday_cake","confidence":0.92}]; her=[{"id":"people","confidence":0.8}]; ids=sys.argv[1:]; print(json.dumps({"analysisVersion":1,"modelVersion":"smoke","observations":[{"assetID":a,"labels":cake if n % 4 < 2 else her,"aesthetic":0.05 if n % 4 < 2 else 0.4,"isUtility":False,"peopleCount":1,"animalCount":0} for n, a in enumerate(ids)]}))' "${SHORT[@]}" "${LONG[@]}")
curl -s -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' -d "$SEEN" >/dev/null
PAGE=$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1")
album(){ echo "$PAGE" | python3 -c 'import sys,json; print(" ".join("%s|%s" % (c["title"], c["coverAssetIDs"][0]) for c in (json.load(sys.stdin).get("allOccasions") or []) if c["key"] == sys.argv[1]))' "$1"; }
LONGCARD=$(album 2024-06-20)
check "the party long enough to be an album is his" "Thomas's Birthday" "${LONGCARD%%|*}"
check "and its cover shows him, not the better photos of Emma" "yes" "$(shows_kid "${LONGCARD##*|}")"
check "the short one isn't an album" "" "$(album 2024-06-12)"
# Which photos are featured is dealt by the date; find a day that deals one
# of hers from the short party.
FEAT=""
for n in $(seq 0 150); do
  d=$(python3 -c 'import datetime,sys; print(datetime.date(2026, 10, 12) + datetime.timedelta(days=int(sys.argv[1])))' "$n")
  FEAT=$(curl -s "$API/v1/spaces/$P1/collections?date=$d" -H "$A1" | python3 -c 'import sys,json; print(" ".join("%s|%s" % (c["title"], c["coverAssetIDs"][0]) for c in (json.load(sys.stdin).get("featured") or []) if c["key"] == "2024-06-12"))')
  [ -n "$FEAT" ] && break
done
check "a featured photo from a party too short for an album says whose it was" "Thomas's Birthday" "${FEAT%%|*}"
check "and shows him, though the photo featured was hers" "yes" "$(shows_kid "${FEAT##*|}")"
TCOVER=$(echo "$PAGE" | python3 -c 'import sys,json; print(" ".join(t["coverAssetIDs"][0] for t in (json.load(sys.stdin).get("traditions") or []) if t["title"] == sys.argv[1]))' "Thomas's Birthday")
check "Over the Years shows whose birthday comes round" "yes" "$(shows_kid "$TCOVER")"

echo "Faces in the family's photos"
# The neighbor's family library, which the owner is in. Its photos are read
# for him too (CURATED-ALBUMS.md §12), but a face in them only adds to
# someone he named. A cousin in five of them, like himself in each, is no
# one to him; a near likeness of Emma is a question about her.
FAM=$(curl -s -X POST "$API/v1/spaces" -H "$A2" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family\",\"memberIDs\":[\"$U1\"]}" | jq '["id"]')
[ -n "$FAM" ] || { echo "setup failed: no family library"; tail -20 "$ROOT/server.log"; exit 1; }
EVERYONE=$(q "SELECT count(*) FROM people WHERE user_id = '$U1'")
FEMMA=(); for i in 1 2 3; do FEMMA+=("$(PHOTO_SPACE=$FAM PHOTO_AUTH=$A2 photo "fam-emma$i" $((940 + i)) "2025-07-1$i" emma)"); done
FCOUSIN=(); for i in 1 2 3 4 5; do FCOUSIN+=("$(PHOTO_SPACE=$FAM PHOTO_AUTH=$A2 photo "fam-cousin$i" $((950 + i)) "2025-07-2$i" cousin)"); done
FNEAR=$(PHOTO_SPACE=$FAM PHOTO_AUTH=$A2 photo "fam-near" 960 "2025-07-30" near-emma)
# faces <state> <asset…> → how many of those photos' faces are someone's for
# the owner, as "auto" or "suggested"
faces(){ local state=$1 ids; shift; ids=$(printf "'%s'," "$@")
  q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE pf.user_id = '$U1' AND a.id IN (${ids%,}) AND pf.state = '$state'"; }
until_true 90 '[ "$(q "SELECT count(*) FROM nas_analysis n JOIN assets a ON a.sha256 = n.sha256 JOIN space_assets sa ON sa.asset_id = a.id WHERE sa.space_id = '"'$FAM'"' AND n.user_id = '"'$U1'"' AND n.status = '"'done'"'")" = "9" ]'
check "the family's photos are read for him" "9" "$(q "SELECT count(*) FROM nas_analysis n JOIN assets a ON a.sha256 = n.sha256 JOIN space_assets sa ON sa.asset_id = a.id WHERE sa.space_id = '$FAM' AND n.user_id = '$U1'")"
until_true 60 '[ "$(faces auto "${FEMMA[@]}")" = "3" ]'
check "Emma in them joins Emma" "3" "$(q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id IN ('${FEMMA[0]}', '${FEMMA[1]}', '${FEMMA[2]}') AND pf.person_id = '$E' AND pf.state = 'auto'")"
until_true 30 '[ "$(faces suggested "$FNEAR")" = "1" ]'
check "a face only like her is a question about her" "1" "$(q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '$FNEAR' AND pf.person_id = '$E' AND pf.state = 'suggested'")"
sleep 8
check "the cousin, in five of them, is no one" "0:0" "$(faces auto "${FCOUSIN[@]}"):$(faces suggested "${FCOUSIN[@]}")"
check "and no new person was started" "$EVERYONE" "$(q "SELECT count(*) FROM people WHERE user_id = '$U1'")"
# In his own photos, the cousin is someone, as anyone is.
MINE=(); for i in 1 2 3 4; do MINE+=("$(photo "cousin$i" $((970 + i)) "2025-08-0$i" cousin)"); done
until_true 90 '[ "$(faces auto "${MINE[@]}")" = "4" ]'
check "four in his own photos start someone new" "4:1" \
  "$(faces auto "${MINE[@]}"):$(q "SELECT count(DISTINCT pf.person_id) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id IN ('${MINE[0]}', '${MINE[1]}', '${MINE[2]}', '${MINE[3]}')")"
COUSIN=$(q "SELECT pf.person_id FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '${MINE[0]}' LIMIT 1")
check "but the family's photos of him don't join someone unnamed" "0" "$(faces auto "${FCOUSIN[@]}")"
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/people/$COUSIN" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Cousin Lee"}'
until_true 60 '[ "$(faces auto "${FCOUSIN[@]}")" = "5" ]'
check "named, the family's photos of him join him" "5" "$(q "SELECT count(*) FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id IN ('${FCOUSIN[0]}', '${FCOUSIN[1]}', '${FCOUSIN[2]}', '${FCOUSIN[3]}', '${FCOUSIN[4]}') AND pf.person_id = '$COUSIN' AND pf.state = 'auto'")"
check "the neighbor, who isn't enrolled, has no one" "0" "$(q "SELECT count(*) FROM people WHERE user_id = '$U2'")"

echo "What every album is called, for checking an update first"
# `analysis album-titles` (DEPLOY.md, "Album names before an update") lists
# the page's names by this version's rules without saving any of it. Here the
# saved tags are emptied first, as if older rules had made them, so the names
# can only come out right if it worked the tags out for itself.
titles(){ (cd "$SERVER_DIR" && "$BIN" analysis album-titles Owner "$@" 2>/dev/null); }
standing(){ q "SELECT md5(string_agg(t, '|' ORDER BY t)) FROM (SELECT o::text AS t FROM media_observations o UNION ALL SELECT c::text FROM curated_albums c) x"; }
PAGE=$(curl -s "$API/v1/spaces/$P1/collections" -H "$A1")
q "CREATE TABLE seen_before AS SELECT user_id, sha256, tags, vocabulary_version FROM media_observations"
q "UPDATE media_observations SET tags = '{}', vocabulary_version = 0"
BEFORE=$(standing)
titles > "$ROOT/titles.txt"
check "every album on the page is listed by the name it has there" "" "$(echo "$PAGE" | python3 -c '
import json, sys
page = json.load(sys.stdin)
listed = {tuple(line.rstrip("\n").split("\t")[1:]) for line in open(sys.argv[1]) if line.startswith("album\t")}
shown = {(c["key"], c["title"]) for c in (page.get("allTrips") or []) + (page.get("allOccasions") or [])}
shown |= {(t["id"], t["title"]) for t in page.get("traditions") or []}
print("nothing on the page" if not shown else "\n".join(sorted(" ".join(c) for c in shown - listed)))' "$ROOT/titles.txt")"
has "a day too short for an album too" "Thomas's Birthday" "$(grep "2024-06-12" "$ROOT/titles.txt")"
check "and nothing is saved" "$BEFORE" "$(standing)"
SAME=$(titles --compare < "$ROOT/titles.txt")
has "compared with itself, nothing would change" "Nothing would change." "$SAME"
# The stand-in scenes are noise, and now and then noise reads as anything.
CANDLES=$(q "SELECT count(*) FILTER (WHERE (l->>'confidence')::real >= 0.8) || ' of ' || count(*) FILTER (WHERE (l->>'confidence')::real >= 0.3)
  FROM nas_observations o, jsonb_array_elements(o.labels) AS l WHERE o.user_id = '$U1' AND l->>'id' = 'blowing_candles'")
has "and how many photos the NAS read each moment in" "blowing_candles $CANDLES," "$SAME"
has "compared with another version's, what's renamed is said" "June 12, 2024: Birthday party → Thomas's Birthday" \
  "$(python3 -c 'import sys; print("".join(l.replace("Thomas\x27s Birthday", "Birthday party") if "2024-06-12" in l else l for l in open(sys.argv[1])))' "$ROOT/titles.txt" | titles --compare)"
q "UPDATE media_observations o SET tags = b.tags, vocabulary_version = b.vocabulary_version FROM seen_before b WHERE b.user_id = o.user_id AND b.sha256 = o.sha256"
q "DROP TABLE seen_before"

echo "People off, and on again"
check "People can be turned off" "200" "$(code -X PUT "$API/v1/curation/settings" -H "$A1" -H 'Content-Type: application/json' -d '{"people":false}')"
check "the settings say so" "False" "$(curl -s "$API/v1/curation" -H "$A1" | jq '["nas"]["people"]')"
check "nor is any photo's writing read" "0" "$(written | jq '["remaining"]')"
check "then there's no People" "404" "$(code "$API/v1/spaces/$P1/people" -H "$A1")"
check "nor a People row" "None" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | jq '.get("people")')"
check "nor anyone under a title" "False" "$(curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | python3 -c 'import sys; print("Emma" in sys.stdin.read())')"
check "no one, no names, no face templates" "0:0" "$(q "SELECT (SELECT count(*) FROM people WHERE user_id = '$U1') || ':' || (SELECT count(*) FROM nas_faces WHERE user_id = '$U1' AND embedding IS NOT NULL)")"
check "a photo still knows how many faces it has" "yes" "$(q "SELECT CASE WHEN count(*) > 0 THEN 'yes' ELSE 'no' END FROM nas_faces WHERE user_id = '$U1'")"
OFF=$(photo "while-off" 760 "10-01" emma)
until_true 60 '[ "$(q "SELECT count(*) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256 WHERE a.id = '"'$OFF'"'")" = "1" ]'
check "a photo analyzed while it's off keeps no template" "1:0" "$(q "SELECT count(*) || ':' || count(f.embedding) FROM nas_faces f JOIN assets a ON a.sha256 = f.sha256 WHERE a.id = '$OFF'")"
check "on again" "200" "$(code -X PUT "$API/v1/curation/settings" -H "$A1" -H 'Content-Type: application/json' -d '{"people":true}')"
until_true 120 '[ "$(curl -s "$API/v1/spaces/$P1/people" -H "$A1" | jq '"'"'["people"].__len__()'"'"')" != "0" ]'
check "the NAS looks again, and People comes back" "yes" "$(q "SELECT CASE WHEN count(*) > 0 THEN 'yes' ELSE 'no' END FROM people WHERE user_id = '$U1'")"

echo "Taken away with the AI data"
check "Delete AI data answers" "204" "$(code -X DELETE "$API/v1/curation/data" -H "$A1")"
check "and the people go too" "0:0" "$(q "SELECT (SELECT count(*) FROM people WHERE user_id = '$U1') || ':' || (SELECT count(*) FROM person_faces WHERE user_id = '$U1')")"
check "and what was written on the cakes" "0" "$(q "SELECT count(*) FROM media_observations WHERE user_id = '$U1' AND written IS NOT NULL")"

echo
echo "smoke-people: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
