-- =====================================================================
-- Newscasa: initial schema
-- Tables, enums, helper functions, triggers and row-level security
-- for v1 (see "Newscasa — Data Model and Architecture").
--
-- Run with the Supabase CLI:  supabase db push
-- Jobs (ingestion, clustering, scoring) use the service key, which
-- bypasses RLS. Triggers below let them through because auth.uid()
-- is null for the service role.
-- =====================================================================

create extension if not exists vector with schema extensions;

-- ---------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------
-- Order matters for user_role: has_role_at_least() compares positions.
create type public.user_role      as enum ('reader', 'writer', 'moderator', 'admin');
create type public.account_status as enum ('active', 'suspended');
create type public.content_kind   as enum ('outlet_article', 'user_article', 'photo', 'video');
create type public.content_status as enum ('draft', 'pending_review', 'published', 'hidden', 'removed');
create type public.feed_kind      as enum ('rss', 'api');
create type public.score_axis     as enum ('political', 'economic', 'social');
create type public.confidence     as enum ('high', 'medium', 'low');
create type public.dispute_status as enum ('open', 'upheld', 'rejected');
create type public.report_status  as enum ('open', 'actioned', 'dismissed');
create type public.report_reason  as enum ('spam', 'harassment', 'hate', 'violence', 'sexual',
                                           'illegal', 'misinformation', 'other');
create type public.mod_action     as enum ('hide', 'remove', 'restore', 'approve', 'warn',
                                           'suspend', 'unsuspend', 'comments_off', 'comments_on');

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------

-- One row per signed-in user; created automatically on sign-up.
create table public.profiles (
  id               uuid primary key references auth.users (id) on delete cascade,
  display_name     text not null check (char_length(display_name) between 2 and 50),
  role             public.user_role not null default 'reader',
  status           public.account_status not null default 'active',
  is_18_plus       boolean not null default false,
  writer_terms_at  timestamptz,
  approved_posts   int not null default 0,
  created_at       timestamptz not null default now(),
  constraint writers_are_adults check (role = 'reader' or is_18_plus)
);

create table public.outlets (
  id                  uuid primary key default gen_random_uuid(),
  name                text not null unique,
  homepage_url        text not null,
  country             char(2) not null default 'GB',   -- ISO 3166-1 alpha-2
  language            text not null default 'en',      -- BCP 47, e.g. 'en', 'fr'
  rating_political    numeric(3, 2) check (rating_political between -2 and 2),
  rating_economic     numeric(3, 2) check (rating_economic  between -2 and 2),
  rating_social       numeric(3, 2) check (rating_social    between -2 and 2),
  rating_reviewed_at  timestamptz,
  created_at          timestamptz not null default now()
);

create table public.feeds (
  id               uuid primary key default gen_random_uuid(),
  outlet_id        uuid not null references public.outlets (id) on delete cascade,
  url              text not null unique,
  section          text not null,
  kind             public.feed_kind not null default 'rss',
  active           boolean not null default true,
  last_fetched_at  timestamptz,
  failure_count    int not null default 0,
  created_at       timestamptz not null default now()
);

-- Everything readers see: outlet articles, user articles, photos, videos.
create table public.content (
  id                 uuid primary key default gen_random_uuid(),
  kind               public.content_kind not null,
  outlet_id          uuid references public.outlets (id),
  feed_id            uuid references public.feeds (id) on delete set null,
  author_id          uuid references public.profiles (id) on delete cascade,
  title              text not null,
  url                text unique,                  -- canonical link out (outlet articles)
  summary            text,                         -- snippet from the feed
  body               text,                         -- full text (user articles only)
  published_at       timestamptz not null default now(),
  country            char(2) not null default 'GB',  -- market the item belongs to (ISO 3166-1)
  language           text not null default 'en',     -- BCP 47
  status             public.content_status not null default 'published',
  declared_position  jsonb,                        -- writer's self-declared position
  comments_enabled   boolean not null default true,
  embedding          extensions.vector(1024),      -- match the chosen embedding model's size
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint one_owner check ((outlet_id is null) <> (author_id is null)),
  constraint outlet_kind check ((outlet_id is null) = (kind <> 'outlet_article')),
  constraint outlet_has_url check (kind <> 'outlet_article' or url is not null)
);

