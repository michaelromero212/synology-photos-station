#!/bin/bash
# The stream ladder: what a phone plays away from home. Every video fat enough
# to need one gets a few sizes, cut into one-second pieces that start at the
# same instants in every size, with playlists a player can choose between. An
# app that asks for one gets a link to it; an app from before ladders goes on
# getting what it always did. And the link is checked on every piece. And the
# one-file rendition from before ladders goes from beside every ladder, while a
# clip without one keeps it.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-ladder.sh
#
# Runs its own server against its own database and blob store, with clips the
# dev library already has rather than new ones made for the run: they are read
# from the dev stack's blob store, never written to.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_ladder; PORT=8064; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/ladder"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
# The log stays for a look after a failure; the files made for the run go.
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/files" "$ROOT/blobroot"' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

newuser(){ local c; c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"$1-phone\",\"platform\":\"ios\"}" \
    | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["token"],d["personalSpace"]["id"],d["user"]["id"])'; }
read -r T1 P1 U1 <<< "$(newuser Michael)"
read -r T2 P2 U2 <<< "$(newuser Morgan)"
A1="Authorization: Bearer $T1"; A2="Authorization: Bearer $T2"

# file mime width height -> assetID, sent in the chunks the probe asks for.
upload(){
  local f="$1" sha size probe up chunk n
  sha=$(shasum -a 256 "$f" | awk '{print $1}'); size=$(stat -f%z "$f")
  probe=$(curl -s -X POST "$API/v1/uploads/probe" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"sha256\":\"$sha\",\"byteSize\":$size,\"filename\":\"$(basename "$f")\"}")
  up=$(echo "$probe" | jq '["uploadID"]'); chunk=$(echo "$probe" | jq '["chunkSize"]')
  for n in $(seq 0 $(( (size - 1) / chunk ))); do
    dd if="$f" bs="$chunk" skip="$n" count=1 2>/dev/null \
      | curl -s -X PUT "$API/v1/uploads/$up/chunk/$n" -H "$A1" --data-binary @- >/dev/null
  done
  curl -s -X POST "$API/v1/uploads/$up/commit" -H "$A1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$P1\",\"mediaType\":\"video\",\"mime\":\"$2\",\"width\":$3,\"height\":$4,\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}
DEV_ROOT=$(sed -n 's/^export //; s/^FRAMESTATION_BLOB_ROOT=//p' "$HOME/.framestation-dev/env" 2>/dev/null \
  | tr -d '"' | head -1)
# name sha256 extension: a dev library clip, by the content it's stored under.
devclip(){
  local from="$DEV_ROOT/blobs/${2:0:2}/${2:2:2}/$2.$3"
  [ -s "$from" ] || { echo "the dev library's $1 isn't at $from"; exit 1; }
  cp "$from" "$ROOT/files/$1"
}

echo "Four of the dev library's videos: 4K with sound, 4K without, 720p, and one already lean"
devclip prefetch-b.mov f89eb7fa25f384847c394541c3c6dc6404d390fe8819db4a11d142cd7234de6f mov
devclip prefetch-a.mov c2c7101bf4ca016803fe7c2d2174f75129eb2ff3974b314c6491e0cacdf2000b mov
devclip flip-test.mp4 d2d3ab13f2297efc80d143ebae1d7e22803fc3a0dfd0533eb33fa3f89eb00535 mp4
devclip held-video.mp4 cff1da2e863733f8ae10b7c768eb45806409d6060fd5e3a0647e73d5803bc386 mp4
FOURK=$(upload "$ROOT/files/prefetch-b.mov" video/quicktime 3840 2160)
SILENT=$(upload "$ROOT/files/prefetch-a.mov" video/quicktime 3840 2160)
HD=$(upload "$ROOT/files/flip-test.mp4" video/mp4 1280 720)
LEAN=$(upload "$ROOT/files/held-video.mp4" video/mp4 640 360)

for _ in $(seq 1 360); do
  [ "$(q "SELECT count(*) FROM derivation_jobs WHERE kind = 'ladder' AND state IN ('done', 'failed')")" = "4" ] && break
  sleep 0.5
done
check "every video's ladder job finishes" "4|0" \
  "$(q "SELECT count(*) FILTER (WHERE state = 'done') || '|' || count(*) FILTER (WHERE state = 'failed')
        FROM derivation_jobs WHERE kind = 'ladder'")"
check "and no one-file rendition is queued any more" "0" "$(q "SELECT count(*) FROM derivation_jobs WHERE kind = 'playback'")"
dir(){ local s; s=$(q "SELECT sha256 FROM assets WHERE id = '$1'"); echo "$FRAMESTATION_BLOB_ROOT/derivatives/${s:0:2}/${s:2:2}/$s/stream-v1"; }
LADDER=$(dir "$FOURK")
check "the 4K clip gets four sizes" "v1080 v270 v432 v720" \
  "$(ls "$LADDER" | grep m3u8 | grep -v master | sed 's/.m3u8//' | sort | tr '\n' ' ' | sed 's/ $//')"
check "the lean clip gets none" "no" "$([ -e "$(dir "$LEAN")" ] && echo yes || echo no)"
check "and nothing half-built is left behind" "0" "$(find "$FRAMESTATION_BLOB_ROOT" -name '*.partial' | wc -l | tr -d ' ')"

echo
echo "The top-level playlist"
MASTER=$(cat "$LADDER/master.m3u8")
has "a player can choose between them" "#EXT-X-STREAM-INF" "$MASTER"
check "listing every size" "4" "$(echo "$MASTER" | grep -c '^#EXT-X-STREAM-INF')"
python3 - "$LADDER" > "$ROOT/variants.txt" <<'PY'
import re, sys
lines = open(sys.argv[1] + "/master.m3u8").read().splitlines()
for i, line in enumerate(lines):
    if line.startswith("#EXT-X-STREAM-INF:"):
        attrs = dict(re.findall(r'([A-Z-]+)=("[^"]*"|[^,]*)', line[len("#EXT-X-STREAM-INF:"):]))
        print(lines[i + 1].replace(".m3u8", ""), attrs["RESOLUTION"], attrs["FRAME-RATE"],
              attrs["CODECS"].strip('"'), attrs["BANDWIDTH"], attrs["AVERAGE-BANDWIDTH"])
PY
variant(){ awk -v n="$1" '$1 == n' "$ROOT/variants.txt"; }
check "1080p at the clip's own 30 frames a second" "1920x1080 30.000" "$(variant v1080 | awk '{print $2, $3}')"
check "and 720p the same" "1280x720 30.000" "$(variant v720 | awk '{print $2, $3}')"
check "and the small two" "768x432 480x270" "$(echo "$(variant v432 | awk '{print $2}') $(variant v270 | awk '{print $2}')")"
has "each says what decodes it" "avc1.64" "$(variant v720 | awk '{print $4}')"
has "sound included" "mp4a.40.2" "$(variant v720 | awk '{print $4}')"
check "peak never under average" "ok" "$(awk '$5 < $6 {bad=1} END {print bad ? "bad" : "ok"}' "$ROOT/variants.txt")"
FIRST=$(head -1 "$ROOT/variants.txt" | awk '{print $1, $6}')
check "it starts on a size near 2 Mbps, not the largest" "yes" \
  "$(echo "$FIRST" | awk '{fits = ($2 <= 2000000 || $1 == "v270") && ($1 != "v1080"); print fits ? "yes" : "no"}')"

echo
echo "Every size cut at the same instants"
python3 - "$LADDER" > "$ROOT/cuts.txt" <<'PY'
import sys, os
base = sys.argv[1]
for name in sorted(n[:-5] for n in os.listdir(base) if n.endswith(".m3u8") and n != "master.m3u8"):
    durations, uris, maps = [], set(), set()
    for line in open(f"{base}/{name}.m3u8").read().splitlines():
        if line.startswith("#EXTINF:"):
            durations.append(round(float(line[8:].split(",")[0]), 3))
        elif line.startswith("#EXT-X-MAP:"):
            maps.add(line.split('URI="')[1].split('"')[0])
        elif line and not line.startswith("#"):
            uris.add(line)
    print(name, ",".join(map(str, durations)), "|".join(sorted(uris)), "|".join(sorted(maps)))
PY
check "the same pieces in every size" "1" "$(awk '{print $2}' "$ROOT/cuts.txt" | sort -u | wc -l | tr -d ' ')"
check "a second each" "1.0" "$(awk 'NR == 1 {n = split($2, d, ","); print d[1]}' "$ROOT/cuts.txt")"
check "five of them" "5" "$(awk 'NR == 1 {print split($2, d, ",")}' "$ROOT/cuts.txt")"
check "each playlist names its own file, beside it" "v1080.m4s v1080.m4s" "$(awk '$1 == "v1080" {print $3, $4}' "$ROOT/cuts.txt")"

echo
echo "The odd ones"
SDIR=$(dir "$SILENT")
check "a clip with no sound gets its four sizes too" "4" "$(grep -c '^#EXT-X-STREAM-INF' "$SDIR/master.m3u8")"
check "and no sound in them" "no" "$(grep -q mp4a "$SDIR/master.m3u8" && echo yes || echo no)"
check "a 720p clip tops out at 720p" "v270 v432 v720" \
  "$(ls "$(dir "$HD")" | grep m3u8 | grep -v master | sed 's/.m3u8//' | sort | tr '\n' ' ' | sed 's/ $//')"

echo
echo "Sound ffmpeg can't read"
# An iPhone's Spatial Audio, which no ffmpeg decodes, is a track beside ordinary
# stereo, and in some clips the first. Made here from a clip of the library's
# own: its sound twice, or once, with the first renamed to a codec ffmpeg
# doesn't know, which is what the real thing looks like to it.
unreadable(){ python3 - "$1" <<'PY'
import sys
d = bytearray(open(sys.argv[1], "rb").read())
at = d.find(b"stsd")
while at >= 0 and d[at + 12:at + 16] != b"mp4a":
    if d[at + 16:at + 20] == b"mp4a":
        end = at + 12 + int.from_bytes(d[at + 12:at + 16], "big")
        d[at + 16:at + 20] = b"apac"
        esds = d.find(b"esds", at, end)
        d[esds:esds + 4] = b"dapa"
        open(sys.argv[1], "wb").write(d)
        break
    at = d.find(b"stsd", at + 4)
else:
    sys.exit("no AAC track to rename")
PY
}
finished(){ local s
  for _ in $(seq 1 240); do
    s=$(q "SELECT state || '|' || attempts FROM derivation_jobs WHERE kind = 'ladder' AND asset_id = '$1'")
    case "$s" in done*|"failed|3") break;; esac; sleep 0.5
  done; echo "${s%|*}"; }
