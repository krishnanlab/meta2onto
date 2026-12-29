#!/usr/bin/env bash

gcloud storage cp \
	gs://meta2onto-staging/disease_predictions.parquet \
	gs://meta2onto-staging/eval.parquet \
	gs://meta2onto-staging/positive_study_annotations.parquet \
	gs://meta2onto-staging/tissue_predictions.parquet \
	.