-- Files behind photo and video content.
create table public.media (
  id                   uuid primary key default gen_random_uuid(),
  content_id           uuid not null unique references public.content (id) on delete cascade,
  storage_path         text,                       -- photos: Supabase Storage path
  stream_uid           text,                       -- videos: Bunny Stream video id
  duration_s           numeric(5, 2) check (duration_s is null or duration_s <= 60),
  width                int,
  height               int,
  caption              text not null,
  transcript           text,                       -- videos: from Bunny Stream transcription
  location_stripped    boolean not null default false,
  rights_confirmed_at  timestamptz not null,
  created_at           timestamptz not null default now(),
  constraint one_file check ((storage_path is null) <> (stream_uid is null))
);

-- Clusters of content about one event.
create table public.stories (
  id                uuid primary key default gen_random_uuid(),
  title             text not null,
  country           char(2) not null default 'GB',
  first_seen_at     timestamptz not null default now(),
  last_updated_at   timestamptz not null default now(),
  item_count        int not null default 0,
  comments_enabled  boolean not null default true
);

create table public.story_items (
  story_id    uuid not null references public.stories (id) on delete cascade,
  content_id  uuid not null references public.content (id) on delete cascade,
  similarity  real,
  added_at    timestamptz not null default now(),
  primary key (story_id, content_id)
);

-- One row per content item, axis and rubric version.
create table public.scores (
  id              bigint generated always as identity primary key,
  content_id      uuid not null references public.content (id) on delete cascade,
  axis            public.score_axis not null,
  rubric_version  text not null,
  rubric_country  char(2) not null default 'GB',  -- each market has its own calibrated rubric
  score           smallint check (score between -2 and 2),
  applicable      boolean not null,
  confidence      public.confidence not null,
  reason          text not null,
  model           text not null,
  is_current      boolean not null default true,
  created_at      timestamptz not null default now(),
  constraint score_matches_applicable check (applicable = (score is not null))
);

create table public.disputes (
  id             uuid primary key default gen_random_uuid(),
  content_id     uuid not null references public.content (id) on delete cascade,
  axis           public.score_axis not null,
  user_id        uuid not null references public.profiles (id) on delete cascade,
  reason         text not null check (char_length(reason) between 10 and 2000),
  status         public.dispute_status not null default 'open',
  decided_by     uuid references public.profiles (id),
  decision_note  text,
  created_at     timestamptz not null default now(),
  decided_at     timestamptz
);

create table public.comments (
  id          uuid primary key default gen_random_uuid(),
  story_id    uuid references public.stories (id) on delete cascade,
  content_id  uuid references public.content (id) on delete cascade,
  author_id   uuid not null references public.profiles (id) on delete cascade,
  parent_id   uuid references public.comments (id) on delete cascade,
  body        text not null check (char_length(body) between 1 and 2000),
  status      public.content_status not null default 'published',
  created_at  timestamptz not null default now(),
  edited_at   timestamptz,
  constraint one_target check ((story_id is null) <> (content_id is null))
);

create table public.reports (
  id           uuid primary key default gen_random_uuid(),
  content_id   uuid references public.content (id) on delete cascade,
  comment_id   uuid references public.comments (id) on delete cascade,
  reporter_id  uuid not null references public.profiles (id) on delete cascade,
  reason       public.report_reason not null,
  note         text check (char_length(note) <= 1000),
  status       public.report_status not null default 'open',
  created_at   timestamptz not null default now(),
  resolved_at  timestamptz,
  constraint one_target check ((content_id is null) <> (comment_id is null))
);
-- One report per person per item.
create unique index reports_one_per_person_content on public.reports (reporter_id, content_id) where content_id is not null;
create unique index reports_one_per_person_comment on public.reports (reporter_id, comment_id) where comment_id is not null;

