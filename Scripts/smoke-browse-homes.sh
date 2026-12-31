#!/bin/bash
# Everyone's File Station copies are in their own DSM home, however they typed
# their name when they signed in. DSM takes `gavin rivera` for `Gavin Rivera`;
# the NAS's disk doesn't, and the tree used to make a second home beside the
# real one. A new sign-in saves the name as the home folder spells it. An
# account saved before that is put right by the next sweeps: its copies are
# cloned into the real home, edits and all, so they get its permissions, and
# the wrong folder goes once it's empty. Stopped partway, the next start
# finishes it. Where two folders could be somebody's, nothing is touched.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-browse-homes.sh
#
# Runs its own server against its own database, with a stand-in for DSM's
# sign-in. The homes are on a case-sensitive disk image, because on a Mac's own
# disk the two spellings are one folder and none of this can happen.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_browse_homes; PORT=8118; DSM=8119; API="http://127.0.0.1:$PORT"
TOP="$SCRATCH/browse-homes"
hdiutil detach -quiet -force "$TOP/disk" 2>/dev/null
rm -rf "$TOP"; mkdir -p "$TOP/disk"; TOP=$(cd "$TOP" && pwd -P)
hdiutil create -quiet -size 300m -type SPARSE -fs "Case-sensitive APFS" -volname fs-homes "$TOP/homes" \
  && hdiutil attach -quiet -nobrowse -mountpoint "$TOP/disk" "$TOP/homes.sparseimage" \
  || { echo "couldn't make a case-sensitive disk"; exit 1; }
ROOT="$TOP/disk"; HOMES="$ROOT/homes"; mkdir -p "$ROOT/blobroot" "$ROOT/files" "$HOMES"
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
export FRAMESTATION_HOMES_ROOT="$HOMES"
export FRAMESTATION_BROWSE_TREE=1
export FRAMESTATION_DSM_URL="http://127.0.0.1:$DSM"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"

