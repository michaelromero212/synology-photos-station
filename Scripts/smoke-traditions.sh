#!/bin/bash
# Over the Years: what comes round every year, with each year of it. Every
# Christmas as one card, home or away. A date photographed most years whose
# photos show a birthday. The birthday party held about the same week every
# spring. A day somebody named for every year. And what isn't one: a holiday
# from a single year, a date that was busy a few times by coincidence, a date
# busy every year for no reason its photos show, and the day after the Fourth.
# Next year's Christmas joins on its own, the Albums page around it stays as it
# was, and an older app's fields are all still there.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-traditions.sh
#
# Runs its own server against its own database. The library is written straight
# into the database, nine years of it, as seed-dev-collections.sh writes the dev
# library: what's tested is arithmetic over dates and counts, not uploads.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"
export FRAMESTATION_GEONAMES_DIR="${FRAMESTATION_GEONAMES_DIR:-$(cd "$(dirname "$0")/.." && pwd)/Data/geonames}"

DB=framestation_traditions; PORT=8100; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/traditions"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"

PASS=0; FAIL=0
q(){ psql -h 127.0.0.1 -p 55432 -U framestation -d $DB -tAqc "$1"; }
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "contains '$2'" "$3";; esac; }
lacks(){ case "$3" in *"$2"*) bad "$1" "no '$2'" "$3";; *) ok "$1";; esac; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }

(cd "$SERVER_DIR" && swift build >/dev/null 2>&1) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1; admin "CREATE DATABASE $DB" >/dev/null
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
# The log stays for a look after a failure, and the database goes.
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/blobroot"; admin "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

redeem(){
  local c
  c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}"
}
R=$(redeem Traditions)
TOKEN=$(echo "$R" | jq '["token"]'); SPACE=$(echo "$R" | jq '["personalSpace"]["id"]')
USER_ID=$(echo "$R" | jq '["user"]["id"]'); AUTH="Authorization: Bearer $TOKEN"
[ -n "$SPACE" ] || { echo "setup failed"; tail -20 "$ROOT/server.log"; exit 1; }

CULPEPER="'Culpeper, Virginia', 38.4716, -77.9967"
ASHEVILLE="'Asheville, North Carolina', 35.5951, -82.5515"
# photos <day> <how many> [place]: straight into the library, from 9am on.
photos(){ q "WITH made AS (
    INSERT INTO assets (sha256, byte_size, media_type, mime, blob_ext, local_captured_at, place_name, lat, lon)
    SELECT 'TRAD' || md5('$1' || g || clock_timestamp()::text), 1000, 'photo', 'image/jpeg', 'jpg',
           '$1'::date + make_interval(hours => 9 + (g % 10)), ${3:-$CULPEPER}
    FROM generate_series(1, $2) g RETURNING id)
  INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id)
  SELECT '$SPACE', id, '$USER_ID' FROM made" >/dev/null; }
# videos <day> <how many>: the same, as videos.
videos(){ q "WITH made AS (
    INSERT INTO assets (sha256, byte_size, media_type, mime, blob_ext, local_captured_at, place_name, lat, lon)
    SELECT 'TRADV' || md5('$1' || g || clock_timestamp()::text), 1000, 'video', 'video/mp4', 'mp4',
           '$1'::date + make_interval(hours => 9 + (g % 10)), $CULPEPER
    FROM generate_series(1, $2) g RETURNING id)
  INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id)
  SELECT '$SPACE', id, '$USER_ID' FROM made" >/dev/null; }
