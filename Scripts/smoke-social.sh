#!/bin/bash
# Social Media in a scratch personal library. Synthetic rows stand in for
# files, including the fullDump copied when a file goes to a shared library.
set -uo pipefail
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
SERVER_DIR="${FRAMESTATION_SERVER_DIR:-$(cd "$(dirname "$0")/../Server" && pwd)}"
export PATH="/opt/homebrew/bin:$PATH"

DB=framestation_social; PORT=8115; API="http://127.0.0.1:$PORT"
export FRAMESTATION_DATABASE_URL="postgres://framestation:x@127.0.0.1:55432/$DB?sslmode=disable"
ROOT="$SCRATCH/social"; rm -rf "$ROOT"; mkdir -p "$ROOT/blobroot" "$ROOT/files"
ROOT=$(cd "$ROOT" && pwd -P)
export FRAMESTATION_PERSON_PAGE=2
export FRAMESTATION_BLOB_ROOT="$ROOT/blobroot"
admin(){ psql -h 127.0.0.1 -p 55432 -U framestation -d postgres -tAqc "$1"; }
jq(){ python3 -c "import sys,json; print(json.load(sys.stdin)$1)" 2>/dev/null; }
(cd "$SERVER_DIR" && swift build --force-resolved-versions >/dev/null) || { echo "server build failed"; exit 1; }
BIN="$(cd "$SERVER_DIR" && swift build --show-bin-path)/FrameStationServer"
# Whatever already answers on this port would be tested in this server's place.
curl -s -o /dev/null "$API/health" && { echo "port $PORT is already in use"; exit 1; }
admin "DROP DATABASE IF EXISTS $DB" && admin "CREATE DATABASE $DB" || exit 1
"$BIN" serve --hostname 127.0.0.1 --port $PORT > "$ROOT/server.log" 2>&1 &
SERVER=$!
# The log stays for a look after a failure; the files made for the run go.
trap 'kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$ROOT/files" "$ROOT/blobroot"' EXIT
for _ in $(seq 1 120); do curl -s -o /dev/null "$API/health" && break; sleep 0.5; done
curl -s -o /dev/null "$API/health" || { echo "server didn't start:"; tail -20 "$ROOT/server.log"; exit 1; }

signin(){
  local c R
  c=$(cd "$SERVER_DIR" && "$BIN" invite 2>/dev/null | grep "Invite code:" | awk '{print $3}')
  R=$(curl -s -X POST "$API/v1/auth/redeem" -H 'Content-Type: application/json' \
    -d "{\"code\":\"$c\",\"displayName\":\"$1\",\"deviceName\":\"iPhone\",\"platform\":\"ios\"}")
  echo "$(echo "$R" | jq '["token"]') $(echo "$R" | jq '["personalSpace"]["id"]')"
}
read -r T SP <<<"$(signin Curator)"
read -r T2 SP2 <<<"$(signin Neighbor)"
# Fail loudly here rather than reporting thirty confusing 404s downstream.
[ -n "$SP" ] && [ -n "$SP2" ] || { echo "setup failed: no space"; tail -20 "$ROOT/server.log"; exit 1; }

# Keep the requests and their expected sets of asset ids together.
python3 - "$API" "$DB" "$SP" "$T" "$SP2" "$T2" <<'PY'
import hashlib, json, subprocess, sys, uuid
from urllib.request import Request, urlopen
from urllib.error import HTTPError

api, db, space, token, other, neighbor = sys.argv[1:]
checks = 0

def check(label, expected, actual):
    global checks
    if expected != actual:
        raise SystemExit(f"{label}: expected {expected}, got {actual}")
    checks += 1
    print("  ✓", label)

def sql(query):
    return subprocess.check_output([
        "psql", "-X", "-h", "127.0.0.1", "-p", "55432", "-U", "framestation",
        "-d", db, "-v", "ON_ERROR_STOP=1", "-tAqc", query
    ], text=True).strip()

def call(path, body=None, auth=token, method=None, status=200):
    data = None if body is None else json.dumps(body).encode()
    req = Request(api + path, data=data, method=method, headers={
        "Authorization": "Bearer " + auth, "Content-Type": "application/json"
    })
    try:
        with urlopen(req) as response:
            code, raw = response.status, response.read()
    except HTTPError as error:
        code, raw = error.code, error.read()
    if code != status:
        raise SystemExit(f"{path}: expected {status}, got {code}: {raw[:200]}")
    if status == 200:
        return json.loads(raw)
    print("  ✓", path, status)

