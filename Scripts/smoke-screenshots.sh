#!/bin/bash
# The NAS reads screenshots for the Social Media album. See NAS-ANALYSIS.md §10.
#
# What it checks:
#  - the real analyzer tells a post from a conversation, on pictures drawn here;
#  - only the person's own library is read, only once it's switched on, and
#    only after every photo has been analyzed;
#  - everyone's are read in turn, so a big library can't hold up a small one;
#  - the words are nowhere afterward: not in the database, the logs or an answer;
#  - the album takes the iPhone's word or the NAS's, and "Not Social Media"
#    still wins;
#  - the iPhone isn't asked to read what the NAS already has;
#  - turning it off, deleting AI data, removing a person and deleting a photo
#    for good each take the readings away;
#  - one that can't be read is left for later, one that keeps crashing the
#    analyzer is set aside, and an analyzer from before this reads none.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-screenshots.sh
#
# Runs its own server, database and analyzer (Analyzer/dev.sh). Every picture
# is made for the run.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_screenshots; PORT=8121; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/screenshots"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot/blobs" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
# Short, for macOS's 104-byte limit on a socket's path; see smoke-analysis.sh.
mkdir -p "$HOME/.framestation-dev/sock"; SOCK="$HOME/.framestation-dev/sock/screenshots-smoke.sock"
export FRAMESTATION_ANALYZER_SOCKET="$SOCK" FRAMESTATION_ANALYSIS_START_DELAY=1 FRAMESTATION_ANALYSIS_IDLE=1
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }
until_true(){ local n=$1; shift; for _ in $(seq 1 "$n"); do eval "$@" && return 0; sleep 1; done; return 1; }

