#!/bin/bash
# People, taken off: the owner removes someone from People (a pet, a
# stranger, someone they'd rather not name) and can put them back. See
# PeopleController (`hide`, `hiddenSummaries`) and PeopleClusterer (`write`,
# the questions in `plan`).
#
# What it checks:
#  - the NAS says it can (`hide-people` in /health);
#  - taken off, they leave People and the Albums page's row, and Removed
#    People lists them with their photos and face; no one else carries
#    `isHidden`;
#  - their photos stay in the library, and their own page still opens;
#  - a new photo of them goes with them, out of sight, not to someone new;
#  - a photo's Information panel leaves them out, and still shows the rest;
#  - someone named, taken off, keeps their name, isn't asked about ("Is this
#    Emma?" goes quiet), and has it all back when put back;
#  - two groups found to be one, either of them taken off: the one left is
#    off too;
#  - errors: nothing to change, too many, another person's library; another
#    user's person id changes nothing;
#  - put back, they're on People again and Removed People is empty.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-people-remove.sh
#
# Runs its own server and database. The analyzer is a stand-in: each photo's
# faces are made-up vectors around one of a few directions (Emma, Jack, a
# dog), a sibling-close face, or a stranger, so who is who is known in
# advance. No one's real face is involved. The photos are noise images made
# for the run.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_people_remove; PORT=8113; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/people-remove"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
mkdir -p "$HOME/.framestation-dev/sock"; SOCK="$HOME/.framestation-dev/sock/people-remove-smoke.sock"
export FRAMESTATION_ANALYZER_SOCKET="$SOCK" FRAMESTATION_ANALYSIS_START_DELAY=1 FRAMESTATION_ANALYSIS_IDLE=2
export FRAMESTATION_PEOPLE_START_DELAY=2 FRAMESTATION_PEOPLE_INTERVAL=3 FRAMESTATION_PEOPLE_SETTLE=0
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
# each "emma", "jack", "dog", "near-emma" (about as like Emma as a sibling, in
# the band where the NAS asks rather than decides) or "stranger". A face is
# its direction at cosine 0.95 plus noise of its own, so each one's faces are
# a tight group. As in smoke-people.sh.
cat > "$ROOT/fake.py" <<'PY'
import base64, hashlib, http.server, json, os, socketserver, sys
import numpy as np
sock, plan_path = sys.argv[1:3]
def unit(v): return v / np.linalg.norm(v)
people = {name: unit(np.random.default_rng(seed).standard_normal(128)) for name, seed in (("emma", 1), ("jack", 2), ("dog", 4))}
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
        for i, who in enumerate(plan.get(sha, [])):
            x = 0.1 + 0.45 * i
            faces.append({"box": [x, 0.2, 0.3, 0.4],
                          "landmarks": [x + .08, .3, x + .2, .3, x + .14, .38, x + .1, .46, x + .2, .46],
                          "score": 0.95, "size": 120, "sharpness": 50.0,
                          "embedding": b64(face_vector(who, int(hashlib.sha256((sha + str(i)).encode()).hexdigest()[:8], 16)))})
        scene = b64(unit(np.random.default_rng(int(sha[:8], 16)).standard_normal(768)))
        self.reply({"protocol": 1, "analyzer": 1, "timings": {"totalMS": 1},
                    "models": {"scene": "siglip2-base-patch32-256@0ddb7507cfcb"},
                    "frames": [{"ms": None, "width": 640, "height": 480, "scene": scene, "faces": faces}]})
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
# day is MM-DD in 2025; the minute comes from the width.
photo(){
  local name=$1 width=$2 day=$3; shift 3
  local f="$ROOT/files/$name.jpg" sha size up w="$ROOT/files"
  vips gaussnoise "$w/n.v" "$width" 480 >/dev/null 2>&1; vips copy "$w/n.v" "$f" >/dev/null 2>&1
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  python3 -c "import json,os,sys; p=sys.argv[1]; d=json.load(open(p)) if os.path.exists(p) else {}; d[sys.argv[2]]=sys.argv[3:]; json.dump(d, open(p,'w'))" "$ROOT/plan.json" "$sha" "$@"
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$name.jpg\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "$A1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$width,\"height\":480,\"capturedAt\":\"2025-${day}T12:$(printf %02d $((width % 60))):00Z\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}
people(){ curl -s "$API/v1/spaces/$P1/people" -H "$A1"; }
hidden(){ curl -s "$API/v1/spaces/$P1/people/hidden" -H "$A1"; }
ids(){ python3 -c 'import sys,json; print(" ".join(sorted(p["id"].lower() for p in json.load(sys.stdin)["people"])))'; }
count(){ python3 -c 'import sys,json; print(len(json.load(sys.stdin)["people"]))'; }
hide(){ local body; body=$(printf '{"personIDs":["%s"],"isHidden":%s}' "$1" "$2")
  code -X POST "$API/v1/spaces/$P1/people/hide" -H "$A1" -H 'Content-Type: application/json' -d "$body"; }
person_of(){ q "SELECT pf.person_id FROM person_faces pf JOIN assets a ON a.sha256 = pf.sha256 WHERE a.id = '$1' AND pf.ordinal = ${2:-0} AND pf.state IN ('auto', 'confirmed') LIMIT 1"; }
row_people(){ curl -s "$API/v1/spaces/$P1/collections?date=2026-10-12" -H "$A1" | python3 -c 'import sys,json; print(" ".join(sorted(p["id"].lower() for p in (json.load(sys.stdin).get("people") or []))))'; }
faces_in(){ curl -s "$API/v1/spaces/$P1/assets/$1/people" -H "$A1" | python3 -c 'import sys,json; print(",".join("%s:%s" % (f["ordinal"], f.get("name")) for f in json.load(sys.stdin)["faces"]))'; }

echo "A library: Emma, Jack, the dog, and Emma with the dog"
EMMA=(); for i in 1 2 3 4 5 6; do EMMA+=("$(photo "emma$i" $((600 + i)) "03-0${i}" emma)"); done
JACK=(); for i in 1 2 3 4 5; do JACK+=("$(photo "jack$i" $((620 + i)) "04-0${i}" jack)"); done
DOG=(); for i in 1 2 3 4 5; do DOG+=("$(photo "dog$i" $((640 + i)) "05-0${i}" dog)"); done
PAIR=$(photo "pair" 660 "06-01" emma dog)
until_true 60 '[ "$(q "SELECT count(*) FROM assets WHERE derived_at IS NOT NULL")" = "17" ]'
cli analysis enroll Owner >/dev/null
until_true 90 '[ "$(q "SELECT count(*) FROM nas_analysis WHERE user_id = '"'$U1'"'")" = "17" ]'
until_true 60 '[ "$(people | count)" = "3" ]'
check "three found: Emma, Jack and the dog" "3" "$(people | count)"
E=$(person_of "${EMMA[0]}"); J=$(person_of "${JACK[0]}"); D=$(person_of "${DOG[0]}")
check "the dog is one of them" "yes" "$([ -n "$D" ] && [ "$D" != "$E" ] && [ "$D" != "$J" ] && echo yes || echo no)"
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/people/$E" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Emma"}'
has "the NAS says it can take people off" "hide-people" "$(curl -s "$API/health")"
check "no one's taken off yet" "0" "$(hidden | count)"
lacks "and no one on People says isHidden" "isHidden" "$(people)"

