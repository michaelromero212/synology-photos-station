#!/bin/bash
# Cross-user isolation: what one family member must not be able to reach, and
# what an upload mustn't be able to do to the server or to whoever opens it.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-security.sh
#
# Runs its own server against its own database and blob store.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_security; PORT=8078; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/security"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
# Denied is what matters. The server answers 404 rather than 403 for a space
# you're not in, so the response can't be used to confirm it exists — asserting
# one exact code would lock in the weaker behavior.
denied(){ case "$2" in 400|401|403|404) ok "$1";; *) bad "$1" "denied (4xx)" "$2";; esac }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
# The photo tools, each noting what it was started with before it runs.
mkdir -p "$ROOT/tools"
for t in vips exiftool ffmpeg ffprobe; do
  REAL=$(command -v $t) || continue
  printf '#!/bin/bash\nenv > "%s/$$-%s"\nexec "%s" "$@"\n' "$ROOT/tools" "$t.env" "$REAL" > "$ROOT/tools/$t"
  chmod +x "$ROOT/tools/$t"
done
PATH="$ROOT/tools:$PATH" POSTGRES_PASSWORD=x "$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
# The log stays for a look after a failure; the files made for the run go.
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/files" "$ROOT/blobroot" "$ROOT/tools"' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

newuser(){ local c; c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
   -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"$1-phone\",\"platform\":\"ios\"}" \
   | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"],d["user"]["id"])'; }
read -r TA PA UA <<< "$(newuser Alice)"
read -r TB PB UB <<< "$(newuser Mallory)"
read -r TC PC UC <<< "$(newuser Carol)"

upload(){ # token space label -> assetID
  local f="$ROOT/files/$3.jpg"
  vips gaussnoise "$ROOT/files/$3.v" 400 300 >/dev/null 2>&1
  vips copy "$ROOT/files/$3.v" "$f" >/dev/null 2>&1
  local sha size up
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$3.jpg\"}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "Authorization: Bearer $1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":400,\"height\":300,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}

APRIV=$(upload "$TA" "$PA" alice-private)
ASHA=$(shasum -a 256 "$ROOT/files/alice-private.jpg" | awk '{print $1}')
ASZ=$(stat -f%z "$ROOT/files/alice-private.jpg")

echo "=== 1. another user's personal photo is unreachable ==="
check "original"  "404" "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$APRIV/original")"
check "preview"   "404" "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$APRIV/preview")"
check "thumbnail" "404" "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$APRIV/thumb")"
check "playback"  "404" "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$APRIV/playback")"
check "favorite" "404" "$(code -X PUT -H "Authorization: Bearer $TB" "$API/v1/spaces/$PA/assets/$APRIV/favorite")"
check "no token at all" "401" "$(code "$API/v1/assets/$APRIV/original")"

echo
echo "=== 2. the hash is not an existence oracle ==="
# Mallory holds a copy of the same file and asks whether the NAS has it.
P=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $TB" -H 'Content-Type: application/json' \
  -d "{\"spaceID\":\"$PB\",\"sha256\":\"$ASHA\",\"byteSize\":$ASZ,\"filename\":\"guess.jpg\"}")
check "probe does not answer 'have'" "need" "$(echo "$P" | jq '["status"]')"
check "probe leaks no asset id" "" "$(echo "$P" | jq '["assetID"]')"

echo
echo "=== 3. an asset id is not a capability ==="
check "cannot link another user's asset" "404" \
  "$(code -X POST "$API/v1/spaces/$PB/assets/$APRIV" -H "Authorization: Bearer $TB" \
      -H 'Content-Type: application/json' -d '{}')"
check "still unreadable afterward" "404" \
  "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$APRIV/original")"
denied "cannot link into someone else's space" \
  "$(code -X POST "$API/v1/spaces/$PA/assets/$APRIV" -H "Authorization: Bearer $TB" \
      -H 'Content-Type: application/json' -d '{}')"

echo
echo "=== 4. own library still dedups ==="
D=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $TA" -H 'Content-Type: application/json' \
  -d "{\"spaceID\":\"$PA\",\"sha256\":\"$ASHA\",\"byteSize\":$ASZ,\"filename\":\"again.jpg\"}")
check "re-upload of your own file is free" "have" "$(echo "$D" | jq '["status"]')"
check "and returns the same asset" "$APRIV" "$(echo "$D" | jq '["assetID"]')"