"$REPO/Analyzer/dev.sh" setup >/dev/null || { echo "analyzer setup failed"; exit 1; }
(cd "$SERVER_DIR" && swift build --force-resolved-versions >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
cli(){ (cd "$SERVER_DIR" && "$BIN" "$@" 2>&1); }
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

ANALYZER=""; SERVER=""
start_analyzer(){
  rm -f "$SOCK"
  "$REPO/Analyzer/dev.sh" run "$SOCK" "$ROOT/blobroot/blobs" >> "$ROOT/analyzer.log" 2>&1 &
  ANALYZER=$!
  until_true 60 '[ -S "$SOCK" ]' || { echo "analyzer didn't start:"; tail -20 "$ROOT/analyzer.log"; exit 1; }
}
stop_analyzer(){ [ -n "$ANALYZER" ] && kill "$ANALYZER" 2>/dev/null; wait "$ANALYZER" 2>/dev/null; ANALYZER=""; }
start_server(){
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 &
  SERVER=$!
  until_true 60 'curl -s -o /dev/null "$API/health"' || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }
}
stop_server(){ [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; SERVER=""; }
trap 'touch "$ROOT/stop-crash"; pkill -f "$ROOT/fake.py" 2>/dev/null; stop_server; stop_analyzer; rm -rf "$ROOT/files" "$ROOT/blobroot" "$ROOT/fake.py" "$ROOT/stop-crash" "$SOCK"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
start_analyzer
start_server

newuser(){ local c; c=$(cli invite | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"$1-phone\",\"platform\":\"ios\"}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"],d["user"]["id"])'; }
read -r T1 P1 U1 <<< "$(newuser Owner)"
read -r T2 P2 U2 <<< "$(newuser Neighbor)"
A1="Authorization: Bearer $T1"; A2="Authorization: Bearer $T2"
[ -n "$P1" ] && [ -n "$P2" ] || { echo "setup failed: no space"; tail -20 "$ROOT/server.log"; exit 1; }

# draw <name> <line>…: a page the size of an iPhone's, one line to a row. A
# line starting with "=" is a row of buttons, separated by "/".
draw(){ "$HOME/.framestation-dev/analyzer/venv/bin/python" - "$ROOT/files/$1.png" "${@:2}" <<'PY'
import sys
from PIL import Image, ImageDraw, ImageFont
page = Image.new("RGB", (1179, 2556), (255, 255, 255))
pen, font = ImageDraw.Draw(page), ImageFont.load_default(48)
lines = sys.argv[2:]
for i, line in enumerate(lines):
    y = 250 + i * 1900 // max(1, len(lines) - 1)
    parts = line[1:].split("/") if line.startswith("=") else [line]
    for j, part in enumerate(parts):
        pen.text((70 + j * 1050 // len(parts), y), part.strip(), font=font, fill=(15, 15, 15))
page.save(sys.argv[1])
PY
}
# upload <name> <space> <auth> <capturedAt> [subtypes] → asset id
upload(){
  local f="$ROOT/files/$1.png" sha size probe up chunk n
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  probe=$(curl -s -X POST "$API/v1/uploads/probe" -H "$3" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$1.png\",\"isAutomaticBackup\":false}")
  up=$(echo "$probe" | jq '["uploadID"]'); chunk=$(echo "$probe" | jq '["chunkSize"]')
  for n in $(seq 0 $(( (size - 1) / chunk ))); do
    dd if="$f" bs="$chunk" skip="$n" count=1 2>/dev/null \
      | curl -s -X PUT "$API/v1/uploads/$up/chunk/$n" -H "$3" --data-binary @- >/dev/null
  done
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$3" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"image/png\",\"width\":1179,\"height\":2556,\"capturedAt\":\"$4\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false,\"mediaSubtypes\":${5:-[\"screenshot\"]}}" | jq '["assetID"]'
}
sha(){ q "SELECT sha256 FROM assets WHERE id = '$1'"; }
# reading <user> <asset> → the app, "-" for not a post, "!code" for a failure
# and nothing when it hasn't been read
reading(){ q "SELECT CASE WHEN error IS NOT NULL THEN '!' || error ELSE coalesce(platform, '-') END FROM nas_social WHERE user_id = '$1' AND sha256 = '$(sha "$2")'"; }
read_count(){ q "SELECT count(*) FROM nas_social WHERE user_id = '$1' AND error IS NULL"; }
# album <space> <auth> → the asset ids in Social Media, sorted
album(){ curl -s "$API/v1/spaces/$1/collections/items?kind=mediaType&key=social&family=1" -H "$2" \
  | python3 -c 'import sys,json; d=json.load(sys.stdin); print(" ".join(sorted(i["assetID"].lower() for i in d.get("items", []))))' 2>/dev/null; }
sorted(){ echo "$@" | tr ' ' '\n' | tr 'A-Z' 'a-z' | sort | tr '\n' ' ' | sed 's/ $//'; }
pending(){ curl -s "$API/v1/spaces/$P1/curation/social/pending?readingVersion=1&limit=50" -H "$A1" \
  | python3 -c 'import sys,json; d=json.load(sys.stdin); print(" ".join(sorted(i["assetID"].lower() for i in d["items"])))'; }
observe(){ curl -s -o /dev/null -X POST "$API/v1/spaces/$P1/curation/observations" -H "$A1" -H 'Content-Type: application/json' \
  -d "{\"analysisVersion\":1,\"modelVersion\":\"smoke\",\"observations\":[$(for a in "$@"; do printf '{"assetID":"%s","labels":[],"isUtility":true,"peopleCount":0,"animalCount":0},' "$a"; done | sed 's/,$//')]}"; }
switch(){ curl -s -o /dev/null -X PUT "$API/v1/curation/settings" -H "$A1" -H 'Content-Type: application/json' -d "{\"enabled\":$1}"; }

echo "Uploads"
draw post "Post" "Sample Person" "@opalpond" "ZANZIBARQUILT is a word nobody else says" "7:42 PM · Dec 3, 2026" "1,204 Reposts" "Post your reply"
draw liked "Instagram" "Liked by glassfin and others" "View all 48 comments" "Add a comment..."
draw face "Sample Person · 3h" "The garden this morning" "43 comments" "=Like/Comment/Share" "Write a comment..."
draw chat "Sample Person" "Are we still on for dinner?" "Yes, seven" "Delivered" "iMessage"
draw plain "Trip list" "Boots and rain coat" "Two flashlights"
draw camera "Post your reply" "@opalpond" "1,204 Reposts"
draw theirs "Post" "@opalpond" "1,204 Reposts" "Post your reply"
POST=$(upload post "$P1" "$A1" "2026-12-03T12:00:00Z")
LIKED=$(upload liked "$P1" "$A1" "2026-11-03T12:00:00Z")
FACE=$(upload face "$P1" "$A1" "2026-10-03T12:00:00Z")
CHAT=$(upload chat "$P1" "$A1" "2026-09-03T12:00:00Z")
PLAIN=$(upload plain "$P1" "$A1" "2026-08-03T12:00:00Z")
CAMERA=$(upload camera "$P1" "$A1" "2026-07-03T12:00:00Z" '["portrait"]')
THEIRS=$(upload theirs "$P2" "$A2" "2026-06-03T12:00:00Z")
until_true 120 '[ "$(q "SELECT count(*) FROM assets WHERE derived_at IS NOT NULL")" = "7" ]'
check "7 files uploaded and thumbnailed" "7" "$(q "SELECT count(*) FROM assets WHERE derived_at IS NOT NULL")"

echo "Nothing is read until it's switched on"
q "UPDATE users SET nas_analysis = 'shadow'" >/dev/null
until_true 120 '[ "$(q "SELECT count(*) FROM nas_analysis WHERE status = '"'done'"'")" = "7" ]'
sleep 4
check "photos analyzed, no screenshot read" "7:0" "$(q "SELECT (SELECT count(*) FROM nas_analysis) || ':' || (SELECT count(*) FROM nas_social)")"
has "status says it's off" "screenshots: not read by the NAS (5 in their library)" "$(cli analysis status)"
check "and so do the app's settings" "False" "$(curl -s "$API/v1/curation" -H "$A1" | jq '["nas"]["screenshots"]')"
check "and the album is empty" "" "$(album "$P1" "$A1")"

echo "Switched on for one library"
has "it says whose" "Owner: the NAS reads their screenshots" "$(cli analysis screenshots on Owner)"
until_true 90 '[ "$(read_count "$U1")" = "5" ]'
check "a post on X" "x" "$(reading "$U1" "$POST")"
check "a post on Instagram" "instagram" "$(reading "$U1" "$LIKED")"
check "a post on Facebook" "facebook" "$(reading "$U1" "$FACE")"
check "a conversation isn't one" "-" "$(reading "$U1" "$CHAT")"
check "nor is a list" "-" "$(reading "$U1" "$PLAIN")"
check "a photo that isn't a screenshot is never read" "" "$(reading "$U1" "$CAMERA")"
check "nor is anyone else's" "0" "$(q "SELECT count(*) FROM nas_social WHERE user_id = '$U2'")"
check "the album has the three posts, and nothing else" "$(sorted "$POST" "$LIKED" "$FACE")" "$(album "$P1" "$A1")"
check "the app's settings say it's on" "True" "$(curl -s "$API/v1/curation" -H "$A1" | jq '["nas"]["screenshots"]')"
counted(){ local s; s=$(curl -s "$API/v1/curation" -H "$A1"); echo "$(echo "$s" | jq '["nas"].get("screenshotsRead")'):$(echo "$s" | jq '["nas"].get("screenshotsTotal")')"; }
check "and how far along it is" "5:5" "$(counted)"
has "status counts them" "screenshots: 5 of 5 read, 0 failed" "$(cli analysis status)"
until_true 20 'grep -q "screenshots: 5 read, 0 failed" "$ROOT/server.log"'
has "and so does the log" "screenshots: 5 read, 0 failed" "$(cat "$ROOT/server.log")"

echo "The words are gone"
OUT="$(curl -s "$API/v1/spaces/$P1/collections" -H "$A1")$(curl -s "$API/v1/spaces/$P1/collections/items?kind=mediaType&key=social&family=1" -H "$A1")$(curl -s "$API/v1/curation" -H "$A1")$(curl -s "$API/v1/spaces/$P1/assets/$POST/detail" -H "$A1")"
for where in "database:$(pg_dump -h 127.0.0.1 -p 55432 -U framestation $DB 2>/dev/null)" "server's log:$(cat "$ROOT/server.log")" "analyzer's log:$(cat "$ROOT/analyzer.log")" "answers:$OUT"; do
  name="${where%%:*}"; text="${where#*:}"
  if [ -z "$text" ] && [ "$name" != "analyzer's log" ]; then bad "the $name could be searched" "something" "nothing"; continue; fi
  case "$(echo "$text" | tr 'a-z' 'A-Z')" in *ZANZIBAR*|*OPALPOND*|*GLASSFIN*) bad "no word in the $name" "none" "(found)";; *) ok "no word in the $name";; esac
done

echo "The iPhone and the NAS"
observe "$POST" "$LIKED" "$FACE" "$CHAT" "$PLAIN"
check "the iPhone isn't asked to read what the NAS has" "" "$(pending)"
q "DELETE FROM nas_social WHERE sha256 = '$(sha "$PLAIN")'; UPDATE users SET nas_screenshots = false WHERE id = '$U1'" >/dev/null
check "it is for one the NAS hasn't" "$(sorted "$PLAIN")" "$(pending)"
curl -s -o /dev/null -X POST "$API/v1/spaces/$P1/curation/social" -H "$A1" -H 'Content-Type: application/json' \
  -d "{\"readingVersion\":1,\"photos\":[{\"assetID\":\"$PLAIN\",\"platform\":\"reddit\"},{\"assetID\":\"$POST\",\"platform\":\"x\"},{\"assetID\":\"$CHAT\"}]}"
check "one only the iPhone found is in the album too" "$(sorted "$POST" "$LIKED" "$FACE" "$PLAIN")" "$(album "$P1" "$A1")"
q "UPDATE users SET nas_screenshots = true WHERE id = '$U1'" >/dev/null
until_true 60 '[ "$(read_count "$U1")" = "5" ]'
check "and stays when the NAS finds no post in it" "-:$(sorted "$POST" "$LIKED" "$FACE" "$PLAIN")" "$(reading "$U1" "$PLAIN"):$(album "$P1" "$A1")"
COMPARED=$(cli analysis screenshots compare Owner)
has "compare counts what both read" "Owner: 3 screenshots read by both" "$COMPARED"
has "where they agree" "Same answer: 2 (1 posts, 1 not)" "$COMPARED"
has "and where they don't" "Different: 1 (a post only to the iPhone 1, only to the NAS 0, another app 0)" "$COMPARED"
case "$COMPARED" in *2026-08-03*) bad "no dates unless asked" "none" "$COMPARED";; *) ok "no dates unless asked";; esac
has "and dates when asked" "2026-08-03 12:00  iPhone: reddit, NAS: not a post" "$(cli analysis screenshots compare Owner --dates)"
curl -s -o /dev/null -X POST "$API/v1/spaces/$P1/curation/social/exclusions" -H "$A1" -H 'Content-Type: application/json' -d "{\"assetIDs\":[\"$LIKED\"],\"excluded\":true}"
check "\"Not Social Media\" still wins" "$(sorted "$POST" "$FACE" "$PLAIN")" "$(album "$P1" "$A1")"

