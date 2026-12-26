#!/bin/bash
# Invite codes, retired routes, and restoring previously hidden photos in
# the library and All Photos after migration 0046.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-safety.sh
#
# Runs its own server against its own database and blob store.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_safety; PORT=8087; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/safety"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
# So an upload's notification is sent, and its inbox entry made, in seconds.
export FRAMESTATION_ACTIVITY_IDLE_SECONDS=1 FRAMESTATION_ACTIVITY_SWEEP_SECONDS=1

PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
py(){ python3 -c "import sys,json; d=json.load(sys.stdin); print($1)" 2>/dev/null; }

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

# invite [options] → a code, or nothing when the command refused
invite(){ (cd "$SERVER_DIR" && "$BIN" invite "$@" 2>/dev/null) | grep 'Invite code:' | awk '{print $3}'; }
redeem_with(){ curl -s -o "$ROOT/reply" -w '%{http_code}' -X POST "$API/v1/auth/redeem" \
  -H 'Content-Type: application/json' \
  -d "{\"code\":\"$1\",\"displayName\":\"$2\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}"; }
redeem(){ redeem_with "$(invite)" "$1" >/dev/null; cat "$ROOT/reply"; }
# call <token> <curl args…> → HTTP status, the body kept in $ROOT/reply
call(){ local token=$1; shift
  curl -s -o "$ROOT/reply" -w '%{http_code}' -H "Authorization: Bearer $token" "$@"; }
reply(){ cat "$ROOT/reply"; }
total(){ curl -s "$API/v1/spaces/$2/timeline?zoom=day" -H "Authorization: Bearer $1" | jq '["total"]'; }
pid(){ q "SELECT id FROM space_assets WHERE space_id = '$1' AND asset_id = '$2'"; }
report(){ call "$1" -X POST "$API/v1/spaces/$2/reports" -H 'Content-Type: application/json' \
  -d "{\"placementID\":\"$3\",\"reason\":\"${4:-inappropriate}\"}"; }
resolve(){ call "$1" -X POST "$API/v1/spaces/$2/reports/$3/resolve" \
  -H 'Content-Type: application/json' -d "{\"outcome\":\"$4\"}"; }

# upload <token> <space> <name> <width> → asset id
upload(){
  local f="$ROOT/files/$3" SHA SZ UP
  vips gaussnoise "$ROOT/files/n.v" "$4" 200 >/dev/null 2>&1
  vips copy "$ROOT/files/n.v" "$f" >/dev/null 2>&1
  SHA=$(shasum -a 256 "$f" | awk '{print $1}'); SZ=$(stat -f%z "$f")
  local body="{\"spaceID\":\"$2\",\"sha256\":\"$SHA\",\"byteSize\":$SZ,\"filename\":\"$3\",\"isAutomaticBackup\":false}"
  UP=$(curl -s -X POST "$API/v1/uploads/probe" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "$body" | jq '["uploadID"]')
  curl -s -X PUT "$API/v1/uploads/$UP/chunk/0" -H "Authorization: Bearer $1" --data-binary "@$f" >/dev/null
  curl -s -X POST "$API/v1/uploads/$UP/commit" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"spaceID\":\"$2\",\"mediaType\":\"photo\",\"mime\":\"image/jpeg\",\"width\":$4,\"height\":200,\"capturedAt\":\"2025-06-01T12:00:00Z\",\"isRaw\":false,\"burstPick\":false}" | jq '["assetID"]'
}

serve
# An owner, two members, and someone who shares no library with any of them.
R=$(redeem Owner); OT=$(echo "$R" | jq '["token"]'); OWNER=$(echo "$R" | jq '["user"]["id"]')
R=$(redeem Alice); AT=$(echo "$R" | jq '["token"]'); ALICE=$(echo "$R" | jq '["user"]["id"]')
AP=$(echo "$R" | jq '["personalSpace"]["id"]')
R=$(redeem Bob); BT=$(echo "$R" | jq '["token"]'); BOB=$(echo "$R" | jq '["user"]["id"]')
R=$(redeem Carol); CT=$(echo "$R" | jq '["token"]'); CAROL=$(echo "$R" | jq '["user"]["id"]')
newspace(){ curl -s -X POST "$API/v1/spaces" -H "Authorization: Bearer $OT" -H 'Content-Type: application/json' \
  -d "{\"name\":\"$1\",\"memberIDs\":[$2]}" | jq '["id"]'; }
SHARED=$(newspace "Family Shared" "\"$ALICE\",\"$BOB\"")
[ -n "$SHARED" ] && [ -n "$CT" ] || { echo "setup failed"; exit 1; }

OPEN=$(pid "$SHARED" "$(upload "$OT" "$SHARED" open.jpg 401)")
KEPT=$(pid "$SHARED" "$(upload "$OT" "$SHARED" kept.jpg 402)")
B3=$(upload "$BT" "$SHARED" b3.jpg 403)
BOBS=$(pid "$SHARED" "$B3")
CREDIT=$(pid "$SHARED" "$(upload "$OT" "$SHARED" credit.jpg 404)")
OTHER=$(pid "$SHARED" "$(upload "$AT" "$SHARED" other.jpg 405)")
PRIVATE=$(pid "$AP" "$(upload "$AT" "$AP" private.jpg 406)")
REMOVED=$(upload "$OT" "$SHARED" removed.jpg 407)
[ "$(q 'SELECT count(*) FROM space_assets')" = 7 ] || { echo "uploads failed"; exit 1; }

