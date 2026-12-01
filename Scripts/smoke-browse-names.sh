#!/bin/bash
# A photo keeps its name wherever it goes. Shared into a library, or linked into
# one by a phone that found the NAS already had it, it's IMG_7.jpg in the app's
# Info and in every member's File Station, not b7c5d883394f082c.jpg. Photos
# shared before that take their names from migration 0043, and their File
# Station copies are renamed, a clash getting the hash suffix. A name is only
# ever taken from a library the person who shared it is in.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-browse-names.sh
#
# Runs its own server against its own database and a fake homes root, because
# the tree is only written with FRAMESTATION_BROWSE_TREE=1.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
MIGRATION="$SERVER_DIR/Sources/FrameStationServer/Migrations/SQL/0043_placement_names.sql"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_browse_names; PORT=8109; API="http://127.0.0.1:$PORT"
ROOT="$SCRATCH/browse-names"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files" "$ROOT/homes"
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
# arrives <path> [seconds]: waits for a path to appear; says whether it did
arrives(){ for _ in $(seq 0 "${2:-90}"); do [ -e "$1" ] && return 0; sleep 1; done; return 1; }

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
read -r OT O PERSONAL <<<"$(signin Owner owner)"; read -r MT M MPERSONAL <<<"$(signin Member member)"
A="Authorization: Bearer $OT"; AM="Authorization: Bearer $MT"
LIB=$(curl -s -X POST "$API/v1/spaces" -H "$A" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$M\"]}" | jq '["id"]')
[ -n "$LIB" ] && [ -n "$PERSONAL" ] && [ -n "$MPERSONAL" ] || { echo "setup failed"; exit 1; }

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
# share <from library> <asset> <to library> → status, as the app's Share sends it
share(){ code -X POST "$API/v1/spaces/$1/assets/share" -H "$A" -H 'Content-Type: application/json' \
  -d "{\"assetIDs\":[\"$2\"],\"destinationSpaceID\":\"$3\"}"; }
# link <library> <asset> → status, as the member's phone sends it for a photo the NAS has
link(){ code -X POST "$API/v1/spaces/$1/assets/$2" -H "$AM" -H 'Content-Type: application/json' -d '{}'; }
named(){ q "SELECT COALESCE(filename, '(none)') FROM space_assets WHERE space_id = '$1' AND asset_id = '$2'"; }
hashed(){ q "SELECT left(sha256, 16) || '.' || blob_ext FROM assets WHERE id = '$1'"; }
OWN="$HOMES/owner/Photos/Shared/Family Shared"; MEM="$HOMES/member/Photos/Shared/Family Shared"

