#!/usr/bin/env bash

# builds the Meta2Onto database from its source data, rather than from a dump.
# (to load a dump instead, see run_stack.sh or db-exports/host_load_db.sh)
#
# usage: ./build_db.sh [--from STEP] [--allow-existing]
#                      [--no-save-user-data] [--no-restore-user-data]
#
# WARNING: a full build first deletes the existing database, without asking.
# carts, feedback, and user accounts can't be rebuilt from the source data, so by
# default they're saved to user-data/user_data_<timestamp>.sql beforehand, and
# loaded into the new database at the end of the build.
#
#   --from STEP        resume at the given step, e.g. after fixing a failure;
#                      keeps the existing database
#   --allow-existing   run every step, but keep the existing database; source
#                      tables are updated or replaced in place
#   --[no-]save-user-data      save user data before deleting the database
#                              (default: save). with --no-save-user-data, any
#                              user data in the database is lost for good
#   --[no-]restore-user-data   load saved user data once the build is complete
#                              (default: restore). this includes data saved by
#                              an earlier build that didn't finish
#
# steps, in order:
#   migrate       create the schema
#   geo           load GEO platforms, series, samples from OmicIDX (downloads ~2.7GB)
#   derived       fill columns and materialized views derived from the GEO tables
#   searchterms   bulk-load disease and tissue predictions
#   annotations   load ontology term ratings and positive study annotations
#   ontology      load ontology terms and synonyms
#   databases     load links from series to other databases
#   summaries     compute platform mapping, facets, and site statistics
#
# every step can be rerun. the old database is only deleted once the input files
# have been found and the images built. deleting it stops the whole stack.
#
# this script is intended to be run from the host machine, not inside a container

set -euo pipefail

STEPS="migrate geo derived searchterms annotations ontology databases summaries"

die() { echo "Error: $*" >&2; exit 1; }

# ================================================================
# == arguments, preflight checks
# ================================================================

FROM_STEP=""
ALLOW_EXISTING=0
SAVE_USER_DATA=1
RESTORE_USER_DATA=1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --from) FROM_STEP="${2:-}"; [ -n "${FROM_STEP}" ] || die "--from needs a step name"; shift 2 ;;
        --allow-existing) ALLOW_EXISTING=1; shift ;;
        --save-user-data) SAVE_USER_DATA=1; shift ;;
        --no-save-user-data) SAVE_USER_DATA=0; shift ;;
        --restore-user-data) RESTORE_USER_DATA=1; shift ;;
        --no-restore-user-data) RESTORE_USER_DATA=0; shift ;;
        -h|--help) sed -n '3,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) die "unknown argument '$1' (see --help)" ;;
    esac
done

if [ -n "${FROM_STEP}" ]; then
    case " ${STEPS} " in
        *" ${FROM_STEP} "*) ;;
        *) die "unknown step '${FROM_STEP}'; expected one of: ${STEPS}" ;;
    esac
fi

[ ! -f /.dockerenv ] || die "this script should be run from the host, not inside a container"

cd "$( dirname -- "${BASH_SOURCE[0]}" )"

[ -f .env ] || die ".env not found; run ./run_stack.sh once to create it, or copy .env.TEMPLATE and fill in the secrets"

MISSING=0
for f in \
    search_tables/disease_predictions.parquet \
    search_tables/tissue_predictions.parquet \
    search_tables/eval.parquet \
    search_tables/positive_study_annotations.parquet \
    ontology_search.duckdb \
    geo_metadata/ids__level-series.parquet \
    geo_metadata/geo_series.parquet
do
    [ -s "data/$f" ] || { echo "Missing input: data/$f" >&2; MISSING=1; }
done
for db in archs4 recount3 refinebio; do
    compgen -G "data/expression_db_references/${db}_*" > /dev/null \
        || { echo "Missing input: data/expression_db_references/${db}_*" >&2; MISSING=1; }
done
[ "${MISSING}" = 0 ] || die "add the missing files above, then rerun
  (ontology_search.duckdb comes from the meta-hq repo, at data/ontology/)"

# ================================================================
# == helpers
# ================================================================

compose() {
    docker compose -f docker-compose.yml -f compose-envs/docker-compose.build-db.yml "$@"
}

# runs psql in the db container; SQL can be piped in or given with -c
db_psql() {
    compose exec -T db sh -c 'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 "$@"' psql "$@"
}

sql_value() { db_psql -qtAc "$1" < /dev/null; }

manage() { compose run --rm -T -w /app/src backend python manage.py "$@" < /dev/null; }