echo "Capabilities and retired routes"
HEALTH=$(curl -s "$API/health")
check "neither retired capability" True "$(echo "$HEALTH" | py 'set(d["capabilities"]).isdisjoint(["account-deletion","report-and-block"])')"
check "all other capabilities remain" True "$(echo "$HEALTH" | py 'set(["background-upload","people-albums","recently-deleted-preview","search-suggestions","large-faces","capture-time-wall-clock","upload-autocommit","hide-people","all-libraries"]).issubset(d["capabilities"])')"
check "POST reports" 404 "$(report "$AT" "$SHARED" "$OPEN")"
check "GET reports" 404 "$(call "$OT" "$API/v1/spaces/$SHARED/reports")"
check "POST resolve" 404 "$(resolve "$OT" "$SHARED" "$OPEN" kept)"
check "GET blocks" 404 "$(call "$AT" "$API/v1/blocks")"
check "PUT block" 404 "$(call "$AT" -X PUT "$API/v1/blocks/$BOB")"
check "no reports or blocks written" "0|0" "$(q 'SELECT (SELECT count(*) FROM content_reports), (SELECT count(*) FROM user_blocks)')"
check "DELETE block" 404 "$(call "$AT" -X DELETE "$API/v1/blocks/$BOB")"
status=$(call "$AT" -X DELETE "$API/v1/me")
case "$status" in 404|405) ok "DELETE me unavailable" ;; *) bad "DELETE me" "404 or 405" "$status" ;; esac
check "GET me still works" 200 "$(call "$AT" "$API/v1/me")"
check "retired requests leave both tables empty" "0|0" "$(q 'SELECT (SELECT count(*) FROM content_reports), (SELECT count(*) FROM user_blocks)')"
check "same signed-in member" "$ALICE" "$(reply | jq '["user"]["id"]')"

echo "Invite codes"
CODE=$(invite --space "$SHARED")
check "a code made for a library" "200" "$(redeem_with "$CODE" Dana)"
DANA=$(reply | jq '["user"]["id"]')
check "puts its person in it" "contributor" "$(q "SELECT role FROM space_members WHERE space_id = '$SHARED' AND user_id = '$DANA'")"
check "and works once" "401" "$(redeem_with "$CODE" Dana2)"
MULTI=$(invite --uses 2)
check "a code for two lets in the first" "200" "$(redeem_with "$MULTI" Reviewer1)"
check "and the second" "200" "$(redeem_with "$MULTI" Reviewer2)"
check "but not a third" "401" "$(redeem_with "$MULTI" Reviewer3)"
check "and no one can make a code for more than fifty" "" "$(invite --uses 51)"

echo "Older libraries"
# Finish thumbnail updates before taking the two feed cursors.
for _ in $(seq 1 120); do
  [ "$(q 'SELECT count(*) FROM assets WHERE derived_at IS NULL')" = 0 ] && break
  sleep 0.5
done
check "thumbnail updates finished" 0 "$(q 'SELECT count(*) FROM assets WHERE derived_at IS NULL')"
check "the owner removes a photo" 204 "$(call "$OT" -X DELETE "$API/v1/spaces/$SHARED/assets/$REMOVED")"
check "gone for Bob too" 5 "$(total "$BT" "$SHARED")"
make_album(){
  local body="{\"name\":\"Summer\",\"spaceID\":\"$SHARED\",\"spaceAssetIDs\":[\"$OPEN\",\"$KEPT\",\"$BOBS\",\"$CREDIT\"]}"
  call "$OT" -X POST "$API/v1/albums" -H 'Content-Type: application/json' -d "$body"
}
check "shared album created" 200 "$(make_album)"
ALBUM=$(reply | jq '["id"]')
# Only a nonmember reported OTHER or blocked its uploader. CREDIT is
# attributed to Bob, and the personal copy credited to him stays private.
q "UPDATE assets SET place_name = 'Summerfield';
   UPDATE space_assets SET credited_to_user_id = '$BOB' WHERE id IN ('$CREDIT','$PRIVATE');
   INSERT INTO content_reports (space_asset_id, reporter_id, reason) VALUES
     ('$OPEN','$ALICE','spam'), ('$OPEN','$BOB','spam'), ('$BOBS','$OWNER','spam'),
     ('$OTHER','$CAROL','spam'), ('$(pid "$SHARED" "$REMOVED")','$ALICE','spam');
   INSERT INTO content_reports (space_asset_id, reporter_id, reason, outcome, resolved_at, resolved_by)
     VALUES ('$KEPT','$ALICE','other','kept',now(),'$OWNER');
   INSERT INTO user_blocks (blocker_id, blocked_id) VALUES ('$ALICE','$BOB'), ('$CAROL','$ALICE')" || exit 1