echo "Shared into a library"
P7=$(put "$PERSONAL" IMG_7.jpg 2024-06-01T12:00:00Z)
check "the owner shares IMG_7 into Family Shared" "200" "$(share "$PERSONAL" "$P7" "$LIB")"
S7=$(q "SELECT sa.asset_id FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
        WHERE sa.space_id = '$LIB' AND a.sha256 = (SELECT sha256 FROM assets WHERE id = '$P7')")
check "it keeps its name there" "IMG_7.jpg" "$(named "$LIB" "$S7")"
check "which Info shows" "IMG_7.jpg" \
  "$(curl -s "$API/v1/spaces/$LIB/assets/$S7/detail" -H "$AM" | jq '["filename"]')"
arrives "$MEM/2024/06/IMG_7.jpg" && ok "the member's File Station copy is IMG_7.jpg" \
  || bad "the member's File Station copy is IMG_7.jpg" "$MEM/2024/06/IMG_7.jpg" "$(ls "$MEM/2024/06" 2>/dev/null)"
exists "and so is the owner's" "$OWN/2024/06/IMG_7.jpg"

echo "Linked by a phone that found the NAS already had it"
check "the member's phone links it into their own library" "200" "$(link "$MPERSONAL" "$S7")"
L7=$(q "SELECT sa.asset_id FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
        WHERE sa.space_id = '$MPERSONAL' AND a.sha256 = (SELECT sha256 FROM assets WHERE id = '$P7')")
check "it keeps its name there too" "IMG_7.jpg" "$(named "$MPERSONAL" "$L7")"
arrives "$HOMES/member/Photos/Personal/2024/06/IMG_7.jpg" && ok "in the member's Personal folder" \
  || bad "in the member's Personal folder" "IMG_7.jpg" "$(ls "$HOMES/member/Photos/Personal/2024/06" 2>/dev/null)"

echo "Shared before, without a name"
# As the old share made it: a placement with no name, and copies named by hash.
P8=$(put "$PERSONAL" IMG_8.jpg 2024-07-01T12:00:00Z)
OTHER8=$(put "$LIB" IMG_8.jpg 2024-07-15T12:00:00Z)      # a different photo, same name, same month
q "INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) VALUES ('$LIB', '$P8', '$O')" >/dev/null
# And one whose only name is in a library its sharer isn't in.
SECRET=$(put "$PERSONAL" Secret.jpg 2024-08-01T12:00:00Z)
q "INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id) VALUES ('$MPERSONAL', '$SECRET', '$M')" >/dev/null
H8=$(hashed "$P8"); HS=$(hashed "$SECRET")
arrives "$MEM/2024/07/$H8" && arrives "$OWN/2024/07/$H8" 30 \
  && arrives "$HOMES/member/Photos/Personal/2024/08/$HS" 30 && ok "copies made under their hash, as before" \
  || { bad "copies made under their hash, as before" "$H8, $HS" "missing"; tail -5 "$ROOT/server.log"; }
exists "beside the other IMG_8.jpg" "$OWN/2024/07/IMG_8.jpg"

echo "Migration 0043"
SEQ=$(q "SELECT COALESCE(max(seq), 0) FROM change_log")
psql "$FRAMESTATION_DATABASE_URL" -qX -v ON_ERROR_STOP=1 -f "$MIGRATION" >/dev/null 2>&1 \
  && ok "runs" || bad "runs" "exit 0" "failed"
check "the shared one takes its name" "IMG_8.jpg" "$(named "$LIB" "$P8")"
check "and the library is told" "1" \
  "$(q "SELECT count(*) FROM change_log c JOIN space_assets sa ON sa.id = c.entity_id
        WHERE c.seq > $SEQ AND sa.space_id = '$LIB' AND sa.asset_id = '$P8' AND c.op = 'update'")"
check "one named only where its sharer can't see stays nameless" "(none)" "$(named "$MPERSONAL" "$SECRET")"
SUFFIXED="IMG_8-$(q "SELECT left(sha256, 6) FROM assets WHERE id = '$P8'").jpg"
arrives "$MEM/2024/07/$SUFFIXED" 60 && ok "the member's copy is renamed, with the suffix for the clash" \
  || bad "the member's copy is renamed" "$SUFFIXED" "$(ls "$MEM/2024/07")"
arrives "$OWN/2024/07/$SUFFIXED" 30 && ok "so is the owner's" || bad "so is the owner's" "$SUFFIXED" "$(ls "$OWN/2024/07")"
gone "no hash-named copy left" "$OWN/2024/07/$H8"
check "the other IMG_8.jpg is untouched" "$(q "SELECT sha256 FROM assets WHERE id = '$OTHER8'")" \
  "$(shasum -a 256 < "$OWN/2024/07/IMG_8.jpg" | awk '{print $1}')"
exists "the nameless one keeps its hash name" "$HOMES/member/Photos/Personal/2024/08/$HS"

echo "Everything agrees"
sleep 25   # one more sweep
check "no copy is named by hash once its photo has a name" "0" \
  "$(q "SELECT count(*) FROM browse_entries be
        JOIN space_assets sa ON sa.id = be.space_asset_id JOIN assets a ON a.id = sa.asset_id
        WHERE sa.filename IS NOT NULL
          AND regexp_replace(be.path, '^.*/', '') ~ ('^' || left(a.sha256, 16) || '(-' || left(a.sha256, 6) || ')?\.')")"
MISSING=0
while IFS= read -r path; do [ -e "$path" ] || MISSING=$((MISSING + 1)); done < <(q "SELECT path FROM browse_entries")
check "every row finds its file" "0" "$MISSING"
check "nothing failed along the way" "0" "$(grep -c 'could not move' "$ROOT/server.log")"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
