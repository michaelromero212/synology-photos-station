#!/bin/bash
# Signing in, and being signed out. Wrong passwords are only listened to so many
# times, from wherever they come, without ever stopping the family: home still
# gets in while the internet is refused, and a device that's signed in isn't
# asked. And a sign-in ends on the NAS, not only on the device: by that device,
# or from another of the same account, and nobody else's.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-sign-in.sh
#
# Runs its own server against its own database, with a stand-in for DSM's
# sign-in that counts the passwords it's asked about. Runs on Linux too.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_signin; PORT=8126; DSM=8127; API="http://127.0.0.1:$PORT"
ROOT="$SCRATCH/sign-in"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/homes"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot" FRAMESTATION_HOMES_ROOT="$ROOT/homes"
export FRAMESTATION_DSM_URL="http://127.0.0.1:$DSM"

PASS=0; FAIL=0
q(){ psql "$FRAMESTATION_DATABASE_URL" -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "…$2…" "$3";; esac }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null

# DSM's sign-in: one password for everybody, and a code as well for `coded`.
# GET answers how many passwords it has been asked about.
dsm(){ python3 - "$DSM" <<'PY' >/dev/null 2>&1 &
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs
asked = 0
class DSM(BaseHTTPRequestHandler):
    def reply(self, body):
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self): self.reply(str(asked).encode())
    def do_POST(self):
        global asked
        form = parse_qs(self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode())
        field = lambda name: form.get(name, [""])[0]
        answer = {"success": True, "data": {"sid": "test"}}
        if field("method") == "login":
            asked += 1
            error = (400 if field("passwd") != "right"
                     else 403 if field("account") == "coded" and not field("otp_code")
                     else 404 if field("account") == "coded" and field("otp_code") != "123456" else 0)
            if error: answer = {"success": False, "error": {"code": error}}
        self.reply(json.dumps(answer).encode())
    def log_message(self, *_): pass
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), DSM).serve_forever()
PY
STUB=$!; for _ in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:$DSM/" && break; sleep 0.25; done; }
asked(){ curl -s "http://127.0.0.1:$DSM/"; }

SERVER=""; STUB=""
start(){
  "$BIN" serve --hostname 127.0.0.1 --port $PORT >> "$ROOT/server.log" 2>&1 & SERVER=$!
  for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && return; sleep 0.5; done
  echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1
}
stop(){ kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; SERVER=""; }
# What was counted is kept in memory, so a restart is a clean slate.
fresh(){ stop; start; }
trap 'stop; kill $STUB 2>/dev/null; rm -rf "$ROOT/blobroot" "$ROOT/homes"' EXIT
dsm; start

# signin <address> <account> <password> [code]: the HTTP status, with the answer
# in $ROOT/reply and its headers in $ROOT/headers. The address is what the
# reverse proxy would have added.
signin(){ curl -s -D "$ROOT/headers" -o "$ROOT/reply" -w '%{http_code}' -X POST "$API/v1/auth/dsm" \
  -H "X-Forwarded-For: $1" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$2\",\"password\":\"$3\",\"deviceName\":\"${5:-phone}\",\"platform\":\"${6:-ios}\"${4:+,\"otpCode\":\"$4\"}}"; }
token(){ jq '["token"]' < "$ROOT/reply"; }
# The answers on stdin, counted: "401x5 429x3". times <n> <command…>: one command's.
counted(){ sort | uniq -c | awk '{printf "%s%sx%s", s, $2, $1; s=" "}'; }
times(){ local n=$1; shift; for _ in $(seq 1 "$n"); do "$@"; echo; done | counted; }
AWAY=203.0.113.9; HOME_IP=192.168.1.20

echo "Wrong passwords"
check "the right one signs in" "200" "$(signin $HOME_IP mom right)"; MOM=$(token)
BEFORE=$(asked)
seq 1 30 | xargs -P 10 -I{} curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API/v1/auth/dsm" \
  -H "X-Forwarded-For: $AWAY" -H 'Content-Type: application/json' \
  -d '{"username":"mom","password":"guess{}","deviceName":"x","platform":"ios"}' \
  | counted > "$ROOT/answers"
check "of 30 at once, five are heard" "401x5 429x25" "$(cat "$ROOT/answers")"
check "and DSM hears no more than that" "5" "$(( $(asked) - BEFORE ))"
check "even the right one has to wait" "429" "$(signin $AWAY mom right)"
has "and says for how long" "Too many wrong passwords. Try again in " "$(jq '["reason"]' < "$ROOT/reply")"
has "in the header as well" "retry-after: " "$(tr 'A-Z' 'a-z' < "$ROOT/headers")"
check "she still signs in from home" "200" "$(signin $HOME_IP mom right)"
check "and a device already signed in isn't asked" "200" "$(code -H "Authorization: Bearer $MOM" "$API/v1/me")"
BEFORE=$(asked)
check "no address of theirs helps, past the sixth" "401x1 429x7" \
  "$(for i in 1 2 3 4 5 6 7 8; do signin "198.51.100.$i" "person$i" wrong; echo; done | counted)"
check "nor saying they're at home" "429" "$(signin "$HOME_IP, 198.51.100.99" dad wrong)"
check "and home still gets in" "200" "$(signin $HOME_IP mom right)"