-- Decision log (Online Safety Act records). Never updated or deleted.
create table public.moderation_actions (
  id            bigint generated always as identity primary key,
  content_id    uuid references public.content (id) on delete set null,
  comment_id    uuid references public.comments (id) on delete set null,
  story_id      uuid references public.stories (id) on delete set null,
  user_id       uuid references public.profiles (id) on delete set null,
  moderator_id  uuid references public.profiles (id) on delete set null,  -- null = automated
  action        public.mod_action not null,
  reason        text not null,
  created_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Indexes
-- ---------------------------------------------------------------------
create index content_feed_idx       on public.content (country, published_at desc) where status = 'published';
create index content_outlet_idx     on public.content (outlet_id);
create index content_author_idx     on public.content (author_id);
create index content_review_idx     on public.content (created_at) where status = 'pending_review';
create index content_embedding_idx  on public.content using hnsw (embedding extensions.vector_cosine_ops);
create unique index scores_one_current on public.scores (content_id, axis) where is_current;
create index story_items_content_idx on public.story_items (content_id);
create index stories_recent_idx     on public.stories (last_updated_at desc);
create index comments_story_idx     on public.comments (story_id, created_at);
create index comments_content_idx   on public.comments (content_id, created_at);
create index reports_open_idx       on public.reports (created_at) where status = 'open';
create index disputes_open_idx      on public.disputes (created_at) where status = 'open';

-- ---------------------------------------------------------------------
-- Helper functions
-- ---------------------------------------------------------------------

-- True while a trigger below is making an automatic (system) change,
-- such as hiding content after 3 reports. Lets the guard triggers
-- tell those apart from changes a user makes directly.
create or replace function public.is_system_change()
returns boolean
language sql stable set search_path = ''
as $$
  select coalesce(current_setting('newscasa.system_change', true), '') = 'on';
$$;

-- True if the caller is an active user with at least this role.
create or replace function public.has_role_at_least(min_role public.user_role)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.status = 'active' and p.role >= min_role
  );
$$;

-- Create a profile when someone signs up.
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''), 'Reader ' || left(new.id::text, 8))
  );
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Users may edit their own profile, but only moderators change status
-- and only admins change roles. Becoming a writer needs 18+ and terms.
create or replace function public.protect_profile_fields()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null then return new; end if;  -- service role / SQL editor

  if new.role is distinct from old.role and not public.has_role_at_least('admin') then
    -- The one self-service change allowed: reader -> writer.
    if not (old.id = auth.uid() and old.role = 'reader' and new.role = 'writer'
            and new.is_18_plus and new.writer_terms_at is not null) then
      raise exception 'Not allowed to change role';
    end if;
  end if;

  if new.status is distinct from old.status and not public.has_role_at_least('moderator') then
    raise exception 'Not allowed to change account status';
  end if;

  if new.approved_posts is distinct from old.approved_posts then
    raise exception 'approved_posts is maintained automatically';
  end if;

  return new;
end;
$$;

create trigger protect_profile_fields
  before update on public.profiles
  for each row execute function public.protect_profile_fields();

-- Writers control their own drafts and publishing; only moderators
-- hide, remove or restore. New writers' first 3 posts go to review.
create or replace function public.guard_content_status()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  approved int;
begin
  if auth.uid() is null or public.is_system_change() then return new; end if;  -- jobs, triggers
  if public.has_role_at_least('moderator') then return new; end if;

  if tg_op = 'UPDATE' and old.status in ('hidden', 'removed') then
    raise exception 'This content is under moderation';
  end if;

  if new.status in ('hidden', 'removed') then
    raise exception 'Only moderators can hide or remove content';
  end if;

  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    select p.approved_posts into approved from public.profiles p where p.id = new.author_id;
    if coalesce(approved, 0) < 3 then
      new.status := 'pending_review';
    end if;
  end if;

  new.updated_at := now();
  return new;
end;
$$;

create trigger guard_content_status
  before insert or update on public.content
  for each row execute function public.guard_content_status();