echo
echo "=== 5. shared spaces are limited to members ==="
FAM=$(curl -s -X POST "$API/v1/spaces" -H "Authorization: Bearer $TA" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$UB\"]}" | jq '["id"]')
ASHARED=$(upload "$TA" "$FAM" alice-shared)
check "a member can read it"      "200" "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$ASHARED/original")"
check "a non-member cannot"       "404" "$(code -H "Authorization: Bearer $TC" "$API/v1/assets/$ASHARED/original")"
denied "non-member sees no timeline" \
  "$(code -H "Authorization: Bearer $TC" "$API/v1/spaces/$FAM/timeline")"
# Bodies go in a variable first: inside "$(…)" the Mac's own bash splits them at
# their commas, and broken JSON is refused whoever sends it.
BODY="{\"spaceID\":\"$FAM\",\"sha256\":\"$ASHA\",\"byteSize\":$ASZ,\"filename\":\"x.jpg\"}"
denied "non-member cannot upload to it" \
  "$(code -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $TC" -H 'Content-Type: application/json' \
      -d "$BODY")"
denied "non-member cannot rename it" \
  "$(code -X PATCH "$API/v1/spaces/$FAM" -H "Authorization: Bearer $TC" -H 'Content-Type: application/json' \
      -d '{"name":"Hijacked"}')"
denied "a member who is not owner cannot rename it" \
  "$(code -X PATCH "$API/v1/spaces/$FAM" -H "Authorization: Bearer $TB" -H 'Content-Type: application/json' \
      -d '{"name":"Hijacked"}')"

echo
echo "=== 6. leaving a shared space ends access ==="
curl -s -X DELETE "$API/v1/spaces/$FAM/members/$UB" -H "Authorization: Bearer $TA" >/dev/null
check "removed member loses the photo" "404" \
  "$(code -H "Authorization: Bearer $TB" "$API/v1/assets/$ASHARED/original")"

echo
echo "=== 7. tokens ==="
check "a forged bearer token is rejected" "401" \
  "$(code -H "Authorization: Bearer notarealtoken" "$API/v1/me")"
check "tokens are stored hashed, never in the clear" "0" \
  "$(q "select count(*) from devices where token_hash = '$TA';")"

echo
echo "=== 8. an upload is what arrives, not what it says it is ==="
# send <token> <space> <file> <hash> <type> -> the commit's answer
send(){ local up
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"sha256\":\"$4\",\"byteSize\":$(stat -f%z "$3"),\"filename\":\"photo.jpg\"}" | jq '["uploadID"]')
  curl -s -o /dev/null -X PUT "$API/v1/uploads/$up/chunk/0" -H "Authorization: Bearer $1" --data-binary "@$3"
  curl -s -w '\n%{http_code}' -X POST "$API/v1/uploads/$up/commit" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"$5\",\"width\":400,\"height\":300,\"isRaw\":false,\"burstPick\":false}"; }
head -c 2000 /dev/urandom > "$ROOT/files/junk"
denied "the hash of someone's photo doesn't get it without the photo" \
  "$(send "$TB" "$PB" "$ROOT/files/junk" "$ASHA" image/jpeg | tail -1)"
check "nothing is added" "0" "$(q "select count(*) from assets a join space_assets sa on sa.asset_id = a.id where sa.space_id = '$PB';")"
MINE=$(send "$TB" "$PB" "$ROOT/files/alice-private.jpg" "$ASHA" image/jpeg)
check "with the photo itself it's theirs too" "200" "$(echo "$MINE" | tail -1)"
check "and is still kept once" "1" "$(find "$ROOT/blobroot" -name "$ASHA*" -type f | wc -l | tr -d ' ')"
# The photo's file is stored a moment before the photo is recorded. A commit
# that stops in between can be made again, without sending the file again.
vips gaussnoise "$ROOT/files/again.v" 400 300 >/dev/null 2>&1; vips copy "$ROOT/files/again.v" "$ROOT/files/again.jpg" >/dev/null 2>&1
q "create function away() returns trigger language plpgsql as \$\$ begin raise exception 'away'; end \$\$;" >/dev/null
q "create trigger away before insert on assets for each row execute function away();" >/dev/null
check "a commit the database lets down fails" "500" \
  "$(send "$TB" "$PB" "$ROOT/files/again.jpg" "$(shasum -a 256 "$ROOT/files/again.jpg" | awk '{print $1}')" image/jpeg | tail -1)"
