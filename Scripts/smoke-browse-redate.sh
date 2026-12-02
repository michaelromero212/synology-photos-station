#!/bin/bash
# A File Station copy follows its photo's date. Re-dating a photo in the app
# moves every person's copy of it into the new month's folder straight away,
# shared or personal; a date changed any other way (a backfill, `redate`, a fix
# run by hand) is caught by the tree's walk. A name already taken in the new
# month gets the hash suffix, a copy its person deleted stays deleted, folders
# a move empties go, and a folder holding someone's own file stays. A rebuilt
# library's photo, whose only file is a member's copy, moves with its row, and
# the walk carries on past such files to the photos after them.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-browse-redate.sh
#
# Runs its own server against its own database and a fake homes root, because
# the tree is only written with FRAMESTATION_BROWSE_TREE=1.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_browse_redate; PORT=8108; API="http://127.0.0.1:$PORT"
ROOT="$SCRATCH/browse-redate"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files" "$ROOT/homes"
ROOT=$(cd "$ROOT" && pwd -P)
HOMES="$ROOT/homes"
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
export FRAMESTATION_HOMES_ROOT="$HOMES"
export FRAMESTATION_BROWSE_TREE=1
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
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }
# until_there <path> [gone] [seconds]: waits for a path to appear, or with
# "gone", to disappear; prints how many seconds it took.
until_there(){ local i; for i in $(seq 0 "${3:-90}"); do
  if [ "${2:-}" = gone ]; then [ -e "$1" ] || { echo "$i"; return 0; }
  else [ -e "$1" ] && { echo "$i"; return 0; }; fi
  sleep 1; done; echo never; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done

# signin <name> <dsm user> → "token user-id personal-library-id", with a DSM home
signin(){
  local c R id
  c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  R=$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}")
  id=$(echo "$R" | jq '["user"]["id"]')
  q "UPDATE users SET dsm_username = '$2' WHERE id = '$id'" >/dev/null
  echo "$(echo "$R" | jq '["token"]') $id $(echo "$R" | jq '["personalSpace"]["id"]')"
}
read -r OT O PERSONAL <<<"$(signin Owner owner)"; read -r MT M _ <<<"$(signin Member member)"
A="Authorization: Bearer $OT"
LIB=$(curl -s -X POST "$API/v1/spaces" -H "$A" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$M\"]}" | jq '["id"]')
[ -n "$LIB" ] && [ -n "$PERSONAL" ] || { echo "setup failed"; exit 1; }

