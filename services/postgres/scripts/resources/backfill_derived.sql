-- fills the columns and materialized views that are derived from the GEO tables.
--
-- the migrations that introduced these (0044, 0048, 0053-0055) only populated
-- them from rows that existed at the time, so this must be run after every GEO
-- load (i.e., after load_omicidx_geo_duckdb.sh). it's safe to rerun.

\timing on

\echo '>>> api_geosample.series_set'
UPDATE api_geosample
SET series_set = array_remove(regexp_split_to_array(trim(series_id), '\s*;\s*'), '')
WHERE series_id IS NOT NULL;

\echo '>>> api_geoseries.samples_ct'
UPDATE api_geoseries g
SET samples_ct = COALESCE(c.n, 0)
FROM api_geoseries g2
LEFT JOIN (
    SELECT gse, count(*) AS n
    FROM (SELECT DISTINCT gsm, unnest(series_set) AS gse FROM api_geosample) x
    GROUP BY gse
) c ON c.gse = g2.gse
WHERE g.gse = g2.gse;

\echo '>>> materialized views'
REFRESH MATERIALIZED VIEW api_geoseries_organism;
REFRESH MATERIALIZED VIEW api_geoseries_technology;
REFRESH MATERIALIZED VIEW api_geoseries_platform;

ANALYZE;