# observe <day> <how many show it> [what] [people] [extra labels on the first]: what the person's phone saw
# in that day's photos, the first few a birthday cake (or `what`, with
# `people` in frame) and the rest sky.
CAKE='[{"id":"birthday_cake","confidence":0.92},{"id":"candle","confidence":0.6}]'
CONCERT='[{"id":"concert","confidence":0.9},{"id":"crowd","confidence":0.6}]'
CAPGOWN='[{"id":"graduation","confidence":0.7},{"id":"gown","confidence":0.6},{"id":"ceremony","confidence":0.5}]'
BASEBALL='[{"id":"baseball","confidence":0.9},{"id":"crowd","confidence":0.5}]'
FIREWORKS='[{"id":"fireworks","confidence":0.9},{"id":"flag","confidence":0.6}]'
SKY='[{"id":"sky","confidence":0.9},{"id":"outdoor","confidence":0.8}]'
observe(){
  local ids body
  ids=$(q "SELECT a.id FROM assets a JOIN space_assets sa ON sa.asset_id = a.id
           WHERE sa.space_id = '$SPACE' AND a.local_captured_at::date = '$1' ORDER BY a.local_captured_at, a.id")
  body=$(echo "$ids" | python3 -c "
import sys, json
ids = [l.strip() for l in sys.stdin if l.strip()]
seen, sky = json.loads('${3:-$CAKE}'), json.loads('$SKY')
print(json.dumps({'analysisVersion': 1, 'modelVersion': 'smoke', 'observations': [
    {'assetID': i, 'labels': (seen if n < $2 else sky) + (json.loads('${5:-[]}') if n == 0 else []), 'aesthetic': 0.4, 'isUtility': False,
     'peopleCount': ${4:-0} if n < $2 else 0, 'animalCount': 0} for n, i in enumerate(ids)]}))")
  curl -s -o /dev/null -X POST "$API/v1/spaces/$SPACE/curation/observations" -H "$AUTH" \
    -H 'Content-Type: application/json' -d "$body"
}
settings(){ curl -s -o /dev/null -X PUT "$API/v1/curation/settings" -H "$AUTH" \
  -H 'Content-Type: application/json' -d "$1"; }
name(){ code -X PUT "$API/v1/spaces/$SPACE/collections/name" -H "$AUTH" -H 'Content-Type: application/json' \
  -d "{\"day\":\"$1\",\"name\":\"$2\",\"everyYear\":${3:-true}}"; }

# page [date] [space] [auth]: the Albums page as of that day, kept for `T`.
page(){ curl -s "$API/v1/spaces/${2:-$SPACE}/collections?date=${1:-2026-11-03}" -H "${3:-$AUTH}" > "$ROOT/page.json"; }
cat > "$ROOT/read.py" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
what, args = sys.argv[2], sys.argv[3:]
ts = d.get('traditions')
by = {t['id']: t for t in (ts or [])}
if what == 'present': print(ts is not None)
elif what == 'titles': print('|'.join(t['title'] for t in ts or []))
elif what == 'field': print(by.get(args[0], {}).get(args[1]))
elif what == 'years': print('|'.join(y['title'] for y in by.get(args[0], {}).get('years', [])))
elif what == 'keys': print('|'.join(y['key'] for y in by.get(args[0], {}).get('years', [])))
elif what == 'occasion':
    print('|'.join(c['title'] for c in d.get('allOccasions') or [] if c['key'] == args[0]))
elif what == 'holidaykeys':
    print('|'.join(c['key'] for c in d.get('allOccasions') or [] if args[0] in c['key'] or args[1] in c['key']))
elif what == 'oldest': print(all(a['key'] < b['key'] for a, b in zip(by[args[0]]['years'], by[args[0]]['years'][1:])))
elif what == 'naming':
    n = by.get(args[0], {}).get('naming')
    print(None if n is None else f"{n['key']} {n['title']} {n['isNamed']} {n['recursAnnually']}")
elif what == 'namingkept': print((by.get(args[0], {}).get('naming') or {}).get('keptName'))
elif what == 'occasions': print('|'.join(c['title'] for c in d.get('allOccasions') or []))
elif what == 'days': print('|'.join(c['title'] for c in d.get('days') or []))
elif what == 'daysyearly': print(len(d.get('days') or []) == 3 and any(c.get('tradition') for c in d.get('days') or []))
elif what == 'trips': print('|'.join(c['title'] for c in d.get('allTrips') or []))
elif what == 'shape': print('|'.join(k for k in ['hero', 'trips', 'days', 'revisits', 'mediaTypes',
                                                 'allTrips', 'allOccasions', 'featured'] if k in d))
elif what == 'wide':
    wide = d.get('wideDays') or []
    print(len(d.get('days') or []) == 3 and 3 < len(wide) <= 12 and all(c.get('tradition') is None for c in wide))
elif what == 'widetitles': print('|'.join(c['title'] for c in d.get('wideDays') or []))
elif what == 'marked':
    print('|'.join(f"{c['title']}={c.get('tradition')}" for c in d.get('allOccasions') or [] if c['title'] == args[0]))
PY
T(){ python3 "$ROOT/read.py" "$ROOT/page.json" "$@"; }

echo "A library of nine years"
# A quiet baseline: a photo every other day. Without it the median day rises
# until nothing is busy, and every date looks like every other.
q "WITH made AS (
    INSERT INTO assets (sha256, byte_size, media_type, mime, blob_ext, local_captured_at, place_name, lat, lon)
    SELECT 'TRADQ' || g, 1000, 'photo', 'image/jpeg', 'jpg', ('2018-01-01'::date + g * 2) + time '13:00',
           $CULPEPER
    FROM generate_series(0, 1610) g RETURNING id)
  INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id)
  SELECT '$SPACE', id, '$USER_ID' FROM made" >/dev/null
# Christmas: Christmas Eve only in 2021, then the day itself, and one spent away.
photos 2021-12-24 5; photos 2022-12-25 6; photos 2024-12-25 6; photos 2025-12-25 6
for d in 23 24 25 26; do photos "2023-12-$d" 5 "$ASHEVILLE"; done
# Two Thanksgivings, and one Halloween.
photos 2024-11-28 6; photos 2025-11-27 6; photos 2025-10-31 6
# April 5 most years, busy all but one, with a cake in the photos twice.
for y in 2019 2021 2022 2023 2024 2025; do photos "$y-04-05" 10; done; photos 2020-04-05 5
# A birthday party the Saturday nearest the middle of May, four years running.
for d in 2022-05-14 2023-05-20 2024-05-18 2025-05-17; do photos "$d" 6; done
# August 14 three years running, quietly.
for y in 2023 2024 2025; do photos "$y-08-14" 5; done
# June 10, three years, busy once, in Junes photographed every other day: a
# coincidence the page used to ask to name.
photos 2021-06-10 4; photos 2022-06-10 4; photos 2023-06-10 12
for y in 2021 2022 2023; do for d in 01 03 05 07 09 11 13 15 17 19 21 23 25; do photos "$y-06-$d" 5; done; done
# Memorial Day twice among those Junes: a few photos on a day off, not a
# holiday this family keeps.
photos 2021-05-31 5; photos 2023-05-29 5
# March 10 every year, and a concert near it most years but never on it: the
# date isn't a concert.
for y in 2021 2022 2023 2024 2025; do photos "$y-03-10" 5; done
for d in 2021-03-07 2022-03-12 2023-03-08 2024-03-11; do photos "$d" 6; done
# September 20 every year, and a birthday party a week before it most years:
# the date isn't that birthday.
for y in 2021 2022 2023 2024 2025; do photos "$y-09-20" 5; done
for d in 2021-09-12 2022-09-13 2023-09-11 2024-09-14; do photos "$d" 6; done
# October 20 every year with cake twice, and in 2024 a graduation that fell on
# it: a year of something else, not of the birthday.
for y in 2020 2021 2022 2023 2024 2025; do photos "$y-10-20" 6; done
# Father's Day three years among those busy Junes, each a ball game with a
# crowd: the crowd is the game's, and the day isn't kept as Father's Day.
for d in 2021-06-20 2022-06-19 2023-06-18; do photos "$d" 6; done
# The Fourth every year, fireworks in two of them, and the day after it busy
# every year too, with a cake in two: the lake the day after the Fourth, not a
# birthday on July 5 (his library, 2026-11-10).
for y in 2021 2022 2023 2024 2025; do photos "$y-07-04" 8; photos "$y-07-05" 8; done
# The baseline out of the way of the days it's a baseline for.
BASELINE_IN_THE_WAY="SELECT q.id FROM assets q WHERE q.sha256 LIKE 'TRADQ%' AND (
     to_char(q.local_captured_at, 'MM-DD') IN ('12-24','12-25','12-31','01-01') OR q.local_captured_at::date IN (
     SELECT local_captured_at::date FROM assets WHERE sha256 LIKE 'TRAD%' AND sha256 NOT LIKE 'TRADQ%'))"
