#!/usr/bin/env bash
#
# Back up the journal's Postgres database, prove the backup restores, and
# count what the journal table holds.
#
# Usage:
#   DATABASE_URL=... ./scripts/journal-db.sh backup FILE   # Write a backup
#   DATABASE_URL=... ./scripts/journal-db.sh verify FILE   # Restore and compare
#   DATABASE_URL=... ./scripts/journal-db.sh count         # Count journal rows
#
# The address comes only from DATABASE_URL, because an argument would show in
# the process list. The script never prints the address, a password or a row,
# and every connection to that database is read-only.
#
# `verify` restores into a private Postgres that it starts in a temporary
# folder, reachable only through a local socket, and deletes afterwards.
#
# Set PG_BIN to the folder that holds pg_dump, initdb and the rest when they
# are not on PATH.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SAMPLE_ROWS="$SCRIPT_DIR/../backend/tools/data/journal.csv"
SCRATCH_DB="restored"
WORK_DIR=""
PARTIAL=""
SERVER_STARTED=false

usage() {
    echo "Usage: DATABASE_URL=... $0 backup FILE | verify FILE | count" >&2
    exit 2
}

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

cleanup() {
    if [ -n "$PARTIAL" ]; then
        rm -f "$PARTIAL"
    fi
    if [ "$SERVER_STARTED" = true ]; then
        pg_ctl -D "$WORK_DIR/data" -m immediate -w stop >/dev/null 2>&1 || true
    fi
    if [ -n "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}

make_work_dir() {
    # Under /tmp by name: a socket path has to stay under about 100 characters,
    # and macOS's own temporary folder is too long.
    WORK_DIR="$(mktemp -d /tmp/journal-db.XXXXXX)"
    trap cleanup EXIT
}

require_tools() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 ||
            fail "$tool not found. Install Postgres 16 or newer, or set PG_BIN."
    done
}

# Turn DATABASE_URL into the PG* variables that every Postgres tool reads, so
# that no tool is ever handed the address as an argument.
source_settings() {
    python3 - <<'PY'
import os
import shlex
import sys
from urllib.parse import parse_qsl, unquote, urlsplit

OPTIONS = {
    "sslmode": "PGSSLMODE",
    "sslrootcert": "PGSSLROOTCERT",
    "channel_binding": "PGCHANNELBINDING",
    "connect_timeout": "PGCONNECT_TIMEOUT",
}
ENCRYPTED = ("require", "verify-ca", "verify-full")


def stop(message: str) -> None:
    sys.exit(f"ERROR: {message}")


url = os.environ.get("DATABASE_URL", "")
if not url:
    stop("DATABASE_URL is not set.")
try:
    parts = urlsplit(url)
    port = parts.port
except ValueError:
    stop("DATABASE_URL is not a valid address.")
if parts.scheme.split("+")[0] not in ("postgres", "postgresql"):
    stop("DATABASE_URL is not a Postgres address.")

host = unquote(parts.hostname or "")
is_local = host.startswith("/") or host in ("localhost", "127.0.0.1", "::1")
settings = {
    "PGHOST": host,
    "PGPORT": str(port or ""),
    "PGUSER": unquote(parts.username or ""),
    "PGPASSWORD": unquote(parts.password or ""),
    "PGDATABASE": unquote(parts.path.lstrip("/")),
    # Postgres's tools would otherwise fall back to an unencrypted connection.
    "PGSSLMODE": "" if is_local else "require",
}
for name, value in parse_qsl(parts.query):
    if name not in OPTIONS:
        stop("DATABASE_URL has an option this script does not know.")
    settings[OPTIONS[name]] = value
if not is_local and settings["PGSSLMODE"] not in ENCRYPTED:
    stop("DATABASE_URL must ask for an encrypted connection.")
if not settings["PGHOST"] or not settings["PGDATABASE"]:
    stop("DATABASE_URL must name a host and a database.")
for name, value in settings.items():
    if value:
        print(f"export {name}={shlex.quote(value)}")
PY
}

# Run a command against the source database. Its connection is read-only, and
# its error output stays out of sight because Postgres puts the host in it.
on_source() {
    (
        eval "$SOURCE_SETTINGS"
        export PGOPTIONS="-c default_transaction_read_only=on"
        "$@" 2>"$WORK_DIR/source-errors"
    )
}

on_scratch() {
    PGHOST="$WORK_DIR" PGUSER=scratch PGDATABASE="$SCRATCH_DB" "$@"
}

# Say why the source refused, without repeating what Postgres printed.
source_failure() {
    local errors="$WORK_DIR/source-errors"
    if grep -q "server version mismatch" "$errors"; then
        fail "pg_dump is older than the database. Use a newer Postgres's tools."
    elif grep -q "authentication failed" "$errors"; then
        fail "the database refused the name or password in DATABASE_URL."
    elif grep -q "does not support SSL" "$errors"; then
        fail "the database does not offer an encrypted connection."
    elif grep -Eq "connection to server|could not translate" "$errors"; then
        fail "could not connect to the database in DATABASE_URL."
    fi
    fail "$1"
}

run_sql() {
    psql --no-psqlrc --quiet --tuples-only --no-align --field-separator=' ' \
        --no-password --set=ON_ERROR_STOP=1
}

# One line per table: row count, checksum, and the name last, because a name can
# hold spaces. The checksum is an md5 over
# the md5 of every row as text, sorted, so it does not depend on the order in
# which either server keeps or sorts its rows.
fingerprints() {
    cat <<'SQL'
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL TimeZone = 'UTC';
SET LOCAL DateStyle = 'ISO';
SET LOCAL IntervalStyle = 'postgres';
SET LOCAL extra_float_digits = 1;
SET LOCAL bytea_output = 'hex';
SELECT format(
    $query$
    SELECT count(*), md5(coalesce(
        string_agg(fingerprint, '' ORDER BY fingerprint COLLATE "C"), ''
    )), %L FROM (SELECT md5(source::text) AS fingerprint FROM ONLY %I.%I AS source) AS f
    $query$,
    CASE WHEN n.nspname = 'public' THEN format('%I', c.relname)
         ELSE format('%I.%I', n.nspname, c.relname) END,
    n.nspname, c.relname
)
FROM pg_class AS c
JOIN pg_namespace AS n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND n.nspname <> 'information_schema'
  AND n.nspname NOT LIKE 'pg\_%'
ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C"
\gexec
COMMIT;
SQL
}

backup() {
    local file="$1"
    require_tools pg_dump
    [ ! -e "$file" ] || fail "$file already exists. Choose a new name."
    [ -d "$(dirname "$file")" ] || fail "the folder for $file does not exist."
    # mktemp makes a file that only its owner can read.
    PARTIAL="$(mktemp "$file.partial.XXXXXX")"
    on_source pg_dump --format=custom --no-password >"$PARTIAL" ||
        source_failure "the backup failed, and no file was written."
    # A hard link refuses to replace a file that appeared in the meantime. Some
    # drives have no hard links, and mv -n leaves an existing file alone too.
    ln "$PARTIAL" "$file" 2>/dev/null || mv -n "$PARTIAL" "$file" 2>/dev/null || true
    if [ ! -e "$file" ]; then
        fail "could not write $file."
    elif [ -e "$PARTIAL" ] && [ ! "$PARTIAL" -ef "$file" ]; then
        fail "$file already exists. Choose a new name."
    fi
    echo "OK: backup written to $file. Run verify before you rely on it."
}

start_scratch_server() {
    [ "$(id -u)" -ne 0 ] || fail "verify can't run as root, because Postgres won't."
    initdb --pgdata="$WORK_DIR/data" --username=scratch --auth=trust \
        --encoding=UTF8 --locale=C --no-sync >"$WORK_DIR/server-log" 2>&1 ||
        fail "could not create the temporary database."
    # Set first, so that being interrupted while it starts still stops it.
    SERVER_STARTED=true
    # Without a locale set, Postgres on a Mac can refuse to start.
    LC_ALL=C pg_ctl -D "$WORK_DIR/data" -l "$WORK_DIR/server-log" -w \
        -o "-c listen_addresses='' -c unix_socket_directories='$WORK_DIR' -c fsync=off" \
        start >/dev/null 2>&1 || fail "could not start the temporary database."
    PGHOST="$WORK_DIR" PGUSER=scratch createdb --maintenance-db=postgres "$SCRATCH_DB"
}

# Print both sides table by table, and fail when anything differs.
compare() {
    awk '
        { count = $1; checksum = $2 "x"; sub(/^[^ ]+ [^ ]+ /, ""); name = $0 }
        !(name in seen) { seen[name] = 1; names[++n] = name }
        NR == FNR { rows[name] = count; sum[name] = checksum; next }
        { copied[name] = count; copied_sum[name] = checksum }
        END {
            for (i = 1; i <= n; i++) {
                t = names[i]
                left = (t in rows) ? rows[t] : "missing"
                right = (t in copied) ? copied[t] : "missing"
                same = left == right && sum[t] == copied_sum[t]
                if (!same) bad = 1
                verdict = same ? "checksum match" : "NO MATCH"
                relation = left == right ? "=" : "vs"
                printf "%-24s rows %s %s %s   %s\n", t, left, relation, right, verdict
            }
            exit (n == 0 || bad)
        }
    ' "$1" "$2"
}

verify() {
    local file="$1"
    require_tools psql pg_restore initdb pg_ctl createdb
    [ -f "$file" ] || fail "$file does not exist."
    start_scratch_server
    on_scratch pg_restore --exit-on-error --no-owner --no-acl \
        --dbname="$SCRATCH_DB" "$file" >/dev/null 2>&1 ||
        fail "the backup does not restore."
    fingerprints | on_source run_sql >"$WORK_DIR/source" ||
        source_failure "could not read the database."
    fingerprints | on_scratch run_sql >"$WORK_DIR/copy" 2>/dev/null ||
        fail "could not read the restored copy."
    compare "$WORK_DIR/source" "$WORK_DIR/copy" ||
        fail "the backup does not match the database. If the database changed since the backup, make a new one."
    echo "OK: the backup restores and matches"
}

# The sample rows that ship with the server, as an SQL VALUES list.
sample_values() {
    python3 - "$SAMPLE_ROWS" <<'PY'
import csv
import sys
from datetime import datetime

with open(sys.argv[1], newline="", encoding="utf-8-sig") as handle:
    rows = [
        (
            int(row["user_id"]),
            datetime.fromisoformat(row["created_at"].replace("Z", "+00:00")),
            int(row["curriculum_id"]),
        )
        for row in csv.DictReader(handle)
    ]
print(
    ", ".join(
        f"({user}, timestamptz '{at.isoformat()}', {feeling})"
        for user, at, feeling in rows
    )
)
PY
}

count() {
    local samples
    require_tools psql
    samples="$(sample_values)"
    on_source run_sql <<SQL || source_failure "could not read the journal table."
BEGIN TRANSACTION READ ONLY;
SET LOCAL TimeZone = 'UTC';
WITH sample (user_id, created_at, curriculum_id) AS (VALUES $samples),
marked AS (
    SELECT user_id, created_at,
        coalesce(
            (user_id, created_at, curriculum_id) IN (SELECT * FROM sample), false
        ) AS is_sample
    FROM journal
),
report (position, line) AS (
    SELECT 0, format('journal: %s rows, %s different numbers, %s sample rows',
        count(*), count(DISTINCT user_id), count(*) FILTER (WHERE is_sample))
    FROM marked
    UNION ALL
    SELECT row_number() OVER (ORDER BY user_id),
        format('number %s: %s rows, %s to %s%s',
            user_id, count(*),
            to_char(min(created_at), 'YYYY-MM-DD'),
            to_char(max(created_at), 'YYYY-MM-DD'),
            CASE WHEN bool_and(is_sample) THEN ' (samples only)' ELSE '' END)
    FROM marked GROUP BY user_id
)
SELECT line FROM report ORDER BY position;
COMMIT;
SQL
}

if [ -n "${PG_BIN:-}" ]; then
    PATH="$PG_BIN:$PATH"
fi
# Settings meant for another database must not reach either server.
for name in $(compgen -e PG); do
    unset "$name"
done

case "${1:-}" in
    backup | verify) [ $# -eq 2 ] && [ "${2#-}" = "$2" ] || usage ;;
    count) [ $# -eq 1 ] || usage ;;
    *) usage ;;
esac

require_tools python3
SOURCE_SETTINGS="$(source_settings)"
make_work_dir
"$@"