echo "Read again only when something changed"
WHEN=$(q "SELECT max(read_at) FROM nas_social"); sleep 4
check "nothing is read twice" "$WHEN" "$(q "SELECT max(read_at) FROM nas_social")"
q "UPDATE nas_social SET rules_version = 0, platform = NULL WHERE sha256 = '$(sha "$POST")'" >/dev/null
until_true 30 '[ "$(reading "$U1" "$POST")" = "x" ]'
check "older rules have it read again" "x" "$(reading "$U1" "$POST")"

echo "Turning things off"
switch false
q "DELETE FROM nas_social WHERE sha256 = '$(sha "$FACE")'" >/dev/null; sleep 4
check "curation off: none is read" "" "$(reading "$U1" "$FACE")"
check "Delete AI data answers" "204" "$(code -X DELETE "$API/v1/curation/data" -H "$A1")"
check "and takes every reading with it" "0" "$(q "SELECT count(*) FROM nas_social WHERE user_id = '$U1'")"
switch true
until_true 120 '[ "$(read_count "$U1")" = "5" ]'
check "back on, they're read again, after the photos" "5" "$(read_count "$U1")"
has "off says how many went" "Owner: the NAS no longer reads their screenshots; 5 readings deleted" "$(cli analysis screenshots off Owner)"
sleep 3
check "and none come back" "0:" "$(read_count "$U1"):$(album "$P1" "$A1")"