check("health capability", True, "social-media" in call("/health")["capabilities"])
shared = call("/v1/spaces", {"name": "Social smoke", "memberIDs": []})["id"]
owner = sql(f"SELECT created_by FROM spaces WHERE id='{space}'")
second = sql(f"SELECT created_by FROM spaces WHERE id='{other}'")
call(f"/v1/spaces/{space}/members/{second}", {}, method="PUT", status=403)

def dump(value):
    return [{"title": "File", "entries": [{"label": "Note", "value": value}]}]

def asset(name, day, kind="photo", exif=None, screenshot=False, observed=True,
          library=space, ready=True, mime="image/jpeg"):
    aid = str(uuid.uuid4())
    sha = hashlib.sha256(name.encode()).hexdigest()
    user = second if library == other else owner
    metadata = "NULL" if exif is None else "'" + json.dumps(exif) + "'"
    sql(f"""
        INSERT INTO assets (id, sha256, byte_size, media_type, mime, width, height,
                            local_captured_at, captured_at, derived_at, media_subtypes, exif)
        VALUES ('{aid}', '{sha}', 1000, '{kind}', '{mime}', 400, 600,
                '2025-01-{day:02d}', '2025-01-{day:02d}T00:00:00Z', {"now()" if ready else "NULL"},
                '{"{screenshot}" if screenshot else "{}"}', {metadata});
        INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id)
        VALUES ('{library}', '{aid}', '{user}');
    """)
    if observed:
        sql(f"""INSERT INTO media_observations
            (user_id, sha256, analysis_version, model_version, labels, is_utility)
            VALUES ('{user}', '{sha}', 1, 'smoke', '[]', true)""")
    return aid

def source(aid):
    return sql(f"SELECT coalesce(saved_from, '-') FROM assets WHERE id='{aid}'")

video = asset("video", 1, "video", dump("vid:v123"), mime="video/mp4")
photo = asset("photo", 2, exif=dump("FBMD123"))
check("TikTok on insert", "tiktok", source(video))
check("Facebook on insert", "facebook", source(photo))
sql(f"UPDATE assets SET exif=NULL WHERE id='{photo}'")
check("clearing the dump clears the source", "-", source(photo))
sql(f"""UPDATE assets SET exif='{json.dumps(dump("FBMDagain"))}' WHERE id='{photo}'""")
check("derivation after upload", "facebook", source(photo))
copy = sql(f"""INSERT INTO assets (sha256, byte_size, media_type, mime, derived_at, exif)
    SELECT sha256, byte_size, media_type, mime, now(), exif FROM assets WHERE id='{video}'
    RETURNING id""")
check("row copy", "tiktok", source(copy))
sql(f"""INSERT INTO space_assets (space_id, asset_id, uploaded_by_user_id)
        VALUES ('{shared}', '{copy}', '{owner}')""")
for i, (kind, metadata) in enumerate([
    ("video", dump("prefix vid:v1")), ("photo", dump("vid:v2")), ("video", dump("FBMD")),
    ("photo", [{"title": "FBMD", "entries": [{"label": "FBMD", "value": "other"}]}]),
    ("photo", {"entries": [{"value": "FBMD"}]}), ("photo", [{"entries": {"value": "FBMD"}}]),
    ("photo", [None, 1, {"entries": [None, False, {"value": ["FBMD"]}]}]),
]):
    check(f"near miss or malformed dump {i}", "-", source(asset(f"miss{i}", 3, kind, metadata)))

old = asset("old", 4, mime="image/png")
new = asset("new", 6, screenshot=True)
negative = asset("negative", 5, screenshot=True)
missing = asset("missing", 7, screenshot=True, observed=False)
waiting = asset("waiting", 8, screenshot=True, ready=False)
hidden = asset("hidden", 9, screenshot=True)
sql(f"UPDATE assets SET stacked_under='{photo}' WHERE id='{hidden}'")
foreign = asset("new", 6, screenshot=True, library=other)
base = f"/v1/spaces/{space}"
social = base + "/curation/social"

def pending(version, limit=8):
    result = call(f"{social}/pending?readingVersion={version}&limit={limit}")
    return result["remaining"], [item["assetID"].lower() for item in result["items"]]

def submit(version, pairs, expected):
    body = {"readingVersion": version, "photos": [
        {"assetID": aid, "platform": name} for aid, name in pairs
    ]}
    check(f"accepted at version {version}", expected, call(social, body)["accepted"])

def exclude(ids, excluded=True):
    call(social + "/exclusions", {"assetIDs": ids, "excluded": excluded})

def cards(library=space, auth=token):
    return call(f"/v1/spaces/{library}/collections", auth=auth)["mediaTypes"]

