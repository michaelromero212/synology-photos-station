#!/bin/bash
# People at the same age: a brother and sister five years apart, who look much
# alike at three. See PeopleAges.swift and NAS-ANALYSIS.md §6–7.
#
# The bug, without it: she has many photos from when she was small and he has
# few, so his face at three is as like hers then as like his own later on, and
# some of them go to her or to no one. The photo's date settles it: she was
# eight by then.
#
# What it checks:
#  - all of him at three is his, and all of her at eight is hers;
#  - a few of him already filed as hers don't bring in the rest of him;
#  - the daily check switches it off in a library where it gets things wrong;
#  - with no photo of him from then to go by, he's no one yet, and not her;
#  - photos that are in Family Shared too, so in the database twice, are one
#    face each, on the day their own library says. The first version of this
#    crashed on the second copy (2026-12-31).
# It says how it goes without matching by age too, which is luck: some of him
# usually goes to her, and sometimes none does.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-people-ages.sh
#
# Runs its own server on port 8120 and its own database. The analyzer is a
# stand-in: each photo's face is made-up numbers. No one's real face is
# involved. The photos are one noise image made for the run.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_people_ages; PORT=8120; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/people-ages"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
mkdir -p "$HOME/.framestation-dev/sock"; SOCK="$HOME/.framestation-dev/sock/people-ages-smoke.sock"
export FRAMESTATION_ANALYZER_SOCKET="$SOCK" FRAMESTATION_ANALYSIS_START_DELAY=1 FRAMESTATION_ANALYSIS_IDLE=2
export FRAMESTATION_PEOPLE_START_DELAY=2 FRAMESTATION_PEOPLE_INTERVAL=3 FRAMESTATION_PEOPLE_SETTLE=0
export FRAMESTATION_PEOPLE_LOOKS=1 FRAMESTATION_SELF_CHECK_DELAY=3600
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
until_true(){ local n=$1; shift; for _ in $(seq 1 "$n"); do eval "$@" && return 0; sleep 1; done; return 1; }

"$SERVER_DIR/../Analyzer/dev.sh" setup >/dev/null || { echo "analyzer setup failed"; exit 1; }
PY="$HOME/.framestation-dev/analyzer/venv/bin/python"
(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

# The stand-in analyzer. $ROOT/plan.json maps a file's SHA-256 to its faces,
# each "emma@3.1#him 4" or the like: who, how old, and which photo, so the
# faces are the same numbers on every run.
cat > "$ROOT/fake.py" <<'PY'
import base64, hashlib, http.server, json, os, socketserver, sys
import numpy as np
sock, plan_path = sys.argv[1:3]
def unit(v): return v / np.linalg.norm(v)
basis = np.linalg.qr(np.random.default_rng(7).standard_normal((128, 16)))[0].T
kids = {"emma": 0, "jack": 1}
def looks_like(who, age):
    """A child's face at an age: it turns 13 degrees a year, and seven tenths
    of it is what the two of them share at that age."""
    turn = np.radians(13 * age)
    def at(a, b): return np.cos(turn) * basis[a] + np.sin(turn) * basis[b]
    return unit(np.sqrt(0.3) * at(2 + 2 * kids[who], 3 + 2 * kids[who]) + np.sqrt(0.7) * at(0, 1))
def face_vector(who, seed):
    """
    "jack@3.1" is him at three, in a photo of its own: 0.78 from how he
    looked, so two photos of him that week are 0.61 alike."""
    who, age = who.split("@")
    target = looks_like(who, float(age))
    noise = np.random.default_rng(seed).standard_normal(128)
    noise = unit(noise - (noise @ target) * target)
    return unit(0.78 * target + np.sqrt(1 - 0.78 ** 2) * noise)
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
                          "embedding": b64(face_vector(who.split("#")[0], int(hashlib.sha256(who.encode()).hexdigest()[:8], 16)))})
        scene = b64(unit(np.random.default_rng(int(sha[:8], 16)).standard_normal(768)))
        self.reply({"protocol": 1, "analyzer": 1, "timings": {"totalMS": 1},
                    "models": {"scene": "siglip2-base-patch32-256@0ddb7507cfcb"},
                    "frames": [{"ms": None, "width": 640, "height": 480, "scene": scene, "faces": faces}]})
socketserver.UnixStreamServer(sock, H).serve_forever()
PY
rm -f "$SOCK"; "$PY" "$ROOT/fake.py" "$SOCK" "$ROOT/plan.json" > "$ROOT/analyzer.log" 2>&1 & ANALYZER=$!
until_true 20 '[ -S "$SOCK" ]'
SERVER=
trap 'kill $SERVER $ANALYZER 2>/dev/null; wait $SERVER $ANALYZER 2>/dev/null; rm -rf "$ROOT/files" "$ROOT/blobroot" "$SOCK"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
start_server(){
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 &
  SERVER=$!
  until_true 60 'curl -s -o /dev/null "$API/health"' || { echo "server didn't start"; tail -20 "$ROOT/server.log"; exit 1; }
}
# A server that isn't there to be stopped crashed, which no pass may do.
CRASHES=0
stop_server(){ kill $SERVER 2>/dev/null || CRASHES=$((CRASHES+1)); wait $SERVER 2>/dev/null; }
# The day's check of matching by age: on or off as it stands, or due again.
ages(){ q "UPDATE users SET self_checks = jsonb_build_object('ages', jsonb_build_object('state', '$1', 'checked', 1,
  'wrong', 0, 'at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')))" >/dev/null; }