q "drop trigger away on assets;" >/dev/null
UP=$(q "select id from upload_sessions where committed_at is null and user_id = '$UB' order by created_at desc limit 1;")
BODY="{\"spaceID\":\"$PB\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":400,\"height\":300,\"isRaw\":false,\"burstPick\":false}"
check "and can be made again" "200" "$(code -X POST "$API/v1/uploads/$UP/commit" -H "Authorization: Bearer $TB" \
  -H 'Content-Type: application/json' -d "$BODY")"
UP=$(echo "$UP" | tr 'a-f' 'A-F')
check "with nothing of it left behind" "0" "$(ls -d "$ROOT/blobroot/incoming/$UP" 2>/dev/null | wc -l | tr -d ' ')"
for size in 274877906945 99999999999999 9223372036854775807; do
  BODY="{\"spaceID\":\"$PB\",\"sha256\":\"$(printf 'f%.0s' $(seq 64))\",\"byteSize\":$size,\"filename\":\"big.mov\"}"
  check "a file of $size bytes isn't believed" "413" "$(code -X POST "$API/v1/uploads/probe" \
    -H "Authorization: Bearer $TB" -H 'Content-Type: application/json' -d "$BODY")"
done
check "and the server is still up" "200" "$(code "$API/health")"

# typed <label> <type> -> the headers its original is sent with
typed(){ vips gaussnoise "$ROOT/files/$1.v" 400 300 >/dev/null 2>&1; vips copy "$ROOT/files/$1.v" "$ROOT/files/$1.jpg" >/dev/null 2>&1
  local id; id=$(send "$TA" "$PA" "$ROOT/files/$1.jpg" "$(shasum -a 256 "$ROOT/files/$1.jpg" | awk '{print $1}')" "$2" | head -1 | jq '["assetID"]')
  curl -s -D- -o /dev/null -H "Authorization: Bearer $TA" "$API/v1/assets/$id/original" | tr -d '\r' | tr 'A-Z' 'a-z'; }
H=$(typed page text/html)
check "a page isn't sent as one" "content-type: image/jpeg" "$(echo "$H" | grep '^content-type')"
check "and nothing is to guess otherwise" "x-content-type-options: nosniff" "$(echo "$H" | grep '^x-content-type-options')"
H=$(typed lines 'image/jpeg\r\nX-Added: 1')
check "a type can't add headers" "0" "$(echo "$H" | grep -c '^x-added')"
check "a real one is kept" "content-type: image/heic" "$(typed heic image/heic | grep '^content-type')"
ID=$(echo "$MINE" | head -1 | jq '["assetID"]')
q "update assets set mime = E'text/html\\r\\nX-Added: 1' where id = '$ID';" >/dev/null
H=$(curl -s -D- -o /dev/null -H "Authorization: Bearer $TB" "$API/v1/assets/$ID/original" | tr -d '\r' | tr 'A-Z' 'a-z')
check "one stored before this is held to it" "content-type: application/octet-stream:0" \
  "$(echo "$H" | grep '^content-type'):$(echo "$H" | grep -c '^x-added')"

echo
echo "=== 9. the photo tools aren't given the server's secrets ==="
for _ in $(seq 1 60); do ls "$ROOT/tools" | grep -q 'exiftool.env' && ls "$ROOT/tools" | grep -q 'vips.env' && break; sleep 0.5; done
check "the tools ran" "exiftool vips" "$(ls "$ROOT/tools" | grep -oE '(vips|exiftool)\.env' | sort -u | sed 's/\.env//' | xargs)"
check "without the database's address or password" "0" "$(cat "$ROOT"/tools/*.env | grep -cE '^(FRAMESTATION|POSTGRES)_')"
check "and with what keeps vips to safe formats" "0" "$(grep -L '^VIPS_BLOCK_UNTRUSTED=1' "$ROOT"/tools/*.env | wc -l | tr -d ' ')"

echo
echo "════════════════════════════════════"
echo "  passed: $PASS   failed: $FAIL"
echo "════════════════════════════════════"
[ "$FAIL" -eq 0 ]