echo "Everyone"
q "UPDATE users SET nas_analysis = 'off' WHERE id = '$U2'" >/dev/null
has "someone the NAS doesn't analyze can't be switched on" "Neighbor: not analyzed by the NAS" "$(cli analysis screenshots on Neighbor)"
cli analysis enroll Neighbor >/dev/null
check "enrolling someone includes screenshots" "t" "$(q "SELECT nas_screenshots FROM users WHERE id = '$U2'")"
q "UPDATE users SET nas_screenshots = false" >/dev/null
OUT=$(cli analysis screenshots on everyone)
has "everyone is everyone analyzed" "Owner: the NAS reads" "$OUT"; has "each by name" "Neighbor: the NAS reads" "$OUT"
until_true 90 '[ "$(read_count "$U1"):$(read_count "$U2")" = "5:1" ]'
check "and both libraries are read" "5:1" "$(read_count "$U1"):$(read_count "$U2")"
check "each album its own" "$(sorted "$THEIRS")" "$(album "$P2" "$A2")"
cli analysis screenshots nonsense Owner >/dev/null; check "an unknown action changes nothing" "t" "$(q "SELECT nas_screenshots FROM users WHERE id = '$U1'")"

echo "Everyone in turn"
# 30 more of Owner's, every one newer than the neighbor's only screenshot, and
# enough for several batches of ten. They're rows with no file behind them, which
# is enough to see what order they're taken in. Curation off holds the worker
# back while they go in.
q "UPDATE users SET curation_enabled = false" >/dev/null; sleep 4
q "DELETE FROM nas_social;
   INSERT INTO assets (sha256, byte_size, media_type, mime, blob_ext, media_subtypes, local_captured_at, captured_at, derived_at)
   SELECT 'turn-' || g, 1, 'photo', 'image/png', 'png', '{screenshot}', t, t, now()
   FROM generate_series(1, 30) g, LATERAL (SELECT timestamp '2026-12-20' + g * interval '1 hour' AS t) x;
   INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) SELECT '$P1', id, '$U1' FROM assets WHERE sha256 LIKE 'turn-%';
   INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status, error)
   SELECT '$U1', sha256, (SELECT max(analyzer_version) FROM nas_analysis), 'none', 'skipped', 'unsupported' FROM assets WHERE sha256 LIKE 'turn-%'" >/dev/null