PASS=0; FAIL=0
q(){ psql "$FRAMESTATION_DATABASE_URL" -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
exists(){ [ -e "$2" ] && ok "$1" || bad "$1" "exists: $2" "missing"; }
gone(){ [ -e "$2" ] && bad "$1" "gone: $2" "still there" || ok "$1"; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
inode(){ stat -f%i "$1" 2>/dev/null; }
# until_there <path> [gone]: waits out a few sweeps for a path to appear, or
# with "gone", to disappear.
until_there(){ for _ in $(seq 1 90); do
  if [ "${2:-}" = gone ]; then [ -e "$1" ] || return 0; else [ -e "$1" ] && return 0; fi
  sleep 1; done; }
# until_is <sql> <value>
until_is(){ for _ in $(seq 1 90); do [ "$(q "$1")" = "$2" ] && return 0; sleep 1; done; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
SERVER=""; STUB=""
start(){
  echo "--- started" >> "$TOP/server.log"
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$TOP/server.log" 2>&1 & SERVER=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
}
stop(){ kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; SERVER=""; }
# A sweep now, rather than up to 20 seconds from now: there's one at every start.
sweep(){ stop; start; }
finish(){
  [ -n "$SERVER" ] && stop; [ -n "$STUB" ] && { kill "$STUB"; wait "$STUB"; } 2>/dev/null
  admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1
  cd /; hdiutil detach -quiet -force "$TOP/disk"; rm -rf "$TOP/homes.sparseimage" "$TOP/plain"
}
trap finish EXIT
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

# DSM's sign-in, which takes any name in any capitalization.
python3 - "$DSM" <<'PY' >/dev/null 2>&1 &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class DSM(BaseHTTPRequestHandler):
    def answer(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = b'{"success":true,"data":{"sid":"test"}}'
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = do_POST = answer
HTTPServer(("127.0.0.1", int(sys.argv[1])), DSM).serve_forever()
PY
STUB=$!
start

# dsm <typed name> → "token user-id personal-library-id"
dsm(){
  local R; R=$(curl -s -X POST "$API/v1/auth/dsm" -H 'Content-Type: application/json' \
    -d "{\"username\":\"$1\",\"password\":\"x\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}")
  echo "$R" | python3 -c 'import sys,json; r=json.load(sys.stdin); print(r["token"], r["user"]["id"], [s["id"] for s in r["spaces"] if s["kind"]=="personal"][0])'
}
N=0
# put <token> <library> <name> <capturedAt>
put(){
  N=$((N + 1))
  local f="$ROOT/files/$N-$3" sha size up
  vips gaussnoise "$ROOT/files/n.v" $((200 + N)) 200 >/dev/null 2>&1; vips copy "$ROOT/files/n.v" "$f" >/dev/null 2>&1
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$3\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "Authorization: Bearer $1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$((200 + N)),\"height\":200,\"capturedAt\":\"$4\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" >/dev/null
}
entry(){ q "SELECT be.path FROM browse_entries be JOIN space_assets sa ON sa.id = be.space_asset_id WHERE be.user_id = '$1' AND sa.filename = '$2'"; }
derived(){ until_is "SELECT count(*) FROM assets WHERE derived_at IS NULL" 0; }
blobs(){ (cd "$ROOT/blobroot/blobs" && find . -type f -exec shasum -a 256 {} + | sort | shasum); }

echo "Signing in for the first time, in lowercase"
mkdir -p "$HOMES/Gavin Rivera/Documents"
read -r GT G GP <<<"$(dsm "gavin rivera")"; [ -n "$GP" ] || { echo "setup failed"; exit 1; }
check "the name is saved as the home folder spells it" "Gavin Rivera|Gavin Rivera" \
  "$(q "SELECT dsm_username || '|' || display_name FROM users WHERE id = '$G'")"
read -r _ G2 _ <<<"$(dsm "GAVIN RIVERA")"
check "another capitalization is the same account" "$G" "$G2"

# With no home of theirs yet, a name can only be saved as typed, and the tree
# makes the folder. That's how every account from before looks.
read -r LT L LP <<<"$(dsm "laura rivera")"; read -r MT M MP <<<"$(dsm "martin rivera")"; read -r JT J JP <<<"$(dsm "james dalton")"
q "UPDATE users SET display_name = 'Dad' WHERE id = '$M'"
LIB=$(curl -s -X POST "$API/v1/spaces" -H "Authorization: Bearer $GT" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$L\",\"$M\"]}" | jq '["id"]')
put "$GT" "$GP" IMG_1.jpg 2024-06-01T12:00:00Z; put "$GT" "$LIB" SHARED.jpg 2024-07-04T12:00:00Z
for n in PLAIN CLASH EDITED REFILLED DELETED HALF DONE; do put "$LT" "$LP" $n.jpg 2024-06-01T12:00:00Z; done
put "$MT" "$MP" MINE.jpg 2024-06-01T12:00:00Z; put "$MT" "$MP" ONLY.jpg 2024-05-01T12:00:00Z
put "$JT" "$JP" JAMES.jpg 2024-06-01T12:00:00Z
derived; sweep
until_is "SELECT count(*) FROM browse_entries" 14
exists "a photo lands in the real home" "$HOMES/Gavin Rivera/Photos/Personal/2024/06/IMG_1.jpg"
gone "and no second home is made" "$HOMES/gavin rivera"

echo "Accounts saved as they were typed"
WL="$HOMES/laura rivera/Photos"; WM="$HOMES/martin rivera/Photos"; WJ="$HOMES/james dalton/Photos"
exists "their copies start out in the wrong home" "$WL/Personal/2024/06/PLAIN.jpg"
exists "the shared ones too" "$WL/Shared/Family Shared/2024/07/SHARED.jpg"
ORIGINALS=$(blobs); GAVIN=$(inode "$HOMES/Gavin Rivera/Photos/Personal/2024/06/IMG_1.jpg")
stop

# While the server is down: DSM's homes appear, and one move is caught partway.
RL="$HOMES/Laura Rivera/Photos"; RM="$HOMES/Martin Rivera/Photos"
mkdir -p "$HOMES/Laura Rivera/Documents" "$HOMES/Martin Rivera/Documents" "$HOMES/James Dalton/Documents"
mkdir -p "$RL/Personal/2024/06"
OLD="$WL/Personal/2024/06"; NEW="$RL/Personal/2024/06"
echo "somebody else's photo" > "$NEW/CLASH.jpg"
echo "retouched" >> "$OLD/EDITED.jpg"; touch -t 202501020304 "$OLD/EDITED.jpg"
EDITED=$(shasum < "$OLD/EDITED.jpg")
touch -t 203001010000 "$OLD/REFILLED.jpg"    # newer than its row, as a refilled one is
rm "$OLD/DELETED.jpg"
cp "$OLD/HALF.jpg" "$NEW/"                    # made, the old one still there
mv "$OLD/DONE.jpg" "$NEW/"                    # moved, the row not written
PLAIN=$(inode "$OLD/PLAIN.jpg"); PLAINSUM=$(shasum < "$OLD/PLAIN.jpg")
EDITEDNODE=$(inode "$OLD/EDITED.jpg"); REFILLED=$(inode "$OLD/REFILLED.jpg")
# More than one sweep's worth, so the move is still going when the rest of the
# sweep gets its turn, and when the server stops.
for n in $(seq 1 110); do cp -c "$OLD/PLAIN.jpg" "$OLD/BULK_$n.jpg"; done
psql "$FRAMESTATION_DATABASE_URL" -qAt >/dev/null <<SQL
DO \$\$
DECLARE like_it assets%ROWTYPE; placed uuid;
BEGIN
  SELECT a.* INTO like_it FROM assets a JOIN space_assets sa ON sa.asset_id = a.id WHERE sa.filename = 'PLAIN.jpg';
  FOR n IN 1..110 LOOP
    like_it.id := gen_random_uuid();
    INSERT INTO assets SELECT like_it.*;
    INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id, filename)
      VALUES ('$LP', like_it.id, '$L', 'BULK_' || n || '.jpg') RETURNING id INTO placed;
    INSERT INTO browse_entries (space_asset_id, user_id, path, link_kind)
      VALUES (placed, '$L', '$OLD/BULK_' || n || '.jpg', 'reflink');
  END LOOP;
END \$\$;
SQL
check "110 more are set up there" "110" "$(q "SELECT count(*) FROM browse_entries WHERE path LIKE '$OLD/BULK%'")"
mkdir -p "$OLD/@eaDir/PLAIN.jpg"; echo t > "$OLD/@eaDir/PLAIN.jpg/thumb.jpg"
echo "mine" > "$WM/Personal/2024/06/notes.txt"
q "UPDATE assets SET storage_path = '$WM/Personal/2024/05/ONLY.jpg' WHERE id = (SELECT asset_id FROM space_assets WHERE filename = 'ONLY.jpg')"
echo "his" > "$HOMES/james dalton/letter.txt"
start

echo "Put right"
until_is "SELECT count(*) FROM browse_entries WHERE path LIKE '$WL/%'" 18
check "100 move in a sweep" "18" "$(q "SELECT count(*) FROM browse_entries WHERE path LIKE '$WL/%'")"
sweep
until_is "SELECT count(*) FROM browse_entries WHERE path LIKE '$WL/%'" 0
check "and the rest after a restart" "118" "$(q "SELECT count(*) FROM browse_entries WHERE path LIKE '$RL/%'")"
sweep
until_there "$HOMES/laura rivera" gone
gone "the wrong home goes, thumbnails and all" "$HOMES/laura rivera"
exists "what was in the real one stays" "$HOMES/Laura Rivera/Documents"
check "every row but the deleted one's has its file" "$NEW/DELETED.jpg" \
  "$(q "SELECT path FROM browse_entries WHERE user_id = '$L'" | while read -r f; do [ -e "$f" ] || echo "$f"; done)"
check "the saved name is the real one, and so is the name shown" "Laura Rivera|Laura Rivera" \
  "$(q "SELECT dsm_username || '|' || display_name FROM users WHERE id = '$L'")"
dsm "laura rivera" >/dev/null
check "and signing in in lowercase again doesn't undo it" "Laura Rivera" "$(q "SELECT dsm_username FROM users WHERE id = '$L'")"
check "a copy is the same photo" "$PLAINSUM" "$(shasum < "$NEW/PLAIN.jpg")"
check "made in its new folder, not carried over with the old one's permissions" "yes" \
  "$([ "$(inode "$NEW/PLAIN.jpg")" != "$PLAIN" ] && echo yes)"
check "so is one refilled after its row was written" "yes" \
  "$([ "$(inode "$NEW/REFILLED.jpg")" != "$REFILLED" ] && echo yes)"
check "and an edited one, with its edit and its date" "$EDITED 202501020304 yes" \
  "$(shasum < "$NEW/EDITED.jpg") $(stat -f%Sm -t%Y%m%d%H%M "$NEW/EDITED.jpg") $([ "$(inode "$NEW/EDITED.jpg")" != "$EDITEDNODE" ] && echo yes)"
exists "a shared library's copy too" "$RL/Shared/Family Shared/2024/07/SHARED.jpg"
gone "a copy they had deleted stays deleted" "$NEW/DELETED.jpg"
check "what already had a photo's name is left" "somebody else's photo" "$(cat "$NEW/CLASH.jpg")"
check "and the photo sits beside it under a name of its own" "1" \
  "$(entry "$L" CLASH.jpg | grep -c "^$NEW/CLASH-[0-9a-f]\{6\}.jpg$")"
check "a move stopped halfway isn't done twice" "$NEW/HALF.jpg 1" "$(entry "$L" HALF.jpg) $(ls "$NEW" | grep -c HALF)"
check "nor one stopped before its row was written" "$NEW/DONE.jpg 1" "$(entry "$L" DONE.jpg) $(ls "$NEW" | grep -c DONE)"

echo "What isn't the tree's to move"
exists "the photo moves" "$RM/Personal/2024/06/MINE.jpg"
check "a name they chose for the app is kept" "Martin Rivera|Dad" \
  "$(q "SELECT dsm_username || '|' || display_name FROM users WHERE id = '$M'")"
check "their own file stays, and so does its folder" "mine" "$(cat "$WM/Personal/2024/06/notes.txt")"
exists "a photo's only file stays" "$WM/Personal/2024/05/ONLY.jpg"
check "where its row says" "$WM/Personal/2024/05/ONLY.jpg" "$(entry "$M" ONLY.jpg)"
check "no original changed" "$ORIGINALS" "$(blobs)"

echo "Everything else"
# No restart here: a running server has to do this by itself.
curl -s -o /dev/null -X PATCH "$API/v1/spaces/$LIB" -H "Authorization: Bearer $GT" -H 'Content-Type: application/json' -d '{"name":"The Riveras"}'
put "$LT" "$LP" LATER.jpg 2024-08-01T12:00:00Z
until_there "$RL/Personal/2024/08/LATER.jpg"; until_there "$RL/Shared/The Riveras/2024/07/SHARED.jpg"
exists "a later photo goes to the real home" "$RL/Personal/2024/08/LATER.jpg"
exists "and renaming a library still reaches the moved copies" "$RL/Shared/The Riveras/2024/07/SHARED.jpg"
gone "with no second home made since" "$HOMES/laura rivera"
check "somebody filed right all along isn't touched" "$GAVIN" "$(inode "$HOMES/Gavin Rivera/Photos/Personal/2024/06/IMG_1.jpg")"
check "where two folders could be somebody's, the name isn't changed" "james dalton" "$(q "SELECT dsm_username FROM users WHERE id = '$J'")"
exists "nothing is moved" "$WJ/Personal/2024/06/JAMES.jpg"
check "and a start logs it once" "1" \
  "$(awk '/^--- started/{n=0} /are all homes for james dalton/{n++} END{print n+0}' "$TOP/server.log")"

echo "A disk that ignores case, as a Mac's does"
# The two spellings are one folder there, so moving a copy would delete it.
stop
PLAINDISK="$TOP/plain"; mkdir -p "$PLAINDISK/homes"
if touch "$PLAINDISK/case" && [ -e "$PLAINDISK/CASE" ]; then
  cp -R "$ROOT/blobroot" "$PLAINDISK/"; cp -R "$HOMES/Laura Rivera" "$PLAINDISK/homes/"
  q "UPDATE users SET dsm_username = 'laura rivera' WHERE id = '$L'"
  q "UPDATE browse_entries SET path = replace(path, '$HOMES/Laura Rivera/', '$PLAINDISK/homes/laura rivera/') WHERE user_id = '$L'"
  FILES=$(find "$PLAINDISK/homes" -type f | sort | shasum)
  export FRAMESTATION_BLOB_ROOT="$PLAINDISK/blobroot" FRAMESTATION_HOMES_ROOT="$PLAINDISK/homes"
  LOWER="SELECT count(*) FROM browse_entries WHERE path LIKE '$PLAINDISK/homes/laura rivera/%'"
  start; until_is "$LOWER" 19; sweep; until_is "$LOWER" 0
  check "the rows take the folder's spelling" "119" \
    "$(q "SELECT count(*) FROM browse_entries WHERE path LIKE '$PLAINDISK/homes/Laura Rivera/%'")"
  check "and every file is still there" "$FILES" "$(find "$PLAINDISK/homes" -type f | sort | shasum)"
else
  echo "  - skipped: this Mac's disk keeps the two apart"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
