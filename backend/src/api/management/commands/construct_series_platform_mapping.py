"""
Docstring for backend.src.api.management.commands.construct_series_platform_mapping
"""

from django.core.management.base import BaseCommand

from django.db import connection, transaction

from api.models import GEOSeriesToGEOPlatforms


class Command(BaseCommand):
    help = "Construct mapping between GEOSeries and their GEOPlatforms"

    def handle(self, *args, **options):
        self.stdout.write(
            "Starting construction of GEOSeries to GEOPlatform mapping..."
        )

        # Clear existing mappings
        GEOSeriesToGEOPlatforms.objects.all().delete()

        # a sample can belong to several series, so join on each entry of its
        # series_set rather than on series_id, which is a delimited list.
        # (series_set must be populated first; see
        # services/postgres/scripts/resources/backfill_derived.sql)
        copy_sql = """
        INSERT INTO api_geoseriestogeoplatforms (gse, platforms)
        SELECT series.gse, array_agg(DISTINCT platforms.gpl)
        FROM api_geosample AS samples
        CROSS JOIN LATERAL unnest(samples.series_set) AS sample_series(gse)
        INNER JOIN api_geoseries AS series ON series.gse = sample_series.gse
        INNER JOIN api_geoplatform AS platforms ON samples.gpl = platforms.gpl
        GROUP BY series.gse;
        """

        with transaction.atomic():
            with connection.cursor() as cursor:
                cursor.execute(copy_sql)

        self.stdout.write(
            self.style.SUCCESS(
                "Successfully constructed GEOSeries to GEOPlatform mapping."
            )
        )