check "nothing is read while it's held back" "0" "$(q "SELECT count(*) FROM nas_social")"
q "UPDATE users SET curation_enabled = true" >/dev/null
until_true 120 '[ "$(q "SELECT count(*) FROM nas_social")" = "36" ]'
check "a small library isn't left behind a big one" "2 of 36" "$(q "SELECT p || ' of ' || n FROM (SELECT user_id, row_number() OVER (ORDER BY read_at) AS p, count(*) OVER () AS n FROM nas_social) r WHERE user_id = '$U2'")"
check "and each person's newest still come first" "0" "$(q "SELECT count(*) FROM (
  SELECT a.local_captured_at AS taken, lag(a.local_captured_at) OVER (ORDER BY n.read_at) AS before
  FROM nas_social n JOIN assets a ON a.sha256 = n.sha256 WHERE n.user_id = '$U1') r WHERE taken > before")"
q "DELETE FROM nas_social WHERE sha256 LIKE 'turn-%'; DELETE FROM nas_analysis WHERE sha256 LIKE 'turn-%';
   DELETE FROM space_assets WHERE asset_id IN (SELECT id FROM assets WHERE sha256 LIKE 'turn-%'); DELETE FROM assets WHERE sha256 LIKE 'turn-%'" >/dev/null
check "with the real ones read as before" "5:1" "$(read_count "$U1"):$(read_count "$U2")"

echo "Deleted for good"
curl -s -o /dev/null -X DELETE "$API/v1/spaces/$P1/assets/$FACE" -H "$A1"
curl -s -o /dev/null -X POST "$API/v1/spaces/$P1/collections/deleted/purge" -H "$A1" -H 'Content-Type: application/json' -d "{\"assetIDs\":[\"$FACE\"]}"
stop_server; start_server
until_true 30 '[ "$(read_count "$U1")" = "4" ]'
check "its reading goes with it, and no other" "4:" "$(read_count "$U1"):$(reading "$U1" "$FACE")"

echo "When it can't be read"
cat > "$ROOT/fake.py" <<'PY'
# A stand-in analyzer: photos are always fine, and reading is what's named.
# "old" is from before reading. "lie" gives a box off the page. "unsure" sees
# part of a post at first and the rest on a second look. "crash" dies.
import http.server, json, os, socketserver, sys, base64, struct
mode = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def address_string(self): return "local"
    def log_message(self, *a): pass
    def reply(self, body, status=200):
        data = json.dumps(body).encode(); self.send_response(status)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        health = {"status": "ok", "protocol": 1, "analyzer": 1, "models": {"scene": "fake@0"}, "threads": 1}
        if mode != "old": health["reader"] = {"version": 1, "models": {}}
        self.reply(health)
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/v1/analyze":
            frame = {"ms": None, "width": 1280, "height": 960, "faces": [], "scene": base64.b64encode(struct.pack("<768f", *[0.1] * 768)).decode()}
            return self.reply({"protocol": 1, "analyzer": 1, "models": {"scene": "fake@0"}, "timings": {"totalMS": 1}, "frames": [frame]})
        with open(sys.argv[3], "a") as log: log.write("large\n" if request["large"] else "small\n")
        if mode == "crash": os._exit(1)
        if mode == "refuse": return self.reply({"error": "decode"}, 422)
        line = lambda text, y: {"text": text, "box": [0.1, y, 0.5, 0.02]}
        lines = [line("Post your reply", 0.8)]
        if mode == "lie": lines[0]["box"][0] = 7
        if mode == "unsure" and request["large"]: lines.append(line("1,204 Reposts", 0.6))
        self.reply({"protocol": 1, "reader": 1, "lines": lines})