snapshot(){
  q "SELECT (SELECT json_agg(r ORDER BY r.id) FROM content_reports r),
            (SELECT json_agg(b ORDER BY b.blocker_id, b.blocked_id) FROM user_blocks b)"
}
before=$(snapshot) || exit 1
get(){ curl -s "$API/v1/$1" -H "Authorization: Bearer $AT"; }
space="spaces/$SHARED"
cursor=$(get "$space/timeline?zoom=day" | jq '["cursor"]')
all_cursor=$(get "library/timeline?zoom=day" | jq '["cursor"]')
stop
last=$(q "SELECT max(seq) FROM change_log")
q "DELETE FROM schema_migrations WHERE name = '0046_restore_visibility'"
serve
check "0046 registered again" 1 "$(q "SELECT count(*) FROM schema_migrations WHERE name = '0046_restore_visibility'")"
check "reports and blocks unchanged" "$before" "$(snapshot)"
sorted_ids(){ printf '%s\n' "$@" | LC_ALL=C sort | paste -sd, -; }
expected=$(sorted_ids "$OPEN" "$KEPT" "$BOBS" "$CREDIT")
check "only the four affected placements, once each" "$expected" \
  "$(q "SELECT string_agg(entity_id::text, ',' ORDER BY entity_id) FROM change_log WHERE seq > $last AND entity = 'space_asset' AND op = 'update'")"
feed(){
  get "$1/changes?since=$2" | py "','.join(sorted(c['item']['id'].lower() if c['op']=='$3' and c['entityID']==c['item']['id'] else 'unexpected' for c in d['changes']))"
}
check "library updates carry the missing photos" "$expected" "$(feed "$space" "$cursor" update)"
check "All Photos inserts carry the missing photos" "$expected" "$(feed library "$all_cursor" insert)"
items(){ get "$1" | py '",".join(sorted(i["id"].lower() for i in d["items"]))'; }
shared_ids=$(sorted_ids "$OPEN" "$KEPT" "$BOBS" "$CREDIT" "$OTHER")
check "library timeline" 5 "$(total "$AT" "$SHARED")"
check "library day" "$shared_ids" "$(items "$space/timeline/2025-06-01?zoom=day")"
check "personal library unchanged" 1 "$(total "$AT" "$AP")"
check "All Photos total" 6 "$(get 'library/timeline?zoom=day' | jq '["total"]')"
check "All Photos day" "$(sorted_ids "$OPEN" "$KEPT" "$BOBS" "$CREDIT" "$OTHER" "$PRIVATE")" "$(items 'library/timeline/2025-06-01?zoom=day')"
check "place search count" 5 "$(get "$space/search?place=Summerfield" | jq '["total"]')"
check "place search" "$shared_ids" "$(items "$space/search?place=Summerfield")"
check "shared album" "$expected" "$(items "albums/$ALBUM/items")"
check "shared album count" 4 "$(get "albums/$ALBUM" | jq '["itemCount"]')"
check "library card count" 5 "$(get 'albums?shared=true' | py 'next(l["itemCount"] for l in d["libraries"] if l["name"]=="Family Shared")')"
deleted(){ curl -s "$API/v1/spaces/$2/collections/deleted" -H "Authorization: Bearer $1" | jq '["total"]'; }
check "Recently Deleted for owner" 1 "$(deleted "$OT" "$SHARED")"
check "Recently Deleted for Alice" 1 "$(deleted "$AT" "$SHARED")"
# The uploads above are a burst each; give the sweeper a moment to close them.
for _ in $(seq 1 20); do
  [ "$(q "SELECT count(*) FROM activity_sessions WHERE closed_at IS NULL")" = "0" ] && break
  sleep 0.5
done
check "her inbox includes him" "1" \
  "$(call "$AT" "$API/v1/activity" >/dev/null; reply | py 'sum(1 for i in d["items"] if i["user"]["displayName"] == "Bob")')"
check "the owner's still has him" "1" \
  "$(call "$OT" "$API/v1/activity" >/dev/null; reply | py 'sum(1 for i in d["items"] if i["user"]["displayName"] == "Bob")')"

echo "Former member"
q "DELETE FROM space_members WHERE user_id = '$BOB';
   UPDATE users SET deleted_at = now(), display_name = 'Former member' WHERE id = '$BOB'" || exit 1
check "shared photos stay in the day" "$shared_ids" "$(items "$space/timeline/2025-06-01?zoom=day")"
check "former member still named on the photo" "Former member" \
  "$(get "$space/assets/$B3/detail" | jq '["uploadedBy"]["displayName"]')"
check "and off the household list" "False" \
  "$(call "$OT" "$API/v1/household" >/dev/null; reply | python3 -c "import sys; print('$BOB' in sys.stdin.read())")"
check "and can't be added back" "404" "$(call "$OT" -X PUT "$API/v1/spaces/$SHARED/members/$BOB" \
  -H 'Content-Type: application/json' -d '{}')"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
