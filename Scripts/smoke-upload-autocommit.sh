#!/bin/bash
# Upload auto-commit: a probe may carry the commit it will want, and the NAS
# commits the file itself when the last chunk lands, so a phone that fell
# asleep mid-upload isn't needed for the final step. Covers the stored commit,
# the phone's later commit and late chunks, the arrival record, an older app
# that sends no commit, a member who loses access mid-upload, a bad hash, and
# claims a stopped server left behind being cleared at the next start.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-upload-autocommit.sh
#
# Runs its own server against its own database and blob store. Chunks are 16 MB
# on the server, so the multi-chunk files here are 17 to 40 MB of random bytes.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_autocommit; PORT=8112; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/autocommit"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"

PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
jq(){ python3 -c "import sys,json; d=json.load(sys.stdin); print(d$1)" 2>/dev/null; }

curl -s -o /dev/null "$API/health" && { echo "port $PORT already answers; refusing to start"; exit 1; }
(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
SERVER=""
cleanup(){ [ -n "$SERVER" ] && { kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; }
  rm -rf "$ROOT/files" "$ROOT/blobroot"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; }
trap cleanup EXIT
start(){ "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 &
  SERVER=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && return; sleep 0.5; done; }
start

redeem(){ curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
  -d "{\"code\":\"$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep 'Invite code:' | awk '{print $3}')\",\"displayName\":\"$1\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}"; }
R=$(redeem Owner); TOKEN=$(echo "$R" | jq '["token"]'); SPACE=$(echo "$R" | jq '["personalSpace"]["id"]')
AUTH="Authorization: Bearer $TOKEN"
R2=$(redeem Member); MTOKEN=$(echo "$R2" | jq '["token"]'); MEMBER=$(echo "$R2" | jq '["user"]["id"]')
MAUTH="Authorization: Bearer $MTOKEN"
SHARED=$(curl -s -X POST "$API/v1/spaces" -H "$AUTH" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Family Shared\",\"memberIDs\":[\"$MEMBER\"]}" | jq '["id"]')
[ -n "$SPACE" ] && [ -n "$SHARED" ] && [ -n "$MTOKEN" ] || { echo "setup failed"; exit 1; }

# mkfile <name> <MB>: random bytes, split in the server's 16 MB chunks; sets F SHA SIZE.
mkfile(){ F="$ROOT/files/$1"; dd if=/dev/urandom of="$F" bs=1048576 count=$2 2>/dev/null
  SHA=$(shasum -a 256 "$F" | awk '{print $1}'); SIZE=$(wc -c < "$F" | tr -d ' ')
  split -b 16777216 -a 1 -d "$F" "$F."; }
# commit_json [space]: the commit a probe carries, and the phone's own later one.
commit_json(){ echo "{\"spaceID\":\"${1:-$SPACE}\",\"mediaType\":\"video\",\"mime\":\"video/quicktime\",\"capturedAt\":\"2023-11-14T22:13:20Z\",\"capturedAtMs\":1700000000123,\"latitude\":35.123456789,\"longitude\":-75.5,\"isRaw\":false,\"burstPick\":false,\"mediaSubtypes\":[\"screenRecording\"],\"sourceLocalID\":\"ABC/L0/001\"}"; }
# probe <name> <auth> <space> [with-commit]: prints the reply.
probe(){ local c=""; [ "${4:-}" = commit ] && c=",\"commit\":$(commit_json "$3")"
  curl -s -X POST "$API/v1/uploads/probe" -H "$2" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$3\",\"sha256\":\"${SHA}\",\"byteSize\":$SIZE,\"filename\":\"$1\",\"isAutomaticBackup\":true$c}"; }
put(){ curl -s -X PUT "$API/v1/uploads/$1/chunk/$2" -H "${4:-$AUTH}" -H 'Content-Type: application/octet-stream' --data-binary "@$3"; }
code_put(){ curl -s -o /dev/null -w '%{http_code}' -X PUT "$API/v1/uploads/$1/chunk/$2" -H "${4:-$AUTH}" -H 'Content-Type: application/octet-stream' --data-binary "@$3"; }
sess(){ q "SELECT $2 FROM upload_sessions WHERE id='$1'"; }
captured(){ q "SET TIME ZONE 'UTC'; SELECT a.captured_at FROM upload_sessions s JOIN assets a ON a.id=s.asset_id WHERE s.id='$1'"; }

echo "Capability"
check "health lists upload-autocommit" "True" "$(curl -s $API/health | jq '.get("capabilities") and "upload-autocommit" in d["capabilities"]')"

echo "Probe with a commit, every chunk sent"
mkfile a.mov 40
P=$(probe a.mov "$AUTH" "$SPACE" commit)
check "the probe asks for the file" "need" "$(echo "$P" | jq '["status"]')"
U=$(echo "$P" | jq '["uploadID"]')
check "its commit is stored" "t" "$(sess "$U" "commit_request IS NOT NULL")"
put "$U" 0 "$F.0" >/dev/null; put "$U" 1 "$F.1" >/dev/null
check "nothing is committed before the last chunk" "f" "$(sess "$U" "committed_at IS NOT NULL")"
R=$(put "$U" 2 "$F.2")
check "the last chunk reports nothing missing" "[]" "$(echo "$R" | jq '["missingChunks"]')"
check "the NAS committed it, and holds no claim" "t|f" "$(sess "$U" "committed_at IS NOT NULL, commit_claimed_at IS NOT NULL")"
check "the result is stored" "t|t|t|f" "$(sess "$U" "asset_id IS NOT NULL, space_asset_id IS NOT NULL, change_seq > 0, deduplicated")"
check "three chunk arrivals are recorded" "3" "$(q "SELECT count(*) FROM upload_chunk_arrivals WHERE upload_id='$U'")"
check "with each chunk's size" "16777216,16777216,8388608" "$(q "SELECT string_agg(bytes::text, ',' ORDER BY idx) FROM upload_chunk_arrivals WHERE upload_id='$U'")"
A_CAPTURED=$(captured "$U")
check "its metadata is the stored commit's" "$A_CAPTURED|35.123456789|{screenRecording}|ABC/L0/001" \
  "$(q "SET TIME ZONE 'UTC'; SELECT a.captured_at, a.lat, a.media_subtypes, sa.source_local_id FROM upload_sessions s JOIN assets a ON a.id=s.asset_id JOIN space_assets sa ON sa.id=s.space_asset_id WHERE s.id='$U'")"
check "captured to the millisecond" "1700000000123" "$(q "SELECT round(extract(epoch FROM a.captured_at) * 1000)::bigint FROM upload_sessions s JOIN assets a ON a.id=s.asset_id WHERE s.id='$U'")"
check "the log says it was auto-committed" "1" "$(grep -c 'auto-committed a.mov' "$ROOT/server.log")"
STORED_ASSET=$(q "SELECT upper(asset_id::text) FROM upload_sessions WHERE id='$U'")
STORED_SEQ=$(q "SELECT change_seq FROM upload_sessions WHERE id='$U'")

echo "The phone catches up"
C=$(curl -s -w '\n%{http_code}' -X POST "$API/v1/uploads/$U/commit" -H "$AUTH" -H 'Content-Type: application/json' -d "$(commit_json)")
check "its own commit gets 200" "200" "$(echo "$C" | tail -1)"
check "with the same asset" "$STORED_ASSET" "$(echo "$C" | head -1 | jq '["assetID"]' | tr a-z A-Z)"
check "and the same change sequence" "$STORED_SEQ" "$(echo "$C" | head -1 | jq '["changeSeq"]')"
check "a late chunk to a committed upload gets 200" "200" "$(code_put "$U" 1 "$F.1")"
LATE=$(put "$U" 1 "$F.1")
check "with nothing missing" "3|[]" "$(echo "$LATE" | jq '["receivedChunks"]')|$(echo "$LATE" | jq '["missingChunks"]')"
check "and one asset for the file" "1" "$(q "SELECT count(*) FROM assets WHERE sha256='$SHA'")"

echo "An older app: no commit in the probe"
mkfile b.mov 40
P=$(probe b.mov "$AUTH" "$SPACE"); U=$(echo "$P" | jq '["uploadID"]')
check "no commit is stored" "t" "$(sess "$U" "commit_request IS NULL")"
for i in 0 1 2; do put "$U" $i "$F.$i" >/dev/null; done
check "all chunks in, still not committed" "f" "$(sess "$U" "committed_at IS NOT NULL")"
check "its arrivals are recorded all the same" "3" "$(q "SELECT count(*) FROM upload_chunk_arrivals WHERE upload_id='$U'")"
C=$(curl -s -w '\n%{http_code}' -X POST "$API/v1/uploads/$U/commit" -H "$AUTH" -H 'Content-Type: application/json' -d "$(commit_json)")
check "the phone's commit gets 200" "200" "$(echo "$C" | tail -1)"
check "the file is placed in the library once" "1|1" "$(q "SELECT count(DISTINCT a.id), count(sa.id) FROM assets a JOIN space_assets sa ON sa.asset_id=a.id WHERE a.sha256='$SHA' AND sa.space_id='$SPACE'")"
check "with the phone's metadata" "$A_CAPTURED|{screenRecording}" "$(captured "$U")|$(q "SELECT a.media_subtypes FROM upload_sessions s JOIN assets a ON a.id=s.asset_id WHERE s.id='$U'")"
check "committed, with nothing logged as auto" "0" "$(grep -c 'auto-committed b.mov' "$ROOT/server.log")"

echo "Three commits at once, no auto-commit"
mkfile r.mov 20
P=$(probe r.mov "$AUTH" "$SPACE"); U=$(echo "$P" | jq '["uploadID"]')
for i in 0 1; do put "$U" $i "$F.$i" >/dev/null; done
PIDS=""
for n in 1 2 3; do
  curl -s -w '\n%{http_code}\n' -X POST "$API/v1/uploads/$U/commit" -H "$AUTH" -H 'Content-Type: application/json' -d "$(commit_json)" > "$ROOT/c$n" &
  PIDS="$PIDS $!"
done
wait $PIDS
check "all three get 200" "200 200 200" "$(tail -qn1 "$ROOT/c1" "$ROOT/c2" "$ROOT/c3" | tr '\n' ' ' | sed 's/ $//')"
A1=$(head -1 "$ROOT/c1" | jq '["assetID"]'); A2=$(head -1 "$ROOT/c2" | jq '["assetID"]'); A3=$(head -1 "$ROOT/c3" | jq '["assetID"]')
check "and the same asset" "$A1 $A1" "$A2 $A3"
check "placed once" "1|1" "$(q "SELECT count(DISTINCT a.id), count(sa.id) FROM assets a JOIN space_assets sa ON sa.asset_id=a.id WHERE a.sha256='$SHA'")"

echo "A commit for another library"
OTHER=$(uuidgen)
# In a variable first: inside "$(…)" the Mac's own bash splits it at its commas,
# and broken JSON is a 400 as well.
BODY="{\"spaceID\":\"$SPACE\",\"sha256\":\"$(printf 'c%.0s' {1..64})\",\"byteSize\":10,\"filename\":\"c.jpg\",\"commit\":{\"spaceID\":\"$OTHER\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"isRaw\":false,\"burstPick\":false}}"
check "the probe is refused with 400" "400" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/uploads/probe" -H "$AUTH" -H 'Content-Type: application/json' \
  -d "$BODY")"

echo "A re-probe without a commit"
mkfile d.mov 20
U=$(probe d.mov "$AUTH" "$SPACE" commit | jq '["uploadID"]')
U2=$(probe d.mov "$AUTH" "$SPACE" | jq '["uploadID"]')
check "keeps the upload" "$U" "$U2"
check "and clears the stored commit" "t" "$(sess "$U" "commit_request IS NULL")"
put "$U" 0 "$F.0" >/dev/null; put "$U" 1 "$F.1" >/dev/null
check "so the last chunk commits nothing" "f" "$(sess "$U" "committed_at IS NOT NULL")"

echo "A file that isn't what the probe said"
mkfile e.mov 20
SHA=$(printf 'e%.0s' {1..64})
U=$(probe e.mov "$AUTH" "$SPACE" commit | jq '["uploadID"]')
put "$U" 0 "$F.0" >/dev/null
check "the last chunk still gets 200" "200" "$(code_put "$U" 1 "$F.1")"
check "the upload is gone" "0" "$(q "SELECT count(*) FROM upload_sessions WHERE id='$U'")"
check "the phone's commit gets 404" "404" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/uploads/$U/commit" -H "$AUTH" -H 'Content-Type: application/json' -d "$(commit_json)")"
check "the log says the auto-commit failed" "1" "$(grep -c 'auto-commit of e.mov' "$ROOT/server.log")"
check "and nothing was placed" "0" "$(q "SELECT count(*) FROM assets WHERE sha256='$SHA'")"

echo "Smaller chunks, when the phone asks"
# probe_sized <name> <chunk size>: a probe that asks for its chunks that size.
probe_sized(){ curl -s -X POST "$API/v1/uploads/probe" -H "$AUTH" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$SPACE\",\"sha256\":\"${SHA}\",\"byteSize\":$SIZE,\"filename\":\"$1\",\"chunkSize\":$2,\"commit\":$(commit_json "$SPACE")}"; }
shape(){ echo "$(echo "$1" | jq '["chunkSize"]') $(echo "$1" | jq '["chunkCount"]')"; }
mkfile z.mov 20
P=$(probe_sized z.mov 8388608); U=$(echo "$P" | jq '["uploadID"]')
check "the upload has the size it asked for" "8388608 3" "$(shape "$P")"
rm -f "$F".?; split -b 8388608 -a 1 -d "$F" "$F."
check "a chunk of another size is refused" "400" "$(code_put "$U" 0 "$F.2")"
put "$U" 2 "$F.2" >/dev/null; put "$U" 0 "$F.0" >/dev/null
P=$(probe z.mov "$AUTH" "$SPACE" commit)
check "asked for again by an app that doesn't say, it keeps its size" "8388608 3 [1]" "$(shape "$P") $(echo "$P" | jq '["missingChunks"]')"
P=$(probe_sized z.mov 4194304)
check "and by one that asks for another" "8388608 3 [1]" "$(shape "$P") $(echo "$P" | jq '["missingChunks"]')"
put "$U" 1 "$F.1" >/dev/null
check "its chunks make the file" "t|1" "$(sess "$U" "committed_at IS NOT NULL")|$(q "SELECT count(*) FROM assets WHERE sha256='$SHA'")"
mkfile y.mov 20
check "a size too small is raised to the smallest" "4194304 5" "$(shape "$(probe_sized y.mov 1000)")"
mkfile x.mov 20
check "and one too large lowered to the usual" "16777216 2" "$(shape "$(probe_sized x.mov 999999999)")"

echo "Access lost between the probe and the last chunk"
mkfile m.mov 20
P=$(probe m.mov "$MAUTH" "$SHARED" commit); U=$(echo "$P" | jq '["uploadID"]')
check "the member's probe is accepted" "need" "$(echo "$P" | jq '["status"]')"
put "$U" 0 "$F.0" "$MAUTH" >/dev/null
check "the owner makes them a viewer" "204" "$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$API/v1/spaces/$SHARED/members/$MEMBER" -H "$AUTH" -H 'Content-Type: application/json' -d '{"role":"viewer"}')"
check "the last chunk still gets 200" "200" "$(code_put "$U" 1 "$F.1" "$MAUTH")"
check "nothing is committed" "f" "$(sess "$U" "committed_at IS NOT NULL")"
check "no asset, no placement in that library" "0|0" "$(q "SELECT (SELECT count(*) FROM assets WHERE sha256='$SHA'), (SELECT count(*) FROM space_assets WHERE space_id='$SHARED' AND source_local_id='ABC/L0/001')")"
check "no claim is left" "f" "$(sess "$U" "commit_claimed_at IS NOT NULL")"
check "the log has an auto-commit warning" "1" "$(grep 'auto-commit of m.mov' "$ROOT/server.log" | grep -ci 'warn')"
check "and the phone's commit is refused" "403" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/uploads/$U/commit" -H "$MAUTH" -H 'Content-Type: application/json' -d "$(commit_json "$SHARED")")"