-- When a moderator approves a writer's post, count it towards probation.
create or replace function public.count_approved_post()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.author_id is not null and old.status = 'pending_review' and new.status = 'published' then
    update public.profiles set approved_posts = approved_posts + 1 where id = new.author_id;
  end if;
  return new;
end;
$$;

create trigger count_approved_post
  after update on public.content
  for each row execute function public.count_approved_post();

-- Comment rules: only on items with comments switched on, replies one
-- level deep, authors edit for 15 minutes, only moderators hide/remove.
create or replace function public.guard_comment()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  parent_parent uuid;
  enabled boolean;
begin
  if auth.uid() is null or public.is_system_change() then return new; end if;

  if tg_op = 'INSERT' then
    if new.story_id is not null then
      select s.comments_enabled into enabled from public.stories s where s.id = new.story_id;
    else
      select c.comments_enabled into enabled from public.content c
      where c.id = new.content_id and c.kind = 'user_article' and c.status = 'published';
    end if;
    if not coalesce(enabled, false) then
      raise exception 'Comments are switched off here';
    end if;

    if new.parent_id is not null then
      select c.parent_id into parent_parent from public.comments c where c.id = new.parent_id;
      if parent_parent is not null then
        raise exception 'Replies can only be one level deep';
      end if;
    end if;

    new.status := 'published';  -- the scoring job's pre-screen may hold it afterwards
    return new;
  end if;

  -- UPDATE
  if public.has_role_at_least('moderator') then return new; end if;
  if new.status is distinct from old.status then
    raise exception 'Only moderators can change a comment''s status';
  end if;
  if new.body is distinct from old.body then
    if old.created_at < now() - interval '15 minutes' then
      raise exception 'Comments can only be edited for 15 minutes';
    end if;
    new.edited_at := now();
  end if;
  return new;
end;
$$;

create trigger guard_comment
  before insert or update on public.comments
  for each row execute function public.guard_comment();

-- Hide anything that reaches 3 open reports until a moderator reviews it.
create or replace function public.apply_report_threshold()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  open_count int;
begin
  perform set_config('newscasa.system_change', 'on', true);

  if new.content_id is not null then
    select count(*) into open_count from public.reports
    where content_id = new.content_id and status = 'open';
    if open_count >= 3 then
      update public.content set status = 'hidden'
      where id = new.content_id and status = 'published';
      if found then
        insert into public.moderation_actions (content_id, action, reason)
        values (new.content_id, 'hide', 'Automatic: 3 open reports');
      end if;
    end if;
  else
    select count(*) into open_count from public.reports
    where comment_id = new.comment_id and status = 'open';
    if open_count >= 3 then
      update public.comments set status = 'hidden'
      where id = new.comment_id and status = 'published';
      if found then
        insert into public.moderation_actions (comment_id, action, reason)
        values (new.comment_id, 'hide', 'Automatic: 3 open reports');
      end if;
    end if;
  end if;

  perform set_config('newscasa.system_change', 'off', true);
  return new;
end;
$$;

create trigger apply_report_threshold
  after insert on public.reports
  for each row execute function public.apply_report_threshold();

-- ---------------------------------------------------------------------
-- Row-level security
-- ---------------------------------------------------------------------
alter table public.profiles           enable row level security;
alter table public.outlets            enable row level security;
alter table public.feeds              enable row level security;
alter table public.content            enable row level security;
alter table public.media              enable row level security;
alter table public.stories            enable row level security;
alter table public.story_items        enable row level security;
alter table public.scores             enable row level security;
alter table public.disputes           enable row level security;
alter table public.comments           enable row level security;
alter table public.reports            enable row level security;
alter table public.moderation_actions enable row level security;

-- profiles: public display names; own edits; moderators suspend; admins everything
create policy "profiles: anyone reads"        on public.profiles for select using (true);
create policy "profiles: edit own"            on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
create policy "profiles: moderators update"   on public.profiles for update to authenticated
  using (public.has_role_at_least('moderator'));

-- outlets and feeds: public read, admin write
create policy "outlets: anyone reads"         on public.outlets for select using (true);
create policy "outlets: admin writes"         on public.outlets for all to authenticated
  using (public.has_role_at_least('admin')) with check (public.has_role_at_least('admin'));