require_rows() {
    local table
    for table in "$@"; do
        [ "$( sql_value "SELECT EXISTS (SELECT 1 FROM ${table})" )" = "t" ] \
            || die "${table} is empty after loading; see the output above"
    done
}

# tables that can't be rebuilt from the source data. permissions and groups are
# left out, since they refer to ids that can differ in a new database
USER_TABLES="auth_user api_cart api_cartitem api_feedback"
# lists saved files that haven't been restored yet, one per line, so that a build
# that's interrupted and then resumed or restarted still restores them
PENDING_FILE="user-data/pending_restore"

# saves USER_TABLES from the existing database, if there is one, to a file in
# user-data/. exits on any failure, so that the database isn't deleted after it.
save_user_data() {
    local volume table rows total=0 args=() file

    # don't start the db without a volume, since that'd just create an empty one
    volume=$( compose config | sed -n '/^volumes:/,/^[^ v]/s/^    name: //p' )
    [ -n "${volume}" ] || die "couldn't determine the name of the database volume"
    if [ -z "$( docker volume ls -q --filter "name=^${volume}\$" )" ]; then
        echo "* No existing database, so no user data to save"
        return
    fi

    # stop the app first, so that nothing is written after we've saved the data
    compose stop frontend backend
    compose up -d --wait db

    for table in ${USER_TABLES}; do
        [ "$( sql_value "SELECT to_regclass('public.${table}') IS NOT NULL" )" = "t" ] || continue
        rows=$( sql_value "SELECT count(*) FROM public.${table}" )
        echo "  ${table}: ${rows} rows"
        total=$(( total + rows ))
        args+=( -t "public.${table}" )
    done
    if [ "${total}" = 0 ]; then
        echo "* No user data to save"
        return
    fi

    # one INSERT per row, so that when restoring, a row that refers to a series
    # that no longer exists is skipped without losing the others.
    # the file has emails and password hashes, so make it readable only by us
    mkdir -p user-data
    file="user-data/user_data_$( date +%Y-%m-%d_%H%M%S ).sql"
    ( umask 077; compose exec -T db sh -c \
        'exec pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --data-only --column-inserts --on-conflict-do-nothing "$@"' \
        pg_dump "${args[@]}" < /dev/null > "${file}.partial" ) \
        || die "couldn't save the user data; the database hasn't been deleted"
    [ "$( grep -c '^INSERT INTO ' "${file}.partial" )" -ge "${total}" ] \
        || die "${file}.partial is missing rows; the database hasn't been deleted"
    mv "${file}.partial" "${file}"
    echo "${file}" >> "${PENDING_FILE}"
    echo "* Saved user data to ${file}"
}

print_restore_command() {
    echo "  docker compose exec -T db sh -c 'psql -q -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\"' < $1"
}

# loads every pending file, oldest first. rows that refer to a series that isn't
# in the new database are skipped; any other error stops the script
restore_user_data() {
    local file log missing existing
    while [ -s "${PENDING_FILE}" ]; do
        file=$( head -n 1 "${PENDING_FILE}" )
        [ -f "${file}" ] || die "${file} is listed in ${PENDING_FILE}, but doesn't exist; remove that line to skip it"
        log="${file%.sql}.restore.log"

        echo "* Restoring user data from ${file}..."
        if ! ( umask 077; compose exec -T db sh -c 'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
                < "${file}" > "${log}" 2>&1 ) \
            || [ "$( grep 'ERROR: ' "${log}" | grep -cv 'violates foreign key constraint' )" != 0 ]
        then
            echo "* The database is built, but its user data wasn't fully restored. See ${log}, then retry with:" >&2
            print_restore_command "${file}" >&2
            exit 1
        fi

        # psql prints "INSERT 0 0" for a row whose id or unique key is already taken
        missing=$( grep -c 'ERROR: ' "${log}" || true )
        existing=$( grep -c '^INSERT 0 0' "${log}" || true )
        echo "* Restored $( grep -c '^INSERT 0 1' "${log}" || true ) rows of user data"
        [ "${missing}" = 0 ] || echo "  skipped ${missing} rows for series that aren't in the new database"
        [ "${existing}" = 0 ] || echo "  skipped ${existing} rows that conflict with ones already in the new database"
        if [ "${missing}" = 0 ] && [ "${existing}" = 0 ]; then rm -f "${log}"; else echo "  (see ${log})"; fi

        # done with this file, so take it off the list
        sed 1d "${PENDING_FILE}" > "${PENDING_FILE}.tmp"
        mv "${PENDING_FILE}.tmp" "${PENDING_FILE}"
    done
    rm -f "${PENDING_FILE}"
}