ffmpeg -v error -y -i "$ROOT/files/flip-test.mp4" -f lavfi -i "sine=440:d=60" -f lavfi -i "sine=880:d=60" \
  -map 0:v:0 -map 1 -map 2 -c:v copy -c:a aac -shortest -f mov "$ROOT/files/spatial.mov"
ffmpeg -v error -y -i "$ROOT/files/spatial.mov" -map 0:v:0 -map 0:a:0 -c copy "$ROOT/files/only-spatial.mov"
ffmpeg -v error -y -i "$ROOT/files/spatial.mov" -map 0:v:0 -map 0:a:1 -c copy "$ROOT/files/camcorder.ts"
unreadable "$ROOT/files/spatial.mov"; unreadable "$ROOT/files/only-spatial.mov"
check "a clip that opens with a track like that" "unknown aac" \
  "$(ffprobe -v error -select_streams a -show_entries stream=codec_name -of csv=p=0 "$ROOT/files/spatial.mov" | xargs)"
tone(){ ffmpeg -v error -i "$1/v720.m3u8" -vn -ac 1 -ar 8000 -f s16le - 2>/dev/null | python3 -c '
import struct, sys
d = sys.stdin.buffer.read(); s = struct.unpack("<%dh" % (len(d) // 2), d)[4000:12000]
print(round(sum(a < 0 <= b for a, b in zip(s, s[1:])) / 10) * 10 if len(s) == 8000 else "too short")'; }
SPATIAL=$(upload "$ROOT/files/spatial.mov" video/quicktime 1280 720)
check "gets its ladder" "done" "$(finished "$SPATIAL")"
check "with sound in every size" "3" "$(grep -c 'mp4a.40.2' "$(dir "$SPATIAL")/master.m3u8")"
check "from the track that can be read" "880" "$(tone "$(dir "$SPATIAL")")"
ONLY=$(upload "$ROOT/files/only-spatial.mov" video/quicktime 1280 720)
check "a clip with nothing but that gets none, rather than a silent one" "failed no" \
  "$(finished "$ONLY") $([ -e "$(dir "$ONLY")" ] && echo yes || echo no)"
has "the job says why" "none of it in a form ffmpeg can read" \
  "$(q "SELECT last_error FROM derivation_jobs WHERE kind = 'ladder' AND asset_id = '$ONLY'")"
check "and it plays from the original" "direct" \
  "$(curl -s "$API/v1/assets/$ONLY/playback?quality=mobile&adaptive=1" -H "$A1" | jq '["kind"]')"
# AAC out of a transport stream can't be copied into an MP4 piece as it is.
CAM=$(upload "$ROOT/files/camcorder.ts" video/mp2t 1280 720)
check "a transport stream's AAC is encoded again, and heard" "done 880" "$(finished "$CAM") $(tone "$(dir "$CAM")")"

echo
echo "Which link an app gets"
link(){ curl -s "$API/v1/assets/$1/playback?quality=$2${3:+&adaptive=1}" -H "$A1"; }
R=$(link "$FOURK" mobile yes)
check "an app that can play a ladder gets one" "adaptive" "$(echo "$R" | jq '["kind"]')"
URL=$(echo "$R" | jq '["url"]')
has "named by its top-level playlist" "/v1/hls/$FOURK/$U1/" "$URL"
LIFE=$(echo "$R" | python3 -c 'import sys,json,datetime as d; r=json.load(sys.stdin); print(int(d.datetime.fromisoformat(r["expiresAt"].replace("Z","+00:00")).timestamp() - d.datetime.now(d.timezone.utc).timestamp()))')
check "lasting ten minutes for a five-second clip" "yes" "$([ "$LIFE" -ge 590 ] && [ "$LIFE" -le 615 ] && echo yes || echo "no ($LIFE s)")"
check "an app from before ladders gets the file, as it always did" "direct" "$(link "$FOURK" mobile | jq '["kind"]')"
check "and it plays" "206" "$(code -H 'Range: bytes=0-99' "$(link "$FOURK" mobile | jq '["url"]')")"
check "at home, the original" "direct" "$(link "$FOURK" original yes | jq '["kind"]')"
check "a lean clip, as it is" "direct" "$(link "$LEAN" mobile yes | jq '["kind"]')"
check "no one else can ask for one" "404" "$(code "$API/v1/assets/$FOURK/playback?quality=mobile&adaptive=1" -H "$A2")"

echo
echo "The 1080p rendition from before ladders goes once a clip has one"
# The NAS still holds these for clips its ladders haven't reached. Put one
# beside three clips here, a copy of the clip itself: one whose ladder is
# built again, one that already has its ladder, and one too lean for any.
rendition(){ echo "$(dirname "$(dir "$1")")/playback-1080.mp4"; }
cp "$ROOT/files/flip-test.mp4" "$(rendition "$HD")"
cp "$ROOT/files/prefetch-a.mov" "$(rendition "$SILENT")"
mkdir -p "$(dirname "$(dir "$LEAN")")"; cp "$ROOT/files/held-video.mp4" "$(rendition "$LEAN")"
rm -rf "$(dir "$HD")"
R=$(link "$HD" mobile yes)
check "with no ladder yet, an app is handed the rendition" "rendition" "$(echo "$R" | jq '["kind"]')"
BEFORE=$(echo "$R" | jq '["url"]')
SMASTER=$(shasum -a 256 < "$(dir "$SILENT")/master.m3u8")
q "UPDATE derivation_jobs SET state = 'pending', attempts = 0, last_error = NULL
   WHERE kind = 'ladder' AND asset_id IN ('$HD', '$SILENT', '$LEAN')" >/dev/null
for _ in $(seq 1 240); do
  [ "$(q "SELECT count(*) FROM derivation_jobs WHERE kind = 'ladder' AND state = 'done'
          AND asset_id IN ('$HD', '$SILENT', '$LEAN')")" = "3" ] && break
  sleep 0.5
done
check "the ladder is built again" "yes" "$([ -s "$(dir "$HD")/master.m3u8" ] && echo yes || echo no)"
check "and the rendition beside it is gone" "no" "$([ -e "$(rendition "$HD")" ] && echo yes || echo no)"
check "from beside a ladder already built too" "no" "$([ -e "$(rendition "$SILENT")" ] && echo yes || echo no)"
check "which is left as it was" "$SMASTER" "$(shasum -a 256 < "$(dir "$SILENT")/master.m3u8")"
check "a clip with no ladder keeps its rendition" "yes" "$([ -e "$(rendition "$LEAN")" ] && echo yes || echo no)"
check "and goes on being handed it" "rendition" "$(link "$LEAN" mobile yes | jq '["kind"]')"
check "a rendition link signed before it went still plays, from the original" "206" \
  "$(code -H 'Range: bytes=0-99' "$BEFORE")"
check "an app asking now gets the ladder" "adaptive" "$(link "$HD" mobile yes | jq '["kind"]')"
check "an app from before ladders gets the original" "direct" "$(link "$HD" mobile | jq '["kind"]')"
check "the log says each that went" "2" "$(grep -c 'removed the 1080p rendition the ladder replaces' "$ROOT/server.log")"
# The queue's 'playback' kind is still allowed, and nothing builds it any more:
# a row of it that turns up is closed, not failed and claimed again.
q "INSERT INTO derivation_jobs (asset_id, kind) VALUES ('$LEAN', 'playback')" >/dev/null
for _ in $(seq 1 60); do
  [ "$(q "SELECT state FROM derivation_jobs WHERE kind = 'playback'")" = "done" ] && break
  sleep 0.5
done
check "a rendition job left in the queue is closed, once" "done|1|no longer built: playback" \
  "$(q "SELECT state || '|' || attempts || '|' || last_error FROM derivation_jobs WHERE kind = 'playback'")"

echo
echo "What a player fetches through it"
BASE="${URL%/master.m3u8}"
check "the top-level playlist" "200" "$(code "$URL")"
has "as a playlist" "application/vnd.apple.mpegurl" "$(curl -s -o /dev/null -D- "$URL" | tr -d '\r' | tr 'A-Z' 'a-z')"
check "word for word what's on disk" "$(shasum -a 256 < "$LADDER/master.m3u8")" "$(curl -s "$URL" | shasum -a 256)"
check "a size's playlist beside it" "200" "$(code "$BASE/v432.m3u8")"
RANGE=$(grep -m1 '^#EXT-X-BYTERANGE' "$LADDER/v432.m3u8" | cut -d: -f2)
LEN=${RANGE%@*}; AT=${RANGE#*@}
check "a piece, by the range its playlist gives" "206" "$(code -H "Range: bytes=$AT-$((AT + LEN - 1))" "$BASE/v432.m4s")"
check "exactly those bytes" \
  "$(dd if="$LADDER/v432.m4s" bs=1 skip="$AT" count="$LEN" 2>/dev/null | shasum -a 256)" \
  "$(curl -s -H "Range: bytes=$AT-$((AT + LEN - 1))" "$BASE/v432.m4s" | shasum -a 256)"

echo
echo "The link is checked on every piece"
SIG=$(echo "$URL" | awk -F/ '{print $(NF-1)}'); EXP=$(echo "$URL" | awk -F/ '{print $(NF-2)}')
check "a forged signature" "404" "$(code "${BASE%/*}/AAAA/v432.m3u8")"
check "a later expiry it wasn't signed for" "404" "$(code "${BASE%/*/*}/$((EXP + 60))/$SIG/v432.m3u8")"
check "an expiry long past" "404" "$(code "$(echo "$BASE" | sed -E "s#/$EXP/#/1000000000/#")/v432.m3u8")"
check "someone else's id in it" "404" "$(code "$(echo "$BASE" | sed "s#/$U1/#/$U2/#")/v432.m3u8")"
check "a file a ladder doesn't have" "404" "$(code "$BASE/v999.m3u8")"
check "or a name built to climb out" "404" "$(code "$BASE/..%2F..%2Fthumb-256.jpg")"
check "or the folder itself" "404" "$(code "$BASE/stream-v1")"
curl -s -X DELETE "$API/v1/spaces/$P1/assets/$FOURK" -H "$A1" -H 'Content-Type: application/json' -d '{}' >/dev/null
check "a clip in Recently Deleted still plays" "200" "$(code "$BASE/v432.m3u8")"
q "UPDATE space_assets SET purged_at = now() WHERE asset_id = '$FOURK'" >/dev/null
check "and one deleted for good stops on the next piece" "404" "$(code "$BASE/v432.m3u8")"

echo
echo "HDR: an iPhone's 10-bit HLG clip gets a 10-bit HEVC ladder"
# Optional, as there is no HDR clip in the dev library: point
# FRAMESTATION_HDR_CLIP at a few seconds of one (an iPhone 12 or later's).
if [ -n "${FRAMESTATION_HDR_CLIP:-}" ]; then
  cp "$FRAMESTATION_HDR_CLIP" "$ROOT/files/hdr.mov"
  HDR=$(upload "$ROOT/files/hdr.mov" video/quicktime 1920 1080)
  for _ in $(seq 1 240); do
    [ "$(q "SELECT state FROM derivation_jobs WHERE kind = 'ladder' AND asset_id = '$HDR'")" = "done" ] && break
    sleep 0.5
  done
  check "its ladder job finishes" "done" "$(q "SELECT state FROM derivation_jobs WHERE kind = 'ladder' AND asset_id = '$HDR'")"
  check "it's recorded as HDR" "hdr" "$(q "SELECT dynamic_range FROM assets WHERE id = '$HDR'")"
  check "and the SDR clips as standard" "standard" "$(q "SELECT dynamic_range FROM assets WHERE id = '$HD'")"
  HDIR=$(dir "$HDR" | sed 's#/stream-v1$#/stream-v2#')
  check "built beside the old folder name, as stream-v2" "yes" "$([ -s "$HDIR/master.m3u8" ] && echo yes || echo no)"
  check "with no 8-bit ladder left beside it" "no" "$([ -e "$(dir "$HDR")" ] && echo yes || echo no)"
  HMASTER=$(cat "$HDIR/master.m3u8")
  check "every size says HLG" "$(grep -c '^#EXT-X-STREAM-INF' "$HDIR/master.m3u8")" "$(grep -c 'VIDEO-RANGE=HLG' "$HDIR/master.m3u8")"
  has "and 10-bit HEVC" 'CODECS="hvc1.2.4.L' "$HMASTER"
  check "the SDR ladder's playlist says neither" "no" "$(grep -q 'VIDEO-RANGE' "$LADDER/master.m3u8" 2>/dev/null && echo yes || echo no)"
  PROBE=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,codec_tag_string,profile,pix_fmt,color_primaries,color_transfer \
    -of default=nw=1:nk=1 "$HDIR/v1080.m4s" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
  check "the 1080p size is 10-bit HEVC in HLG, tagged for Apple" "hevc Main 10 hvc1 yuv420p10le arib-std-b67 bt2020" \
    "$(echo "$PROBE" | awk '{print $1, $2, $3, $4, $5, $6, $7}')"
  python3 - "$HDIR" > "$ROOT/hcuts.txt" <<'PY'
import sys, os
base = sys.argv[1]
for name in sorted(n[:-5] for n in os.listdir(base) if n.endswith(".m3u8") and n != "master.m3u8"):
    d = [round(float(l[8:].split(",")[0]), 3) for l in open(f"{base}/{name}.m3u8") if l.startswith("#EXTINF:")]
    print(name, ",".join(map(str, d)))
PY
  check "its sizes cut at the same instants" "1" "$(awk '{print $2}' "$ROOT/hcuts.txt" | sort -u | wc -l | tr -d ' ')"
  HURL=$(link "$HDR" mobile yes | jq '["url"]')
  check "an app is handed the HDR ladder" "$(shasum -a 256 < "$HDIR/master.m3u8")" "$(curl -s "$HURL" | shasum -a 256)"
  check "and its pieces play through the link" "200" "$(code "${HURL%/master.m3u8}/v720.m3u8")"
  # For a look in a real player afterward: the run's own files are removed.
  [ -n "${FRAMESTATION_KEEP_HDR:-}" ] && rm -rf "$FRAMESTATION_KEEP_HDR" && cp -R "$HDIR" "$FRAMESTATION_KEEP_HDR"
else
  echo "  - skipped: set FRAMESTATION_HDR_CLIP to run it"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