fresh
echo "Slips"
check "four slips and then the right one" "401x4" "$(times 4 signin $AWAY mom wrong)"
check "signs in" "200" "$(signin $AWAY mom right)"
check "and the slips are forgiven" "401x4" "$(times 4 signin $AWAY mom wrong)"
fresh
check "being asked for a code isn't a slip" "401x9" "$(times 9 signin $AWAY coded right)"
check "a wrong code is" "401x5 429x1" "$(times 6 signin $AWAY coded right 000000)"
fresh
kill $STUB; wait $STUB 2>/dev/null
# Five at a time, since each waits for DSM until it gives up. Not more: one
# that hasn't been answered yet counts, until it turns out not to be a guess.
check "nor is DSM being down" "502x10" "$(seq 10 | xargs -P 5 -I{} curl -s -o /dev/null -w '%{http_code}\n' \
  -X POST "$API/v1/auth/dsm" -H "X-Forwarded-For: $AWAY" -H 'Content-Type: application/json' \
  -d '{"username":"mom","password":"right","deviceName":"x","platform":"ios"}' | counted)"
dsm
# The server's connection to DSM takes a moment to come back.
for _ in $(seq 1 20); do IN=$(signin $AWAY mom right); [ "$IN" = "502" ] || break; sleep 0.5; done
check "so she's in once it's back" "200" "$IN"
check "with no address given, they're still limited" "401x6 429x3" \
  "$(for i in 1 2 3 4 5 6 7 8 9; do signin "" "person$i" wrong; echo; done | counted)"
fresh
redeem(){ code -X POST "$API/v1/auth/redeem" -H "X-Forwarded-For: $AWAY" -H 'Content-Type: application/json' \
  -d '{"code":"AAAA-0000","displayName":"x","deviceName":"x","platform":"ios"}'; }
check "wrong invite codes are limited too" "401x8 429x4" "$(times 12 redeem)"
head -c 100000 /dev/zero | tr '\0' 'a' > "$ROOT/big"
check "and a sign-in the size of a photo isn't read" "413" \
  "$(code -X POST "$API/v1/auth/dsm" -H 'Content-Type: application/json' --data-binary "@$ROOT/big")"

fresh
echo "Signed-in devices"
q "DELETE FROM devices"
signin $HOME_IP mom right "" "Mom's iPhone" ios >/dev/null; PHONE=$(token)
signin $HOME_IP mom right "" "Living Room" tvos >/dev/null; TV=$(token)
signin $HOME_IP mom right "" "Mom's iPad" ios >/dev/null; PAD=$(token)
signin $HOME_IP dad right "" "Dad's Mac" macos >/dev/null; DAD=$(token)
me(){ code -H "Authorization: Bearer $1" "$API/v1/me"; }
devices(){ curl -s -H "Authorization: Bearer $1" "$API/v1/devices"; }
end(){ code -X DELETE -H "Authorization: Bearer $1" "$API/v1/devices/$2"; }
named(){ q "SELECT id FROM devices WHERE name = '$(echo "$1" | sed "s/'/''/g")'"; }
check "the server says it can" "True" "$(curl -s "$API/health" | python3 -c 'import sys,json; print("signed-in-devices" in json.load(sys.stdin)["capabilities"])')"
check "hers are listed, this one first, and not his" "Mom's iPhone, Mom's iPad, Living Room" \
  "$(devices "$PHONE" | python3 -c 'import sys,json; print(", ".join(d["name"] for d in json.load(sys.stdin)["devices"]))')"
check "with the one asking marked" "True False False" \
  "$(devices "$PHONE" | python3 -c 'import sys,json; print(*[d["isCurrent"] for d in json.load(sys.stdin)["devices"]])')"
check "no list without signing in" "401" "$(code "$API/v1/devices")"
check "she can't end his" "404" "$(end "$PHONE" "$(named "Dad's Mac")")"
check "so he's still in" "200" "$(me "$DAD")"
q "UPDATE devices SET apns_token = 'abc', apns_env = 'production', backup_pending = 3 WHERE name = 'Mom''s iPad'"
check "she ends her iPad's" "204" "$(end "$PHONE" "$(named "Mom's iPad")")"
check "the iPad is signed out, right away" "401" "$(me "$PAD")"
check "and isn't sent notifications" "t|0" "$(q "SELECT apns_token IS NULL, backup_pending FROM devices WHERE name = 'Mom''s iPad'")"
check "it's off the list" "2" "$(devices "$PHONE" | jq '["devices"].__len__()')"
check "ending it again finds nothing" "404" "$(end "$PHONE" "$(named "Mom's iPad")")"
check "her other devices stay" "200 200" "$(me "$PHONE") $(me "$TV")"
check "she ends all but this one" "204" "$(end "$PHONE" others)"
check "the TV is out, the phone and he aren't" "401 200 200" "$(me "$TV") $(me "$PHONE") $(me "$DAD")"
check "signing out ends this one" "204" "$(end "$PHONE" current)"
check "on the NAS as well" "401" "$(me "$PHONE")"
check "and she can sign in again" "200" "$(signin $HOME_IP mom right "" "Mom's iPhone" ios)"
check "which doesn't bring the old one back" "401 200" "$(me "$PHONE") $(me "$(token)")"
q "UPDATE users SET deleted_at = now() WHERE dsm_username = 'dad'"
check "someone taken out of the family is signed out" "401" "$(me "$DAD")"
fresh
check "all of it after a restart too" "401 401 401" "$(me "$PHONE") $(me "$TV") $(me "$PAD")"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
