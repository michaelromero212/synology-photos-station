#!/bin/bash
# The nightly database backup in docker-compose.yml: one is made on the first
# start, it restores whole, a second look makes no other, a failed one leaves
# nothing behind and costs no older one, and only the newest are kept.
#
#   FRAMESTATION_TEST_DIR=/tmp/framestation-test ./Scripts/smoke-db-backup.sh
#
# Runs the script out of the compose file itself, so what's tested is what the
# NAS runs. With Docker (CI) it runs the real `db` and `backup` containers;
# without, as on this Mac, the script runs here against the local Postgres,
# which checks everything but the containers' own settings.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${FRAMESTATION_TEST_DIR:-/tmp/framestation-test}"
ROOT="$SCRATCH/db-backup"; rm -rf "$ROOT"; mkdir -p "$ROOT/backups"
ROOT=$(cd "$ROOT" && pwd -P); DIR="$ROOT/backups"
PASS=0; FAIL=0
ok(){ echo "  ✓ $1"; PASS=$((PASS+1)); }
bad(){ echo "  ✗ $1"; echo "      expected: $2"; echo "      actual:   $3"; FAIL=$((FAIL+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
# until_true <command...>: up to 60 seconds for it to succeed.
until_true(){ for _ in $(seq 1 120); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done; return 1; }

if [ -n "${GITHUB_ACTIONS:-}" ] && command -v docker >/dev/null; then
  export POSTGRES_PASSWORD=smoke FRAMESTATION_DATA="$ROOT"
  mkdir -p "$ROOT/pgdata"
  dc(){ docker compose -p framestation-backup-smoke -f "$HERE/docker-compose.yml" -f "$ROOT/fast.yml" "$@"; }
  printf 'services:\n  backup:\n    environment: { BACKUP_LOOK_SECONDS: "1", BACKUP_KEEP: "3" }\n' > "$ROOT/fast.yml"
  files(){ sudo ls "$DIR" | grep "$1"; }
  sh_in(){ sudo sh -c "cd '$DIR' && $1"; }
  sql(){ dc exec -T db psql -U framestation -d "$1" -tAqc "$2"; }
  # Without the database, when it's down: `up` would bring that back first.
  start(){ dc up -d ${DOWN:+--no-deps} backup >/dev/null 2>&1; }
  stop(){ dc stop backup >/dev/null 2>&1; }
  log(){ dc logs backup 2>&1; }
  restore(){ sudo cat "$DIR/$1" | dc exec -T db pg_restore -U framestation --no-owner -d "$2"; }
  mode(){ sudo stat -c %a "$1"; }
  DOWN=; break_db(){ DOWN=1; dc stop db >/dev/null 2>&1; }; mend_db(){ DOWN=; dc start db >/dev/null 2>&1; }
  trap 'dc down -v >/dev/null 2>&1; sudo rm -rf "$ROOT"' EXIT
  dc up -d db >/dev/null 2>&1 || { echo "the db container didn't start"; dc logs db; exit 1; }
  until_true sql framestation "SELECT 1"
  DB=framestation
  check "the database has room for its workers" "256M" "$(dc exec -T db df -h /dev/shm | awk 'NR==2{print $2}' | sed 's/\.0M/M/')"
else
  export PATH="/opt/homebrew/opt/postgresql@16/bin:/opt/homebrew/bin:$PATH"
  export PGHOST=127.0.0.1 PGPORT=55432 PGUSER=framestation
  DB=framestation_backup
  python3 - "$HERE/docker-compose.yml" > "$ROOT/backup.sh" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
block = text[text.index('\n  backup:\n'):text.index('\n  server:\n')]
script = re.search(r'    command:\n      - \|\n((?:        .*\n|\n)+)', block).group(1)
print(re.sub(r'^ {8}', '', script, flags=re.M).replace('$$', '$').replace('cd /backups', 'cd "$BACKUPS"'))
PY
  files(){ ls "$DIR" | grep "$1"; }
  sh_in(){ (cd "$DIR" && sh -c "$1"); }
  sql(){ psql -d "$1" -tAqc "$2"; }
  start(){ BACKUPS="$DIR" PGDATABASE=${BROKEN:-$DB} BACKUP_HOUR=$(date -u +%H) BACKUP_KEEP=3 BACKUP_LOOK_SECONDS=1 \
    sh "$ROOT/backup.sh" >> "$ROOT/log" 2>&1 & RUNNING=$!; }
  stop(){ kill "$RUNNING" 2>/dev/null; wait "$RUNNING" 2>/dev/null; }
  log(){ cat "$ROOT/log"; }
  restore(){ pg_restore --no-owner -d "$2" "$DIR/$1"; }
  mode(){ stat -f %Lp "$1"; }
  break_db(){ BROKEN=no_such_database; }; mend_db(){ BROKEN=; }
  RUNNING=
  trap 'stop; sql postgres "DROP DATABASE IF EXISTS $DB"; sql postgres "DROP DATABASE IF EXISTS ${DB}_restored"' EXIT
  sql postgres "DROP DATABASE IF EXISTS $DB"; sql postgres "DROP DATABASE IF EXISTS ${DB}_restored"
  sql postgres "CREATE DATABASE $DB"
fi
count(){ files '\.dump$' | wc -l | tr -d ' '; }
made(){ [ "$(count)" -ge "$1" ]; }

echo "The first night"
sql "$DB" "CREATE TABLE names (day date, name text); INSERT INTO names SELECT '2020-01-01'::date + i, 'Day ' || i FROM generate_series(1, 5000) i"
start; until_true made 1
check "one is made on the first start, whatever the hour" "1" "$(count)"
FIRST=$(files '\.dump$' | head -1)
check "the folder is private" "700" "$(mode "$DIR")"
check "and so is the backup" "600" "$(mode "$DIR/$FIRST")"
sleep 3
check "and no other while that one is fresh" "1" "$(count)"
check "with nothing half-made left" "" "$(files partial)"
check "the log says so" "1" "$(log | grep -c "backup: $FIRST")"

echo "It restores"
sql postgres "CREATE DATABASE ${DB}_restored"
restore "$FIRST" "${DB}_restored"
check "every row is there" "5000 Day 5000" "$(sql "${DB}_restored" "SELECT count(*) || ' ' || max(name) FILTER (WHERE day = '2020-01-01'::date + 5000) FROM names")"

echo "A bad night"
stop
# As though the last was made more than a day ago, and one was cut off.
sh_in "mv '$FIRST' nightly-2020-01-01-0800.dump && touch -t 202001010800 nightly-2020-01-01-0800.dump && touch nightly-2020-01-02-0800.partial"
break_db; start
failed(){ log | grep "backup: failed"; }; until_true failed
check "with no database it says it failed" "yes" "$(failed >/dev/null && echo yes)"
check "the older one is kept" "nightly-2020-01-01-0800.dump" "$(files '\.dump$')"
stop
check "and nothing half-made is" "" "$(files partial)"
mend_db; start; until_true made 2
check "the next look makes one" "2" "$(count)"

echo "Two weeks, not forever"
stop
sh_in "for d in 03 04 05 06; do cp nightly-2020-01-01-0800.dump nightly-2020-01-\$d-0800.dump; touch -t 202001\${d}0800 nightly-2020-01-\$d-0800.dump; done
  echo mine > pgdump-before-0052.sql.gz
  for f in nightly-*.dump; do case \$f in nightly-2020*) ;; *) rm \$f;; esac; done"
start; until_true sh -c "! ls '$DIR' 2>/dev/null | grep -q 2020-01-01"; until_true made 3; sleep 2
check "the newest are kept, here three" "3" "$(count)"
check "the oldest went" "nightly-2020-01-05-0800.dump nightly-2020-01-06-0800.dump" \
  "$(files '^nightly-2020' | tr '\n' ' ' | sed 's/ $//')"
check "and one taken by hand is never touched" "mine" "$(sh_in 'cat pgdump-before-0052.sql.gz')"
stop

echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
