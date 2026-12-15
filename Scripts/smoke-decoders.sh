#!/bin/bash
# What the server's decoders will open (Server/Sources/FrameStationServer/
# UntrustedMedia.swift). vips runs with its untrusted loaders blocked, so an
# image only ImageMagick or libraw reads gets no thumbnail; ffmpeg and ffprobe
# open an upload only as one of the video containers the server accepts, so a
# file that isn't the video its name says is refused rather than decoded as
# what it really is. Either way the upload itself still lands, the server
# stays up, and the job says why. Photos and videos of every kind the library
# holds still get their thumbnails, posters and ladders.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-decoders.sh
#
# Runs its own server against its own database and blob store.
# Scripts/smoke-image.sh checks the same rules hold for the tools in the image.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_decoders; PORT=8063; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/decoders"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
F="$ROOT/files"

PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

SERVER=""
serve(){
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 &
  SERVER=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && return; sleep 0.5; done
  echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1
}
stop(){ kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; }
trap stop EXIT

echo "Files: what the library holds, and what it shouldn't open"
src="testsrc2=size=640x360:rate=30:duration=2"
vips gaussnoise "$F/n.v" 900 600 >/dev/null && vips copy "$F/n.v" "$F/photo.jpg" >/dev/null
vips copy "$F/n.v" "$F/screenshot.png" >/dev/null
ffmpeg -v error -y -f lavfi -i "$src" -f lavfi -i sine=d=2 -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$F/clip.mov"
# Only ImageMagick reads a BMP; vips has no loader of its own for one.
ffmpeg -v error -y -f lavfi -i "$src" -frames:v 1 "$F/scan.bmp"
# Not the videos their names say: a WAV and a GIF, which ffmpeg would
# otherwise happily decode as what they are.
ffmpeg -v error -y -f lavfi -i sine=d=2 -f wav "$F/voice.mov"
ffmpeg -v error -y -f lavfi -i "$src" -frames:v 5 -f gif "$F/loop.mp4"
rm -f "$F/n.v"

serve
CODE=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
R=$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
  -d "{\"code\":\"$CODE\",\"displayName\":\"Tester\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}")
TOKEN=$(echo "$R" | jq '["token"]'); SPACE=$(echo "$R" | jq '["personalSpace"]["id"]')
AUTH="Authorization: Bearer $TOKEN"

# upload <file> <photo|video> <mime> → its commit's HTTP status
upload(){
  local f="$F/$1" SHA SZ UP
  SHA=$(shasum -a 256 "$f" | awk '{print $1}'); SZ=$(stat -f%z "$f")
  UP=$(curl -s -X POST "$API/v1/uploads/probe" -H "$AUTH" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$SPACE\",\"sha256\":\"$SHA\",\"byteSize\":$SZ,\"filename\":\"$1\",\"isAutomaticBackup\":false}" \
    | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$UP/chunk/0" -H "$AUTH" --data-binary "@$f" >/dev/null
  curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/uploads/$UP/commit" -H "$AUTH" \
    -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$SPACE\",\"mediaType\":\"$2\",\"mime\":\"$3\",\"width\":640,\"height\":360,\"capturedAt\":\"2025-06-01T12:00:00Z\",\"isRaw\":false,\"burstPick\":false}"
}
asset(){ q "SELECT a.$2 FROM assets a JOIN space_assets sa ON sa.asset_id = a.id WHERE sa.filename = '$1'"; }
job(){ q "SELECT j.$3 FROM derivation_jobs j JOIN assets a ON a.id = j.asset_id
          JOIN space_assets sa ON sa.asset_id = a.id WHERE sa.filename = '$1' AND j.kind = '$2'"; }

check "a JPEG uploads" "200" "$(upload photo.jpg photo image/jpeg)"
check "a PNG uploads" "200" "$(upload screenshot.png photo image/png)"
check "a MOV uploads" "200" "$(upload clip.mov video video/quicktime)"
check "a BMP still uploads" "200" "$(upload scan.bmp photo image/bmp)"
check "a WAV named .mov still uploads" "200" "$(upload voice.mov video video/quicktime)"
check "a GIF named .mp4 still uploads" "200" "$(upload loop.mp4 video video/mp4)"

# Every thumbnail job has been tried at least once: done, or failed and why.
for _ in $(seq 1 180); do
  [ "$(q "SELECT count(*) FROM derivation_jobs WHERE kind = 'thumbnails' AND state IN ('pending','running')
          AND attempts = 0")" = "0" ] \
    && [ "$(q "SELECT count(*) FROM derivation_jobs WHERE kind = 'thumbnails' AND state = 'running'")" = "0" ] && break
  sleep 1
done

echo "What the library holds is made as before"
for f in photo.jpg screenshot.png clip.mov; do
  check "$f has its thumbnails" "done" "$(job $f thumbnails state)"
  SHA=$(asset $f sha256)
  if [ -s "$FRAMESTATION_BLOB_ROOT/derivatives/${SHA:0:2}/${SHA:2:2}/$SHA/thumb-512.jpg" ]; then
    ok "and thumb-512.jpg is on disk"
  else
    bad "$f's thumb-512.jpg is on disk" "a file" "none"
  fi
done
check "a TIFF in between leaves nothing behind" "0" \
  "$(find "$FRAMESTATION_BLOB_ROOT/derivatives" \( -name '*.tif' -o -name '*.v' \) | wc -l | tr -d ' ')"
check "the MOV's metadata was read" "done" "$(job clip.mov metadata state)"

echo "What it shouldn't open, it doesn't"
check "the BMP's thumbnails fail" "failed" "$(job scan.bmp thumbnails state)"
has "because vips won't load it" "is not a known file format" "$(job scan.bmp thumbnails last_error)"
check "the BMP has no thumbnail" "" "$(asset scan.bmp thumbhash)"
for f in voice.mov loop.mp4; do
  check "$f's thumbnails fail" "failed" "$(job $f thumbnails state)"
  check "and it has no poster" "0" \
    "$(SHA=$(asset $f sha256); ls "$FRAMESTATION_BLOB_ROOT/derivatives/${SHA:0:2}/${SHA:2:2}/$SHA/poster.jpg" 2>/dev/null | wc -l | tr -d ' ')"
done
has "ffmpeg says why" "Format not on whitelist" "$(grep -h 'not on whitelist' "$ROOT/server.log" | head -1)"
check "the WAV wasn't read as a video" "failed" "$(job voice.mov metadata state)"

echo "And nothing else gave"
check "the server is still up" "ok" "$(curl -s "$API/health" | jq '["status"]')"
check "and never crashed" "0" "$(grep -c -E 'Fatal error|Segmentation fault|Illegal instruction' "$ROOT/server.log")"
check "its originals are all kept" "6" "$(find "$FRAMESTATION_BLOB_ROOT/blobs" -type f | wc -l | tr -d ' ')"

stop
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1
echo
echo "smoke-decoders: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
