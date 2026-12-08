-- =====================================================================
-- Newscasa: coverage tracking over time
-- Topic tagging, a frozen benchmark set for comparing rubric versions,
-- and monthly summaries of where coverage sits on each axis (the
-- "mainstream band" that shows the window moving).
--
-- Runs after 20261205000000_initial_schema.sql.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Topics: a controlled list the scorer picks from (1-3 per item)
-- ---------------------------------------------------------------------
create table public.topics (
  id          uuid primary key default gen_random_uuid(),
  slug        text not null unique check (slug ~ '^[a-z0-9-]+$'),   -- e.g. 'immigration'
  name        text not null,                                         -- e.g. 'Immigration'
  parent_id   uuid references public.topics (id) on delete set null,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

create table public.content_topics (
  content_id  uuid not null references public.content (id) on delete cascade,
  topic_id    uuid not null references public.topics (id) on delete cascade,
  rubric_version text not null,             -- which scoring run assigned it
  primary key (content_id, topic_id)
);
create index content_topics_topic_idx on public.content_topics (topic_id);

-- ---------------------------------------------------------------------
-- Benchmark set: hand-scored articles, frozen as copies so they survive
-- even if the original content is removed. Every new rubric version
-- re-scores this set, which lets old and new scores be compared.
-- ---------------------------------------------------------------------
create table public.benchmark_articles (
  id            uuid primary key default gen_random_uuid(),
  country       char(2) not null default 'GB',
  outlet_name   text,
  title         text not null,
  body          text not null,                  -- the exact text that gets scored
  source_url    text,
  published_at  timestamptz,
  added_at      timestamptz not null default now(),
  retired_at    timestamptz                     -- set instead of deleting
);

create type public.benchmark_source as enum ('human', 'model');

create table public.benchmark_scores (
  id              bigint generated always as identity primary key,
  benchmark_id    uuid not null references public.benchmark_articles (id) on delete cascade,
  axis            public.score_axis not null,
  source          public.benchmark_source not null,
  scored_by       uuid references public.profiles (id),   -- human scores
  rubric_version  text,                                   -- model scores
  rubric_country  char(2) not null default 'GB',
  model           text,
  score           smallint check (score between -2 and 2),
  applicable      boolean not null,
  confidence      public.confidence,
  reason          text,
  created_at      timestamptz not null default now(),
  constraint benchmark_score_matches check (applicable = (score is not null)),
  constraint benchmark_source_fields check (
    (source = 'human' and scored_by is not null and rubric_version is null) or
    (source = 'model' and rubric_version is not null and model is not null)
  )
);
create unique index benchmark_one_model_run
  on public.benchmark_scores (benchmark_id, axis, rubric_version, rubric_country) where source = 'model';
create unique index benchmark_one_human_score
  on public.benchmark_scores (benchmark_id, axis, scored_by) where source = 'human';

-- ---------------------------------------------------------------------
-- Monthly coverage summaries
-- One row per month, country, axis, rubric version and slice:
--   slice = 'all'    -> all outlet coverage
--   slice = 'topic'  -> one topic (topic_id set)
--   slice = 'outlet' -> one outlet (outlet_id set)
-- p10-p90 is the "mainstream band"; its movement over months is the
-- window moving. outlet_weighted_mean gives each outlet equal weight,
-- so a prolific outlet doesn't drag the average.
-- ---------------------------------------------------------------------
create table public.coverage_monthly (
  id                    bigint generated always as identity primary key,
  month                 date not null check (month = date_trunc('month', month)::date),
  country               char(2) not null,
  axis                  public.score_axis not null,
  rubric_version        text not null,
  slice                 text not null check (slice in ('all', 'topic', 'outlet')),
  topic_id              uuid references public.topics (id) on delete cascade,
  outlet_id             uuid references public.outlets (id) on delete cascade,
  n_items               int not null,
  n_outlets             int not null,
  mean                  numeric(4, 3),
  outlet_weighted_mean  numeric(4, 3),
  stddev                numeric(4, 3),
  p10                   numeric(4, 3),
  p50                   numeric(4, 3),
  p90                   numeric(4, 3),
  share_not_applicable  numeric(4, 3),
  computed_at           timestamptz not null default now(),
  constraint slice_fields check (
    (slice = 'all'    and topic_id is null     and outlet_id is null) or
    (slice = 'topic'  and topic_id is not null and outlet_id is null) or
    (slice = 'outlet' and topic_id is null     and outlet_id is not null)
  )
);
create unique index coverage_monthly_unique on public.coverage_monthly
  (month, country, axis, rubric_version, slice,
   coalesce(topic_id, '00000000-0000-0000-0000-000000000000'::uuid),
   coalesce(outlet_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index coverage_monthly_lookup on public.coverage_monthly (country, axis, slice, month);

-- Recompute one month's summaries for one rubric version.
-- Uses published outlet articles only (user articles are a different
-- population and would blur the media picture). Safe to re-run.
create or replace function public.refresh_coverage_monthly(p_month date, p_rubric_version text)
returns int
language plpgsql security definer set search_path = ''
as $$
declare
  m_start date := date_trunc('month', p_month)::date;
  m_end   date := (date_trunc('month', p_month) + interval '1 month')::date;
  inserted int;
begin
  delete from public.coverage_monthly
  where month = m_start and rubric_version = p_rubric_version;

  with base as (
    select c.id as content_id, c.country, c.outlet_id as src_outlet, s.axis, s.score, s.applicable
    from public.content c
    join public.scores s on s.content_id = c.id and s.rubric_version = p_rubric_version
    where c.kind = 'outlet_article'
      and c.status = 'published'
      and c.published_at >= m_start and c.published_at < m_end
  ),
  sliced as (
    select 'all'::text as slice, null::uuid as topic_id, null::uuid as outlet_id,
           b.content_id, b.country, b.src_outlet, b.axis, b.score, b.applicable
    from base b
    union all
    select 'outlet', null, b.src_outlet,
           b.content_id, b.country, b.src_outlet, b.axis, b.score, b.applicable
    from base b
    union all
    select 'topic', ct.topic_id, null,
           b.content_id, b.country, b.src_outlet, b.axis, b.score, b.applicable
    from base b join public.content_topics ct on ct.content_id = b.content_id
  ),
  per_outlet as (
    select slice, topic_id, outlet_id, country, axis, src_outlet, avg(score) as outlet_mean
    from sliced
    where applicable
    group by slice, topic_id, outlet_id, country, axis, src_outlet
  ),
  agg as (
    select slice, topic_id, outlet_id, country, axis,
           count(*)                                            as n_items,
           count(distinct src_outlet)                          as n_outlets,
           avg(score) filter (where applicable)                as mean,
           stddev_samp(score) filter (where applicable)        as stddev,
           percentile_cont(0.1) within group (order by score) filter (where applicable) as p10,
           percentile_cont(0.5) within group (order by score) filter (where applicable) as p50,
           percentile_cont(0.9) within group (order by score) filter (where applicable) as p90,
           avg(case when applicable then 0 else 1 end)         as share_na
    from sliced
    group by slice, topic_id, outlet_id, country, axis
  )
  insert into public.coverage_monthly
    (month, country, axis, rubric_version, slice, topic_id, outlet_id, n_items, n_outlets,
     mean, outlet_weighted_mean, stddev, p10, p50, p90, share_not_applicable)
  select m_start, a.country, a.axis, p_rubric_version, a.slice, a.topic_id, a.outlet_id,
         a.n_items, a.n_outlets, a.mean,
         (select avg(po.outlet_mean) from per_outlet po
          where po.slice = a.slice and po.country = a.country and po.axis = a.axis
            and po.topic_id is not distinct from a.topic_id
            and po.outlet_id is not distinct from a.outlet_id),
         a.stddev, a.p10, a.p50, a.p90, a.share_na
  from agg a;

  get diagnostics inserted = row_count;
  return inserted;
end;
$$;

-- Only the scheduled jobs (service key) and admins run the refresh.
revoke execute on function public.refresh_coverage_monthly(date, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Row-level security
-- ---------------------------------------------------------------------
alter table public.topics             enable row level security;
alter table public.content_topics     enable row level security;
alter table public.benchmark_articles enable row level security;
alter table public.benchmark_scores   enable row level security;
alter table public.coverage_monthly   enable row level security;

create policy "topics: anyone reads"          on public.topics for select using (true);
create policy "topics: admin writes"          on public.topics for all to authenticated
  using (public.has_role_at_least('admin')) with check (public.has_role_at_least('admin'));
create policy "content_topics: anyone reads"  on public.content_topics for select using (true);
create policy "coverage_monthly: anyone reads" on public.coverage_monthly for select using (true);

-- The benchmark set stays private, so it can't be gamed.
create policy "benchmark_articles: admin only" on public.benchmark_articles for all to authenticated
  using (public.has_role_at_least('admin')) with check (public.has_role_at_least('admin'));
create policy "benchmark_scores: admin only"   on public.benchmark_scores for all to authenticated
  using (public.has_role_at_least('admin')) with check (public.has_role_at_least('admin'));

-- ---------------------------------------------------------------------
-- Starting topic list (edit freely; the scorer only uses active topics)
-- ---------------------------------------------------------------------
insert into public.topics (slug, name) values
  ('economy',        'Economy'),
  ('tax-spending',   'Tax and spending'),
  ('cost-of-living', 'Cost of living'),
  ('health',         'Health and the NHS'),
  ('immigration',    'Immigration'),
  ('crime-justice',  'Crime and justice'),
  ('education',      'Education'),
  ('housing',        'Housing'),
  ('environment',    'Environment and climate'),
  ('energy',         'Energy'),
  ('foreign-policy', 'Foreign policy and defence'),
  ('europe',         'Europe and the EU'),
  ('work-unions',    'Work and unions'),
  ('welfare',        'Welfare and benefits'),
  ('culture-identity','Culture and identity'),
  ('media-tech',     'Media and technology'),
  ('elections',      'Elections and parties'),
  ('devolution',     'Devolution and the union');