# ================================================================
# == steps
# ================================================================

step_migrate() { manage migrate; }

step_geo() {
    compose exec -T -w /opt/scripts db ./load_omicidx_geo_duckdb.sh < /dev/null
    require_rows api_geoplatform api_geoseries api_geosample
}

step_derived() {
    db_psql < services/postgres/scripts/resources/backfill_derived.sql
    require_rows api_geoseries_organism api_geoseries_technology api_geoseries_platform
}

step_searchterms() {
    compose exec -T db sh -c 'PGDB="$POSTGRES_DB" PGUSER="$POSTGRES_USER" exec /opt/scripts/load_searchterms_parquet.sh /data/search_tables' < /dev/null

    # the loader carries on after a failed COPY, so compare the row counts
    local expected loaded
    expected=$( compose exec -T db duckdb -csv -noheader -c \
        "SELECT count(*) FROM read_parquet(['/data/search_tables/disease_predictions.parquet', '/data/search_tables/tissue_predictions.parquet'])" \
        < /dev/null | tr -d '\r' )
    loaded=$( sql_value "SELECT count(*) FROM api_searchterm" )
    [ "${expected}" = "${loaded}" ] || die "expected ${expected} search terms, but loaded ${loaded}"
}

step_annotations() {
    # not using --clear-existing here, since it'd also clear the search terms
    sql_value "TRUNCATE api_ontologytermrating, api_positivestudyannotation RESTART IDENTITY"
    manage import_search_parquet --root /data/search_tables --skip-disease-terms --skip-tissue-terms
    require_rows api_ontologytermrating api_positivestudyannotation
}

step_ontology() {
    manage import_ontology_search_duckdb --root /data --clear-existing
    require_rows api_ontologyterms api_ontologysynonyms
}

step_databases() {
    manage import_series_databases --root /data/geo_metadata --clear-existing
    manage import_external_db_refs --root /data/expression_db_references --clear-existing
    # facets are named after these databases, so normalize before computing them
    manage normalize_database_names
    require_rows api_geoseriesdatabase api_externaldbrefs
}

step_summaries() {
    manage construct_series_platform_mapping
    manage compute_global_facets
    manage populate_site_statistics
    require_rows api_geoseriestogeoplatforms api_facetentry api_sitestatistic
}

# ================================================================
# == run
# ================================================================

echo "* Building images..."
compose build db backend

PURGE=0
if [ -z "${FROM_STEP}" ] && [ "${ALLOW_EXISTING}" = 0 ]; then PURGE=1; fi

if [ "${PURGE}" = 1 ]; then
    if [ "${SAVE_USER_DATA}" = 1 ]; then
        echo "* Saving user data from the existing database..."
        save_user_data
    else
        echo "* Not saving user data, since --no-save-user-data was given"
    fi

    # postgres_data is the only named volume in these compose files; bind mounts
    # (./data, ./db-exports) aren't affected
    echo "* Stopping the stack and deleting the existing database..."
    compose down --volumes
fi

echo "* Starting the database..."
compose up -d --wait db memcached

# `down` can leave a volume behind if something else is using it, so make sure
# that we're really starting from an empty database
if [ "${PURGE}" = 1 ] && [ "$( sql_value "SELECT to_regclass('public.django_migrations') IS NOT NULL" )" = "t" ]; then
    die "the old database is still there; is another container using its volume?"
fi

STARTED=0
[ -n "${FROM_STEP}" ] || STARTED=1

for step in ${STEPS}; do
    [ "${step}" != "${FROM_STEP}" ] || STARTED=1
    [ "${STARTED}" = 1 ] || continue

    echo "* === ${step} (started $( date +%H:%M:%S )) ==="
    trap 'echo "* Build failed in step: '"${step}"'. Resume with: ./build_db.sh --from '"${step}"'" >&2' EXIT
    "step_${step}"
done
trap - EXIT

if [ -s "${PENDING_FILE}" ]; then
    if [ "${RESTORE_USER_DATA}" = 1 ]; then
        restore_user_data
    else
        echo "* Not restoring user data, since --no-restore-user-data was given. To load it later, run:"
        while read -r file; do print_restore_command "${file}"; done < "${PENDING_FILE}"
        # the user has opted out, so don't restore it after some later build
        rm -f "${PENDING_FILE}"
    fi
fi

echo "* Database build complete. You can now start the stack with ./run_stack.sh"