create policy "feeds: anyone reads"           on public.feeds for select using (true);
create policy "feeds: admin writes"           on public.feeds for all to authenticated
  using (public.has_role_at_least('admin')) with check (public.has_role_at_least('admin'));

-- content
create policy "content: read published, own, or as moderator" on public.content for select
  using (status = 'published'
         or author_id = auth.uid()
         or public.has_role_at_least('moderator'));
create policy "content: writers create own" on public.content for insert to authenticated
  with check (author_id = auth.uid()
              and kind in ('user_article', 'photo', 'video')
              and public.has_role_at_least('writer'));
create policy "content: writers edit own" on public.content for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
create policy "content: writers delete own drafts" on public.content for delete to authenticated
  using (author_id = auth.uid() and status = 'draft');
create policy "content: moderators update" on public.content for update to authenticated
  using (public.has_role_at_least('moderator'));
create policy "content: admin deletes" on public.content for delete to authenticated
  using (public.has_role_at_least('admin'));

-- media: readable with its content; writers add files to their own content
create policy "media: read with content" on public.media for select
  using (exists (select 1 from public.content c where c.id = content_id
                 and (c.status = 'published' or c.author_id = auth.uid()
                      or public.has_role_at_least('moderator'))));
create policy "media: writers add to own content" on public.media for insert to authenticated
  with check (exists (select 1 from public.content c where c.id = content_id
                      and c.author_id = auth.uid()));

-- stories and scores: public read (current scores only for non-moderators)
create policy "stories: anyone reads"     on public.stories for select using (true);
create policy "stories: moderators update" on public.stories for update to authenticated
  using (public.has_role_at_least('moderator'));
create policy "story_items: anyone reads" on public.story_items for select using (true);
create policy "scores: read current, or all as moderator" on public.scores for select
  using (is_current or public.has_role_at_least('moderator'));

-- disputes: outcomes are public; own disputes visible; moderators decide
create policy "disputes: read outcomes, own, or as moderator" on public.disputes for select
  using (status <> 'open' or user_id = auth.uid() or public.has_role_at_least('moderator'));
create policy "disputes: signed-in users create" on public.disputes for insert to authenticated
  with check (user_id = auth.uid() and status = 'open');
create policy "disputes: moderators decide" on public.disputes for update to authenticated
  using (public.has_role_at_least('moderator'));

-- comments
create policy "comments: read published, own, or as moderator" on public.comments for select
  using (status = 'published' or author_id = auth.uid() or public.has_role_at_least('moderator'));
create policy "comments: signed-in users create" on public.comments for insert to authenticated
  with check (author_id = auth.uid()
              and exists (select 1 from public.profiles p
                          where p.id = auth.uid() and p.status = 'active'));
create policy "comments: edit own" on public.comments for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
create policy "comments: delete own" on public.comments for delete to authenticated
  using (author_id = auth.uid());
create policy "comments: moderators update" on public.comments for update to authenticated
  using (public.has_role_at_least('moderator'));

-- reports: anyone signed in can report; only reporters and moderators see them
create policy "reports: signed-in users create" on public.reports for insert to authenticated
  with check (reporter_id = auth.uid() and status = 'open');
create policy "reports: read own or as moderator" on public.reports for select to authenticated
  using (reporter_id = auth.uid() or public.has_role_at_least('moderator'));
create policy "reports: moderators resolve" on public.reports for update to authenticated
  using (public.has_role_at_least('moderator'));

-- moderation_actions: append-only log
create policy "moderation_actions: moderators and affected authors read" on public.moderation_actions
  for select to authenticated
  using (public.has_role_at_least('moderator')
         or user_id = auth.uid()
         or exists (select 1 from public.content c where c.id = content_id and c.author_id = auth.uid())
         or exists (select 1 from public.comments m where m.id = comment_id and m.author_id = auth.uid()));
create policy "moderation_actions: moderators add" on public.moderation_actions
  for insert to authenticated
  with check (public.has_role_at_least('moderator') and moderator_id = auth.uid());