check_due(){ q "UPDATE users SET self_checks = '{}'" >/dev/null; }
ages_state(){ q "SELECT self_checks->'ages'->>'state' FROM users WHERE id = '$U1'"; }
start_server

CODE=$(cli invite | grep "Invite code:" | awk '{print $3}')
read -r T1 P1 U1 <<< "$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$CODE\",\"displayName\":\"Owner\",\"deviceName\":\"Owner-phone\",\"platform\":\"ios\"}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"],d["user"]["id"])')"
E=$(python3 -c 'import uuid; print(uuid.uuid4())'); J=$(python3 -c 'import uuid; print(uuid.uuid4())')

# take <group> <who@age…>: one photo each, on the day they were that age. Emma
# was born at the start of 2009, and Jack of 2014. Every photo is the same
# picture with a few bytes of its own at the end.
vips gaussnoise "$ROOT/files/n.v" 640 480 >/dev/null 2>&1; vips copy "$ROOT/files/n.v" "$ROOT/files/base.jpg" >/dev/null 2>&1
cat > "$ROOT/take.py" <<'PY'
import datetime, hashlib, json, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor
root, api, token, space, group = sys.argv[1:6]
base = open(root + "/files/base.jpg", "rb").read()
def kept(name):
    path = root + "/" + name
    return json.load(open(path)) if os.path.exists(path) else {}
plan, groups = kept("plan.json"), kept("groups.json")
def call(method, path, body, kind="application/json"):
    data = body if isinstance(body, bytes) else json.dumps(body).encode()
    headers = {"Authorization": "Bearer " + token, "Content-Type": kind}
    with urllib.request.urlopen(urllib.request.Request(api + path, data, headers, method=method)) as reply:
        text = reply.read()
        return json.loads(text) if text else {}
photos = []
for n, face in enumerate(sys.argv[6:]):
    who, age = face.split("@")
    file = base + ("%s %d %s" % (group, n, face)).encode()
    sha = hashlib.sha256(file).hexdigest()
    at = datetime.datetime({"emma": 2009, "jack": 2014}[who], 1, 1) + datetime.timedelta(days=float(age) * 365.25, minutes=n)
    plan[sha] = ["%s#%s %d" % (face, group, n)]
    photos.append((file, sha, at))
groups[group] = [sha for _, sha, _ in photos]
json.dump(plan, open(root + "/plan.json", "w"))
json.dump(groups, open(root + "/groups.json", "w"))
def upload(photo):
    file, sha, at = photo
    up = call("POST", "/v1/uploads/probe", {
        "spaceID": space, "sha256": sha, "byteSize": len(file), "filename": sha[:8] + ".jpg", "isAutomaticBackup": False})["uploadID"]
    call("PUT", "/v1/uploads/%s/chunk/0" % up, file, "application/octet-stream")
    call("POST", "/v1/uploads/%s/commit" % up, {
        "spaceID": space, "mediaType": "photo", "mime": "image/jpeg", "width": 640, "height": 480,
        "capturedAt": at.strftime("%Y-%m-%dT%H:%M:%SZ"), "capturedTZOffset": 0, "isRaw": False, "burstPick": False})
