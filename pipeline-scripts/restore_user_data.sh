#!/usr/bin/env bash

# adds user data saved by save_user_data.sh to the database, e.g. after building
# it from scratch or loading it from a dump.
#
# usage: pipeline-scripts/restore_user_data.sh [FILE]
#
#   FILE   the file to restore (default: the latest one in user-data/)
#
# the stack's database must be running, with its studies already loaded.
#
# the database may already have user data, e.g. from a dump. the saved rows are
# merged into it, and are given new ids, since the old ones may be taken:
#   accounts   added, unless the username exists; existing accounts are kept as is
#   carts      added, with their items, unless they exist
#   feedback   added; if a user has feedback on the same study in both places,
#              the most recently updated one is kept
# cart items and feedback for studies that aren't in the database are skipped.
#
# either everything is restored or, on an error, nothing is. restoring the same
# file twice is harmless.
#
# this script is intended to be run from the host machine, not inside a container

set -euo pipefail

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
if [ -z "${FILE}" ]; then
    # the names have timestamps, so the last one is the latest
    for f in "${PWD}"/user-data/user_data_*.jsonl; do FILE="$f"; done
    [ -f "${FILE}" ] || die "there are no saved files in user-data/"
fi
[ -f "${FILE}" ] || die "${FILE} doesn't exist"

# "healthy" also means that it's not still loading a dump
[ "$( docker compose -f docker-compose.yml ps --format '{{.Health}}' db )" = "healthy" ] \
    || die "the database isn't running, or isn't ready yet; start the stack first"

echo "* Restoring user data from ${FILE}..."

{
    cat <<'SQL'
\set QUIET on
\pset tuples_only on
\pset format unaligned
SET client_min_messages = warning;
BEGIN;
CREATE TEMP TABLE saved (line jsonb) ON COMMIT DROP;
-- JSON never contains these control characters, so each line is read as is
COPY saved FROM STDIN WITH (FORMAT csv, DELIMITER E'\x02', QUOTE E'\x01');
SQL
    cat "${FILE}"
    printf '\\.\n'
    cat <<'SQL'
CREATE TEMP TABLE report (n serial, message text) ON COMMIT DROP;

DO $$
DECLARE
    tbl text;
    cols text;
    skip text;
    series_col text;
    on_conflict text;
    total bigint;
    missing bigint;
    added bigint;
BEGIN
    IF (SELECT (line->>'rows')::bigint FROM saved WHERE line ? 'rows')
        IS DISTINCT FROM (SELECT count(*) FROM saved WHERE line ? 'table')
    THEN
        RAISE EXCEPTION 'the file is incomplete, or is not from save_user_data.sh';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.api_geoseries) THEN
        RAISE EXCEPTION 'the database has no studies yet; build it or load a dump first';
    END IF;

    -- carts have to come before their items
    FOREACH tbl IN ARRAY ARRAY['auth_user', 'api_cart', 'api_cartitem', 'api_feedback'] LOOP
        SELECT count(*) INTO total FROM saved WHERE line->>'table' = tbl;
        CONTINUE WHEN total = 0;

        -- only use columns that were saved, so that any newer ones get their
        -- defaults. leave out numeric ids, so that new ones are assigned; a
        -- cart's id is a UUID that's part of its link, so that one is kept
        SELECT string_agg(quote_ident(column_name), ', ') INTO cols
        FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = tbl
            AND (column_name <> 'id' OR tbl = 'api_cart')
            AND column_name IN (
                SELECT DISTINCT jsonb_object_keys(line->'row') FROM saved WHERE line->>'table' = tbl
            );

        -- "skip" matches rows (r) that are already in the table (t)
        series_col := NULL;
        on_conflict := '';
        CASE tbl
            WHEN 'auth_user' THEN
                skip := 't.username = r.username';
            WHEN 'api_cart' THEN
                skip := 't.id = r.id';
            WHEN 'api_cartitem' THEN
                series_col := 'series_id';
                skip := '(t.cart_id, t.series_id, t.added_at, t.search, t.term)
                    IS NOT DISTINCT FROM (r.cart_id, r.series_id, r.added_at, r.search, r.term)';
            WHEN 'api_feedback' THEN
                series_col := 'series_id_id';
                skip := '(t.series_id_id, t.user_id, t.created_at, t.updated_at)
                    IS NOT DISTINCT FROM (r.series_id_id, r.user_id, r.created_at, r.updated_at)';
                on_conflict := format(
                    'ON CONFLICT (series_id_id, user_id) DO UPDATE SET (%s) = ROW(%s)
                    WHERE EXCLUDED.updated_at > t.updated_at',
                    cols, 'EXCLUDED.' || replace(cols, ', ', ', EXCLUDED.')
                );
        END CASE;

        missing := 0;
        IF series_col IS NOT NULL THEN
            EXECUTE format(
                'DELETE FROM saved WHERE line->>''table'' = %L AND line->''row''->>%L IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM public.api_geoseries s WHERE s.gse = line->''row''->>%L)',
                tbl, series_col, series_col
            );
            GET DIAGNOSTICS missing = ROW_COUNT;
        END IF;

        EXECUTE format(
            'INSERT INTO public.%1$I AS t (%2$s)
            SELECT %3$s FROM saved, jsonb_populate_record(NULL::public.%1$I, line->''row'') AS r
            WHERE line->>''table'' = %1$L AND NOT EXISTS (SELECT 1 FROM public.%1$I t WHERE %4$s)
            %5$s',
            tbl, cols, 'r.' || replace(cols, ', ', ', r.'), skip, on_conflict
        );
        GET DIAGNOSTICS added = ROW_COUNT;

        INSERT INTO report (message) VALUES (format(
            '  %s: %s of %s rows restored, %s already in the database, %s for studies not in the database',
            tbl, added, total, total - missing - added, missing
        ));
    END LOOP;
END
$$;

SELECT message FROM report ORDER BY n;
COMMIT;
SQL
} | docker compose -f docker-compose.yml exec -T db sh -c \
        'PGCLIENTENCODING=UTF8 exec psql -X -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1' \
    || die "couldn't restore the user data; the database hasn't been changed"

echo "* Restored user data"