q "DELETE FROM space_assets WHERE asset_id IN ($BASELINE_IN_THE_WAY)" >/dev/null
q "DELETE FROM assets WHERE id IN ($BASELINE_IN_THE_WAY)" >/dev/null
for d in 2022-04-05 2024-04-05; do observe "$d" 3; done
for d in 2019-04-05 2020-04-05 2021-04-05 2023-04-05 2025-04-05; do observe "$d" 0; done
for d in 2022-05-14 2023-05-20 2024-05-18 2025-05-17; do observe "$d" 3; done
for d in 2021-03-07 2022-03-12 2023-03-08 2024-03-11; do observe "$d" 4 "$CONCERT"; done
for d in 2021-09-12 2022-09-13 2023-09-11 2024-09-14; do observe "$d" 3; done
for d in 2021-10-20 2023-10-20; do observe "$d" 3; done
for d in 2020-10-20 2022-10-20 2025-10-20; do observe "$d" 0; done
observe 2024-10-20 4 "$CAPGOWN"
for d in 2021-06-20 2022-06-19 2023-06-18; do observe "$d" 6 "$BASEBALL" 4; done
for d in 2022-07-04 2024-07-04; do observe "$d" 4 "$FIREWORKS"; done
for d in 2022-07-05 2024-07-05; do observe "$d" 3; done

echo "Over the Years"
page
check "the page carries them" "True" "$(T present)"
check "the soonest first: Thanksgiving, then Christmas" "Thanksgiving|Christmas" "$(T titles | cut -d'|' -f1-2)"
check "then the rest by date" "Birthday on April 5|Birthday party in Culpeper|Birthday on October 20" \
  "$(T titles | tr '|' '\n' | grep -E '^(Birthday on April 5|Birthday party in Culpeper|Birthday on October 20)$' | uniq | head -3 | paste -sd'|' -)"
check "every Christmas, home or away, Christmas Eve 2021 among them" "5 years · 2021–2025" \
  "$(T field holiday:Christmas subtitle)"
check "each by the name Holidays & Occasions gives it" \
  "Christmas Eve 2021|Christmas 2022|Christmas 2023|Christmas 2024|Christmas 2025" "$(T years holiday:Christmas)"
check "with all its photos" "33" "$(T field holiday:Christmas count)"
check "oldest first, read as a story" "True" "$(T oldest holiday:Christmas)"
check "the one away is just its holiday's days" "2023-12-24..2023-12-25" \
  "$(T keys holiday:Christmas | tr '|' '\n' | grep 2023)"
check "which open on their photos" "10" \
  "$(curl -s "$API/v1/spaces/$SPACE/collections/items?kind=day&key=2023-12-24..2023-12-25" -H "$AUTH" | jq '["total"]')"
has "while the trip keeps its own name" "Christmas in Asheville 2023" "$(T trips)"
lacks "and Holidays & Occasions still doesn't list its days twice" "Christmas 2023|" "$(T occasions)|"
check "two Thanksgivings are a tradition" "2 years · 2024–2025" "$(T field holiday:Thanksgiving subtitle)"
lacks "one Halloween isn't" "Halloween" "$(T titles)"
lacks "nor a holiday that only happened to have photos, twice" "Memorial Day" "$(T titles)"
has "though Holidays & Occasions still lists it, as it did" "Memorial Day 2023" "$(T occasions)"
check "a date with cake in its photos is a birthday" "7 years · 2019–2025" "$(T field date:04-05 subtitle)"
check "every year of it, the quiet one too" \
  "April 5, 2019|April 5, 2020|April 5, 2021|April 5, 2022|April 5, 2023|April 5, 2024|April 5, 2025" \
  "$(T years date:04-05)"
check "which can be named, every year" "2025-04-05 Birthday on April 5 False True" "$(T naming date:04-05)"
check "Holidays & Occasions asks about it by the same name, once" "1" \
  "$(T occasions | tr '|' '\n' | grep -c '^Birthday on April 5$')"
lacks "and no longer as just a date" "Every year on April 5" "$(T occasions)"
check "a party the same week every year is one tradition" "Every May · 4 years · 2022–2025" \
  "$(T field event:birthday:05 subtitle)"
check "each year by its date" "May 14, 2022|May 20, 2023|May 18, 2024|May 17, 2025" \
  "$(T years event:birthday:05)"
check "an event isn't named from here" "None" "$(T naming event:birthday:05)"
check "a date photographed every year, with nothing in its photos to say why, isn't one" "None" \
  "$(T field date:08-14 subtitle)"
lacks "a date busy three times among busy Junes isn't" "June" "$(T titles)"
check "concerts around a date don't make it one" "None" "$(T field date:03-10 title)"
# Not "Every March": there were none in 2025 or 2026.
check "they're their own tradition" "4 years · 2021–2024" "$(T field event:concert:03 subtitle)"
check "nor do a week-earlier birthday's parties" "None" "$(T field date:09-20 title)"
check "which are that birthday's own" "Every September · 4 years · 2021–2024" \
  "$(T field event:birthday:09 subtitle)"
check "a graduation on a birthday's date isn't a year of it" "5 years · 2020–2025" \
  "$(T field date:10-20 subtitle)"
lacks "nor one of its cards" "October 20, 2024" "$(T years date:10-20)"
check "it's still a birthday" "Birthday on October 20" "$(T field date:10-20 title)"
has "and the graduation is a graduation" "Graduation" "$(T occasions)"
lacks "a Father's Day that was a ball game isn't kept as Father's Day" "Father's Day" "$(T titles)"
check "the Fourth is kept, every year of it" "5 years · 2021–2025" "$(T field "holiday:Fourth of July" subtitle)"
check "and the day after it isn't a tradition of its own" "None" "$(T field date:07-05 title)"
lacks "nor a birthday, though it had a cake twice" "July 5" "$(T titles)"
has "though Holidays & Occasions still calls the day that" "Father's Day 2023" "$(T occasions)"
check "a card that's a year of a tradition says which" "Christmas 2024=holiday:Christmas" \
  "$(T marked 'Christmas 2024')"
check "Holidays & Occasions for an app with Over the Years: what happened once, a row of it" "True" "$(T wide)"
has "the graduation among it" "Graduation" "$(T widetitles)"
lacks "and no year of a tradition" "Christmas" "$(T widetitles)"
check "while an older app's three still hold years of a tradition, as they always did" "True" "$(T daysyearly)"
lacks "nor asked about any more" "June 10" "$(T occasions)"
check "an older app finds everything it reads" "hero|trips|days|revisits|mediaTypes|allTrips|allOccasions|featured" \
  "$(T shape)"

