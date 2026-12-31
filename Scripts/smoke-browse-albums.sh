#!/bin/bash
# Every album shared with people has a folder in `Photos/Shared`, in the home of
# everyone in it, beside the shared libraries'. It fills in for albums that were
# there already, follows the album's name, its photos and its people, and goes
# when the album does. Two albums with one name get a folder each. Personal and
# Shared are always there, for everyone with a home. A rebuild knows an album's
# folder from a library's.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-browse-albums.sh
#
# Runs its own server against its own database and a fake homes root, because
# the tree is only written with FRAMESTATION_BROWSE_TREE=1.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_browse_albums; PORT=8123; API="http://127.0.0.1:$PORT"
ROOT="$SCRATCH/browse-albums"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files" "$ROOT/homes"
ROOT=$(cd "$ROOT" && pwd -P)
HOMES="$ROOT/homes"
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
export FRAMESTATION_HOMES_ROOT="$HOMES"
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
# files <folder>: the files below it, in order, without the folder's own path
files(){ (cd "$1" 2>/dev/null && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ' | sed 's/ $//'); }
# folders <who>: what's in their Photos/Shared
folders(){ LC_ALL=C ls "$HOMES/$1/Photos/Shared" 2>/dev/null | tr '\n' ',' | sed 's/,$//'; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
curl -s -o /dev/null "$API/health" && { echo "port $PORT already answers; stop that first"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
SERVER=""
start(){ # $1: browse tree 0 or 1
  FRAMESTATION_BROWSE_TREE="$1" "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 & SERVER=$!
  for _ in $(seq 1 240); do curl -s -o /dev/null "$API/health" && return; sleep 0.25; done
  echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1
}
stop(){ kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; SERVER=""; }
trap '[ -n "$SERVER" ] && stop; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; rm -rf "$ROOT/files" "$ROOT/blobroot" "$HOMES"' EXIT
# A sweep now, rather than up to 20 seconds from now: there's one at every
# start. Then until nothing changes in the homes for a second or so.
sweep(){
  stop; start 1
  local last="" now="" same=0
  for _ in $(seq 1 200); do
    now=$(find "$HOMES" | sort | shasum)
    if [ "$now" = "$last" ]; then same=$((same + 1)); else same=0; fi
    [ $same -ge 4 ] && return; last="$now"; sleep 0.3
  done
}

# signin <name> [dsm user] → "token user-id personal-library-id"
signin(){
  local c R id
  c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  R=$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}")
  id=$(echo "$R" | jq '["user"]["id"]')
  [ -n "${2:-}" ] && q "UPDATE users SET dsm_username = '$2' WHERE id = '$id'" >/dev/null
  echo "$(echo "$R" | jq '["token"]') $id $(echo "$R" | jq '["personalSpace"]["id"]')"
}
N=0
# put <token> <library> <name> <capturedAt>: a photo into a library
put(){
  N=$((N + 1))
  local f="$ROOT/files/$N-$3" sha size up
  vips gaussnoise "$ROOT/files/n.v" $((200 + N)) 200 >/dev/null 2>&1
  vips copy "$ROOT/files/n.v" "$f" >/dev/null 2>&1
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  up=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$3\",\"isAutomaticBackup\":false}" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$up/chunk/0" -H "Authorization: Bearer $1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$((200 + N)),\"height\":200,\"capturedAt\":\"$4\",\"capturedTZOffset\":0,\"isRaw\":false,\"burstPick\":false}" >/dev/null
}
derived(){ for _ in $(seq 1 120); do [ "$(q "SELECT count(*) FROM assets WHERE derived_at IS NULL")" = 0 ] && return; sleep 0.5; done; }
# call <token> <method> <path> [json] → HTTP status, the body kept in $ROOT/reply
call(){ curl -s -o "$ROOT/reply" -w '%{http_code}' -X "$2" "$API$3" -H "Authorization: Bearer $1" \
  -H 'Content-Type: application/json' ${4:+-d "$4"}; }
# JSON is built in these, never at a call site: macOS's bash 3.2 splits an
# escaped-quote body inside "$( )" at its commas.
ids(){ local out="" x; for x in "$@"; do out="$out${out:+,}\"$x\""; done; echo "$out"; }
pid(){ q "SELECT id FROM space_assets WHERE space_id = '$1' AND filename = '$2' AND deleted_at IS NULL"; }
# album <token> <name> <placements> <people> → its id
album(){ call "$1" POST /v1/albums "{\"name\":\"$2\",\"spaceAssetIDs\":[$3],\"memberIDs\":[$4]}" >/dev/null
  jq '["id"]' < "$ROOT/reply"; }
people(){ call "$1" PUT "/v1/albums/$2/people" "{\"memberIDs\":[$3]}"; }
rename(){ call "$1" PATCH "/v1/albums/$2" "{\"name\":\"$3\"}"; }
addto(){ call "$1" POST "/v1/albums/$2/assets" "{\"spaceAssetIDs\":[$3]}"; }
space(){ q "SELECT space_id FROM albums WHERE id = '$1'"; }

# Everyone's home as DSM makes it, but for Nell, who has no home folder, and
# Gus, who was invited and has no DSM account.
for who in martin laura emma; do mkdir -p "$HOMES/$who/Documents"; done
start 0
read -r MT M MP <<<"$(signin Martin martin)"; read -r LT L LP <<<"$(signin Laura laura)"
read -r ET E EP <<<"$(signin Emma emma)"; read -r _ G _ <<<"$(signin Gus)"; read -r _ _ _ <<<"$(signin Nell nell)"
LIB=$(call "$MT" POST /v1/spaces "{\"name\":\"Family\",\"memberIDs\":[\"$L\"]}" >/dev/null; jq '["id"]' < "$ROOT/reply")
[ -n "$MP" ] && [ -n "$LIB" ] || { echo "setup failed"; exit 1; }

echo "Personal and Shared are always there"
gone "no folders before the tree has run" "$HOMES/emma/Photos"
sweep
check "someone with no photos has both" "Personal Shared" "$(ls "$HOMES/emma/Photos" | tr '\n' ' ' | sed 's/ $//')"
exists "their own files are left alone" "$HOMES/emma/Documents"
gone "no home is made up for someone without one" "$HOMES/nell"

echo "Albums from before there were folders"
stop; start 0
for n in 1 2 3; do put "$MT" "$MP" "IMG_$n.jpg" "2025-0$((n + 5))-10T12:00:00Z"; done
put "$LT" "$LP" LAURA.jpg 2025-07-04T12:00:00Z; put "$MT" "$LIB" LIBRARY.jpg 2025-07-05T12:00:00Z
derived
BEACH=$(album "$MT" "Beach Trip" "$(ids "$(pid "$MP" IMG_1.jpg)" "$(pid "$MP" IMG_2.jpg)")" "$(ids "$L" "$G")")
MINE=$(album "$MT" "Just Mine" "$(ids "$(pid "$MP" IMG_1.jpg)")" "")
[ -n "$BEACH" ] && [ -n "$MINE" ] || { echo "albums failed"; exit 1; }
derived; sweep
check "it's in its owner's Shared, by month" "2025/06/IMG_1.jpg 2025/07/IMG_2.jpg" "$(files "$HOMES/martin/Photos/Shared/Beach Trip")"
check "and in that of the person it's shared with" "2025/06/IMG_1.jpg 2025/07/IMG_2.jpg" "$(files "$HOMES/laura/Photos/Shared/Beach Trip")"
check "beside the library, and nothing else" "Beach Trip,Family" "$(folders laura)"
check "nobody else gets it" "" "$(folders emma)"
check "an album shared with nobody has no folder" "Beach Trip,Family" "$(folders martin)"
check "the originals are still in Personal, once each" "2025/06/IMG_1.jpg 2025/07/IMG_2.jpg 2025/08/IMG_3.jpg" "$(files "$HOMES/martin/Photos/Personal")"
check "and none turned up in the other person's" "2025/07/LAURA.jpg" "$(files "$HOMES/laura/Photos/Personal")"
cmp -s "$HOMES/laura/Photos/Shared/Beach Trip/2025/06/IMG_1.jpg" "$HOMES/martin/Photos/Personal/2025/06/IMG_1.jpg" \
  && ok "a copy is the photo itself, byte for byte" || bad "a copy is the photo itself, byte for byte" same different
check "and costs no space" "reflink" "$(q "SELECT DISTINCT link_kind FROM browse_entries")"

echo "Its photos"
check "the other person adds one" "200" "$(addto "$LT" "$BEACH" "$(ids "$(pid "$LP" LAURA.jpg)")")"
derived; sweep
exists "it's in the owner's folder" "$HOMES/martin/Photos/Shared/Beach Trip/2025/07/LAURA.jpg"
exists "and in their own" "$HOMES/laura/Photos/Shared/Beach Trip/2025/07/LAURA.jpg"
check "one is taken out" "204" "$(call "$MT" DELETE "/v1/albums/$BEACH/assets/$(pid "$(space "$BEACH")" IMG_2.jpg)")"
sweep
gone "it leaves the owner's folder" "$HOMES/martin/Photos/Shared/Beach Trip/2025/07/IMG_2.jpg"
gone "and the other person's" "$HOMES/laura/Photos/Shared/Beach Trip/2025/07/IMG_2.jpg"
exists "but not the library it came from" "$HOMES/martin/Photos/Personal/2025/07/IMG_2.jpg"

echo "Its name"
echo "a note of my own" > "$HOMES/laura/Photos/Shared/Beach Trip/notes.txt"
check "it's renamed" "200" "$(rename "$MT" "$BEACH" "7/4 at the Beach")"
sweep
check "the folder follows, slash and all" "7-4 at the Beach,Family" "$(folders laura)"
check "for its owner too" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg" "$(files "$HOMES/martin/Photos/Shared/7-4 at the Beach")"
exists "with what somebody put in it" "$HOMES/laura/Photos/Shared/7-4 at the Beach/notes.txt"
LONG=$(python3 -c 'print("\U0001F3D6\uFE0F" * 60)')
check "a long one, all emoji" "200" "$(rename "$MT" "$BEACH" "$LONG")"
sweep
check "still has a folder" "2" "$(ls "$HOMES/laura/Photos/Shared" | wc -l | tr -d ' ')"
exists "one it can be filed in" "$(ls -d "$HOMES/laura/Photos/Shared/"*/2025/07/LAURA.jpg 2>/dev/null)"
rename "$MT" "$BEACH" "Beach Trip" >/dev/null; sweep

echo "Two with one name"
TWO=$(album "$LT" "beach trip" "$(ids "$(pid "$LP" LAURA.jpg)")" "$(ids "$M" "$E")")
derived; sweep
check "someone in both has a folder for each" "Beach Trip,Family,beach trip (2)" "$(folders laura)"
check "with its own photos in it" "2025/07/LAURA.jpg" "$(files "$HOMES/martin/Photos/Shared/beach trip (2)")"
check "someone in one sees no number, and learns of no other" "beach trip" "$(folders emma)"
check "renamed to a library's name" "200" "$(rename "$LT" "$TWO" "Family")"
sweep
check "the library keeps its folder" "2025/07/LIBRARY.jpg" "$(files "$HOMES/laura/Photos/Shared/Family")"
check "and the album takes a number" "Beach Trip,Family,Family (2)" "$(folders laura)"
NEWER=$(album "$MT" "Lake Trip" "$(ids "$(pid "$MP" IMG_3.jpg)")" "$(ids "$L")"); derived; sweep
INODE=$(stat -f%i "$HOMES/laura/Photos/Shared/Lake Trip")
check "an older album takes a newer one's name" "200" "$(rename "$MT" "$BEACH" "Lake Trip")"
sweep
check "the one that had it keeps its folder" "$INODE" "$(stat -f%i "$HOMES/laura/Photos/Shared/Lake Trip")"
check "and its photos" "2025/08/IMG_3.jpg" "$(files "$HOMES/laura/Photos/Shared/Lake Trip")"
check "the renamed one takes a number" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg notes.txt" "$(files "$HOMES/laura/Photos/Shared/Lake Trip (2)")"
check "the newer one is deleted" "204" "$(call "$MT" DELETE "/v1/albums/$NEWER")"
sweep
check "its folder goes, and the number with it" "Family,Family (2),Lake Trip" "$(folders laura)"
check "nothing changed name on the way" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg notes.txt" "$(files "$HOMES/laura/Photos/Shared/Lake Trip")"
exists "and its photo is still in its library" "$HOMES/martin/Photos/Personal/2025/08/IMG_3.jpg"
rename "$MT" "$BEACH" "Beach Trip" >/dev/null; call "$LT" DELETE "/v1/albums/$TWO" >/dev/null; sweep
check "someone whose last album is deleted keeps an empty Shared" "Personal Shared" "$(ls "$HOMES/emma/Photos" | tr '\n' ' ' | sed 's/ $//')"

echo "Its people"
# Gus, with no DSM account, has been in it all along. A photo he couldn't get a
# copy of used to be marked as done with, for everyone after him too.
q "UPDATE space_assets SET browse_error = 'no DSM account linked — sign in with DSM to get a File Station tree'
   WHERE space_id = '$(space "$BEACH")'" >/dev/null
check "one more is added" "200" "$(people "$MT" "$BEACH" "$(ids "$L" "$G" "$E")")"
sweep
check "they get what's already in it" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg" "$(files "$HOMES/emma/Photos/Shared/Beach Trip")"
mkdir -p "$HOMES/gus"; q "UPDATE users SET dsm_username = 'gus' WHERE id = '$G'" >/dev/null; sweep
check "so does someone who gets a DSM account later" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg" "$(files "$HOMES/gus/Photos/Shared/Beach Trip")"
check "one leaves" "204" "$(call "$ET" DELETE "/v1/albums/$BEACH/people/me")"
sweep
check "their folder goes, and Shared stays" "Personal Shared|" "$(ls "$HOMES/emma/Photos" | tr '\n' ' ' | sed 's/ $//')|$(folders emma)"
exists "while the others keep theirs" "$HOMES/gus/Photos/Shared/Beach Trip/2025/06/IMG_1.jpg"
rm "$HOMES/laura/Photos/Shared/Beach Trip/notes.txt"
check "it's shared with nobody" "200" "$(people "$MT" "$BEACH" "")"
sweep
check "it goes from everyone's Shared" "Family|" "$(folders laura)|$(folders gus)"
check "its owner's too" "Family" "$(folders martin)"
check "and is shared again" "200" "$(people "$MT" "$BEACH" "$(ids "$L")")"
derived; sweep
check "under its own name, each photo once" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg" "$(files "$HOMES/laura/Photos/Shared/Beach Trip")"
people "$MT" "$BEACH" "" >/dev/null; people "$MT" "$BEACH" "$(ids "$L")" >/dev/null; derived; sweep
check "even when both happen between two sweeps" "2025/06/IMG_1.jpg 2025/07/LAURA.jpg" "$(files "$HOMES/laura/Photos/Shared/Beach Trip")"

echo "A lot of it at once"
SP=$(space "$BEACH"); mkdir -p "$HOMES/laura/Photos/Shared/Beach Trip/2020/01"
for i in $(seq 1 450); do echo x > "$HOMES/laura/Photos/Shared/Beach Trip/2020/01/F$i.jpg"; done
q "WITH a AS (INSERT INTO assets (sha256, byte_size, media_type, mime, captured_at)
              SELECT 'fake-' || i, 2, 'photo', 'image/jpeg', '2020-01-05' FROM generate_series(1, 450) i RETURNING id, sha256),
        p AS (INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id, filename)
              SELECT '$SP', id, '$M', 'F' || substr(sha256, 6) || '.jpg' FROM a RETURNING id, filename)
   INSERT INTO browse_entries (space_asset_id, user_id, path, link_kind)
   SELECT id, '$L', '$HOMES/laura/Photos/Shared/Beach Trip/2020/01/' || filename, 'reflink' FROM p" >/dev/null
check "452 photos in it" "452" "$(find "$HOMES/laura/Photos/Shared/Beach Trip" -type f | wc -l | tr -d ' ')"
people "$MT" "$BEACH" "$(ids "$E")" >/dev/null; sweep
check "somebody taken out loses all of them in one sweep" "Family" "$(folders laura)"
q "UPDATE space_assets SET deleted_at = now() WHERE space_id = '$SP' AND filename LIKE 'F%'" >/dev/null

echo "A home the server can't write in doesn't hold up the others"
people "$MT" "$BEACH" "$(ids "$L" "$E")" >/dev/null; sweep
chmod 500 "$HOMES/emma/Photos/Shared"
rename "$MT" "$BEACH" "Seaside" >/dev/null; sweep
check "the others' folders are renamed" "Family,Seaside|Family,Seaside" "$(folders martin)|$(folders laura)"
chmod 755 "$HOMES/emma/Photos/Shared"; sweep
check "and theirs once it can be" "Seaside" "$(folders emma)"

echo "A rebuild knows an album from a library"
RECORD="$ROOT/blobroot/album-folders.json"
sweep   # A name left behind is forgotten a sweep after its folder is gone.
check "the server wrote down which are albums" "emma/Photos/Shared/Seaside,laura/Photos/Shared/Seaside,martin/Photos/Shared/Seaside" \
  "$(python3 -c 'import json,sys; print(",".join(sorted(json.load(open(sys.argv[1]))["folders"])))' "$RECORD")"
check "for itself alone to read" "600" "$(stat -f%Lp "$RECORD")"
check "and nothing of it is in anyone's home" "" "$(find "$HOMES" -name '*.json')"
BEFORE=$(find "$HOMES" -type f | sort | shasum)
stop; admin "DROP DATABASE IF EXISTS $DB" >/dev/null; admin "CREATE DATABASE $DB" >/dev/null
start 1; sleep 2; stop   # A new database's server, before anyone has rebuilt it.
check "a server with an empty database remembers them" "3" "$(grep -c 'Photos/Shared/Seaside' "$RECORD")"
(cd "$SERVER_DIR" && "$BIN" rebuild --homes "$HOMES" --shared "$ROOT/no-shared-root" > "$ROOT/rebuild.log" 2>&1)
check "the library comes back" "Family" "$(q "SELECT string_agg(name, ',') FROM spaces WHERE kind = 'shared'")"
check "the album doesn't come back as one" "0" "$(q "SELECT count(*) FROM spaces WHERE name = 'Seaside'")"
check "nor its photos as anyone's own" "0" "$(q "SELECT count(*) FROM assets WHERE storage_path LIKE '%/Seaside/%'")"
check "everyone's own photos do" "4" "$(q "SELECT count(*) FROM space_assets sa JOIN spaces s ON s.id = sa.space_id WHERE s.kind = 'personal'")"
check "it says so" "1" "$(grep -c 'Albums: *Seaside (left where they are, not indexed)' "$ROOT/rebuild.log")"
check "and touches no file" "$BEFORE" "$(find "$HOMES" -type f | sort | shasum)"

check "nothing else went wrong" "" \
  "$(grep -E '\[ (ERROR|WARNING) \].*browse tree' "$ROOT/server.log" | grep -v 'emma' | head -3)"
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