def opened(key, offset=0):
    return call(f"{base}/collections/items?kind=mediaType&key={key}&offset={offset}&family=1")

def album(expected):
    types = cards()
    matches = [c for c in types if c["key"] == "social"]
    check("card count", [len(expected)] if expected else [], [c["count"] for c in matches])
    if expected:
        keys = [c["key"] for c in types]
        check("after screenshots", keys.index("screenshot") + 1, keys.index("social"))
        check("card title and kind", ("Social Media", "mediaType"), (matches[0]["title"], matches[0]["kind"]))
        check("has a cover", True, bool(matches[0]["coverAssetIDs"]))
    result = opened("social")
    check("opened total", len(expected), result["total"])
    ids = [item["assetID"].lower() for item in result["items"]]
    while result.get("nextOffset") is not None:
        check("next page starts after the items shown", len(ids), result["nextOffset"])
        result = opened("social", result["nextOffset"])
        ids.extend(item["assetID"].lower() for item in result["items"])
    check("opened assets", sorted(expected), sorted(ids))

# A recognized download hidden behind its original must add nothing to
# either the card count or the opened ids checked by album() below.
stacked = asset("stacked download", 10, exif=dump("FBMDstacked"))
sql(f"UPDATE assets SET stacked_under='{photo}' WHERE id='{stacked}'")
check("stacked copy carries the Facebook marker", "facebook", source(stacked))
prior = [c for c in cards() if c["key"] != "social"]
album([video, photo])
check("unread, newest first", (3, [new, negative, old]), pending(1))
check("limit leaves remaining intact", (3, [new]), pending(1, 1))
submit(1, [(new, "x"), (old, "unknown"), (negative, None), (photo, "x"),
           (foreign, "x"), (missing, "x"), (waiting, "x"), (hidden, "x")], 3)
check("unknown and negative are finished reads", (0, []), pending(1))
check("unknown names discarded", "2", sql("SELECT count(*) FROM media_observations WHERE social_version=1 AND social IS NULL"))
album([video, photo, new])
check("same bytes in another library", False, any(c["key"] == "social" for c in cards(other, neighbor)))
check("shared library with a download", False, any(c["key"] == "social" for c in cards(shared)))
for library, auth, status in [(space, neighbor, 404), (shared, token, 400)]:
    root = f"/v1/spaces/{library}"
    call(root + "/collections/items?kind=mediaType&key=social", auth=auth, status=status)
    call(root + "/curation/social/pending", auth=auth, status=404)
    call(root + "/curation/social", {"readingVersion": 1, "photos": []}, auth, status=404)
    call(root + "/curation/social/exclusions", {"assetIDs": [new], "excluded": True}, auth, status=404)
call(social, {"readingVersion": 1, "photos": [{"assetID": new}] * 501}, status=413)
call(social + "/exclusions", {"assetIDs": [new] * 501, "excluded": True}, status=413)
for version in [0, 1001]:
    call(social, {"readingVersion": version, "photos": []}, status=400)
exclude([foreign, str(uuid.uuid4())])
album([video, photo, new])
exclude([new])
check("new version offers excluded screenshots too", (3, [new, negative, old]), pending(2))
submit(2, [(new, "instagram"), (old, "reddit")], 2)
submit(1, [(new, None)], 0)
submit(2, [(old, None)], 0)
check("newer answer kept", "instagram", sql(f"""SELECT social FROM media_observations
    WHERE user_id='{owner}' AND sha256=(SELECT sha256 FROM assets WHERE id='{new}')"""))
album([video, photo, old])
exclude([new], False)
album([video, photo, old, new])
exclude([video, photo])
album([old, new])
check("older media types unchanged", prior, [c for c in cards() if c["key"] != "social"])
check("video remains in Videos", True, video in [i["assetID"].lower() for i in opened("video")["items"]])
call("/v1/curation/settings", {"enabled": False}, method="PUT")
check("off means no pending reads", (0, []), pending(3))
submit(3, [(new, "x")], 0)
album([])
exclude([photo], False)
album([photo])
call("/v1/curation/settings", {"enabled": True}, method="PUT")
album([photo, old, new])
submit(3, [(old, None)], 1)
album([photo, new])
exclude([new])
call("/v1/curation/data", method="DELETE", status=204)
album([photo])
check("both choices survive Delete AI Data", "2", sql("SELECT count(*) FROM social_exclusions"))
check("readings went with the observations", "0", sql("SELECT count(*) FROM media_observations WHERE social_version IS NOT NULL"))
exclude([video], False)
album([video, photo])
print(f"{checks} checks passed")
PY