echo "Taking the dog off"
check "taken off" "204" "$(hide "$D" true)"
check "off People" "$(printf '%s\n' "$E" "$J" | sort | tr '\n' ' ' | sed 's/ $//')" "$(people | ids)"
check "on Removed People, with all six photos, Emma's with him too" "1 $D 6 True" "$(hidden | python3 -c 'import sys,json; p=json.load(sys.stdin)["people"]; print(len(p), p[0]["id"].lower(), p[0]["photoCount"], p[0]["isHidden"])')"
check "with a face" "True" "$(hidden | python3 -c 'import sys,json; print(json.load(sys.stdin)["people"][0]["face"] != "none")')"
check "the face is a picture" "200" "$(code "$API/v1/spaces/$P1/people/$D/face" -H "$A1")"
check "taking them off again changes nothing" "204 1" "$(hide "$D" true) $(hidden | count)"
check "their photos are still in the library" "17" "$(q "SELECT count(*) FROM space_assets WHERE space_id = '$P1' AND deleted_at IS NULL")"
check "their own page still opens" "6" "$(curl -s "$API/v1/spaces/$P1/collections/items?kind=person&key=$D" -H "$A1" | jq '["total"]')"
check "a renamed one still answers as taken off, with their photos" "Rex 6 True" \
  "$(curl -s -X PUT "$API/v1/spaces/$P1/people/$D" -H "$A1" -H 'Content-Type: application/json' -d '{"name":"Rex"}' | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["name"], d["photoCount"], d.get("isHidden"))')"
curl -s -o /dev/null -X PUT "$API/v1/spaces/$P1/people/$D" -H "$A1" -H 'Content-Type: application/json' -d '{"name":null}'
check "a photo's people leave the dog out" "" "$(faces_in "${DOG[0]}")"
check "and keep Emma, beside him" "0:Emma" "$(faces_in "$PAIR")"

echo "A new photo of the dog"
DOG6=$(photo "dog6" 646 "05-06" dog)
until_true 120 '[ "$(person_of "$DOG6")" = "$D" ]'
check "goes with the dog, out of sight" "$D" "$(person_of "$DOG6")"
check "no one new on People" "2" "$(people | count)"
check "and Removed People counts it" "7" "$(hidden | python3 -c 'import sys,json; print(json.load(sys.stdin)["people"][0]["photoCount"])')"