echo "Kept albums"
BEFORE=$(q "SELECT count(*) || ' ' || max(updated_at) FROM curated_albums")
page >/dev/null
check "a second visit writes nothing" "$BEFORE" "$(q "SELECT count(*) || ' ' || max(updated_at) FROM curated_albums")"
check "and the question is never saved" "0" "$(q "SELECT count(*) FROM curated_albums WHERE title LIKE 'Birthday on%'")"

echo "Named by the person"
check "naming August 14 for every year" "204" "$(name 2025-08-14 "Mom's birthday")"
page
check "makes it a tradition by that name" "Mom's birthday" "$(T field date:08-14 title)"
check "says which day it is" "August 14 · 3 years · 2023–2025" "$(T field date:08-14 subtitle)"
check "and each year carries its year" "Mom's birthday 2023|Mom's birthday 2024|Mom's birthday 2025" \
  "$(T years date:08-14)"
check "renaming it renames every year" "2025-08-14 Mom's birthday True True" "$(T naming date:08-14)"

echo "Rename and Remove Name work on the name the card shows"
# A card can show a name for every year or its own year's. The sheet couldn't
# tell, so Remove Name did nothing to one for every year and Rename changed
# only the year in front of it (found 2027-01-01).
# kept <day>: where that day's card says its name is kept.
kept(){ page; python3 - "$ROOT/page.json" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
found = {json.dumps(c.get('keptName'), sort_keys=True) + ' ' + c['title']
         for k in ('allOccasions', 'wideDays', 'days', 'featured') for c in d.get(k) or []
         if c['kind'] == 'day' and sys.argv[2] in c['key'].split('..') and not c.get('kicker')}
found |= {json.dumps(y.get('keptName'), sort_keys=True) + ' ' + y['title']
          for t in d.get('traditions') or [] for y in t['years'] if sys.argv[2] in y['key'].split('..')}
print(sorted(found)[0] if found else None)
PY
}
# rename <day> <name or null> <everyYear> [showing]: as the sheet sends it.
rename(){
  local showing=""
  [ -n "${4:-}" ] && showing=",\"showing\":{\"day\":\"$1\",\"everyYear\":$4}"
  code -X PUT "$API/v1/spaces/$SPACE/collections/name" -H "$AUTH" -H 'Content-Type: application/json' \
    -d "{\"day\":\"$1\",\"name\":$2,\"everyYear\":$3$showing}"
}
names(){ q "SELECT coalesce(string_agg(coalesce(year::text, 'every') || ' ' || name, '|' ORDER BY year NULLS FIRST), 'none') FROM occasion_names WHERE month = 8 AND day = 14"; }
check "a year's card says its name is for every year" \
  '{"day": "2024-08-14", "everyYear": true} Mom'"'"'s birthday' "$(kept 2024-08-14)"
check "so does the card Over the Years renames by" "[('day', '2025-08-14'), ('everyYear', True)]" \
  "$(T namingkept date:08-14 | python3 -c 'import sys, ast; print(sorted((ast.literal_eval(sys.stdin.read().strip()) or {}).items()))')"
check "one year named for itself" "204" "$(rename 2024-08-14 '"Mom turns 60"' false true)"
check "the rest keep the one for every year" "every Mom's birthday|2024 Mom turns 60" "$(names)"
check "and its card says that one is its own" '{"day": "2024-08-14", "everyYear": false} Mom turns 60' "$(kept 2024-08-14)"
check "renamed from that card, for every year" "204" "$(rename 2024-08-14 '"Mom'"'"'s day"' true false)"
check "the year's own name makes way" "every Mom's day" "$(names)"
rename 2024-08-14 '"Mom turns 60"' false true >/dev/null
check "removing takes off the name on the card" "204" "$(rename 2024-08-14 null false false)"
check "and no other" "every Mom's day" "$(names)"
check "asked again, there's nothing more to take" "204 every Mom's day" "$(rename 2024-08-14 null false false) $(names)"
rename 2024-08-14 '"Mom turns 60"' false >/dev/null
check "an older app removes the year's own name first" "204 every Mom's day" "$(rename 2024-08-14 null false) $(names)"
check "then the one for every year, which did nothing before" "204 none" "$(rename 2024-08-14 null false) $(names)"
check "named again" "204" "$(name 2025-08-14 "Mom's birthday")"
check "and removed for every year from the card" "204 none" "$(rename 2024-08-14 null true true) $(names)"
name 2025-08-14 "Mom's birthday" >/dev/null; page

echo "A year of only videos doesn't lead its card"
# Photos on February 9, 2015, and only videos on it in 2016 and 2017, years
# the library's every-other-day photos don't reach. The turn
# that picks which year leads (`coverTurn`) lands on the middle one, whose
# cover could only be a video's frame: a far-off concert crowd led his
# "Birthday on September 20" (2026-11-25). A year with photos leads instead.
photos 2015-02-09 5; videos 2016-02-09 6; videos 2017-02-09 6
check "naming February 9 for every year" "204" "$(name 2017-02-09 "Ski day")"
page
check "the three years are one card" "Ski day 2015|Ski day 2016|Ski day 2017" "$(T years date:02-09)"
LEAD=$(T field date:02-09 coverAssetIDs | python3 -c "import sys, ast; print(ast.literal_eval(sys.stdin.read().strip())[0])")
check "and its cover is a photo, from the year with photos" "photo 2015-02-09" \
  "$(q "SELECT media_type || ' ' || local_captured_at::date FROM assets WHERE id = '$LEAD'")"

echo "The year with the best photo leads its card"
# March 3 in 2012, 2013 and 2014, before the library's baseline, every photo
# drawn. The turn lands on 2013. His "Birthday on September 20" was led by a
# concert stage seen through haze while the same day had a sharp photo of two
# people he'd named (2026-12-01): who's in the photos decides, and the turn
# only between equals.
photos 2012-03-03 4; photos 2013-03-03 4; photos 2014-03-03 4
q "UPDATE assets SET derived_at = now() WHERE sha256 LIKE 'TRAD%'
     AND local_captured_at::date IN ('2012-03-03', '2013-03-03', '2014-03-03')" >/dev/null