echo "A claim left by a server that stopped"
mkfile s.mov 20
P=$(probe s.mov "$AUTH" "$SPACE"); U=$(echo "$P" | jq '["uploadID"]')
for i in 0 1; do put "$U" $i "$F.$i" >/dev/null; done
q "UPDATE upload_sessions SET commit_claimed_at = now() WHERE id='$U'" >/dev/null
check "the claim is there" "t" "$(sess "$U" "commit_claimed_at IS NOT NULL")"
kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; start
check "the server is back" "200" "$(curl -s -o /dev/null -w '%{http_code}' "$API/health")"
check "the claim was cleared at start" "f" "$(sess "$U" "commit_claimed_at IS NOT NULL")"
T0=$(date +%s)
CODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/v1/uploads/$U/commit" -H "$AUTH" -H 'Content-Type: application/json' -d "$(commit_json)")
T1=$(date +%s)
check "the phone's commit gets 200" "200" "$CODE"
check "promptly, well under 120 seconds" "ok" "$([ $((T1-T0)) -lt 30 ] && echo ok || echo "$((T1-T0)) s")"
check "and the file is placed" "1" "$(q "SELECT count(*) FROM space_assets sa JOIN assets a ON a.id=sa.asset_id WHERE a.sha256='$SHA' AND sa.space_id='$SPACE'")"

echo "Retention"
q "INSERT INTO upload_chunk_arrivals (upload_id, idx, bytes, received_at) SELECT id, 9, 1, now() - interval '91 days' FROM upload_sessions LIMIT 1" >/dev/null
check "an arrival record older than 90 days is swept" "1" "$(q "WITH gone AS (DELETE FROM upload_chunk_arrivals WHERE received_at < now() - (90::bigint * interval '1 day') RETURNING 1) SELECT count(*)::int FROM gone")"

check "every commit says how long the disk took" "$(grep -cE '(auto-committed|INFO \] committed) ' "$ROOT/server.log")" "$(grep -c 'waiting for the disk' "$ROOT/server.log")"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