socketserver.UnixStreamServer(sys.argv[1], H).serve_forever()
PY
fake(){ stop_analyzer; rm -f "$SOCK" "$ROOT/asked.log"; touch "$ROOT/asked.log"; python3 "$ROOT/fake.py" "$SOCK" "$1" "$ROOT/asked.log" >> "$ROOT/analyzer.log" 2>&1 & ANALYZER=$!; until_true 20 '[ -S "$SOCK" ]'; }
again(){ q "DELETE FROM nas_social WHERE sha256 = '$(sha "$POST")'" >/dev/null; }
fake old; again; sleep 6
check "an analyzer from before reading is never asked to" ":0" "$(reading "$U1" "$POST"):$(wc -l < "$ROOT/asked.log" | tr -d ' ')"
fake unsure; until_true 60 '[ -n "$(reading "$U1" "$POST")" ]'
check "part of a post gets a second, larger look" "x:small large" "$(reading "$U1" "$POST"):$(tr '\n' ' ' < "$ROOT/asked.log" | sed 's/ $//')"
fake refuse; again; until_true 60 '[ -n "$(reading "$U1" "$POST")" ]'
check "one it can't read says why" "!decode" "$(reading "$U1" "$POST")"; sleep 4
check "and isn't hammered" "1" "$(wc -l < "$ROOT/asked.log" | tr -d ' ')"
check "nor called a post, nor read" "f:t" "$(q "SELECT (platform IS NOT NULL) || ':' || (error IS NOT NULL) FROM nas_social WHERE sha256 = '$(sha "$POST")'" | sed 's/true/t/g; s/false/f/g')"
check "so the iPhone still may" "$(sorted "$POST")" "$(observe "$POST"; q "UPDATE media_observations SET social_version = NULL WHERE sha256 = '$(sha "$POST")'" >/dev/null; pending)"
q "UPDATE nas_social SET read_at = now() - interval '7 hours' WHERE error IS NOT NULL" >/dev/null
until_true 30 '[ "$(q "SELECT attempts FROM nas_social WHERE error IS NOT NULL")" = "2" ]'
check "it's tried again six hours later" "2" "$(q "SELECT attempts FROM nas_social WHERE error IS NOT NULL")"
fake lie; again; until_true 60 '[ -n "$(reading "$U1" "$POST")" ]'
check "an answer that doesn't add up is refused" "!malformed" "$(reading "$U1" "$POST")"
stop_analyzer; rm -f "$SOCK" "$ROOT/stop-crash"; again
( while [ ! -f "$ROOT/stop-crash" ]; do rm -f "$SOCK"; python3 "$ROOT/fake.py" "$SOCK" crash "$ROOT/asked.log" >> "$ROOT/analyzer.log" 2>&1; sleep 0.5; done ) &
CRASHER=$!
until_true 60 '[ -n "$(reading "$U1" "$POST")" ]'
check "one it dies on is counted and passed over" "!analyzer-stopped" "$(reading "$U1" "$POST")"
touch "$ROOT/stop-crash"; pkill -f "$ROOT/fake.py" 2>/dev/null; wait "$CRASHER" 2>/dev/null
check "the server answered throughout" "200" "$(code "$API/health")"
start_analyzer
q "UPDATE nas_social SET read_at = now() - interval '7 hours' WHERE error IS NOT NULL" >/dev/null
until_true 90 '[ "$(reading "$U1" "$POST")" = "x" ]'
check "and with the real one back, it's read" "x" "$(reading "$U1" "$POST")"

has "removing a person removes this too" "Owner: no longer analyzed by the NAS" "$(cli analysis remove Owner)"
check "readings and switch" "0:f" "$(read_count "$U1"):$(q "SELECT nas_screenshots FROM users WHERE id = '$U1'")"

echo
echo "smoke-screenshots: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