N=0
# put <library> <name> <capturedAt> → asset id, uploaded by the owner
put(){
  N=$((N + 1))
  local f="$ROOT/files/$N-$2" sha size up
  vips gaussnoise "$ROOT/files/n.v" $((200 + N)) 200 >/dev/null 2>&1
  vips copy "$ROOT/files/n.v" "$f" >/dev/null 2>&1
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "$A" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$1\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$2\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "$A" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$A" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$1\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$((200 + N)),\"height\":200,\"capturedAt\":\"$3\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}
# redate <library> <asset> <capturedAt> → status, as the app's Adjust Date sends it
redate(){ code -X POST "$API/v1/spaces/$1/assets/capture-time" -H "$A" -H 'Content-Type: application/json' \
  -d "{\"items\":[{\"assetID\":\"$2\",\"capturedAt\":\"$3\"}]}"; }
# redate_clock <library> <asset> <capturedAt> → status, sent as the photo's own clock
redate_clock(){ code -X POST "$API/v1/spaces/$1/assets/capture-time" -H "$A" -H 'Content-Type: application/json' \
  -d "{\"items\":[{\"assetID\":\"$2\",\"capturedAt\":\"$3\",\"isWallClock\":true}]}"; }
sha6(){ q "SELECT left(sha256, 6) FROM assets WHERE id = '$1'"; }
rows_in(){ q "SELECT count(*) FROM browse_entries be JOIN space_assets sa ON sa.id = be.space_asset_id
              WHERE sa.asset_id = '$1' AND be.path LIKE '%/$2/%'"; }

OWN="$HOMES/owner/Photos/Shared/Family Shared"; MEM="$HOMES/member/Photos/Shared/Family Shared"
PER="$HOMES/owner/Photos/Personal"

echo "Placed by date"
S1=$(put "$LIB" IMG_1.jpg 2024-06-01T12:00:00Z)
S2=$(put "$LIB" IMG_2.jpg 2024-06-02T12:00:00Z)
S3=$(put "$LIB" IMG_3.jpg 2024-09-01T12:00:00Z)
# Another photo with the first one's name, already in the month it's going to.
X=$(put "$LIB" IMG_1.jpg 2023-12-20T12:00:00Z)
P1=$(put "$PERSONAL" IMG_P.jpg 2024-03-05T12:00:00Z)
[ "$(until_there "$MEM/2023/12/IMG_1.jpg")" != never ] && [ "$(until_there "$PER/2024/03/IMG_P.jpg")" != never ] \
  && [ "$(until_there "$MEM/2024/09/IMG_3.jpg")" != never ] || { echo "never placed"; tail -20 "$ROOT/server.log"; exit 1; }
exists "the owner's copies are in their months" "$OWN/2024/06/IMG_1.jpg"
exists "so are the member's" "$MEM/2024/06/IMG_2.jpg"
mkdir -p "$PER/2024/03/@eaDir/IMG_P.jpg"            # as Synology's indexing leaves
echo "a note of my own" > "$MEM/2024/09/notes.txt"

echo "Re-dated in the app: shared"
check "the owner moves IMG_1 to Christmas 2023" "200" "$(redate "$LIB" "$S1" 2023-12-25T12:00:00Z)"
TOOK=$(until_there "$OWN/2023/12/IMG_1-$(sha6 "$S1").jpg" "" 15)
[ "$TOOK" != never ] && [ "$TOOK" -le 8 ] && ok "the copy moves straight away, not on the next sweep (${TOOK}s)" \
  || bad "the copy moves straight away" "within 8s" "$TOOK"
exists "the member's copy goes too" "$MEM/2023/12/IMG_1-$(sha6 "$S1").jpg"
gone "nothing left in June" "$OWN/2024/06/IMG_1.jpg"
check "the other IMG_1.jpg already in December is untouched" \
  "$(shasum -a 256 < "$OWN/2023/12/IMG_1.jpg" | awk '{print $1}')" "$(q "SELECT sha256 FROM assets WHERE id = '$X'")"
check "both rows follow" "2" "$(rows_in "$S1" 2023/12)"
exists "June keeps IMG_2" "$OWN/2024/06/IMG_2.jpg"

echo "Re-dated in the app: personal"
check "IMG_P moves to January 2022" "200" "$(redate "$PERSONAL" "$P1" 2022-01-15T12:00:00Z)"
[ "$(until_there "$PER/2022/01/IMG_P.jpg" "" 15)" != never ] && ok "the personal copy moves" \
  || bad "the personal copy moves" "$PER/2022/01/IMG_P.jpg" "missing"
gone "the month it left, holding only Synology's leftovers, goes" "$PER/2024/03"
gone "and so does its year, now empty" "$PER/2024"

echo "A copy its person deleted"
rm "$MEM/2024/06/IMG_2.jpg"
check "IMG_2 moves to the Fourth of July" "200" "$(redate "$LIB" "$S2" 2024-07-04T12:00:00Z)"
[ "$(until_there "$OWN/2024/07/IMG_2.jpg" "" 15)" != never ] && ok "the owner's copy moves" \
  || bad "the owner's copy moves" "$OWN/2024/07/IMG_2.jpg" "missing"
sleep 25   # a whole sweep, which would put a copy back if it was going to
gone "the member's stays deleted" "$MEM/2024/07/IMG_2.jpg"
check "while its row follows the month" "2" "$(rows_in "$S2" 2024/07)"

echo "Re-dated some other way: the walk"
q "UPDATE assets SET captured_at = '2025-01-10 12:00:00+00', local_captured_at = '2025-01-10 12:00:00'
   WHERE id = '$S3'" >/dev/null
TOOK=$(until_there "$MEM/2025/01/IMG_3.jpg" "" 60)
[ "$TOOK" != never ] && ok "the next sweep moves the member's copy (${TOOK}s)" \
  || bad "the next sweep moves the member's copy" "$MEM/2025/01/IMG_3.jpg" "missing"
[ "$(until_there "$OWN/2025/01/IMG_3.jpg" "" 30)" != never ] && ok "and the owner's" \
  || bad "and the owner's" "$OWN/2025/01/IMG_3.jpg" "missing"
gone "the owner's emptied September goes" "$OWN/2024/09"
exists "the member's stays, with their own file in it" "$MEM/2024/09/notes.txt"

echo "A rebuilt library's photo"
# After a rebuild, a shared photo's only file is one member's copy, in their
# home (`RebuildCommand`). It moves with its row (`storage_path`), and the
# other member's copy moves the way any copy does.
TRIP="Photos/Shared/Trip"; mkdir -p "$HOMES/owner/$TRIP/2023/05" "$HOMES/member/$TRIP/2023/05"
vips gaussnoise "$ROOT/files/n.v" 300 200 >/dev/null 2>&1
vips copy "$ROOT/files/n.v" "$HOMES/owner/$TRIP/2023/05/IMG_9.jpg" >/dev/null 2>&1
cp -p "$HOMES/owner/$TRIP/2023/05/IMG_9.jpg" "$HOMES/member/$TRIP/2023/05/"
(cd "$SERVER_DIR" && "$BIN" rebuild --homes "$HOMES" --shared "$ROOT/no-shared-root" --owner owner \
  > "$ROOT/rebuild.log" 2>&1)
REBUILT=$(q "SELECT id FROM spaces WHERE kind = 'shared' AND name = 'Trip'")
NINE=$(q "SELECT id FROM assets WHERE storage_path LIKE '%/IMG_9.jpg'")
check "re-dated to Valentine's Day 2022" "200" "$(redate "$REBUILT" "$NINE" 2022-02-14T12:00:00Z)"
check "its file moves with its row" "$HOMES/owner/$TRIP/2022/02/IMG_9.jpg" \
  "$(q "SELECT storage_path FROM assets WHERE id = '$NINE'")"
exists "and is there" "$HOMES/owner/$TRIP/2022/02/IMG_9.jpg"
[ "$(until_there "$HOMES/member/$TRIP/2022/02/IMG_9.jpg" "" 15)" != never ] && ok "the member's copy follows" \
  || bad "the member's copy follows" "$HOMES/member/$TRIP/2022/02/IMG_9.jpg" "missing"

echo "Re-dated by the photo's own clock"
# What the app shows and edits is the photo's clock, carried as UTC. Sent as
# such, the NAS applies the photo's own offset: 10:30 PM on May 31 in a UTC-4
# place is 02:30 on June 1 in UTC, and the photo belongs in May.
check "the NAS says it can" "1" \
  "$(curl -s "$API/health" | grep -c '"capture-time-wall-clock"')"
W=$(put "$LIB" IMG_W.jpg 2024-03-10T16:00:00Z)
q "UPDATE assets SET captured_tz_off = -14400, local_captured_at = '2024-03-10 12:00:00' WHERE id = '$W'" >/dev/null
until_there "$OWN/2024/03/IMG_W.jpg" >/dev/null
check "set to 10:30 PM on May 31, its own clock" "200" "$(redate_clock "$LIB" "$W" 2024-05-31T22:30:00Z)"
check "its clock is what was asked" "2024-05-31 22:30:00" \
  "$(q "SELECT to_char(local_captured_at, 'YYYY-MM-DD HH24:MI:SS') FROM assets WHERE id = '$W'")"
check "the moment is that clock in its own zone" "2024-06-01 02:30:00" \
  "$(q "SELECT to_char(captured_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') FROM assets WHERE id = '$W'")"
[ "$(until_there "$MEM/2024/05/IMG_W.jpg" "" 15)" != never ] && ok "and its copies go to May, not June" \
  || bad "and its copies go to May, not June" "$MEM/2024/05/IMG_W.jpg" "$(ls "$MEM/2024" 2>/dev/null | tr '\n' ' ')"
check "a moment, as older apps send, still means a moment" "200" "$(redate "$LIB" "$W" 2024-05-31T22:30:00Z)"
check "so its clock is four hours earlier" "2024-05-31 18:30:00" \
  "$(q "SELECT to_char(local_captured_at, 'YYYY-MM-DD HH24:MI:SS') FROM assets WHERE id = '$W'")"

echo "The walk gets past copies it can't move"
# 600 rows first in the walk's order that it must step over: rebuilt photos
# whose only file is the copy. More than one sweep's worth, so the photo after
# them is only reached by a walk that carries on past a sweep of them.
FAKES="Photos/Shared/Fakes"; mkdir -p "$HOMES/owner/$FAKES/2020/01"
FAKE_LIB=$(q "INSERT INTO spaces (kind, name, created_by) VALUES ('shared', 'Fakes', '$O') RETURNING id" | head -1)
q "INSERT INTO space_members (space_id, user_id, role) VALUES ('$FAKE_LIB', '$O', 'owner')" >/dev/null
for i in $(seq 1 600); do touch "$HOMES/owner/$FAKES/2020/01/F$i.jpg"; done
q "WITH n AS (SELECT i FROM generate_series(1, 600) i),
   a AS (INSERT INTO assets (sha256, byte_size, media_type, mime, captured_at, storage_path)
         SELECT 'fake-' || i, 0, 'photo', 'image/jpeg', '2021-06-01 12:00:00+00',
                '$HOMES/owner/$FAKES/2020/01/F' || i || '.jpg' FROM n RETURNING id, storage_path),
   p AS (INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id, filename)
         SELECT '$FAKE_LIB', id, '$O', 'F.jpg' FROM a RETURNING id, asset_id)
   INSERT INTO browse_entries (id, space_asset_id, user_id, path, link_kind)
   SELECT ('00000000-0000-0000-0000-' || lpad(row_number() OVER ()::text, 12, '0'))::uuid,
          p.id, '$O', a.storage_path, 'reflink' FROM p JOIN a ON a.id = p.asset_id" >/dev/null
check "they're first in the walk" "600" \
  "$(q "SELECT count(*) FROM browse_entries WHERE id < '00000000-0000-0000-0000-000000001000'")"
q "UPDATE assets SET captured_at = '2022-05-05 12:00:00+00', local_captured_at = '2022-05-05 12:00:00'
   WHERE id = '$X'" >/dev/null
TOOK=$(until_there "$MEM/2022/05/IMG_1.jpg" "" 120)
[ "$TOOK" != never ] && ok "the photo after them still moves (${TOOK}s)" \
  || bad "the photo after them still moves" "$MEM/2022/05/IMG_1.jpg" "missing"
exists "and its owner's copy" "$OWN/2022/05/IMG_1.jpg"
exists "while the ones it can't move stay put" "$HOMES/owner/$FAKES/2020/01/F600.jpg"

echo "Everything agrees"
sleep 25   # one more sweep
MISFILED="SELECT count(*) FROM browse_entries be
  JOIN space_assets sa ON sa.id = be.space_asset_id JOIN assets a ON a.id = sa.asset_id
  WHERE sa.deleted_at IS NULL AND be.path IS DISTINCT FROM a.storage_path
    AND substring(be.path from '/([0-9]{4}/[0-9]{2})/[^/]+\$') <>
        to_char((a.captured_at + COALESCE(a.captured_tz_off, a.tz_off_fallback, 0) * interval '1 second')
                AT TIME ZONE 'UTC', 'YYYY/MM')"
check "no copy is filed under another month than its photo's" "0" "$(q "$MISFILED")"
MISSING=0
while IFS= read -r path; do [ -e "$path" ] || MISSING=$((MISSING + 1)); done \
  < <(q "SELECT path FROM browse_entries UNION ALL SELECT storage_path FROM assets WHERE storage_path IS NOT NULL")
check "every row finds its file, but the one its person deleted" "1" "$MISSING"
check "nothing failed along the way" "0" "$(grep -c 'could not move' "$ROOT/server.log")"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