echo "Someone named, taken off"
NEAR1=$(photo "near1" 680 "07-01" near-emma); NEAR2=$(photo "near2" 681 "07-02" near-emma)
until_true 90 '[ "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '"'"'["suggestions"].__len__()'"'"')" = "2" ]'
check "Emma's asked about two faces" "2" "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '["suggestions"].__len__()')"
check "taken off" "204" "$(hide "$E" true)"
check "she's off the Albums page's row" "" "$(row_people)"
check "and named, she's first on Removed People" "Emma" "$(hidden | python3 -c 'import sys,json; print(json.load(sys.stdin)["people"][0].get("name"))')"
until_true 30 '[ "$(q "SELECT count(*) FROM person_faces WHERE person_id = '"'$E'"' AND state = '"'suggested'"'")" = "0" ]'
check "no one asks whether those faces are her" "0" "$(q "SELECT count(*) FROM person_faces WHERE state = 'suggested'")"
check "nor is anyone in a photo called her" "" "$(faces_in "${EMMA[0]}")"
check "put back" "204" "$(hide "$E" false)"
check "she's back, named" "Emma" "$(people | python3 -c 'import sys,json; print([p.get("name") for p in json.load(sys.stdin)["people"] if p["id"].lower() == sys.argv[1]][0])' "$E")"
until_true 30 '[ "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '"'"'["suggestions"].__len__()'"'"')" = "2" ]'
check "and the questions about her come back" "2" "$(curl -s "$API/v1/spaces/$P1/people/$E/suggestions" -H "$A1" | jq '["suggestions"].__len__()')"
check "and her photos say so" "0:Emma" "$(faces_in "${EMMA[0]}")"

echo "Two groups found to be one"
# The dog split in two by hand: five photos on People, the other two off.
# The next pass finds them one and keeps the bigger, which is off too.
D2=$(q "INSERT INTO people (user_id) VALUES ('$U1') RETURNING id" | head -1)
q "UPDATE person_faces SET person_id = '$D2' WHERE person_id = '$D' AND sha256 IN (SELECT a.sha256 FROM assets a WHERE a.id IN ('${DOG[0]}', '${DOG[1]}', '${DOG[2]}', '${DOG[3]}', '${DOG[4]}'))" >/dev/null
check "the half on People is" "1" "$(people | python3 -c 'import sys,json; print(sum(1 for p in json.load(sys.stdin)["people"] if p["id"].lower() == sys.argv[1]))' "$D2")"
hide "$J" false >/dev/null  # changes nothing, but has the NAS look again
until_true 60 '[ "$(q "SELECT count(*) FROM people WHERE id IN ('"'$D'"', '"'$D2'"')")" = "1" ]'
check "found to be one" "1" "$(q "SELECT count(*) FROM people WHERE id IN ('$D', '$D2')")"
check "the one left is off People too" "t" "$(q "SELECT hidden FROM people WHERE id IN ('$D', '$D2')")"
check "People is Emma and Jack" "2" "$(people | count)"
check "Removed People has the whole dog" "7" "$(hidden | python3 -c 'import sys,json; print(json.load(sys.stdin)["people"][0]["photoCount"])')"
D=$(q "SELECT id FROM people WHERE id IN ('$D', '$D2')")

echo "Only the owner, and only what's theirs"
check "nothing to change" "400" "$(code -X POST "$API/v1/spaces/$P1/people/hide" -H "$A1" -H 'Content-Type: application/json' -d '{"personIDs":[],"isHidden":true}')"
MANY=$(python3 -c 'import json,uuid; print(json.dumps({"personIDs":[str(uuid.uuid4()) for _ in range(501)],"isHidden":True}))')
check "too many at once" "400" "$(code -X POST "$API/v1/spaces/$P1/people/hide" -H "$A1" -H 'Content-Type: application/json' -d "$MANY")"
check "someone else's library is a 404" "404" "$(code -X POST "$API/v1/spaces/$P1/people/hide" -H "$A2" -H 'Content-Type: application/json' -d "{\"personIDs\":[\"$J\"],\"isHidden\":true}")"
check "and so is its list of the removed" "404" "$(code "$API/v1/spaces/$P1/people/hidden" -H "$A2")"
check "their own isn't analyzed: 404" "404" "$(code -X POST "$API/v1/spaces/$P2/people/hide" -H "$A2" -H 'Content-Type: application/json' -d "{\"personIDs\":[\"$J\"],\"isHidden\":true}")"
OTHER=$(q "INSERT INTO people (user_id, name) VALUES ('$U2', 'Theirs') RETURNING id" | head -1)
check "another user's person: answered the same" "204" "$(hide "$OTHER" true)"
check "and nothing of theirs changed" "f" "$(q "SELECT hidden FROM people WHERE id = '$OTHER'")"
check "Jack wasn't taken off by anyone" "f" "$(q "SELECT hidden FROM people WHERE id = '$J'")"
lacks "no face numbers in the list" "embedding" "$(hidden)"

echo "Putting the dog back"
check "put back" "204" "$(hide "$D" false)"
check "on People again" "3" "$(people | count)"
check "Removed People is empty" "0" "$(hidden | count)"
check "his photos say so again" "0:None" "$(faces_in "${DOG[0]}")"

echo
echo "smoke-people-remove: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