with ThreadPoolExecutor(4) as pool: list(pool.map(upload, photos))
PY
take(){ python3 "$ROOT/take.py" "$ROOT" "$API" "$T1" "$P1" "$@"; }
# range <who> <from> <to> <how many> → that many ages, evenly apart
range(){ python3 -c 'import sys; who, a, b, n = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]); print(" ".join("%s@%.2f" % (who, a + (b - a) * i / (n - 1)) for i in range(n)))' "$@"; }
analyzed(){ [ "$(q "SELECT count(*) FROM nas_analysis WHERE user_id = '$U1' AND status = 'done'")" = "$1" ]; }
# files <group> [from] [to] → a group's files, or some of them, for SQL
files(){ python3 -c 'import json,sys; a = sys.argv[3:]; print(",".join(chr(39) + s + chr(39) for s in json.load(open(sys.argv[1]))[sys.argv[2]][int(a[0]) if a else 0:int(a[1]) if a else None]))' "$ROOT/groups.json" "$@"; }
# give <files> <person> <state>: whose those are
give(){ q "INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, similarity, box)
  SELECT user_id, sha256, ordinal, '$2', '$3', 0.7, box FROM nas_faces WHERE sha256 IN ($1)
  ON CONFLICT (user_id, sha256, ordinal, person_id) DO UPDATE SET state = EXCLUDED.state" >/dev/null; }
# nobodys <files>: as if the NAS had only just read them
nobodys(){ q "DELETE FROM person_faces WHERE sha256 IN ($1); DELETE FROM people WHERE name IS NULL" >/dev/null; }
# whose <files> → who the NAS gave them to: "12 Jack", or a mix, or no one
whose(){ local out; out=$(q "SELECT string_agg(n || ' ' || who, ', ' ORDER BY n DESC, who) FROM (
  SELECT COALESCE(p.name, 'unnamed') AS who, count(*) AS n FROM person_faces pf JOIN people p ON p.id = pf.person_id
  WHERE pf.state = 'auto' AND pf.sha256 IN ($1) GROUP BY 1) t"); echo "${out:-no one}"; }
hers(){ q "SELECT count(*) FROM person_faces WHERE person_id = '$E' AND state = 'auto' AND sha256 IN ($1)"; }
passes(){ sleep 6; }

echo "A sister with many photos from when she was small, and a brother with few"
take emma $(range emma 1.6 4.4 24) $(range emma 5 12 16)
take jack $(range jack 2.3 3.7 5) $(range jack 5.5 9 22)
take him $(range jack 2.8 3.2 12)
take her $(range emma 7.8 8.2 12)
until_true 60 '[ "$(q "SELECT count(*) FROM assets WHERE derived_at IS NOT NULL")" = "91" ]'
cli analysis enroll Owner >/dev/null
until_true 240 'analyzed 91'
# Three of him and three of her are in Family Shared too. On the NAS, where a
# library is files, that's a second file and so a second row
# (`UploadController.copyIntoSpace`), which a server with no File Station copies
# never makes. Theirs say another year: a day changed there is only changed there.
q "CREATE TEMP TABLE copies AS SELECT * FROM assets WHERE sha256 IN ($(files him 5 8), $(files her 0 3));
   UPDATE copies SET id = gen_random_uuid(), local_captured_at = '2009-06-01';
   INSERT INTO assets SELECT * FROM copies" >/dev/null
stop_server
check "the NAS has read them all" "91" "$(q "SELECT count(*) FROM nas_faces WHERE embedding IS NOT NULL")"
check "some are in Family Shared too, a second row each" "6" "$(q "SELECT count(*) FROM (
  SELECT sha256 FROM assets GROUP BY sha256 HAVING count(*) = 2) t")"
q "DELETE FROM person_faces; DELETE FROM people;
   INSERT INTO people (id, user_id, name, named_at) VALUES ('$E', '$U1', 'Emma', now()), ('$J', '$U1', 'Jack', now())" >/dev/null
give "$(files emma)" "$E" auto; give "$(files jack)" "$J" auto
HIM=$(files him); HER=$(files her)

echo "By how they look at any age, with a few of him already filed as hers"
give "$(files him 0 5)" "$E" auto; ages off; start_server; passes; stop_server
echo "      the rest of him at three: $(whose "$(files him 5 12)")"

echo "And by how they looked then"
nobodys "$HIM, $HER"; check_due; start_server
until_true 30 '[ "$(whose "$HIM")/$(whose "$HER")" = "12 Jack/12 Emma" ]'; stop_server
check "the check says it helps here" "on" "$(ages_state)"
check "and so does the log" "yes" "$(grep -q "people: matching by age is on" "$ROOT/server.log" && echo yes || echo no)"
check "all of him at three is his" "12 Jack" "$(whose "$HIM")"
check "and all of her at eight is hers" "12 Emma" "$(whose "$HER")"

echo "And with the same few already filed as hers"
nobodys "$HIM"; give "$(files him 0 5)" "$E" auto
start_server; passes; stop_server
check "they don't bring in the rest: they're his" "7 Jack" "$(whose "$(files him 5 12)")"

echo "Where it would get things wrong"
nobodys "$HIM"; give "$HIM" "$J" rejected; check_due
start_server; until_true 30 '[ -n "$(ages_state)" ]'; stop_server
check "it's off: a dozen the owner said aren't him, and it would say they are" "off" "$(ages_state)"

echo "No photo of him from then to go by"
ages on; nobodys "$HIM"; q "DELETE FROM person_faces WHERE sha256 IN ($(files jack 0 5)); DELETE FROM nas_faces WHERE sha256 IN ($(files jack 0 5))" >/dev/null
start_server; passes; stop_server
echo "      him at three: $(whose "$HIM")"
check "he isn't her, one photo or all of them" "0" "$(hers "$HIM")"

has "the self-check reads the same library" "Events the NAS finds by itself" "$(cli analysis self-check Owner)"
check "and the server never crashed" "0" "$CRASHES"

echo
echo "smoke-people-ages: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