lead(){ T field date:03-03 coverAssetIDs | python3 -c "import sys, ast; print(ast.literal_eval(sys.stdin.read().strip())[0].lower())"; }
day_of(){ q "SELECT local_captured_at::date FROM assets WHERE id = '$1'"; }
# face <photo> <YuNet's confidence> <pixels> [center x] [center y]: a face the
# NAS found in it, in the middle unless it says where.
face(){ q "INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status, frames, face_count)
    SELECT '$USER_ID', sha256, 1, 'smoke', 'done', 1, 1 FROM assets WHERE id = '$1'
    ON CONFLICT DO NOTHING;
  INSERT INTO nas_faces (user_id, sha256, ordinal, box, landmarks, score, size_px, sharpness)
    SELECT '$USER_ID', a.sha256, (SELECT count(*) FROM nas_faces f WHERE f.sha256 = a.sha256),
           ARRAY[${4:-0.5} - 0.05, ${5:-0.5} - 0.05, 0.1, 0.1]::real[],
           '{0.45,0.35,0.55,0.35,0.5,0.4,0.46,0.45,0.54,0.45}', $2, $3, 50
    FROM assets a WHERE a.id = '$1'" >/dev/null; }
# named <photo> <name>: its last face is someone the owner named in People.
named(){ q "WITH p AS (INSERT INTO people (user_id, name, named_at) VALUES ('$USER_ID', '$2', now()) RETURNING id)
  INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, box)
    SELECT '$USER_ID', f.sha256, f.ordinal, p.id, 'confirmed', f.box
    FROM p, nas_faces f JOIN assets a ON a.sha256 = f.sha256
    WHERE a.id = '$1' ORDER BY f.ordinal DESC LIMIT 1" >/dev/null; }
check "naming March 3 for every year" "204" "$(name 2014-03-03 "Kite day")"
page
check "three years, one card" "Kite day 2012|Kite day 2013|Kite day 2014" "$(T years date:03-03)"
check "all alike, the turn picks the year" "2013-03-03" "$(day_of "$(lead)")"
check "one cover a year, as before" "3" \
  "$(T field date:03-03 coverAssetIDs | python3 -c "import sys, ast; print(len(ast.literal_eval(sys.stdin.read().strip())))")"
observe 2012-03-03 0
page
check "a year the phone rated good-looking goes ahead of the turn" "2012-03-03" "$(day_of "$(lead)")"
# A face in one of 2014's photos, its last by the order covers are chosen in,
# so only a look past each year's first cover finds it.
FACED=$(q "SELECT a.id FROM assets a WHERE a.local_captured_at::date = '2014-03-03'
           ORDER BY md5(a.id::text || '2026-11-24') DESC LIMIT 1")
face "$FACED" 0.95 120
page
check "without People, a face doesn't count" "2012-03-03" "$(day_of "$(lead)")"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$USER_ID'" >/dev/null
page
check "with People, a photo with someone in it leads, from any of its year's covers" "$FACED" "$(lead)"
# Faces that aren't anyone, in the good-looking year: the crowd at his
# concert, 33 pixels and smaller along the bottom edge, and one the detector
# isn't sure of. Any of them would put 2012 ahead if it counted.
CROWD=$(q "SELECT a.id FROM assets a WHERE a.local_captured_at::date = '2012-03-03' LIMIT 1")
face "$CROWD" 0.95 33 0.6 0.92; face "$CROWD" 0.95 18 0.85 0.76; face "$CROWD" 0.5 120
page
check "a face too small or too unsure to be someone doesn't count" "$FACED" "$(lead)"
# Someone he named, in 2013, at the top of a tall photo: off the square the
# card shows, so a cover chosen for them would show their shoulders.
TALL=$(q "SELECT a.id FROM assets a WHERE a.local_captured_at::date = '2013-03-03' LIMIT 1")
q "UPDATE assets SET width = 3024, height = 4032 WHERE id = '$TALL'" >/dev/null
face "$TALL" 0.95 150 0.5 0.06; named "$TALL" "Emma"
page
check "a face the card wouldn't show doesn't count" "$FACED" "$(lead)"
# The same photo, now with her in the middle.
q "UPDATE nas_faces SET box = '{0.45,0.45,0.1,0.1}' WHERE sha256 = (SELECT sha256 FROM assets WHERE id = '$TALL')" >/dev/null
page
check "someone named in People goes ahead of anyone's face" "$TALL" "$(lead)"
# 2014's best is a stranger; give it someone named too, smaller and then
# bigger than another named face in the same year.
SMALL=$(q "SELECT a.id FROM assets a WHERE a.local_captured_at::date = '2014-03-03' AND a.id <> '$FACED' LIMIT 1")
face "$SMALL" 0.95 60; named "$SMALL" "Jack"; face "$FACED" 0.95 200 0.5 0.5; named "$FACED" "Jack"
page
check "between years with someone named, the turn decides: 2013" "$TALL" "$(lead)"
check "and 2014 sends its biggest named face, not its first" "$FACED" \
  "$(T field date:03-03 coverAssetIDs | python3 -c "import sys, ast; print(ast.literal_eval(sys.stdin.read().strip())[1].lower())")"
check "and the years still read oldest first" "Kite day 2012|Kite day 2013|Kite day 2014" "$(T years date:03-03)"
q "UPDATE users SET nas_analysis = 'off' WHERE id = '$USER_ID'" >/dev/null

echo "Next year"
photos 2026-12-25 5; photos 2026-04-05 5
page 2026-12-27
check "this Christmas joins the moment its photos do" "6 years · 2021–2026" "$(T field holiday:Christmas subtitle)"
check "at the end, the latest" "Christmas 2026" "$(T years holiday:Christmas | tr '|' '\n' | tail -1)"
check "and this April 5, quiet as it was" "8 years · 2019–2026" "$(T field date:04-05 subtitle)"
has "though it fell on Easter Sunday" "Easter 2026" "$(T occasions)"

echo "The season the top row looks back on"
# Named by the season and its year. "Last fall" on December 1 meant the fall
# of 2025 to anyone reading it, over a card that held the Thanksgiving of the
# week before (his question, 2026-12-01). And in January it asked for a fall
# still to come, so there was no card at all. The row is dealt, so two weeks
# of it, to be sure the season comes up.
seasons(){ for d in "$@"; do curl -s "$API/v1/spaces/$SPACE/collections?date=$d" -H "$AUTH"; echo; done |
  python3 -c "
import sys, json
seen = set()
for line in sys.stdin:
    if line.strip():
        for c in json.loads(line).get('featured') or []:
            if c['kind'] == 'season': seen.add(c['title'] + ' · ' + str(c.get('subtitle')))
print('|'.join(sorted(seen)))"; }
fortnight(){ for d in $(seq 1 14); do printf "$1-%02d " "$d"; done; }
check "in December, the fall just past is Fall 2026" "Fall 2026 · September – November" \
  "$(seasons $(fortnight 2026-12))"
check "and in January it still is" "Fall 2026 · September – November" "$(seasons $(fortnight 2027-01))"
check "in November, the summer before it" "Summer 2026 · June – August" "$(seasons $(fortnight 2026-11))"

echo "Switched off"
settings '{"holidays":false}'
page
lacks "holidays off: no Christmas" "Christmas" "$(T titles)"
lacks "nor Thanksgiving" "Thanksgiving" "$(T titles)"
has "the birthday stays" "Birthday on April 5" "$(T titles)"
lacks "and the day after the Fourth is still the Fourth's, not a birthday" "July 5" "$(T titles)"
settings '{"holidays":true}'
settings '{"enabled":false}'
page
check "curation off: nothing says what the date is, so it isn't one" "None" "$(T field date:04-05 title)"
lacks "and no party is seen" "Birthday party" "$(T titles)"
lacks "nor is the date asked about" "on April 5" "$(T occasions)"
settings '{"enabled":true}'
page
check "back on, it's a birthday again" "Birthday on April 5" "$(T field date:04-05 title)"

echo "Two days of one holiday"
TREE='[{"id":"christmas_tree","confidence":0.9}]'
check "name one Christmas" 204 "$(name 2025-12-25 'Christmas at home' false)"
page
saved_christmas(){ q "SELECT id FROM curated_albums WHERE space_id = '$SPACE' AND key = '$1'"; }
SAVED=$(saved_christmas 2025-12-25)
check "the single day is saved" 1 "$(q "SELECT count(*) FROM curated_albums WHERE key = '2025-12-25'")"
photos 2025-12-24 3; observe 2025-12-24 2 "$TREE"
photos 2021-12-25 1
photos 2022-12-24 3; observe 2022-12-24 0
for d in 21 22 23; do photos "2024-12-$d" 5 "$ASHEVILLE"; done
photos 2024-12-24 3 "$ASHEVILLE"
photos 2019-12-24 3; photos 2019-12-25 3
# One tree would let this day join, except that it's a birthday party.
photos 2026-12-24 4
observe 2026-12-24 3 "$CAKE" 0 "$TREE"
photos 2020-12-24 7; observe 2020-12-24 1 "$TREE"; photos 2020-12-25 6
for y in 2025 2026; do photos "$y-01-01" 6; observe "$y-01-01" 3 "$FIREWORKS"; done
photos 2025-12-31 2; observe 2025-12-31 1 "$FIREWORKS"
page 2026-12-26
check "a quiet Eve joins once" "2025-12-24..2025-12-25" "$(T holidaykeys 2025-12-24 2025-12-25)"
check "the saved row moves with it" "$SAVED" "$(saved_christmas 2025-12-24..2025-12-25)"
check "no old row" "" "$(saved_christmas 2025-12-25)"
check "the name stays on the occasion" "Christmas at home=holiday:Christmas" "$(T marked 'Christmas at home')"
has "and in the tradition" "Christmas at home" "$(T years holiday:Christmas)"
has "a quiet Christmas Day joins Eve" "2021-12-24..2021-12-25" "$(T keys holiday:Christmas)"
has "one tree on an otherwise full day is enough to join" "2020-12-24..2020-12-25" "$(T keys holiday:Christmas)"
has "the busier day names the pair" "Christmas Eve 2020" "$(T years holiday:Christmas)"
has "New Year's crosses the year" "2025-12-31..2026-01-01" "$(T keys "holiday:New Year's")"
check "both days open together" 9 "$(curl -s "$API/v1/spaces/$SPACE/collections/items?kind=day&key=2025-12-24..2025-12-25" -H "$AUTH" | jq '["total"]')"
check "analyzed without a tree" 2022-12-25 "$(T holidaykeys 2022-12-24 2022-12-25)"
has "Eve was away" "Christmas Eve in Asheville 2024" "$(T trips)"
check "a trip keeps Eve" 2024-12-25 "$(T holidaykeys 2024-12-24 2024-12-25)"
check "the event stays separate" "2026-12-25|2026-12-24" "$(T holidaykeys 2026-12-24 2026-12-25)"
check "two quiet days make no album" "" "$(T holidaykeys 2019-12-24 2019-12-25)"
for y in 2019 2022 2024 2026; do lacks "no Eve in Christmas $y" "$y-12-24" "$(T keys holiday:Christmas)"; done
UPDATED=$(q "SELECT updated_at FROM curated_albums WHERE id = '$SAVED'")
page 2026-12-26
check "the next visit leaves the row alone" "$UPDATED" "$(q "SELECT updated_at FROM curated_albums WHERE id = '$SAVED'")"
check "still one card" "2025-12-24..2025-12-25" "$(T holidaykeys 2025-12-24 2025-12-25)"

echo "Today, recent holidays and the next yearly trip"
page 2027-01-03
check "the same order before trips join" "New Year's|Christmas|Ski day" "$(T titles | cut -d'|' -f1-3)"
for y in 2023 2024 2025; do for d in 12 13 14 15; do photos "$y-01-$d" 5 "$ASHEVILLE"; done; done
first_three(){ page "$1"; T titles | cut -d'|' -f1-3; }
check "Christmas Day" "Christmas|New Year's|Asheville Trip" "$(first_three 2026-12-25)"
check "the day after Christmas" "Christmas|New Year's|Asheville Trip" "$(first_three 2026-12-26)"
check "next still means next" 2027-12-24 "$(T field holiday:Christmas next)"
for d in 2026-12-31 2027-01-03 2027-01-08; do
  check "$d: New Year's leads Christmas" "New Year's|Christmas|Asheville Trip" "$(first_three "$d")"
done
check "after fourteen days Christmas falls back" "New Year's|Asheville Trip|Ski day" "$(first_three 2027-01-09)"

echo "A second reading of a holiday"
# nas_day <day> <tag> <how many> [how many analyzed]. Count from the
# other end of the day so a single sign in each reading is on different photos.
nas_day(){ q "WITH seen AS (
    SELECT sha256, row_number() OVER (ORDER BY local_captured_at DESC, id DESC) AS n
    FROM assets WHERE local_captured_at::date = '$1'
  ), made AS (
    INSERT INTO nas_analysis (user_id, sha256, analyzer_version, models, status)
    SELECT '$USER_ID', sha256, 1, 'smoke', 'done' FROM seen WHERE n <= ${4:-100}
    RETURNING user_id, sha256)
  INSERT INTO nas_observations (user_id, sha256, labels, tags, vocabulary_version, scoring)
  SELECT user_id, sha256, '[]', CASE WHEN n <= $3 THEN ARRAY['$2'] ELSE '{}'::text[] END, 6, 'smoke'
  FROM made JOIN seen USING (sha256)" >/dev/null; }
for y in 2027 2028 2029; do
  photos "$y-12-25" 6; observe "$y-12-25" 1 "$TREE"
done
nas_day 2027-12-25 christmas 3
nas_day 2028-12-25 christmas 1
nas_day 2029-12-25 christmas 2 2
photos 2027-06-20 6; observe 2027-06-20 0; nas_day 2027-06-20 gathering 6
# The phone already found a birthday on Christmas Eve.
nas_day 2026-12-24 christmas 3
page 2029-12-26
check "NAS off leaves the phone's decision alone" "" "$(T occasion 2027-12-25)"

# A weekday trip over Halloween, first seen in shadow mode.
for d in 2028-10-30 2028-10-31 2028-11-01; do photos "$d" 5 "$ASHEVILLE"; done
observe 2028-10-31 0; nas_day 2028-10-31 halloween 3
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$USER_ID'"
page 2029-12-26
check "the NAS alone clears both bars" "Christmas 2027" "$(T occasion 2027-12-25)"
check "one tree each doesn't make two" "" "$(T occasion 2028-12-25)"
check "the NAS hasn't seen half the day" "" "$(T occasion 2029-12-25)"
check "a gathering alone doesn't make Father's Day" "" "$(T occasion 2027-06-20)"
has "the phone's birthday stays a birthday" "Birthday party" "$(T occasion 2026-12-24)"
has "the NAS doesn't rename the trip for Halloween" "Asheville Trip 2028" "$(T trips)"
saved_year(){ q "SELECT id, updated_at FROM curated_albums
  WHERE space_id = '$SPACE' AND key = '2027-12-25' AND is_holiday AND NOT provisional"; }
YEAR_ROW=$(saved_year)
check "saved once as a confirmed holiday" 1 "$(echo "$YEAR_ROW" | grep -c '|')"
page 2029-12-26
check "still there on the next visit" "Christmas 2027" "$(T occasion 2027-12-25)"
check "the saved year hasn't been rewritten" "$YEAR_ROW" "$(saved_year)"
q "UPDATE users SET nas_analysis = 'on' WHERE id = '$USER_ID'"
page 2029-12-26
check "NAS on still counts its own gathering" "Father's Day 2027" "$(T occasion 2027-06-20)"

echo "Main covers show the occasion"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$USER_ID'"
main_cover(){ T field "$1" coverAssetIDs | python3 -c "import sys, ast; print(ast.literal_eval(sys.stdin.read())[0].lower())"; }
visit(){ page "${1:-2029-12-26}"; }
shot(){ q "SELECT id FROM assets WHERE local_captured_at::date = '$1' AND media_type = 'photo'
           ORDER BY local_captured_at, id OFFSET $2 LIMIT 1"; }
# tag <table> <asset> <tag> <labels>
tag(){ q "UPDATE $1 SET tags = ARRAY['$3'], labels = '$4'::jsonb
          WHERE user_id = '$USER_ID' AND sha256 = (SELECT sha256 FROM assets WHERE id = '$2')"; }
ready(){ q "UPDATE assets SET derived_at = now() WHERE id = '$1'"; }
guest(){ face "$1" 0.98 180; named "$1" Guest; }

# Keep two trees waiting for thumbnails so the holiday qualifies throughout.
# Five ordinary photos outrank every possible sign in the day's usual order.
photos 2025-12-25 10; videos 2025-12-25 1
observe 2025-12-25 0
nas_day 2025-12-25 christmas 0
XMAS=holiday:Christmas
PORTRAIT=$(shot 2025-12-25 0); TREE_ONLY=$(shot 2025-12-25 5); TOGETHER=$(shot 2025-12-25 6)
WAITING=$(shot 2025-12-25 7); OTHER=$(shot 2025-12-25 8)
tag media_observations "$WAITING" christmas "$TREE"
tag media_observations "$OTHER" christmas "$TREE"
q "UPDATE assets SET derived_at = now() WHERE local_captured_at::date = '2025-12-25'
   AND id NOT IN ('$WAITING','$OTHER');
   UPDATE assets SET camera_make = 'Camera' WHERE id = '$PORTRAIT';
   UPDATE media_observations SET aesthetic = 0 WHERE sha256 IN
   (SELECT sha256 FROM assets WHERE local_captured_at::date = '2025-12-25' AND media_type = 'photo'
    ORDER BY local_captured_at, id OFFSET 5)"
guest "$PORTRAIT"
visit
check "without a ready sign the named face leads" "$PORTRAIT" "$(main_cover "$XMAS")"
PLAIN=$(T field "$XMAS" coverAssetIDs)
TRIP=$(T field 'trip:asheville trip' coverAssetIDs)
has "there is a yearly trip to compare" "[" "$TRIP"
tag nas_observations "$TREE_ONLY" christmas "$TREE"
visit
check "a tree only the NAS saw beyond the first five beats a named face" "$TREE_ONLY" "$(main_cover "$XMAS")"
q "UPDATE users SET nas_analysis = 'off' WHERE id = '$USER_ID'"
visit
check "NAS off ignores its tree" "$PORTRAIT" "$(main_cover "$XMAS")"
q "UPDATE users SET nas_analysis = 'shadow' WHERE id = '$USER_ID';
   UPDATE nas_observations SET tags = '{}', labels = '[]' WHERE sha256 = (SELECT sha256 FROM assets WHERE id = '$TREE_ONLY')"
visit
check "no sign restores the entire previous order" "$PLAIN" "$(T field "$XMAS" coverAssetIDs)"
tag media_observations "$TREE_ONLY" christmas "$TREE"
visit
check "the phone's tree also leads from beyond the five" "$TREE_ONLY" "$(main_cover "$XMAS")"
guest "$TOGETHER"
VAGUE='[{"id":"gift","confidence":0.98},{"id":"candle","confidence":0.95}]'
tag media_observations "$TOGETHER" christmas "$VAGUE"
visit
check "a clear tree beats a vague sign with a named face" "$TREE_ONLY" "$(main_cover "$XMAS")"
tag nas_observations "$TOGETHER" christmas "$VAGUE"
visit
check "both readings agree so the named face wins" "$TOGETHER" "$(main_cover "$XMAS")"
tag media_observations "$TOGETHER" christmas "$TREE"
visit
check "a tree with a named person beats a tree alone" "$TOGETHER" "$(main_cover "$XMAS")"
q "UPDATE nas_observations SET tags = '{utility}' WHERE sha256 = (SELECT sha256 FROM assets WHERE id = '$TOGETHER')"
# Each bad candidate would beat the plain tree by face or confidence.
BAD=$(shot 2025-12-25 9); GONE=$(shot 2025-12-25 10); BURST=$(shot 2025-12-25 11)
STACKED=$(shot 2025-12-25 12)
MOVIE=$(q "SELECT id FROM assets WHERE local_captured_at::date = '2025-12-25' AND media_type = 'video'")
for id in "$BAD" "$GONE" "$BURST" "$STACKED" "$MOVIE" "$WAITING"; do
  tag media_observations "$id" christmas '[{"id":"christmas_tree","confidence":0.99}]'
done
q "UPDATE media_observations SET is_utility = true WHERE sha256 = (SELECT sha256 FROM assets WHERE id = '$BAD');
   UPDATE space_assets SET deleted_at = now() WHERE asset_id = '$GONE';
   UPDATE assets SET stacked_under = '$PORTRAIT' WHERE id = '$STACKED';
   UPDATE assets SET burst_id = 'group', burst_pick = false WHERE id = '$BURST'"
visit
check "utility in either reading, video, deleted, stacked, burst extras and pending thumbnails lose" "$TREE_ONLY" "$(main_cover "$XMAS")"
STILL=$(T field "$XMAS" coverAssetIDs)
visit 2030-01-02
check "the same Christmas covers on another date" "$STILL" "$(T field "$XMAS" coverAssetIDs)"
check "yearly trips keep their covers" "$TRIP" "$(T field 'trip:asheville trip' coverAssetIDs)"

SPARKS=$(shot 2025-12-31 0); PARTY=$(shot 2026-01-01 4)
ready "$SPARKS"; ready "$PARTY"; guest "$PARTY"
tag media_observations "$PARTY" celebration '[{"id":"celebration","confidence":0.99}]'
STAGE=$(shot 2021-03-07 0); AUDIENCE=$(shot 2021-03-07 4)
# A later stretch outside the concert has an even stronger NAS tag.
OUTSIDE=$(shot 2021-03-07 5)
nas_day 2021-03-07 concert 0
q "UPDATE assets SET local_captured_at = '2021-03-07 23:00' WHERE id = '$OUTSIDE'"
tag nas_observations "$OUTSIDE" concert '[{"id":"concert","confidence":0.99}]'
ready "$OUTSIDE"; guest "$OUTSIDE"
ready "$STAGE"; ready "$AUDIENCE"; guest "$AUDIENCE"
SLICE=$(shot 2022-04-05 0); FRIEND=$(shot 2022-04-05 4)
ready "$SLICE"; ready "$FRIEND"; guest "$FRIEND"
visit
check "New Year's Eve fireworks beat a celebration the next day" "$SPARKS" "$(main_cover "holiday:New Year's")"
check "a yearly concert shows the concert within its hours" "$STAGE" "$(main_cover event:concert:03)"
check "a birthday date shows the cake" "$SLICE" "$(main_cover date:04-05)"

# Two parties identify the same person. The guest has the strongest cake
# picture. Only the NAS saw the cake in the smaller portrait, so the
# device's event scope alone would favor the large portrait without it.
nas_day 2022-05-14 birthday 0
SUBJECT=$(q "INSERT INTO people (user_id, name, named_at) VALUES ('$USER_ID', 'Subject', now()) RETURNING id")
subject(){ face "$1" 0.98 "$2"
  q "INSERT INTO person_faces (user_id, sha256, ordinal, person_id, state, box)
     SELECT user_id, sha256, ordinal, '$SUBJECT', 'confirmed', box FROM nas_faces
     WHERE sha256 = (SELECT sha256 FROM assets WHERE id = '$1')"; }
for day in 2022-05-14 2023-05-20; do
  for offset in 0 1; do subject "$(shot "$day" "$offset")" 80; done
done
AT_CAKE=$(shot 2022-05-14 3); ALONE=$(shot 2022-05-14 4); GUEST=$(shot 2022-05-14 2)
ready "$AT_CAKE"; ready "$ALONE"; ready "$GUEST"; guest "$GUEST"
subject "$ALONE" 250; subject "$AT_CAKE" 80
tag nas_observations "$AT_CAKE" birthday '[{"id":"birthday_cake","confidence":0.65}]'
visit
check "the card names the birthday person" "Subject's Birthday" "$(T field event:birthday:05 title)"
check "the birthday person at the cake replaces the guest" "$AT_CAKE" "$(main_cover event:birthday:05)"
lacks "the same year does not appear twice" "$GUEST" "$(T field event:birthday:05 coverAssetIDs | tr '[:upper:]' '[:lower:]')"

echo "Someone else"
R=$(redeem Neighbor); OTHER_AUTH="Authorization: Bearer $(echo "$R" | jq '["token"]')"
OTHER_SPACE=$(echo "$R" | jq '["personalSpace"]["id"]')
page 2026-11-03 "$OTHER_SPACE" "$OTHER_AUTH"
check "a library with nothing that comes round has none" "" "$(T titles)"
check "and the first library's page isn't theirs to read" "404" \
  "$(code "$API/v1/spaces/$SPACE/collections?date=2026-11-03" -H "$OTHER_AUTH")"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
