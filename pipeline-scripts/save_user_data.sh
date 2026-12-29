#!/usr/bin/env bash

# saves the data that can't be rebuilt from source data or a public dump (user
# accounts, carts, and feedback) to a file, for use with restore_user_data.sh.
#
# usage: pipeline-scripts/save_user_data.sh [FILE]
#
#   FILE   where to save; must not exist yet
#          (default: user-data/user_data_<timestamp>.jsonl in the repo)
#
# the stack's database must be running. nothing in it is changed. if there's no
# user data, no file is written.
#
# the file holds one JSON object per row. it has emails and password hashes, so
# it's only readable by you; don't share it or check it in. groups, permissions,
# login sessions, and the admin's history aren't saved.
#
# this script is intended to be run from the host machine, not inside a container

set -euo pipefail

TABLES="auth_user api_cart api_cartitem api_feedback"

die() { echo "Error: $*" >&2; exit 1; }

case "${1:-}" in
    -h|--help) sed -n '3,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    -*) die "unknown argument '$1' (see --help)" ;;
esac
[ "$#" -le 1 ] || die "expected at most one file (see --help)"
[ ! -f /.dockerenv ] || die "this script should be run from the host, not inside a container"

# a given path is relative to where we were called from, so resolve it before moving
FILE="${1:-}"
case "${FILE}" in ""|/*) ;; *) FILE="${PWD}/${FILE}" ;; esac
cd "$( dirname -- "${BASH_SOURCE[0]}" )/.."
FILE="${FILE:-${PWD}/user-data/user_data_$( date +%Y-%m-%d_%H%M%S ).jsonl}"
[ ! -e "${FILE}" ] || die "${FILE} already exists"

# "healthy" also means that it's not still loading a dump
[ "$( docker compose -f docker-compose.yml ps --format '{{.Health}}' db )" = "healthy" ] \
    || die "the database isn't running, or isn't ready yet; start the stack first"

query() {
    docker compose -f docker-compose.yml exec -T db sh -c \
        'PGCLIENTENCODING=UTF8 exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -qtAc "$1"' psql "$1" < /dev/null
}

# save everything in one statement, so that the tables are consistent with each
# other. the row count goes in too, so that a truncated file can be detected
ROWS="" COUNTS="0"
for table in ${TABLES}; do
    # an older database may not have all of the tables
    [ "$( query "SELECT to_regclass('public.${table}') IS NOT NULL" )" = "t" ] || continue
    ROWS="${ROWS} UNION ALL SELECT json_build_object('table', '${table}', 'row', row_to_json(t))::text FROM public.${table} t"
    COUNTS="${COUNTS} + (SELECT count(*) FROM public.${table})"
done

mkdir -p "$( dirname -- "${FILE}" )"
( umask 077; query "SELECT json_build_object('rows', ${COUNTS})::text ${ROWS}" > "${FILE}.partial" ) \
    || die "couldn't save the user data"

TOTAL=$( sed -n 's/^{"rows" : \([0-9]*\)}$/\1/p' "${FILE}.partial" )
[ -n "${TOTAL}" ] && [ "$( wc -l < "${FILE}.partial" )" -eq "$(( TOTAL + 1 ))" ] \
    || die "${FILE}.partial is incomplete"

if [ "${TOTAL}" = 0 ]; then
    rm -f "${FILE}.partial"
    echo "* No user data to save"
    exit 0
fi

mv "${FILE}.partial" "${FILE}"
for table in ${TABLES}; do
    echo "  ${table}: $( grep -c "^{\"table\" : \"${table}\"" "${FILE}" || true ) rows"
done
echo "* Saved user data to ${FILE}"
