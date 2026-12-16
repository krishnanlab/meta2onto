import z from "zod";

export const statsSchema = z.object({
  tissues: z.number(),
  diseases: z.number(),
  studies: z.number(),
  samples: z.number(),
  species: z.number(),
  technologies: z.number(),
  feedback: z.number(),
});

export type Stats = z.infer<typeof statsSchema>;

export const ontologySchema = z.object({
  id: z.string(),
  type: z.string(),
  name: z.string(),
  description: z.string(),
  series: z.string(),
  performance: z.string(),
});

export type Ontology = z.infer<typeof ontologySchema>;

export const ontologiesSchema = z.array(ontologySchema);

export type Ontologies = z.infer<typeof ontologiesSchema>;

export const studySchema = z.object({
  id: z.string(),
  name: z.string(),
  description: z.string(),
  confidence: z.object({
    name: z.string(),
    value: z.number(),
  }),
  submitted_at: z.iso.date(),
  platform: z.array(z.string()),
  database: z.record(
    z.string(),
    z.object({
      url: z.string().trim().url().nullable().optional(),
      external_id: z.string().nullable().optional(),
    }),
  ),
  classification: z.string(),
  organisms: z.array(z.string()),
  sample_count: z.number(),
  keywords: z.array(z.string()),
  feedback: z.object({
    vote_count: z.number(),
    likes: z.number(),
    dislikes: z.number(),
  }),
});

export type Study = z.infer<typeof studySchema>;

export const studiesSchema = z.object({
  count: z.number(),
  results: z.array(studySchema),
  facets: z.record(
    z.string(),
    z.record(z.string(), z.union([z.number(), z.string()])),
  ),
  meta: z
    .object({
      type: z.string(),
      term: z.string(),
      name: z.string(),
      performance: z.string(),
    })
    .optional(),
});

export type Studies = z.infer<typeof studiesSchema>;

export const studyLookupSchema = studiesSchema.extend({
  results: z.array(studySchema.extend({ term: z.string() })),
});

export const sampleSchema = z
  .object({
    id: z.string(),
    type: z.string(),
    description: z.nullable(z.string()),
    submission_date: z.iso.date(),
    last_update_date: z.iso.date(),
  })
  .and(z.record(z.string(), z.unknown()));

export type Sample = z.infer<typeof sampleSchema>;

export const samplesSchema = z.object({
  count: z.number(),
  results: z.array(sampleSchema),
});

export type Samples = z.infer<typeof samplesSchema>;

export const cartSchema = z.object({
  id: z.string(),
  name: z.string(),
  studies: z.array(
    z.object({
      id: z.string(),
      added: z.string(),
      search: z.string(),
      term: z.string(),
    }),
  ),
});

export type Cart = z.infer<typeof cartSchema>;

export const feedbackSchema = z.object({
  rating: z.number().min(-1).max(1),
  qualities: z.array(z.string()),
  keywords: z.record(z.string(), z.string()),
  elaborate: z.string(),
});

export type Feedback = z.infer<typeof feedbackSchema>;

export const feedbacksSchema = z.record(z.string(), feedbackSchema);

export type Feedbacks = z.infer<typeof feedbacksSchema>;
