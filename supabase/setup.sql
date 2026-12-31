-- Course textbooks (GEOG 215 and any other class that uses this database):
-- students sign in with an emailed one-time code or link (no passwords).
--
-- Run once in the Supabase dashboard: SQL Editor > New query > paste > Run.
-- Safe to re-run. Step-by-step setup is in supabase/README.md.
--
-- How it works
--   1. courses lists each class that uses this database, by a short code
--      (e.g. geog215). Each class's site sends its code with everything it
--      records (SDS_COURSE in assets/auth-gate.html).
--   2. roster holds one row per enrollment: a student's name and email in
--      one course and term (plus a random `code` that the admin page uses as
--      the row's id; students never see it). The same email can be on the
--      roster for several courses or terms. Row-level security is on with no
--      policies, so the browser (anon or signed-in) can never read it. Add
--      students on the admin page (geog215.org/admin/), in Table Editor, or
--      with SQL.
--   3. A student enters their email on the sign-in screen and Supabase emails
--      them a code and link (sent through Resend). The first time, that
--      creates their Supabase account, and a trigger links it to every roster
--      row with that email. Rows added later for an email that already has an
--      account are linked when they're added.
--   4. A trigger on auth.users refuses any new account whose email isn't an
--      active, not-yet-linked roster row or an instructor, so nobody else
--      can get in by asking for a code.
--   5. is_current_user_approved(course) lets a signed-in student ask "am I
--      still an active student in this course?" (only about themselves). The
--      book calls it on every page load, so setting active = false locks
--      someone out of that course.
--   6. Progress (pages, self-checks, code runs, chapter quizzes) is keyed by
--      Supabase user id, course and term. The browser sends only the course;
--      the term comes from the student's newest active roster row for that
--      course. Students can only see their own rows; the admin page shows
--      them with names, one course at a time.
--      After a quiz, students see a weekly top-ten leaderboard of their
--      class under made-up names (section 5d), never real names.
--   7. Instructors see the courses listed in instructors.courses, or every
--      course when that is empty (null).
--   8. Polls and surveys (section 8) are written and opened on the admin
--      page; students answer them on the site and see only their own answers.
--   9. Push notifications (section 9): students who turn them on are saved
--      as push subscriptions (one row per device and course); the admin
--      page's Announcements tab sends to them through the `push` Edge
--      Function (supabase/functions/push/).
--  10. Exercise answer keys (section 10) are in a private Storage bucket.
--  11. Weekly quiz leaderboard (section 11): after a quiz, students see the
--      top 10 of the week (ending Friday) in their course and term, with
--      classmates' names hidden unless they opt in; the admin page's Weekly
--      quiz tab shows every student's weekly score.
--  12. Class demo (section 12): a shared code the instructor turns on and off
--      on the admin page lets guests read the book in class, with no account
--      or email and nothing saved.
--  13. Video viewing (section 13): embedded YouTube videos report which
--      parts each signed-in student played on the site (not on YouTube);
--      the admin page's Videos tab shows it per video and per student.
--  14. Course data consent (section 14): the first time a student signs in,
--      and whenever the privacy policy version changes, the site asks them to
--      agree or to use the PDF textbook instead. Nothing is recorded for them
--      until they agree; the admin page's Consent tab shows who has.
--  15. Daily quiz streaks (section 15): how many days in a row each student
--      has finished a quiz (Eastern time). The quiz page shows the streak with
--      an animated number after the first quiz of the day; the admin page's
--      Quiz scores tab shows everyone's.
--  16. Course tutor (section 16): the "Ask the tutor" chat on the textbook
--      pages. The tutor Edge Function (supabase/functions/tutor) searches
--      tutor_chunks (the site's pages, loaded by scripts/build-tutor-index.py)
--      and asks Claude; every message is saved in tutor_messages for the
--      admin page's Tutor tab. Off for students until turned on there.
--  17. Exercise release (section 17): every exercise page starts hidden;
--      students see a "being tested, coming soon" page until the instructor
--      releases it on the admin page's Exercises tab.
--  21. Rastie badges (section 21): badges for milestones (first chapter,
--      10-day quiz streak, first map, ...), worked out from what sections 5
--      to 18 already record. Rastie shows each new badge on the site; the
--      admin page's Badges tab shows who has earned what.
--  22. Class map gallery (section 22): students post project maps and vote for
--      favorites. Off until the instructor turns it on at /admin/gallery.html.
--
-- Upgrading from the one-class version: running this file adds course and
-- term to the roster and every progress table, and fills them in for the
-- existing rows as course 'geog215', term 'Fall 2026' (see 2a). Run it before
-- deploying the matching site, because the new site sends the course code.

create extension if not exists pgcrypto with schema extensions;

-- 0. Retire the old approved-email sign-in -----------------------------------
-- The old trigger rejected every account whose email wasn't on
-- approved_emails, which would block the access-code accounts. The
-- approved_emails table itself is left alone; drop it when you no longer need
-- it:  drop table if exists public.approved_emails;
drop trigger if exists enforce_approved_signup on auth.users;
drop function if exists public.enforce_approved_signup();

-- 1. Access codes -------------------------------------------------------------
-- 8 characters from a 32-symbol alphabet with no look-alikes (no 0/O, 1/I),
-- drawn from a cryptographic random source: about a trillion possibilities.
create or replace function public.new_access_code()
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  -- 32 symbols, so each random byte maps evenly (256 / 32 = 8).
  alphabet constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  b bytea;
  result text := '';
begin
  b := extensions.gen_random_bytes(8);
  for i in 0..7 loop
    result := result || substr(alphabet, (get_byte(b, i) % 32) + 1, 1);
  end loop;
  return result;
end;
$$;

revoke all on function public.new_access_code() from public, anon, authenticated;

-- 1b. Courses -----------------------------------------------------------------
-- One row per class. The code is what that class's site sends (SDS_COURSE in
-- its copy of assets/auth-gate.html). Add a class with SQL, for example:
--   insert into public.courses (course, title, site_url)
--   values ('geog370', 'GEOG 370: Intro to GIS', 'https://geog370.org');
create table if not exists public.courses (
  course   text primary key check (course ~ '^[a-z0-9][a-z0-9-]{1,31}$'),
  title    text not null,
  site_url text,                               -- e.g. https://geog215.org
  added_at timestamptz not null default now()
);

insert into public.courses (course, title, site_url)
values ('geog215', 'GEOG 215: Introduction to Spatial Data Science', 'https://geog215.org')
on conflict (course) do nothing;

alter table public.courses enable row level security;
revoke all on table public.courses from anon, authenticated;

-- 2. The class roster ---------------------------------------------------------
-- One row per student per course and term.
create table if not exists public.roster (
  code         text primary key default public.new_access_code()
               check (code ~ '^[A-Z0-9]{6,16}$'),
  course       text not null references public.courses (course) on update cascade,
  term         text not null,                -- e.g. Fall 2026
  student_name text not null,
  email        text                          -- the student's sign-in email
               check (email = lower(btrim(email))),
  note         text,                         -- e.g. section, onyen
  active       boolean not null default true, -- false = locked out of this course
  allow_reset  boolean not null default false,-- unused since passwords were retired
  user_id      uuid references auth.users (id) on delete set null,
  claimed_at   timestamptz,                  -- when they first signed in
  added_at     timestamptz not null default now()
);

-- Rosters created before email sign-in: add the email column.
alter table public.roster add column if not exists email text;
do $$
begin
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.roster'::regclass and conname = 'roster_email_check') then
    alter table public.roster add constraint roster_email_check check (email = lower(btrim(email)));
  end if;
end;
$$;

-- 2a. Upgrade from the one-class version ---------------------------------------
-- Rows from before courses and terms existed all belong to GEOG 215, Fall 2026.
-- Each block runs only once, when its table doesn't have a course column yet.
do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'roster'
                   and column_name = 'course') then
    alter table public.roster
      add column course text references public.courses (course) on update cascade,
      add column term   text;
    update public.roster set course = 'geog215', term = 'Fall 2026';
    alter table public.roster
      alter column course set not null,
      alter column term   set not null;
  end if;

  -- An email (or account) is unique within a course and term, not overall.
  alter table public.roster drop constraint if exists roster_email_key;
  alter table public.roster drop constraint if exists roster_user_id_key;
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.roster'::regclass and conname = 'roster_enrollment_email_key') then
    alter table public.roster
      add constraint roster_enrollment_email_key unique (course, term, email);
  end if;
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.roster'::regclass and conname = 'roster_enrollment_user_key') then
    alter table public.roster
      add constraint roster_enrollment_user_key unique (course, term, user_id);
  end if;
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.roster'::regclass and conname = 'roster_term_check') then
    alter table public.roster
      add constraint roster_term_check check (term = btrim(term) and term <> '' and length(term) <= 40);
  end if;
end;
$$;

create index if not exists roster_user_idx on public.roster (user_id);
create index if not exists roster_email_idx on public.roster (email);

alter table public.roster enable row level security;
revoke all on table public.roster from anon, authenticated;

-- 2b. Instructors (the admin page at geog215.org/admin/) ----------------------
-- Add your email here, then sign in at geog215.org/admin/ with the emailed
-- code. See supabase/README.md. courses limits an instructor to some courses,
-- e.g. '{geog370}'; leave it null for every course.
create table if not exists public.instructors (
  email    text primary key check (email = lower(btrim(email))),
  courses  text[],                            -- null = every course
  added_at timestamptz not null default now()
);

alter table public.instructors add column if not exists courses text[];

alter table public.instructors enable row level security;
revoke all on table public.instructors from anon, authenticated;

-- "Am I an instructor?" for the signed-in user: of this course, or of any
-- course when p_course is null. Every admin function below checks this, so
-- the admin page can't do anything for anyone else.
drop function if exists public.is_instructor();
create or replace function public.is_instructor(p_course text default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select auth.uid() is not null and exists (
    select 1 from public.instructors i
    where i.email = lower(btrim(auth.jwt() ->> 'email'))
      and (p_course is null or i.courses is null
           or lower(btrim(p_course)) = any (i.courses))
  );
$$;

revoke all on function public.is_instructor(text) from public, anon;
grant execute on function public.is_instructor(text) to authenticated;

-- 3. Only roster students and instructors can get an account -----------------
-- Asking for a sign-in code with an unknown email tries to create an account;
-- this refuses it (the sign-in screen shows the same message either way).
create or replace function public.enforce_roster_signup()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from public.instructors i
    where i.email = lower(btrim(new.email))
  ) then
    return new;
  end if;

  if not exists (
    select 1 from public.roster r
    where r.email = lower(btrim(new.email))
      and r.active
      and r.user_id is null
  ) then
    raise exception 'This email is not on a class list.';
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_roster_signup on auth.users;
create trigger enforce_roster_signup
  before insert on auth.users
  for each row execute function public.enforce_roster_signup();

-- Link each new account to its roster rows (every course and term).
create or replace function public.link_roster_account()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.roster r
  set user_id = new.id, claimed_at = coalesce(r.claimed_at, now())
  where r.email = lower(btrim(new.email)) and r.user_id is null;
  return new;
end;
$$;

drop trigger if exists link_roster_account on auth.users;
create trigger link_roster_account
  after insert on auth.users
  for each row execute function public.link_roster_account();

-- A roster row added (or given a new email) for someone who already has an
-- account, for example a student from last term or another class: link it
-- straight away, since they won't be creating an account again.
create or replace function public.link_roster_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.user_id is null and new.email is not null then
    select u.id into new.user_id
    from auth.users u
    where lower(btrim(u.email)) = new.email
    limit 1;
    if new.user_id is not null then
      new.claimed_at := coalesce(new.claimed_at, now());
    end if;
  end if;
  return new;
end;
$$;

revoke all on function public.link_roster_row() from public, anon, authenticated;

drop trigger if exists link_roster_row on public.roster;
create trigger link_roster_row
  before insert or update of email on public.roster
  for each row execute function public.link_roster_row();

-- Roster rows whose account already exists but isn't linked (for example an
-- account you made by hand in the dashboard).
update public.roster r
set user_id = u.id, claimed_at = coalesce(r.claimed_at, now())
from auth.users u
where r.user_id is null
  and r.email = lower(btrim(u.email));

-- 4. "Am I an active student?" for the signed-in user only --------------------
-- (Section 14 replaces current_enrollment() and is_current_user_approved()
-- with versions that check course data consent.)
-- The caller's newest active enrollment in a course (or in any course when
-- p_course is null). The record_* functions use its term.
create or replace function public.current_enrollment(p_course text default null)
returns table (course text, term text)
language sql
stable
security definer
set search_path = ''
as $$
  select r.course, r.term
  from public.roster r
  where r.user_id = auth.uid() and r.active
    and (p_course is null or r.course = lower(btrim(p_course)))
  order by r.added_at desc, r.code
  limit 1;
$$;

revoke all on function public.current_enrollment(text) from public, anon, authenticated;

-- Instructors of the course count too, so you can read the book while signed
-- in to /admin/.
drop function if exists public.is_current_user_approved();
create or replace function public.is_current_user_approved(p_course text default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.current_enrollment(p_course))
      or public.is_instructor(p_course);
$$;

revoke all on function public.is_current_user_approved(text) from public, anon;
grant execute on function public.is_current_user_approved(text) to authenticated;

-- 5. Progress -----------------------------------------------------------------
-- Every progress table has course and term, filled in by the record_*
-- functions from the student's enrollment (current_enrollment above).
create table if not exists public.page_progress (
  user_id     uuid not null default auth.uid()
              references auth.users (id) on delete cascade,
  course      text not null references public.courses (course) on update cascade,
  term        text not null,
  page        text not null,                 -- e.g. /chapters/census-data-apis
  first_visit timestamptz not null default now(),
  last_visit  timestamptz not null default now(),
  visits      integer not null default 1,
  primary key (user_id, course, term, page)
);

-- 5a. Upgrade from the one-class version: add course and term to a progress
-- table, fill them in as GEOG 215, Fall 2026, and put them in its key. Runs
-- once per table (only while the table has no course column).
create or replace function public.sds_add_course_term(p_table text, p_key text)
returns void
language plpgsql
volatile
set search_path = ''
as $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = p_table
               and column_name = 'course') then
    return;
  end if;
  execute format('alter table public.%I
                    add column course text references public.courses (course) on update cascade,
                    add column term text', p_table);
  execute format('update public.%I set course = %L, term = %L', p_table, 'geog215', 'Fall 2026');
  execute format('alter table public.%I alter column course set not null,
                                         alter column term set not null', p_table);
  if p_key is not null then
    execute format('alter table public.%I drop constraint %I, add primary key (%s)',
                   p_table, p_table || '_pkey', p_key);
  end if;
end;
$$;

revoke all on function public.sds_add_course_term(text, text) from public, anon, authenticated;

select public.sds_add_course_term('page_progress', 'user_id, course, term, page');

alter table public.page_progress enable row level security;
revoke all on table public.page_progress from anon, authenticated;
grant select on table public.page_progress to authenticated;

drop policy if exists "Students read their own progress" on public.page_progress;
create policy "Students read their own progress"
  on public.page_progress for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Students write progress only through this function, so they can't edit
-- their own counts or anyone else's. p_course is the site's course code; old
-- pages that don't send one count toward the student's newest enrollment.
drop function if exists public.record_page_visit(text);
create or replace function public.record_page_visit(p_page text, p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  -- One name per page: "/intro.html" and "/intro" are the same page, and so
  -- are "/index.html" and "/".
  v_page text := regexp_replace(
    regexp_replace(left(coalesce(p_page, '/'), 300), '\.html$', ''),
    '(^|/)index$', '\1');
  v_course text;
  v_term   text;
begin
  -- Only active students of this course; instructors' visits aren't recorded.
  if auth.uid() is null or public.is_instructor() then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  if v_page = '' then v_page := '/'; end if;
  insert into public.page_progress as p (user_id, course, term, page)
  values (auth.uid(), v_course, v_term, v_page)
  on conflict (user_id, course, term, page) do update
    set last_visit = now(), visits = p.visits + 1;
end;
$$;

revoke all on function public.record_page_visit(text, text) from public, anon;
grant execute on function public.record_page_visit(text, text) to authenticated;

-- For you (SQL Editor / Table Editor only; students can't read it).
drop view if exists public.instructor_progress;
create view public.instructor_progress
with (security_invoker = true) as
select r.course,
       r.term,
       r.student_name,
       r.note,
       r.code,
       p.page,
       p.first_visit,
       p.last_visit,
       p.visits
from public.roster r
join public.page_progress p
  on p.user_id = r.user_id and p.course = r.course and p.term = r.term;

revoke all on table public.instructor_progress from anon, authenticated;

-- 5b. Self-check quiz answers and code runs -------------------------------------
-- The book's webexercises questions and webR code cells report here through
-- record_quiz_answer() and record_code_run() (called by assets/auth-gate.html).
-- Like page_progress: one row per student, course, term and question (or code
-- cell) with running totals; students only see their own rows.
-- Whether an answer was correct is decided in the browser (the answers are in
-- the page), so treat it as a self-check record, not a grade.

create table if not exists public.quiz_responses (
  user_id          uuid not null default auth.uid()
                   references auth.users (id) on delete cascade,
  course           text not null references public.courses (course) on update cascade,
  term             text not null,
  page             text not null,
  question         text not null,          -- id made in the browser from the question text
  label            text,                   -- the question text, for the admin page
  attempts         integer not null default 1,
  correct          boolean not null,       -- was the latest answer right?
  ever_correct     boolean not null,       -- right at least once
  last_answer      text,
  first_at         timestamptz not null default now(),
  first_correct_at timestamptz,
  last_at          timestamptz not null default now(),
  primary key (user_id, course, term, page, question)
);

create table if not exists public.code_runs (
  user_id    uuid not null default auth.uid()
             references auth.users (id) on delete cascade,
  course     text not null references public.courses (course) on update cascade,
  term       text not null,
  page       text not null,
  cell       text not null,                -- id made in the browser from the cell's starting code
  label      text,                         -- section heading and first line of code
  runs       integer not null default 1,
  error_runs integer not null default 0,   -- runs that ended in an R error
  last_code  text,                         -- the code as last run (first 4000 characters)
  last_error boolean not null default false,
  first_run  timestamptz not null default now(),
  last_run   timestamptz not null default now(),
  primary key (user_id, course, term, page, cell)
);

select public.sds_add_course_term('quiz_responses', 'user_id, course, term, page, question');
select public.sds_add_course_term('code_runs', 'user_id, course, term, page, cell');

alter table public.quiz_responses enable row level security;
alter table public.code_runs enable row level security;
revoke all on table public.quiz_responses from anon, authenticated;
revoke all on table public.code_runs from anon, authenticated;
grant select on table public.quiz_responses to authenticated;
grant select on table public.code_runs to authenticated;

drop policy if exists "Students read their own quiz answers" on public.quiz_responses;
create policy "Students read their own quiz answers"
  on public.quiz_responses for select
  to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists "Students read their own code runs" on public.code_runs;
create policy "Students read their own code runs"
  on public.code_runs for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Same rule as record_page_visit: active students of the course only, never
-- instructors.
drop function if exists public.record_quiz_answer(text, text, text, text, boolean);
create or replace function public.record_quiz_answer(
  p_page text, p_question text, p_label text, p_answer text, p_correct boolean,
  p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_page     text := public.normalize_page(left(p_page, 300));
  v_question text := left(btrim(coalesce(p_question, '')), 100);
  v_correct  boolean := coalesce(p_correct, false);
  v_course   text;
  v_term     text;
begin
  if auth.uid() is null or public.is_instructor() or v_question = '' then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  insert into public.quiz_responses as q
    (user_id, course, term, page, question, label, correct, ever_correct, last_answer, first_correct_at)
  values (auth.uid(), v_course, v_term, v_page, v_question, left(p_label, 500), v_correct, v_correct,
          left(p_answer, 500), case when v_correct then now() end)
  on conflict (user_id, course, term, page, question) do update
    set attempts         = q.attempts + 1,
        label            = coalesce(excluded.label, q.label),
        correct          = excluded.correct,
        ever_correct     = q.ever_correct or excluded.correct,
        last_answer      = excluded.last_answer,
        first_correct_at = coalesce(q.first_correct_at, excluded.first_correct_at),
        last_at          = now();
end;
$$;

drop function if exists public.record_code_run(text, text, text, text, boolean);
create or replace function public.record_code_run(
  p_page text, p_cell text, p_label text, p_code text, p_error boolean,
  p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_page   text := public.normalize_page(left(p_page, 300));
  v_cell   text := left(btrim(coalesce(p_cell, '')), 100);
  v_error  boolean := coalesce(p_error, false);
  v_course text;
  v_term   text;
begin
  if auth.uid() is null or public.is_instructor() or v_cell = '' then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  insert into public.code_runs as c
    (user_id, course, term, page, cell, label, error_runs, last_code, last_error)
  values (auth.uid(), v_course, v_term, v_page, v_cell, left(p_label, 300), v_error::int,
          left(p_code, 4000), v_error)
  on conflict (user_id, course, term, page, cell) do update
    set runs       = c.runs + 1,
        error_runs = c.error_runs + excluded.error_runs,
        label      = coalesce(excluded.label, c.label),
        last_code  = excluded.last_code,
        last_error = excluded.last_error,
        last_run   = now();
end;
$$;

revoke all on function public.record_quiz_answer(text, text, text, text, boolean, text) from public, anon;
grant execute on function public.record_quiz_answer(text, text, text, text, boolean, text) to authenticated;
revoke all on function public.record_code_run(text, text, text, text, boolean, text) from public, anon;
grant execute on function public.record_code_run(text, text, text, text, boolean, text) to authenticated;

-- 5c. Chapter quizzes -------------------------------------------------------------
-- The quiz page after each chapter (assets/quiz/quiz.js) asks about 10 random
-- questions from that chapter's bank, then re-asks the ones a student got wrong
-- until all are right. Every answer counts: "correct" and "incorrect" include
-- the re-asks, so success = correct / (correct + incorrect). Each run through a
-- quiz is a session; students can take as many as they like.
--
-- Score (worked out here, not in the browser): every answer, re-asks included,
-- is +100 if right and -100 if wrong. A right answer also earns a streak bonus
-- of 10 for each right answer in a row just before it in the same quiz, so a
-- run of right answers scores 100, 110, 120, 130, ... A wrong answer resets the
-- streak to 0, and each new quiz starts at 0. A student's total score is the sum
-- over all their quizzes. assets/quiz/quiz.js shows the same numbers to the
-- student as they go (QUIZ_POINTS there must match these).

create table if not exists public.chapter_quiz_sessions (
  id                uuid primary key,             -- made in the browser
  user_id           uuid not null default auth.uid()
                    references auth.users (id) on delete cascade,
  course            text not null references public.courses (course) on update cascade,
  term              text not null,
  chapter           text not null,                -- the bank's id, e.g. r-rstudio-rmarkdown
  chapter_title     text,
  questions         integer not null default 0,   -- questions in this session
  correct           integer not null default 0,
  incorrect         integer not null default 0,
  first_try_correct integer not null default 0,   -- right the first time they were asked
  score             integer not null default 0,   -- points, see above
  streak            integer not null default 0,   -- right answers in a row right now
  best_streak       integer not null default 0,
  started_at        timestamptz not null default now(),
  last_at           timestamptz not null default now(),
  completed_at      timestamptz                   -- null until every question is right
);

-- Scores were added in November 2026. Sessions from before then get 100 per
-- right answer and -100 per wrong one (the order of their answers wasn't kept,
-- so no streak bonus). This runs only the first time, when the column is added.
do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'chapter_quiz_sessions'
                   and column_name = 'score') then
    alter table public.chapter_quiz_sessions
      add column score       integer not null default 0,
      add column streak      integer not null default 0,
      add column best_streak integer not null default 0;
    update public.chapter_quiz_sessions set score = 100 * (correct - incorrect);
  end if;
end;
$$;

-- Sessions keep their own id as the key; course and term are just columns.
select public.sds_add_course_term('chapter_quiz_sessions', null);

drop index if exists public.chapter_quiz_sessions_user_idx;
create index if not exists chapter_quiz_sessions_enrollment_idx
  on public.chapter_quiz_sessions (user_id, course, term, chapter);

-- Running totals for each student and question, across all their sessions.
create table if not exists public.chapter_quiz_answers (
  user_id           uuid not null default auth.uid()
                    references auth.users (id) on delete cascade,
  course            text not null references public.courses (course) on update cascade,
  term              text not null,
  chapter           text not null,
  question          text not null,                -- the question's id in the bank
  label             text,                         -- the question text, for the admin page
  correct           integer not null default 0,
  incorrect         integer not null default 0,
  first_try_correct integer not null default 0,
  first_try_total   integer not null default 0,   -- times it was asked fresh
  last_at           timestamptz not null default now(),
  primary key (user_id, course, term, chapter, question)
);

select public.sds_add_course_term('chapter_quiz_answers', 'user_id, course, term, chapter, question');

alter table public.chapter_quiz_sessions enable row level security;
alter table public.chapter_quiz_answers enable row level security;
revoke all on table public.chapter_quiz_sessions from anon, authenticated;
revoke all on table public.chapter_quiz_answers from anon, authenticated;
grant select on table public.chapter_quiz_sessions to authenticated;
grant select on table public.chapter_quiz_answers to authenticated;

drop policy if exists "Students read their own quiz sessions" on public.chapter_quiz_sessions;
create policy "Students read their own quiz sessions"
  on public.chapter_quiz_sessions for select
  to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists "Students read their own chapter quiz answers" on public.chapter_quiz_answers;
create policy "Students read their own chapter quiz answers"
  on public.chapter_quiz_answers for select
  to authenticated
  using (user_id = (select auth.uid()));

-- One answer. The first answer of a session creates the session row, in the
-- student's current enrollment for the course.
drop function if exists public.record_chapter_quiz_answer(uuid, text, text, integer, text, text, boolean, boolean);
create or replace function public.record_chapter_quiz_answer(
  p_session uuid, p_chapter text, p_chapter_title text, p_size integer,
  p_question text, p_label text, p_correct boolean, p_first_try boolean,
  p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_chapter  text := left(btrim(coalesce(p_chapter, '')), 100);
  v_question text := left(btrim(coalesce(p_question, '')), 100);
  v_correct  boolean := coalesce(p_correct, false);
  v_first    boolean := coalesce(p_first_try, false);
  v_course   text;
  v_term     text;
begin
  if auth.uid() is null or public.is_instructor()
     or p_session is null or v_chapter = '' or v_question = '' then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;

  insert into public.chapter_quiz_sessions (id, user_id, course, term, chapter, chapter_title, questions)
  values (p_session, auth.uid(), v_course, v_term, v_chapter, left(p_chapter_title, 200),
          least(greatest(coalesce(p_size, 0), 0), 100))
  on conflict (id) do nothing;

  -- Only the student's own, unfinished session (a session id can't be reused
  -- to add answers to someone else's). Its course and term are used for the
  -- question totals, so a session never straddles two enrollments.
  -- Score: +100 plus 10 per right answer in a row before this one, or -100.
  -- (The right-hand sides all see the row as it was before this update.)
  update public.chapter_quiz_sessions s
  set correct           = s.correct + v_correct::int,
      incorrect         = s.incorrect + (not v_correct)::int,
      first_try_correct = s.first_try_correct + (v_correct and v_first)::int,
      score             = s.score + case when v_correct then 100 + 10 * s.streak else -100 end,
      streak            = case when v_correct then s.streak + 1 else 0 end,
      best_streak       = case when v_correct then greatest(s.best_streak, s.streak + 1)
                               else s.best_streak end,
      last_at           = now()
  where s.id = p_session and s.user_id = auth.uid() and s.completed_at is null
  returning s.course, s.term into v_course, v_term;
  if not found then
    return;
  end if;

  insert into public.chapter_quiz_answers as a
    (user_id, course, term, chapter, question, label, correct, incorrect, first_try_correct, first_try_total)
  values (auth.uid(), v_course, v_term, v_chapter, v_question, left(p_label, 500),
          v_correct::int, (not v_correct)::int, (v_correct and v_first)::int, v_first::int)
  on conflict (user_id, course, term, chapter, question) do update
    set correct           = a.correct + excluded.correct,
        incorrect         = a.incorrect + excluded.incorrect,
        first_try_correct = a.first_try_correct + excluded.first_try_correct,
        first_try_total   = a.first_try_total + excluded.first_try_total,
        label             = coalesce(excluded.label, a.label),
        last_at           = now();
end;
$$;

-- Every question answered correctly: the session is finished. (p_course is
-- accepted because the sign-in gate sends it with every call; the session
-- already knows its course.)
drop function if exists public.record_chapter_quiz_finish(uuid);
create or replace function public.record_chapter_quiz_finish(p_session uuid, p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or p_session is null then
    return;
  end if;
  update public.chapter_quiz_sessions s
  set completed_at = now(), last_at = now()
  where s.id = p_session and s.user_id = auth.uid() and s.completed_at is null;
end;
$$;

revoke all on function public.record_chapter_quiz_answer(uuid, text, text, integer, text, text, boolean, boolean, text) from public, anon;
grant execute on function public.record_chapter_quiz_answer(uuid, text, text, integer, text, text, boolean, boolean, text) to authenticated;
revoke all on function public.record_chapter_quiz_finish(uuid, text) from public, anon;
grant execute on function public.record_chapter_quiz_finish(uuid, text) to authenticated;

-- 5d. Weekly quiz leaderboard -----------------------------------------------------
-- When a student finishes a chapter or unit quiz, the quiz page shows the top
-- ten quiz scores in their class (course and term) for the current week. A
-- week runs Saturday through Friday, Chapel Hill time, so it "ends on Friday".
-- A quiz counts toward the week it was started in, and a student's weekly
-- score is the sum of the points from every quiz they started that week (the
-- same points as the Quiz scores tab).
--
-- Privacy (FERPA): quiz scores are education records, so the leaderboard
-- never shows students' names. Each student gets a made-up leaderboard name,
-- such as "Swift Meridian", from a hash of their account, course and term.
-- It stays the same all term, other students can't work out whose it is, and
-- the student sees their own row marked "You". The admin page's Weekly
-- quizzes tab shows each student's real name next to their leaderboard name.

-- The Friday that ends the week containing p_at (Chapel Hill time).
create or replace function public.sds_quiz_week_end(p_at timestamptz default now())
returns date
language sql
stable
set search_path = ''
as $$
  select d + ((12 - extract(dow from d)::int) % 7)
  from (select (p_at at time zone 'America/New_York')::date as d) x;
$$;

-- The first and last moment of the week that ends on p_week_end.
create or replace function public.sds_quiz_week_bounds(p_week_end date)
returns table (starts timestamptz, ends timestamptz)
language sql
stable
set search_path = ''
as $$
  select ((p_week_end - 6)::timestamp at time zone 'America/New_York'),
         ((p_week_end + 1)::timestamp at time zone 'America/New_York');
$$;

-- A student's leaderboard name in one course and term.
create or replace function public.sds_quiz_nickname(p_user uuid, p_course text, p_term text)
returns text
language sql
immutable
set search_path = ''
as $$
  with h as (
    select md5(p_user::text || '|' || p_course || '|' || p_term || '|leaderboard') as x
  ), w as (
    select array['Swift', 'Bold', 'Bright', 'Calm', 'Clever', 'Daring', 'Eager', 'Fearless',
                 'Gentle', 'Golden', 'Happy', 'Keen', 'Lively', 'Lucky', 'Mighty', 'Nimble',
                 'Noble', 'Patient', 'Quick', 'Quiet', 'Rapid', 'Ready', 'Sharp', 'Silver',
                 'Steady', 'Sunny', 'Tidy', 'Brave', 'Witty', 'Zesty', 'Cosmic', 'Crimson',
                 'Azure', 'Amber', 'Coral', 'Jade', 'Misty', 'Rugged', 'Rocky', 'Sandy',
                 'Snowy', 'Stormy', 'Windy', 'Wild', 'Polar', 'Tropical', 'Arctic', 'Coastal',
                 'Northern', 'Southern', 'Eastern', 'Western', 'Lofty', 'Hidden', 'Wandering', 'Roving',
                 'Curious', 'Jolly', 'Plucky', 'Spry', 'Stellar', 'Radiant', 'Vivid', 'Breezy'] as adj,
           array['Meridian', 'Contour', 'Compass', 'Atlas', 'Raster', 'Pixel', 'Vector', 'Polygon',
                 'Vertex', 'Node', 'Datum', 'Geoid', 'Ellipsoid', 'Azimuth', 'Bearing', 'Latitude',
                 'Longitude', 'Equator', 'Isobar', 'Isoline', 'Hillshade', 'Watershed', 'Delta', 'Estuary',
                 'Mesa', 'Butte', 'Ridge', 'Summit', 'Canyon', 'Glacier', 'Fjord', 'Lagoon',
                 'Atoll', 'Prairie', 'Tundra', 'Savanna', 'Plateau', 'Valley', 'Basin', 'Cartographer',
                 'Surveyor', 'Navigator', 'Explorer', 'Pathfinder', 'Wayfinder', 'Mapper', 'Geocoder', 'Buffer',
                 'Centroid', 'Graticule', 'Benchmark', 'Transect', 'Quadrangle', 'Legend', 'Scale Bar', 'Basemap',
                 'Layer', 'Waypoint', 'Landmark', 'Isthmus', 'Peninsula', 'Archipelago', 'Monadnock', 'Sandhill'] as noun
  )
  select w.adj[1 + (('x' || substr(h.x, 1, 7))::bit(28)::int % 64)] || ' ' ||
         w.noun[1 + (('x' || substr(h.x, 8, 7))::bit(28)::int % 64)]
  from h, w;
$$;

-- Leaderboard names for everyone on a course and term's roster. Two students
-- whose names come out the same get " 2", " 3", ... in the order they were
-- added, so every name on a leaderboard is different.
create or replace function public.sds_quiz_nicknames(p_course text, p_term text)
returns table (user_id uuid, nickname text)
language sql
stable
set search_path = ''
as $$
  select n.user_id,
         n.base || case when n.k > 1 then ' ' || n.k else '' end
  from (
    select r.user_id, x.base,
           row_number() over (partition by x.base order by r.added_at, r.code) as k
    from public.roster r
    cross join lateral (select public.sds_quiz_nickname(r.user_id, r.course, r.term) as base) x
    where r.course = p_course and r.term = p_term and r.user_id is not null
  ) n;
$$;

revoke all on function public.sds_quiz_week_end(timestamptz) from public, anon;
grant execute on function public.sds_quiz_week_end(timestamptz) to authenticated;
revoke all on function public.sds_quiz_week_bounds(date) from public, anon;
grant execute on function public.sds_quiz_week_bounds(date) to authenticated;
revoke all on function public.sds_quiz_nickname(uuid, text, text) from public, anon, authenticated;
revoke all on function public.sds_quiz_nicknames(text, text) from public, anon, authenticated;

-- This week's top ten in the caller's class, plus the caller's own row when
-- they aren't in the top ten. Ties share a rank. Only leaderboard names,
-- scores and quiz counts come back, never names, emails or account ids.
-- Instructors (and anyone without an active enrollment) get no rows.
drop function if exists public.quiz_week_leaderboard(text);
create or replace function public.quiz_week_leaderboard(p_course text default null)
returns table (
  rank bigint, name text, score bigint, quizzes bigint, is_me boolean,
  students bigint, week_start date, week_end date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
  v_end    date := public.sds_quiz_week_end(now());
  v_from   timestamptz;
  v_to     timestamptz;
begin
  if auth.uid() is null then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  select b.starts, b.ends into v_from, v_to from public.sds_quiz_week_bounds(v_end) b;

  return query
    with totals as (
      select s.user_id, sum(s.score)::bigint as score, count(*)::bigint as quizzes
      from public.chapter_quiz_sessions s
      join public.roster r on r.user_id = s.user_id and r.course = s.course and r.term = s.term
      where s.course = v_course and s.term = v_term and r.active
        and s.started_at >= v_from and s.started_at < v_to
        and (s.correct + s.incorrect) > 0
      group by s.user_id
    ), ranked as (
      select t.*, rank() over (order by t.score desc) as rnk,
             row_number() over (order by t.score desc, t.quizzes desc, t.user_id) as pos,
             count(*) over () as n
      from totals t
    )
    select k.rnk, coalesce(nn.nickname, 'Classmate'), k.score, k.quizzes,
           k.user_id = auth.uid(), k.n, v_end - 6, v_end
    from ranked k
    left join public.sds_quiz_nicknames(v_course, v_term) nn on nn.user_id = k.user_id
    where k.pos <= 10 or k.user_id = auth.uid()
    order by k.pos;
end;
$$;

revoke all on function public.quiz_week_leaderboard(text) from public, anon;
grant execute on function public.quiz_week_leaderboard(text) to authenticated;

-- 6. Admin page functions (instructors only) ------------------------------------
-- Used by geog215.org/admin/. Each one stops with "Instructors only." unless
-- the caller is signed in as an instructor, so the admin page can't be used by
-- anyone else even though the page itself is public.
--
-- They all take p_course (a course code) and most take p_term. The admin page
-- always sends one course; p_course null means every course you teach, and
-- p_term null means every term. Progress always comes with its own course and
-- term, so a student's work in two classes (or two terms) stays apart.

drop function if exists public.require_instructor();

-- The courses the caller may see: p_course alone, or every course they teach
-- when p_course is null. Stops unless they're an instructor of it.
create or replace function public.require_instructor(p_course text default null)
returns text[]
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course  text := nullif(lower(btrim(coalesce(p_course, ''))), '');
  v_courses text[];
begin
  if not public.is_instructor(v_course) then
    raise exception 'Instructors only.' using errcode = '42501';
  end if;
  select coalesce(array_agg(c.course order by c.course), '{}') into v_courses
  from public.courses c
  where (v_course is null or c.course = v_course) and public.is_instructor(c.course);
  if v_course is not null and v_courses = '{}' then
    raise exception 'No course has the code %.', p_course;
  end if;
  return v_courses;
end;
$$;

revoke all on function public.require_instructor(text) from public, anon, authenticated;

-- Same page naming as record_page_visit (older rows may still end in .html).
create or replace function public.normalize_page(p_page text)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(nullif(
    regexp_replace(regexp_replace(coalesce(p_page, '/'), '\.html$', ''),
                   '(^|/)index$', '\1'), ''), '/');
$$;

-- The courses you teach, with their terms (newest first) and student counts.
-- The admin page's course and term pickers come from this.
create or replace function public.admin_courses()
returns table (course text, title text, site_url text, terms text[], students bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(null);
begin
  return query
    select c.course, c.title, c.site_url,
           coalesce((select array_agg(t.term order by t.newest desc)
                     from (select r.term, max(r.added_at) as newest
                           from public.roster r where r.course = c.course
                           group by r.term) t), '{}'),
           (select count(*) from public.roster r where r.course = c.course)
    from public.courses c
    where c.course = any (v_courses)
    order by c.course;
end;
$$;

-- Every enrollment with its status and activity totals for that course and
-- term. (Dropped first because its columns change from time to time:
-- passwords were retired, then quiz and code totals were added, then chapter
-- quiz scores, then course and term.)
drop function if exists public.admin_roster();
drop function if exists public.admin_roster(text, text);
create or replace function public.admin_roster(p_course text default null, p_term text default null)
returns table (
  code text, course text, term text, student_name text, email text, note text, active boolean,
  signed_in boolean, claimed_at timestamptz, added_at timestamptz,
  pages_opened bigint, total_visits bigint, last_active timestamptz,
  quiz_answered bigint, quiz_correct bigint, code_runs bigint, code_errors bigint,
  cq_correct bigint, cq_incorrect bigint, cq_completed bigint, cq_score bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, r.course, r.term, r.student_name, r.email, r.note, r.active,
           r.user_id is not null, r.claimed_at, r.added_at,
           count(distinct public.normalize_page(p.page)) filter (where p.page is not null),
           coalesce(sum(p.visits), 0)::bigint,
           greatest(max(p.last_visit),
                    (select max(q.last_at) from public.quiz_responses q
                     where q.user_id = r.user_id and q.course = r.course and q.term = r.term),
                    (select max(c.last_run) from public.code_runs c
                     where c.user_id = r.user_id and c.course = r.course and c.term = r.term),
                    (select max(s.last_at) from public.chapter_quiz_sessions s
                     where s.user_id = r.user_id and s.course = r.course and s.term = r.term)),
           (select count(*) from public.quiz_responses q
            where q.user_id = r.user_id and q.course = r.course and q.term = r.term),
           (select count(*) from public.quiz_responses q
            where q.user_id = r.user_id and q.course = r.course and q.term = r.term and q.ever_correct),
           (select coalesce(sum(c.runs), 0) from public.code_runs c
            where c.user_id = r.user_id and c.course = r.course and c.term = r.term)::bigint,
           (select coalesce(sum(c.error_runs), 0) from public.code_runs c
            where c.user_id = r.user_id and c.course = r.course and c.term = r.term)::bigint,
           (select coalesce(sum(s.correct), 0) from public.chapter_quiz_sessions s
            where s.user_id = r.user_id and s.course = r.course and s.term = r.term)::bigint,
           (select coalesce(sum(s.incorrect), 0) from public.chapter_quiz_sessions s
            where s.user_id = r.user_id and s.course = r.course and s.term = r.term)::bigint,
           (select count(*) from public.chapter_quiz_sessions s
            where s.user_id = r.user_id and s.course = r.course and s.term = r.term
              and s.completed_at is not null),
           (select coalesce(sum(s.score), 0) from public.chapter_quiz_sessions s
            where s.user_id = r.user_id and s.course = r.course and s.term = r.term)::bigint
    from public.roster r
    left join public.page_progress p
      on p.user_id = r.user_id and p.course = r.course and p.term = r.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by r.code
    order by r.student_name, r.code;
end;
$$;

-- Add students to one course and term. p_students is a JSON array like
--   [{"name": "Ada Lovelace", "email": "ada@unc.edu"}, ...]
-- Returns each new student. Emails already on the roster for that course and
-- term are skipped (not returned). Without p_course, you must teach exactly
-- one course; without p_term, the course's newest term is used.
drop function if exists public.admin_add_students(text[], text);
drop function if exists public.admin_add_students(jsonb, text);
create or replace function public.admin_add_students(
  p_students jsonb, p_note text default null, p_course text default null, p_term text default null)
returns table (student_name text, email text, code text)
language plpgsql
volatile
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  bad       text;
  v_courses text[] := public.require_instructor(p_course);
  v_course  text;
  v_term    text := nullif(btrim(coalesce(p_term, '')), '');
begin
  if array_length(v_courses, 1) is distinct from 1 then
    raise exception 'Pick a course to add students to.';
  end if;
  v_course := v_courses[1];
  if v_term is null then
    select r.term into v_term from public.roster r
    where r.course = v_course order by r.added_at desc limit 1;
  end if;
  if v_term is null then
    raise exception 'Enter a term, for example Spring 2027.';
  end if;
  if length(v_term) > 40 then
    raise exception 'Keep the term under 40 characters.';
  end if;
  if jsonb_typeof(p_students) is distinct from 'array' then
    raise exception 'Send a list of students.';
  end if;
  if jsonb_array_length(p_students) > 500 then
    raise exception 'Add at most 500 students at a time.';
  end if;

  select x.e into bad
  from (
    select lower(btrim(coalesce(el ->> 'email', ''))) as e
    from jsonb_array_elements(p_students) as el
  ) x
  where x.e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
  limit 1;
  if found then
    raise exception 'Not a valid email address: "%".', bad;
  end if;

  return query
    insert into public.roster as r (course, term, student_name, email, note)
    select v_course, v_term,
           coalesce(nullif(btrim(t.el ->> 'name'), ''), split_part(lower(btrim(t.el ->> 'email')), '@', 1)),
           lower(btrim(t.el ->> 'email')),
           nullif(btrim(coalesce(p_note, '')), '')
    from jsonb_array_elements(p_students) with ordinality as t(el, ord)
    order by t.ord
    on conflict (course, term, email) do nothing
    returning r.student_name, r.email, r.code;
end;
$$;

-- An enrollment the caller may change: its course, term and account.
create or replace function public.admin_enrollment(p_code text)
returns table (course text, term text, user_id uuid)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(null);
begin
  return query
    select r.course, r.term, r.user_id from public.roster r
    where r.code = upper(btrim(p_code)) and r.course = any (v_courses);
  if not found then raise exception 'No student has the code %.', p_code; end if;
end;
$$;

revoke all on function public.admin_enrollment(text) from public, anon, authenticated;

-- Lock a student out of that course (false) or let them back in (true).
create or replace function public.admin_set_active(p_code text, p_active boolean)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform public.admin_enrollment(p_code);
  update public.roster r set active = p_active where r.code = upper(btrim(p_code));
end;
$$;

-- Password resets were retired with passwords.
drop function if exists public.admin_allow_reset(text, boolean);

-- Remove a student from one course and term: the roster row and their
-- progress there. Their account goes too, unless they're on the roster for
-- another course or term (or are an instructor).
create or replace function public.admin_delete_student(p_code text)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
  v_user   uuid;
begin
  select e.course, e.term, e.user_id into v_course, v_term, v_user
  from public.admin_enrollment(p_code) e;
  delete from public.roster r where r.code = upper(btrim(p_code));
  if v_user is null then
    return;
  end if;
  delete from public.page_progress x
  where x.user_id = v_user and x.course = v_course and x.term = v_term;
  delete from public.quiz_responses x
  where x.user_id = v_user and x.course = v_course and x.term = v_term;
  delete from public.code_runs x
  where x.user_id = v_user and x.course = v_course and x.term = v_term;
  delete from public.chapter_quiz_answers x
  where x.user_id = v_user and x.course = v_course and x.term = v_term;
  delete from public.chapter_quiz_sessions x
  where x.user_id = v_user and x.course = v_course and x.term = v_term;
  -- (questions exists once section 7 below has run.)
  if to_regclass('public.questions') is not null then
    delete from public.questions x
    where x.user_id = v_user and x.course = v_course and x.term = v_term;
  end if;
  -- (poll_responses exists once section 8 below has run.)
  if to_regclass('public.poll_responses') is not null then
    delete from public.poll_responses x
    where x.user_id = v_user and x.course = v_course and x.term = v_term;
  end if;
  if not exists (select 1 from public.roster r where r.user_id = v_user)
     and not exists (select 1 from public.instructors i, auth.users u
                     where u.id = v_user and i.email = lower(btrim(u.email))) then
    delete from auth.users u where u.id = v_user;
  end if;
end;
$$;

-- Most recent page visits.
drop function if exists public.admin_activity(integer);
drop function if exists public.admin_activity(integer, text, text);
create or replace function public.admin_activity(
  p_limit integer default 200, p_course text default null, p_term text default null)
returns table (
  student_name text, code text, page text,
  first_visit timestamptz, last_visit timestamptz, visits integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.code, public.normalize_page(p.page),
           p.first_visit, p.last_visit, p.visits
    from public.page_progress p
    join public.roster r on r.user_id = p.user_id and r.course = p.course and r.term = p.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    order by p.last_visit desc
    limit least(greatest(coalesce(p_limit, 200), 1), 2000);
end;
$$;

-- Each page: how many students have opened it, and how often.
drop function if exists public.admin_pages();
drop function if exists public.admin_pages(text, text);
create or replace function public.admin_pages(p_course text default null, p_term text default null)
returns table (course text, page text, students bigint, visits bigint, last_visit timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select p.course, public.normalize_page(p.page) as pg,
           count(distinct p.user_id),
           sum(p.visits)::bigint,
           max(p.last_visit)
    from public.page_progress p
    join public.roster r on r.user_id = p.user_id and r.course = p.course and r.term = p.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by p.course, pg
    order by p.course, pg;
end;
$$;

-- Each quiz question: how many students answered it and got it right.
drop function if exists public.admin_quiz();
drop function if exists public.admin_quiz(text, text);
create or replace function public.admin_quiz(p_course text default null, p_term text default null)
returns table (
  course text, page text, question text, label text, students bigint,
  students_correct bigint, attempts bigint, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select q.course, q.page, q.question, max(q.label),
           count(*), count(*) filter (where q.ever_correct),
           sum(q.attempts)::bigint, max(q.last_at)
    from public.quiz_responses q
    join public.roster r on r.user_id = q.user_id and r.course = q.course and r.term = q.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by q.course, q.page, q.question
    order by q.course, q.page, min(q.first_at);
end;
$$;

-- One enrollment's quiz answers (p_code), or everyone's, newest first.
drop function if exists public.admin_quiz_responses(text, integer);
drop function if exists public.admin_quiz_responses(text, integer, text, text);
create or replace function public.admin_quiz_responses(
  p_code text default null, p_limit integer default 1000,
  p_course text default null, p_term text default null)
returns table (
  student_name text, code text, page text, question text, label text,
  attempts integer, correct boolean, ever_correct boolean, last_answer text,
  first_at timestamptz, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.code, q.page, q.question, q.label,
           q.attempts, q.correct, q.ever_correct, q.last_answer, q.first_at, q.last_at
    from public.quiz_responses q
    join public.roster r on r.user_id = q.user_id and r.course = q.course and r.term = q.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and (p_code is null or r.code = upper(btrim(p_code)))
    order by q.last_at desc
    limit least(greatest(coalesce(p_limit, 1000), 1), 5000);
end;
$$;

-- Each code cell: how many students ran it, how often, and how often it errored.
drop function if exists public.admin_code();
drop function if exists public.admin_code(text, text);
create or replace function public.admin_code(p_course text default null, p_term text default null)
returns table (
  course text, page text, cell text, label text, students bigint,
  runs bigint, error_runs bigint, last_run timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select c.course, c.page, c.cell, max(c.label), count(*),
           sum(c.runs)::bigint, sum(c.error_runs)::bigint, max(c.last_run)
    from public.code_runs c
    join public.roster r on r.user_id = c.user_id and r.course = c.course and r.term = c.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by c.course, c.page, c.cell
    order by c.course, c.page, min(c.first_run);
end;
$$;

-- One enrollment's code runs (p_code), or everyone's, newest first.
drop function if exists public.admin_code_runs(text, integer);
drop function if exists public.admin_code_runs(text, integer, text, text);
create or replace function public.admin_code_runs(
  p_code text default null, p_limit integer default 1000,
  p_course text default null, p_term text default null)
returns table (
  student_name text, code text, page text, cell text, label text,
  runs integer, error_runs integer, last_code text, last_error boolean,
  first_run timestamptz, last_run timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.code, c.page, c.cell, c.label,
           c.runs, c.error_runs, c.last_code, c.last_error, c.first_run, c.last_run
    from public.code_runs c
    join public.roster r on r.user_id = c.user_id and r.course = c.course and r.term = c.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and (p_code is null or r.code = upper(btrim(p_code)))
    order by c.last_run desc
    limit least(greatest(coalesce(p_limit, 1000), 1), 5000);
end;
$$;

-- Chapter quizzes: one row per enrollment and chapter. score is the sum over
-- all of that student's quizzes for the chapter; best_score is their best one
-- quiz. (Dropped first because its columns have changed.)
drop function if exists public.admin_chapter_quizzes();
drop function if exists public.admin_chapter_quizzes(text, text);
create or replace function public.admin_chapter_quizzes(p_course text default null, p_term text default null)
returns table (
  student_name text, code text, chapter text, chapter_title text,
  started bigint, completed bigint, correct bigint, incorrect bigint,
  best_first_try numeric, last_at timestamptz,
  score bigint, best_score integer, best_streak integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.code, s.chapter, max(s.chapter_title),
           count(*), count(*) filter (where s.completed_at is not null),
           sum(s.correct)::bigint, sum(s.incorrect)::bigint,
           -- best share of a finished session's questions right on the first try
           max(round(100.0 * s.first_try_correct / nullif(s.questions, 0), 1))
             filter (where s.completed_at is not null),
           max(s.last_at),
           sum(s.score)::bigint, max(s.score), max(s.best_streak)
    from public.chapter_quiz_sessions s
    join public.roster r on r.user_id = s.user_id and r.course = s.course and r.term = s.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by r.code, r.student_name, s.chapter
    order by r.student_name, s.chapter;
end;
$$;

-- Chapter quizzes: each question's totals across the class.
drop function if exists public.admin_chapter_quiz_questions();
drop function if exists public.admin_chapter_quiz_questions(text, text);
create or replace function public.admin_chapter_quiz_questions(p_course text default null, p_term text default null)
returns table (
  course text, chapter text, question text, label text, students bigint,
  correct bigint, incorrect bigint, first_try_correct bigint, first_try_total bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select a.course, a.chapter, a.question, max(a.label), count(*),
           sum(a.correct)::bigint, sum(a.incorrect)::bigint,
           sum(a.first_try_correct)::bigint, sum(a.first_try_total)::bigint
    from public.chapter_quiz_answers a
    join public.roster r on r.user_id = a.user_id and r.course = a.course and r.term = a.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by a.course, a.chapter, a.question
    order by a.course, a.chapter, a.question;
end;
$$;

-- Weekly quizzes: one row per enrollment and quiz bank for the week that ends
-- on p_week_end (a Friday; the current week when null), from quizzes started
-- that week (see 5d). nickname is the student's name on the students'
-- weekly leaderboard.
drop function if exists public.admin_quiz_week(text, text, date);
create or replace function public.admin_quiz_week(
  p_course text default null, p_term text default null, p_week_end date default null)
returns table (
  student_name text, code text, nickname text, chapter text, chapter_title text,
  started bigint, completed bigint, correct bigint, incorrect bigint,
  score bigint, best_score integer, best_streak integer, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
  v_end     date := public.sds_quiz_week_end(coalesce(p_week_end::timestamp at time zone 'America/New_York', now()));
  v_from    timestamptz;
  v_to      timestamptz;
begin
  select b.starts, b.ends into v_from, v_to from public.sds_quiz_week_bounds(v_end) b;
  return query
    select r.student_name, r.code,
           (select nn.nickname from public.sds_quiz_nicknames(r.course, r.term) nn
            where nn.user_id = r.user_id),
           s.chapter, max(s.chapter_title),
           count(*), count(*) filter (where s.completed_at is not null),
           sum(s.correct)::bigint, sum(s.incorrect)::bigint,
           sum(s.score)::bigint, max(s.score), max(s.best_streak), max(s.last_at)
    from public.chapter_quiz_sessions s
    join public.roster r on r.user_id = s.user_id and r.course = s.course and r.term = s.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and s.started_at >= v_from and s.started_at < v_to
    group by r.code, r.student_name, r.user_id, r.course, r.term, s.chapter
    order by r.student_name, s.chapter;
end;
$$;

-- 7. Questions on highlighted text -------------------------------------------
-- A signed-in student highlights text in a chapter, clicks "Ask a question",
-- and types a question (assets/questions.html). record_question() saves it
-- here and emails it to the course's questions_email (one email per question,
-- sent through Resend by pg_net; see "Questions" in supabase/README.md). You
-- answer on the admin page's Questions tab, and the student sees your answer
-- under "My questions" on the site.
--
-- Email needs two things, both done once:
--   * your Resend API key in Supabase Vault, named resend_api_key:
--       select vault.create_secret('re_...', 'resend_api_key');
--   * courses.questions_email set (GEOG 215 starts as daveparr@unc.edu).
-- Without them, questions are still saved; they just aren't emailed.
--
-- Resend's free plan sends 100 emails a day, shared with sign-in codes. So
-- question emails stop for the rest of a 24-hour window after
-- sds_question_email_daily_limit() of them (questions are still saved and
-- shown on the admin page), and one student can ask at most
-- sds_question_student_daily_limit() questions in 24 hours.
create extension if not exists pg_net;

alter table public.courses add column if not exists questions_email text;
update public.courses set questions_email = 'daveparr@unc.edu'
where course = 'geog215' and questions_email is null;

create table if not exists public.questions (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references auth.users (id) on delete cascade,
  course           text not null references public.courses (course) on update cascade,
  term             text not null,
  from_instructor  boolean not null default false,  -- a test question from an instructor
  page             text not null,                    -- e.g. /chapters/r-basics
  page_title       text,
  section          text,                             -- the heading the text is under
  anchor           text,                             -- that heading's id, e.g. sec-vectors
  highlighted      text not null,                    -- the text the student highlighted
  question         text not null,
  asked_at         timestamptz not null default now(),
  status           text not null default 'open'
                   check (status in ('open', 'answered', 'closed')),
  answer           text,
  answered_at      timestamptz,
  answered_by      text,
  email_status     text,          -- queued / not sent: daily limit / not sent: no key / ...
  email_request_id bigint         -- pg_net request, to look up whether Resend took it
);

create index if not exists questions_enrollment_idx on public.questions (course, term, asked_at desc);
create index if not exists questions_user_idx on public.questions (user_id, asked_at desc);

alter table public.questions enable row level security;
revoke all on table public.questions from anon, authenticated;
grant select on table public.questions to authenticated;

-- Students see their own questions and your answers; nobody else's.
drop policy if exists "Students read their own questions" on public.questions;
create policy "Students read their own questions"
  on public.questions for select
  to authenticated
  using (user_id = (select auth.uid()));

create or replace function public.sds_question_email_daily_limit()
returns integer language sql immutable set search_path = '' as $$ select 60 $$;

create or replace function public.sds_question_student_daily_limit()
returns integer language sql immutable set search_path = '' as $$ select 20 $$;

-- Helpers for the email: HTML-escape student text, and percent-encode the
-- highlighted text for the link back to it.
create or replace function public.sds_html(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select replace(replace(replace(replace(replace(coalesce(p, ''),
    '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;'), '''', '&#39;');
$$;

create or replace function public.sds_urlencode(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(string_agg(
    case when t.ch ~ '^[A-Za-z0-9._~-]$' then t.ch
         else (select string_agg('%' || upper(lpad(to_hex(get_byte(b.v, i)), 2, '0')), '' order by i)
               from (select convert_to(t.ch, 'UTF8') as v) b,
                    generate_series(0, length(convert_to(t.ch, 'UTF8')) - 1) as i)
    end, '' order by t.n), '')
  from regexp_split_to_table(coalesce(p, ''), '') with ordinality as t(ch, n);
$$;

-- The link in the email and on the admin page: the page, plus ?sds-ask= (the
-- start of the highlighted text) and &sds-sec= (the heading's id). The site
-- scrolls to that text and marks it (assets/questions.html).
create or replace function public.sds_question_link(p_id uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(nullif(rtrim(c.site_url, '/'), ''), 'https://geog215.org')
         || q.page
         || '?sds-ask=' || public.sds_urlencode(left(regexp_replace(q.highlighted, '\s+', ' ', 'g'), 120))
         || case when nullif(q.anchor, '') is null then ''
                 else '&sds-sec=' || public.sds_urlencode(q.anchor) end
  from public.questions q
  join public.courses c on c.course = q.course
  where q.id = p_id;
$$;

revoke all on function public.sds_question_link(uuid) from public, anon, authenticated;

-- Email one question to the course's questions_email through Resend. Never
-- raises: a question is saved even if the email can't be sent. Returns the
-- email status it recorded. The email never names the student or includes
-- their email address (UNC's mail filtering held emails that did); who asked
-- is on the admin page's Questions tab.
create or replace function public.sds_email_question(p_id uuid)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  q        public.questions;
  v_to     text;
  v_title  text;
  v_key    text;
  v_who    text;
  v_link   text;
  v_status text;
  v_req    bigint;
  v_html   text;
  v_text   text;
begin
  select * into q from public.questions where id = p_id;
  if not found then
    return null;
  end if;
  select c.questions_email, c.title into v_to, v_title
  from public.courses c where c.course = q.course;

  if nullif(btrim(coalesce(v_to, '')), '') is null then
    v_status := 'not sent: no questions_email for the course';
  elsif (select count(*) from public.questions x
         where x.email_status = 'queued' and x.asked_at > now() - interval '24 hours')
        >= public.sds_question_email_daily_limit() then
    v_status := 'not sent: daily email limit';
  else
    begin
      select s.decrypted_secret into v_key
      from vault.decrypted_secrets s where s.name = 'resend_api_key' limit 1;
    exception when others then
      v_key := null;
    end;
    if v_key is null then
      v_status := 'not sent: no resend_api_key in Vault';
    end if;
  end if;

  if v_status is null then
    v_who := case when q.from_instructor then 'An instructor (test question)' else 'A student' end;
    v_link := public.sds_question_link(q.id);

    v_html :=
      '<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.45;color:#1f2933">'
      || '<p>' || v_who || ' asked a question on <a href="' || public.sds_html(v_link) || '">'
      || public.sds_html(coalesce(nullif(q.page_title, ''), q.page)) || '</a>'
      || coalesce(', in <em>' || public.sds_html(nullif(q.section, '')) || '</em>', '') || '.</p>'
      || '<p style="margin:0 0 4px;color:#52606d;font-size:13px">Highlighted text:</p>'
      || '<blockquote style="margin:0 0 16px;padding:8px 12px;border-left:4px solid #f2c94c;background:#fffbea">'
      || replace(public.sds_html(q.highlighted), E'\n', '<br>') || '</blockquote>'
      || '<p style="margin:0 0 4px;color:#52606d;font-size:13px">Question:</p>'
      || '<p style="margin:0 0 16px;white-space:pre-wrap">' || public.sds_html(q.question) || '</p>'
      || '<p><a href="' || public.sds_html(v_link) || '">Open this spot in the textbook</a>'
      || ' &middot; <a href="https://geog215.org/admin/">Answer on the admin page</a></p>'
      || '<p style="color:#52606d;font-size:13px">The admin page shows who asked. '
      || 'An answer there shows to the student on the site under "My questions".</p>'
      || '</div>';
    v_text :=
      v_who || ' asked a question on '
      || coalesce(nullif(q.page_title, ''), q.page)
      || coalesce(', in "' || nullif(q.section, '') || '"', '') || E'.\n\n'
      || E'Highlighted text:\n> ' || replace(q.highlighted, E'\n', E'\n> ') || E'\n\n'
      || E'Question:\n' || q.question || E'\n\n'
      || 'Open this spot: ' || v_link || E'\n'
      || E'Answer on the admin page: https://geog215.org/admin/\n';

    begin
      select net.http_post(
        url     := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || v_key,
                                      'Content-Type', 'application/json'),
        body    := jsonb_strip_nulls(jsonb_build_object(
          'from',     coalesce(nullif(btrim(split_part(v_title, ':', 1)), ''), upper(q.course))
                      || ' Questions <questions@mail.geog215.org>',
          'to',       jsonb_build_array(btrim(v_to)),
          'subject',  'New question on ' || left(coalesce(nullif(q.page_title, ''), q.page), 80),
          'html',     v_html,
          'text',     v_text))
      ) into v_req;
      v_status := 'queued';
    exception when others then
      v_status := 'not sent: ' || left(sqlerrm, 200);
    end;
  end if;

  update public.questions
  set email_status = v_status, email_request_id = v_req
  where id = p_id;
  return v_status;
end;
$$;

revoke all on function public.sds_email_question(uuid) from public, anon, authenticated;

-- Ask a question. Active students of the course, plus instructors (whose
-- questions are marked as tests, so you can try it yourself). Returns the
-- new question's id.
create or replace function public.record_question(
  p_page text, p_highlighted text, p_question text,
  p_page_title text default null, p_section text default null, p_anchor text default null,
  p_course text default null)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
  v_test   boolean := false;
  v_high   text := btrim(left(coalesce(p_highlighted, ''), 2000));
  v_q      text := btrim(left(coalesce(p_question, ''), 4000));
  v_anchor text := nullif(left(btrim(coalesce(p_anchor, '')), 120), '');
  v_id     uuid;
begin
  if auth.uid() is null then
    raise exception 'Sign in to ask a question.' using errcode = '42501';
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    v_course := nullif(lower(btrim(coalesce(p_course, ''))), '');
    if v_course is null or not public.is_instructor(v_course)
       or not exists (select 1 from public.courses c where c.course = v_course) then
      raise exception 'Only students in this course can ask questions here.' using errcode = '42501';
    end if;
    v_test := true;
    select r.term into v_term from public.roster r
    where r.course = v_course order by r.added_at desc limit 1;
    v_term := coalesce(v_term, 'Test');
  end if;
  if length(v_high) < 1 then
    raise exception 'Highlight some text to ask about.';
  end if;
  if length(v_q) < 2 then
    raise exception 'Type your question.';
  end if;
  if v_anchor is not null and v_anchor !~ '^[A-Za-z0-9_:.-]+$' then
    v_anchor := null;
  end if;
  if (select count(*) from public.questions x
      where x.user_id = auth.uid() and x.asked_at > now() - interval '24 hours')
     >= public.sds_question_student_daily_limit() then
    raise exception 'You''ve asked % questions today, the most for one day. Email your instructor, or ask again tomorrow.',
      public.sds_question_student_daily_limit();
  end if;

  insert into public.questions (user_id, course, term, from_instructor, page, page_title,
                                section, anchor, highlighted, question)
  values (auth.uid(), v_course, v_term, v_test, public.normalize_page(left(p_page, 300)),
          nullif(btrim(left(coalesce(p_page_title, ''), 200)), ''),
          nullif(btrim(left(coalesce(p_section, ''), 200)), ''),
          v_anchor, v_high, v_q)
  returning id into v_id;

  perform public.sds_email_question(v_id);
  return v_id;
end;
$$;

revoke all on function public.record_question(text, text, text, text, text, text, text) from public, anon;
grant execute on function public.record_question(text, text, text, text, text, text, text) to authenticated;

-- Questions for the admin page's Questions tab, newest first. p_status is
-- open / answered / closed, or null for all. email_status becomes 'sent' or
-- 'failed (HTTP ...)' once Resend has replied (pg_net keeps replies for about
-- 6 hours; after that a queued email just shows as queued).
create or replace function public.admin_questions(
  p_course text default null, p_term text default null, p_status text default null,
  p_limit integer default 500)
returns table (
  id uuid, course text, term text, student_name text, email text, code text,
  from_instructor boolean, page text, page_title text, section text, anchor text,
  highlighted text, question text, asked_at timestamptz, status text,
  answer text, answered_at timestamptz, answered_by text, email_status text, link text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select q.id, q.course, q.term,
           coalesce(r.student_name, case when q.from_instructor then 'Instructor (test)' end, u.email),
           coalesce(r.email, lower(u.email)), r.code, q.from_instructor,
           q.page, q.page_title, q.section, q.anchor, q.highlighted, q.question, q.asked_at,
           q.status, q.answer, q.answered_at, q.answered_by,
           case
             when q.email_status = 'queued' and resp.status_code between 200 and 299 then 'sent'
             when q.email_status = 'queued' and resp.status_code is not null
               then 'failed (HTTP ' || resp.status_code || ': ' || left(coalesce(resp.content, ''), 120) || ')'
             when q.email_status = 'queued' and resp.error_msg is not null
               then 'failed (' || left(resp.error_msg, 120) || ')'
             else q.email_status
           end,
           public.sds_question_link(q.id)
    from public.questions q
    left join auth.users u on u.id = q.user_id
    left join lateral (
      select r.student_name, r.email, r.code from public.roster r
      where r.user_id = q.user_id and r.course = q.course and r.term = q.term
      order by r.added_at desc limit 1) r on true
    left join net._http_response resp on resp.id = q.email_request_id
    where q.course = any (v_courses) and (p_term is null or q.term = p_term)
      and (p_status is null or q.status = p_status)
    order by q.asked_at desc
    limit least(greatest(coalesce(p_limit, 500), 1), 5000);
end;
$$;

-- Answer a question (p_answer), or just change its status: 'answered' with an
-- answer, 'closed' (dealt with, e.g. in class or by email, without an answer
-- here), or 'open' to reopen it. The student sees the answer on the site.
create or replace function public.admin_answer_question(
  p_id uuid, p_answer text default null, p_status text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_answer text := nullif(btrim(left(coalesce(p_answer, ''), 8000)), '');
  v_status text := coalesce(nullif(btrim(coalesce(p_status, '')), ''),
                            case when v_answer is not null then 'answered' end);
begin
  select q.course into v_course from public.questions q where q.id = p_id;
  if v_course is null then
    raise exception 'That question no longer exists.';
  end if;
  perform public.require_instructor(v_course);
  if v_status is null or v_status not in ('open', 'answered', 'closed') then
    raise exception 'Status must be open, answered or closed.';
  end if;
  if v_status = 'answered' and v_answer is null
     and not exists (select 1 from public.questions q where q.id = p_id and q.answer is not null) then
    raise exception 'Type an answer first.';
  end if;
  update public.questions q
  set status      = v_status,
      answer      = coalesce(v_answer, q.answer),
      answered_at = case when v_answer is not null and v_answer is distinct from q.answer
                         then now() else q.answered_at end,
      answered_by = case when v_answer is not null and v_answer is distinct from q.answer
                         then (select lower(u.email) from auth.users u where u.id = auth.uid())
                         else q.answered_by end
  where q.id = p_id;
end;
$$;

-- Delete a question (for example a test one).
create or replace function public.admin_delete_question(p_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select q.course into v_course from public.questions q where q.id = p_id;
  if v_course is null then
    return;
  end if;
  perform public.require_instructor(v_course);
  delete from public.questions q where q.id = p_id;
end;
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'admin_courses()',
    'admin_roster(text, text)', 'admin_add_students(jsonb, text, text, text)',
    'admin_set_active(text, boolean)',
    'admin_delete_student(text)', 'admin_activity(integer, text, text)',
    'admin_pages(text, text)',
    'admin_quiz(text, text)', 'admin_quiz_responses(text, integer, text, text)',
    'admin_code(text, text)', 'admin_code_runs(text, integer, text, text)',
    'admin_chapter_quizzes(text, text)', 'admin_chapter_quiz_questions(text, text)',
    'admin_quiz_week(text, text, date)',
    'admin_questions(text, text, text, integer)', 'admin_answer_question(uuid, text, text)',
    'admin_delete_question(uuid)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;

-- 8. Polls and surveys ----------------------------------------------------------
-- Short polls and longer surveys that students take on the site
-- (assets/polls.html). Each poll belongs to one course, and to one term or to
-- every term (term null). You write and edit polls on the admin page's Polls
-- tab, open and close them there, and download the answers as CSV or Excel.
--
-- While a poll is open, a signed-in student who hasn't taken it sees a banner
-- at the top of every page. Students can change their answers until you close
-- the poll. Answers are saved with the student's account (polls aren't
-- anonymous), and students can read only their own.
--
-- Question kinds:
--   single  pick one option (radio buttons); allow_other adds "Other: ____"
--   multi   pick any number of options (checkboxes); allow_other too
--   scale   a number from scale_min to scale_max (e.g. 1 to 5), with optional
--           labels for the two ends
--   short   one line of text
--   long    a paragraph of text
-- Answers are stored as JSON keyed by question id: a string (single, short,
-- long; "Other: ..." for a typed-in other), an array of strings (multi) or a
-- number (scale).
--
-- New polls start as drafts, which students never see. Status open shows it;
-- closed hides it again and stops changes, but keeps every answer.

create table if not exists public.polls (
  id          uuid primary key default gen_random_uuid(),
  course      text not null references public.courses (course) on update cascade,
  term        text,                                  -- null: every term of the course
  title       text not null,
  intro       text,                                  -- shown above the questions
  status      text not null default 'draft'
              check (status in ('draft', 'open', 'closed')),
  seed_key    text,                                  -- the built-in example poll(s)
  created_at  timestamptz not null default now(),
  created_by  text,
  updated_at  timestamptz not null default now(),
  opened_at   timestamptz,
  closed_at   timestamptz
);

create unique index if not exists polls_seed_idx on public.polls (course, seed_key)
  where seed_key is not null;
create index if not exists polls_course_idx on public.polls (course, status);

create table if not exists public.poll_questions (
  id           uuid primary key default gen_random_uuid(),
  poll_id      uuid not null references public.polls (id) on delete cascade,
  position     integer not null default 0,
  kind         text not null check (kind in ('single', 'multi', 'scale', 'short', 'long')),
  prompt       text not null,
  help         text,                                 -- smaller text under the question
  options      text[] not null default '{}',         -- single / multi
  allow_other  boolean not null default false,       -- single / multi
  required     boolean not null default false,
  scale_min    integer not null default 1,
  scale_max    integer not null default 5,
  min_label    text,                                 -- e.g. "Not at all"
  max_label    text                                  -- e.g. "Very"
);

create index if not exists poll_questions_poll_idx on public.poll_questions (poll_id, position);

-- One response per student per poll (changing answers updates it).
create table if not exists public.poll_responses (
  id               uuid primary key default gen_random_uuid(),
  poll_id          uuid not null references public.polls (id) on delete cascade,
  user_id          uuid not null references auth.users (id) on delete cascade,
  course           text not null references public.courses (course) on update cascade,
  term             text not null,
  from_instructor  boolean not null default false,   -- an instructor trying it out
  answers          jsonb not null default '{}'::jsonb,
  submitted_at     timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (poll_id, user_id)
);

create index if not exists poll_responses_enrollment_idx on public.poll_responses (course, term);
create index if not exists poll_responses_user_idx on public.poll_responses (user_id);

alter table public.polls enable row level security;
alter table public.poll_questions enable row level security;
alter table public.poll_responses enable row level security;
-- Students reach polls only through the functions below. They may read their
-- own responses; nobody can read anyone else's from the browser.
revoke all on table public.polls from anon, authenticated;
revoke all on table public.poll_questions from anon, authenticated;
revoke all on table public.poll_responses from anon, authenticated;
grant select on table public.poll_responses to authenticated;

drop policy if exists "Students read their own poll responses" on public.poll_responses;
create policy "Students read their own poll responses"
  on public.poll_responses for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Who is taking a poll: the caller's enrollment that the poll is for (course
-- and term), or an instructor of the course trying it out (test = true; the
-- term is the poll's own, else the course's newest). Raises otherwise.
create or replace function public.sds_poll_taker(p_poll uuid)
returns table (course text, term text, test boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_poll   public.polls;
  v_course text;
  v_term   text;
begin
  if auth.uid() is null then
    raise exception 'Sign in to take this poll.' using errcode = '42501';
  end if;
  select * into v_poll from public.polls p where p.id = p_poll;
  if v_poll.id is null then
    raise exception 'That poll no longer exists.';
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(v_poll.course) e;
  if v_course is not null and (v_poll.term is null or v_poll.term = v_term) then
    return query select v_course, v_term, false;
    return;
  end if;
  if public.is_instructor(v_poll.course) then
    if v_poll.term is null then
      select r.term into v_term from public.roster r
      where r.course = v_poll.course order by r.added_at desc limit 1;
    end if;
    return query select v_poll.course, coalesce(v_poll.term, v_term, 'Test'), true;
    return;
  end if;
  raise exception 'This poll is for another class or term.' using errcode = '42501';
end;
$$;

revoke all on function public.sds_poll_taker(uuid) from public, anon, authenticated;

-- A poll's questions as JSON, in order (for the site and the admin page).
create or replace function public.sds_poll_questions_json(p_poll uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', q.id, 'position', q.position, 'kind', q.kind, 'prompt', q.prompt,
           'help', q.help, 'options', to_jsonb(q.options), 'allow_other', q.allow_other,
           'required', q.required, 'scale_min', q.scale_min, 'scale_max', q.scale_max,
           'min_label', q.min_label, 'max_label', q.max_label)
         order by q.position, q.prompt), '[]'::jsonb)
  from public.poll_questions q
  where q.poll_id = p_poll;
$$;

revoke all on function public.sds_poll_questions_json(uuid) from public, anon, authenticated;

-- Check a student's answers against the poll's questions and return them
-- cleaned up (trimmed, unknown questions and blank answers dropped). Raises
-- with a message the student can act on.
create or replace function public.sds_poll_clean_answers(p_poll uuid, p_answers jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  q      public.poll_questions;
  v_in   jsonb := coalesce(p_answers, '{}'::jsonb);
  v_out  jsonb := '{}'::jsonb;
  v_val  jsonb;
  v_txt  text;
  v_list text[];
  v_item text;
  v_num  numeric;
  v_n    integer := 0;
begin
  if jsonb_typeof(v_in) <> 'object' then
    raise exception 'Answers must be a JSON object.';
  end if;
  for q in select * from public.poll_questions x where x.poll_id = p_poll order by x.position loop
    v_n := v_n + 1;
    v_val := v_in -> q.id::text;
    if v_val is null or v_val = 'null'::jsonb then
      v_val := null;
    end if;

    if q.kind in ('short', 'long', 'single') then
      if v_val is not null and jsonb_typeof(v_val) not in ('string', 'number') then
        raise exception 'Question %: answer with text.', v_n;
      end if;
      v_txt := nullif(btrim(left(coalesce(v_val #>> '{}', ''), case when q.kind = 'long' then 4000 else 500 end)), '');
      if v_txt is not null and q.kind = 'single' and not (v_txt = any (q.options)) then
        if q.allow_other and v_txt like 'Other:%' and length(btrim(substr(v_txt, 7))) > 0 then
          v_txt := 'Other: ' || btrim(substr(v_txt, 7));
        else
          raise exception 'Question %: pick one of the choices.', v_n;
        end if;
      end if;
      if v_txt is not null then
        v_out := v_out || jsonb_build_object(q.id::text, v_txt);
      end if;
    elsif q.kind = 'multi' then
      v_list := '{}';
      if v_val is not null then
        if jsonb_typeof(v_val) <> 'array' then
          raise exception 'Question %: pick from the list.', v_n;
        end if;
        for v_item in select btrim(left(e, 500)) from jsonb_array_elements_text(v_val) e loop
          continue when v_item = '' or v_item = any (v_list);
          if v_item = any (q.options) then
            v_list := v_list || v_item;
          elsif q.allow_other and v_item like 'Other:%' and length(btrim(substr(v_item, 7))) > 0 then
            v_list := v_list || ('Other: ' || btrim(substr(v_item, 7)));
          else
            raise exception 'Question %: "%" isn''t one of the choices.', v_n, left(v_item, 60);
          end if;
        end loop;
      end if;
      if cardinality(v_list) > 0 then
        v_out := v_out || jsonb_build_object(q.id::text, to_jsonb(v_list));
        v_txt := 'x';
      else
        v_txt := null;
      end if;
    elsif q.kind = 'scale' then
      v_txt := null;
      if v_val is not null then
        begin
          v_num := (v_val #>> '{}')::numeric;
        exception when others then
          raise exception 'Question %: pick a number.', v_n;
        end;
        if v_num <> trunc(v_num) or v_num < q.scale_min or v_num > q.scale_max then
          raise exception 'Question %: pick a number from % to %.', v_n, q.scale_min, q.scale_max;
        end if;
        v_out := v_out || jsonb_build_object(q.id::text, v_num::integer);
        v_txt := 'x';
      end if;
    end if;

    if q.required and v_txt is null then
      raise exception 'Question % needs an answer.', v_n;
    end if;
  end loop;
  return v_out;
end;
$$;

revoke all on function public.sds_poll_clean_answers(uuid, jsonb) from public, anon, authenticated;

-- Open polls for the signed-in student in this course and term (instructors:
-- every open poll of the course), newest first, and whether they've taken
-- each one. The site's banner and Polls button come from this.
create or replace function public.my_polls(p_course text default null)
returns table (id uuid, title text, intro text, questions integer,
               answered boolean, submitted_at timestamptz, updated_at timestamptz, test boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text := nullif(lower(btrim(coalesce(p_course, ''))), '');
  v_term   text;
  v_test   boolean := false;
begin
  if auth.uid() is null then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(v_course) e;
  if v_course is null then
    v_course := nullif(lower(btrim(coalesce(p_course, ''))), '');
    if v_course is null or not public.is_instructor(v_course) then
      return;
    end if;
    v_test := true;
  end if;
  return query
    select p.id, p.title, p.intro,
           (select count(*)::integer from public.poll_questions q where q.poll_id = p.id),
           r.id is not null, r.submitted_at, r.updated_at, v_test
    from public.polls p
    left join public.poll_responses r on r.poll_id = p.id and r.user_id = auth.uid()
    where p.course = v_course and p.status = 'open'
      and (v_test or p.term is null or p.term = v_term)
    order by coalesce(p.opened_at, p.created_at) desc;
end;
$$;

revoke all on function public.my_polls(text) from public, anon;
grant execute on function public.my_polls(text) to authenticated;

-- One open poll with its questions and the caller's answers so far (null if
-- they haven't taken it).
create or replace function public.get_poll(p_poll uuid, p_course text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_poll public.polls;
  v_resp public.poll_responses;
  v_test boolean;
begin
  select t.test into v_test from public.sds_poll_taker(p_poll) t;
  select * into v_poll from public.polls p where p.id = p_poll;
  if v_poll.status <> 'open' and not public.is_instructor(v_poll.course) then
    raise exception 'This poll is closed.';
  end if;
  select * into v_resp from public.poll_responses r
  where r.poll_id = p_poll and r.user_id = auth.uid();
  return jsonb_build_object(
    'id', v_poll.id, 'title', v_poll.title, 'intro', v_poll.intro, 'status', v_poll.status,
    'test', v_test,
    'questions', public.sds_poll_questions_json(v_poll.id),
    'answers', case when v_resp.id is null then null else v_resp.answers end,
    'submitted_at', v_resp.submitted_at, 'updated_at', v_resp.updated_at);
end;
$$;

revoke all on function public.get_poll(uuid, text) from public, anon;
grant execute on function public.get_poll(uuid, text) to authenticated;

-- Save (or change) the caller's answers to an open poll. p_answers is a JSON
-- object keyed by question id. Returns when it was saved.
create or replace function public.submit_poll(p_poll uuid, p_answers jsonb, p_course text default null)
returns timestamptz
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
  v_test   boolean;
  v_clean  jsonb;
begin
  select t.course, t.term, t.test into v_course, v_term, v_test from public.sds_poll_taker(p_poll) t;
  if not exists (select 1 from public.polls p where p.id = p_poll and p.status = 'open') then
    raise exception 'This poll is closed, so answers can''t be changed.';
  end if;
  if length(coalesce(p_answers, '{}'::jsonb)::text) > 100000 then
    raise exception 'Those answers are too long.';
  end if;
  v_clean := public.sds_poll_clean_answers(p_poll, p_answers);
  insert into public.poll_responses as r (poll_id, user_id, course, term, from_instructor, answers)
  values (p_poll, auth.uid(), v_course, v_term, v_test, v_clean)
  on conflict (poll_id, user_id) do update
    set answers = excluded.answers, updated_at = now();
  return now();
end;
$$;

revoke all on function public.submit_poll(uuid, jsonb, text) from public, anon;
grant execute on function public.submit_poll(uuid, jsonb, text) to authenticated;

-- Admin: polls for the Polls tab. A term-specific poll shows only under its
-- term (or All terms); an every-term poll shows under every term. responses
-- counts students (not instructors' tests) in the picked term; eligible is
-- the number of active students it's for.
create or replace function public.admin_polls(p_course text default null, p_term text default null)
returns table (
  id uuid, course text, term text, title text, intro text, status text, questions integer,
  responses bigint, test_responses bigint, eligible bigint, last_response timestamptz,
  created_at timestamptz, updated_at timestamptz, opened_at timestamptz, closed_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select p.id, p.course, p.term, p.title, p.intro, p.status,
           (select count(*)::integer from public.poll_questions q where q.poll_id = p.id),
           (select count(*) from public.poll_responses r
            where r.poll_id = p.id and not r.from_instructor and (p_term is null or r.term = p_term)),
           (select count(*) from public.poll_responses r where r.poll_id = p.id and r.from_instructor),
           (select count(*) from public.roster s
            where s.course = p.course and s.active
              and (p.term is null or s.term = p.term) and (p_term is null or s.term = p_term)),
           (select max(r.updated_at) from public.poll_responses r where r.poll_id = p.id),
           p.created_at, p.updated_at, p.opened_at, p.closed_at
    from public.polls p
    where p.course = any (v_courses)
      and (p_term is null or p.term is null or p.term = p_term)
    order by (p.status = 'open') desc, coalesce(p.opened_at, p.created_at) desc;
end;
$$;

-- Admin: one poll with its questions (the editor and the exports use this).
create or replace function public.admin_poll(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_poll public.polls;
begin
  select * into v_poll from public.polls p where p.id = p_id;
  if v_poll.id is null then
    raise exception 'That poll no longer exists.';
  end if;
  perform public.require_instructor(v_poll.course);
  return to_jsonb(v_poll) || jsonb_build_object('questions', public.sds_poll_questions_json(v_poll.id));
end;
$$;

-- Admin: create or update a poll from JSON:
--   {"id": null for a new poll, "course": "geog215", "term": "Spring 2027" or null,
--    "title": "...", "intro": "...",
--    "questions": [{"id": (keep for existing questions), "kind": "single",
--                   "prompt": "...", "help": "...", "options": ["A", "B"],
--                   "allow_other": false, "required": true,
--                   "scale_min": 1, "scale_max": 5, "min_label": "", "max_label": ""}, ...]}
-- Questions are saved in the order given. A question left out is deleted
-- (answers already given to it stay in the responses but aren't exported).
-- Status isn't changed here; see admin_set_poll_status. Returns the poll id.
create or replace function public.admin_save_poll(p_poll jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id     uuid := nullif(p_poll ->> 'id', '')::uuid;
  v_course text := nullif(lower(btrim(coalesce(p_poll ->> 'course', ''))), '');
  v_term   text := nullif(btrim(coalesce(p_poll ->> 'term', '')), '');
  v_title  text := nullif(btrim(left(coalesce(p_poll ->> 'title', ''), 200)), '');
  v_intro  text := nullif(btrim(left(coalesce(p_poll ->> 'intro', ''), 4000)), '');
  v_qs     jsonb := coalesce(p_poll -> 'questions', '[]'::jsonb);
  v_q      jsonb;
  v_qid    uuid;
  v_keep   uuid[] := '{}';
  v_kind   text;
  v_prompt text;
  v_opts   text[];
  v_min    integer;
  v_max    integer;
  v_pos    integer := 0;
  v_me     text := (select lower(u.email) from auth.users u where u.id = auth.uid());
begin
  if v_id is not null then
    select p.course into v_course from public.polls p where p.id = v_id;
    if v_course is null then
      raise exception 'That poll no longer exists.';
    end if;
  end if;
  if v_course is null then
    raise exception 'Pick a course for the poll.';
  end if;
  perform public.require_instructor(v_course);
  if v_title is null then
    raise exception 'Give the poll a title.';
  end if;
  if jsonb_typeof(v_qs) <> 'array' or jsonb_array_length(v_qs) = 0 then
    raise exception 'Add at least one question.';
  end if;
  if jsonb_array_length(v_qs) > 100 then
    raise exception 'A poll can have at most 100 questions.';
  end if;

  if v_id is null then
    insert into public.polls (course, term, title, intro, created_by)
    values (v_course, v_term, v_title, v_intro, v_me)
    returning id into v_id;
  else
    update public.polls p
    set term = v_term, title = v_title, intro = v_intro, updated_at = now()
    where p.id = v_id;
  end if;

  for v_q in select * from jsonb_array_elements(v_qs) loop
    v_pos := v_pos + 1;
    v_kind := lower(btrim(coalesce(v_q ->> 'kind', '')));
    v_prompt := nullif(btrim(left(coalesce(v_q ->> 'prompt', ''), 1000)), '');
    if v_kind not in ('single', 'multi', 'scale', 'short', 'long') then
      raise exception 'Question %: the type must be single, multi, scale, short or long.', v_pos;
    end if;
    if v_prompt is null then
      raise exception 'Question % has no text.', v_pos;
    end if;
    select coalesce(array_agg(o order by n), '{}') into v_opts
    from (select distinct on (btrim(o)) btrim(left(o, 300)) as o, n
          from jsonb_array_elements_text(
                 case when jsonb_typeof(v_q -> 'options') = 'array' then v_q -> 'options' else '[]'::jsonb end
               ) with ordinality as t(o, n)
          where btrim(o) <> '' order by btrim(o), n) d;
    if v_kind in ('single', 'multi') and cardinality(v_opts) = 0 then
      raise exception 'Question % needs at least one choice.', v_pos;
    end if;
    if v_kind <> 'scale' then
      v_min := 1; v_max := 5;
    else
      v_min := coalesce(nullif(v_q ->> 'scale_min', '')::integer, 1);
      v_max := coalesce(nullif(v_q ->> 'scale_max', '')::integer, 5);
      if v_min < 0 or v_max > 10 or v_max <= v_min then
        raise exception 'Question %: the scale must run from 0 or 1 up to at most 10.', v_pos;
      end if;
    end if;
    v_qid := nullif(v_q ->> 'id', '')::uuid;
    if v_qid is not null and not exists (
         select 1 from public.poll_questions x where x.id = v_qid and x.poll_id = v_id) then
      v_qid := null;
    end if;
    if v_qid is null then
      insert into public.poll_questions (poll_id, position, kind, prompt) values (v_id, v_pos, v_kind, v_prompt)
      returning id into v_qid;
    end if;
    update public.poll_questions x
    set position = v_pos, kind = v_kind, prompt = v_prompt,
        help = nullif(btrim(left(coalesce(v_q ->> 'help', ''), 1000)), ''),
        options = case when v_kind in ('single', 'multi') then v_opts else '{}' end,
        allow_other = v_kind in ('single', 'multi') and coalesce((v_q ->> 'allow_other')::boolean, false),
        required = coalesce((v_q ->> 'required')::boolean, false),
        scale_min = v_min, scale_max = v_max,
        min_label = case when v_kind = 'scale' then nullif(btrim(left(coalesce(v_q ->> 'min_label', ''), 100)), '') end,
        max_label = case when v_kind = 'scale' then nullif(btrim(left(coalesce(v_q ->> 'max_label', ''), 100)), '') end
    where x.id = v_qid;
    v_keep := v_keep || v_qid;
  end loop;

  delete from public.poll_questions x where x.poll_id = v_id and not (x.id = any (v_keep));
  return v_id;
end;
$$;

-- Admin: open a poll (students see it), close it (hidden, answers kept, no
-- more changes), or put it back to draft.
create or replace function public.admin_set_poll_status(p_id uuid, p_status text)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select p.course into v_course from public.polls p where p.id = p_id;
  if v_course is null then
    raise exception 'That poll no longer exists.';
  end if;
  perform public.require_instructor(v_course);
  if p_status is null or p_status not in ('draft', 'open', 'closed') then
    raise exception 'Status must be draft, open or closed.';
  end if;
  update public.polls p
  set status = p_status, updated_at = now(),
      opened_at = case when p_status = 'open' and p.status <> 'open' then now() else p.opened_at end,
      closed_at = case when p_status = 'closed' and p.status <> 'closed' then now()
                       when p_status <> 'closed' then null else p.closed_at end
  where p.id = p_id;
end;
$$;

-- Admin: every response to a poll (one term, or all with p_term null), with
-- the student's name and email from the roster.
create or replace function public.admin_poll_responses(p_id uuid, p_term text default null)
returns table (
  id uuid, student_name text, email text, code text, term text, note text,
  from_instructor boolean, submitted_at timestamptz, updated_at timestamptz, answers jsonb
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
begin
  select p.course into v_course from public.polls p where p.id = p_id;
  if v_course is null then
    raise exception 'That poll no longer exists.';
  end if;
  perform public.require_instructor(v_course);
  return query
    select x.id,
           coalesce(r.student_name, case when x.from_instructor then 'Instructor (test)' end, u.email),
           coalesce(r.email, lower(u.email)), r.code, x.term, r.note,
           x.from_instructor, x.submitted_at, x.updated_at, x.answers
    from public.poll_responses x
    left join auth.users u on u.id = x.user_id
    left join lateral (
      select r.student_name, r.email, r.code, r.note from public.roster r
      where r.user_id = x.user_id and r.course = x.course and r.term = x.term
      order by r.added_at desc limit 1) r on true
    where x.poll_id = p_id and (p_term is null or x.term = p_term)
    order by x.submitted_at;
end;
$$;

-- Admin: delete one response (for example your own test), or a whole poll
-- with all of its responses.
create or replace function public.admin_delete_poll_response(p_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select x.course into v_course from public.poll_responses x where x.id = p_id;
  if v_course is null then
    return;
  end if;
  perform public.require_instructor(v_course);
  delete from public.poll_responses x where x.id = p_id;
end;
$$;

create or replace function public.admin_delete_poll(p_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select p.course into v_course from public.polls p where p.id = p_id;
  if v_course is null then
    return;
  end if;
  perform public.require_instructor(v_course);
  delete from public.polls p where p.id = p_id;
end;
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'admin_polls(text, text)', 'admin_poll(uuid)', 'admin_save_poll(jsonb)',
    'admin_set_poll_status(uuid, text)', 'admin_poll_responses(uuid, text)',
    'admin_delete_poll_response(uuid)', 'admin_delete_poll(uuid)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;

-- 8a. Example: start-of-semester survey (GEOG 215) ------------------------------
-- (sds_seeded remembers that it was added, so deleting it on the admin page
-- doesn't bring it back the next time this file runs.)
create table if not exists public.sds_seeded (
  key      text primary key,
  added_at timestamptz not null default now()
);
alter table public.sds_seeded enable row level security;
revoke all on table public.sds_seeded from anon, authenticated;

-- Based on the Google Form "Fall 2026 Student Start-of-Semester Survey
-- (SSoSS)". Added once, as a draft for every term; edit it on the admin
-- page's Polls tab and open it when you're ready. Re-running this file never
-- changes or re-adds it (delete it on the admin page if you don't want it).
do $$
declare
  v_poll uuid;
  v_pos  integer := 0;
  q      jsonb;
begin
  if exists (select 1 from public.sds_seeded s where s.key = 'poll:geog215:start-of-semester')
     or exists (select 1 from public.polls p where p.course = 'geog215' and p.seed_key = 'start-of-semester')
     or not exists (select 1 from public.courses c where c.course = 'geog215') then
    return;
  end if;
  insert into public.sds_seeded (key) values ('poll:geog215:start-of-semester');
  insert into public.polls (course, term, title, intro, seed_key, created_by)
  values ('geog215', null, 'Start-of-semester survey',
          'Help me get to know you! This takes about 10 minutes. Your answers go only to me '
          || '(Dr. Parr), with your name, and aren''t graded. Questions marked * need an answer; '
          || 'you can change your answers until the survey closes.',
          'start-of-semester', 'setup.sql')
  returning id into v_poll;

  for q in select * from jsonb_array_elements($json$[
    {"kind": "short", "prompt": "What name do you like to be called?",
     "help": "Your first name, a nickname, or anything else you go by."},
    {"kind": "short", "prompt": "How do you pronounce your name?",
     "help": "I won't share the answer with the class, but it is helpful for me to refer to when learning names."},
    {"kind": "single", "prompt": "What pronouns do you prefer?",
     "options": ["she/her", "he/him", "they/them", "Prefer not to say"], "allow_other": true},
    {"kind": "single", "prompt": "What year are you at in school?", "required": true,
     "options": ["First-Year / Freshman / Freshwoman / Freshperson", "Sophomore", "Junior", "Senior",
                 "Graduate student"], "allow_other": true},
    {"kind": "short", "prompt": "What are you planning to major/majoring in?", "required": true},
    {"kind": "scale", "prompt": "How would you rate your comfort level with computers?", "required": true,
     "scale_min": 1, "scale_max": 5, "min_label": "Not comfortable", "max_label": "Very comfortable"},
    {"kind": "multi", "prompt": "Which of the following programming languages have you used before?",
     "help": "Pick all that apply, or none.",
     "options": ["Python", "R", "JavaScript", "C/C++", "Java", "SQL", "SAS", "MATLAB"], "allow_other": true},
    {"kind": "single", "prompt": "How many college-level math classes have you taken?", "required": true,
     "options": ["None (0)", "1", "2", "3", "4", "5 or more"]},
    {"kind": "multi", "prompt": "What kind(s) of computer do you use or have access to?", "required": true,
     "options": ["Windows Laptop", "Windows PC", "Apple Mac Laptop (like a Macbook)", "Apple iMac",
                 "Chromebook", "iPad Tablet", "Linux"], "allow_other": true},
    {"kind": "single", "prompt": "Have you read the syllabus and course resources yet?", "required": true,
     "options": ["Yes", "No", "Maybe"]},
    {"kind": "single", "prompt": "Will you read the syllabus and course resources?", "required": true,
     "options": ["Yes", "No", "Maybe"]},
    {"kind": "single", "required": true,
     "prompt": "Outside of the classroom, how much time do you normally spend on classwork each week for each class on average?",
     "options": ["Less than 2 hours", "2-4 hours", "4-6 hours", "6-8 hours", "8-10 hours", "More than 10 hours"]},
    {"kind": "scale", "prompt": "On a scale of 1 to 5, how well do you handle obstacles and difficulty when they come up?",
     "required": true, "scale_min": 1, "scale_max": 5, "min_label": "Not well", "max_label": "Very well"},
    {"kind": "long", "prompt": "What's a piece of culture (movie, book, piece of music, video, game, etc) that you love that I should watch, read, listen to, or play?"},
    {"kind": "long", "prompt": "What was your favorite experience from this summer?",
     "help": "(Mine was hiking the redwoods in California.)"},
    {"kind": "single", "prompt": "Are you from North Carolina? (Just curious!)",
     "options": ["Yes", "No", "Sort of"]},
    {"kind": "long", "prompt": "What's something about you that you want me to know?",
     "help": "I won't share this with the class."},
    {"kind": "long", "prompt": "What's something about me (Dr. Parr) that you'd like to know?"},
    {"kind": "long", "prompt": "I learn best from teachers that ..."},
    {"kind": "long", "prompt": "I struggle to learn from teachers that ..."},
    {"kind": "long", "prompt": "Do you have any questions or concerns? What would you like to know?",
     "help": "I'll sum these up and answer them in class."}
  ]$json$::jsonb) loop
    v_pos := v_pos + 1;
    insert into public.poll_questions (poll_id, position, kind, prompt, help, options, allow_other,
                                       required, scale_min, scale_max, min_label, max_label)
    values (v_poll, v_pos, q ->> 'kind', q ->> 'prompt', q ->> 'help',
            coalesce(array(select jsonb_array_elements_text(q -> 'options')), '{}'),
            coalesce((q ->> 'allow_other')::boolean, false), coalesce((q ->> 'required')::boolean, false),
            coalesce((q ->> 'scale_min')::integer, 1), coalesce((q ->> 'scale_max')::integer, 5),
            q ->> 'min_label', q ->> 'max_label');
  end loop;
end;
$$;

-- 9. Push notifications (announcements) ------------------------------------------
-- A student who installs a course site on their home screen can tap
-- "Notifications" (bottom right, assets/notifications.html) and allow them.
-- Their browser then makes a push subscription: an address on Apple's,
-- Google's or Mozilla's push service plus two encryption keys. It is saved
-- here as one row, with the student's user id and the course code. It holds
-- no message content, only where to deliver.
--
-- The instructor writes an announcement on the admin page's Announcements
-- tab. The Supabase Edge Function `push` (supabase/functions/push/) checks
-- that the caller is an instructor of the course, reads the course's
-- subscriptions through admin_push_targets, sends the message to each one,
-- and removes the ones the push service says are gone (the student turned
-- notifications off or deleted the app) through admin_push_finish.
--
-- Students never read this table: RLS is on with no policies, and the
-- functions below only add or remove the caller's own rows.
create table if not exists public.push_subscriptions (
  endpoint   text primary key
             check (endpoint ~ '^https://' and length(endpoint) <= 1024),
  user_id    uuid not null references auth.users (id) on delete cascade,
  course     text not null references public.courses (course) on update cascade on delete cascade,
  p256dh     text not null check (length(p256dh) between 40 and 200),
  auth       text not null check (length(auth) between 8 and 100),
  user_agent text check (length(user_agent) <= 300),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  last_ok_at timestamptz                       -- last successful delivery
);

create index if not exists push_subscriptions_course_idx on public.push_subscriptions (course);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions (user_id);

alter table public.push_subscriptions enable row level security;
revoke all on table public.push_subscriptions from anon, authenticated;

-- What was sent, for the admin page's list (no student data).
create table if not exists public.push_announcements (
  id         uuid primary key default gen_random_uuid(),
  course     text not null references public.courses (course) on update cascade on delete cascade,
  term       text,                             -- null = every active student
  title      text not null check (length(title) between 1 and 120),
  body       text not null default '' check (length(body) <= 400),
  url        text check (url is null or (url ~ '^/' and length(url) <= 500)),
  test       boolean not null default false,   -- sent only to the sender's own devices
  sent_by    text,
  sent_at    timestamptz not null default now(),
  devices    integer not null default 0,
  delivered  integer not null default 0,
  removed    integer not null default 0,
  failed     integer not null default 0
);

create index if not exists push_announcements_course_idx on public.push_announcements (course, sent_at desc);

alter table public.push_announcements enable row level security;
revoke all on table public.push_announcements from anon, authenticated;

-- Student (or instructor): save this browser's subscription for a course.
-- Only someone who may read that course can. Re-saving the same endpoint
-- (it's sent again on every page load) just refreshes it. Keeps at most 10
-- devices per person per course.
create or replace function public.save_push_subscription(
  p_course text, p_endpoint text, p_p256dh text, p_auth text, p_user_agent text default null
)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
begin
  if auth.uid() is null or not public.is_current_user_approved(v_course) then
    raise exception 'Not signed in to this course.' using errcode = '42501';
  end if;
  insert into public.push_subscriptions (endpoint, user_id, course, p256dh, auth, user_agent)
  values (btrim(p_endpoint), auth.uid(), v_course, btrim(p_p256dh), btrim(p_auth), left(p_user_agent, 300))
  on conflict (endpoint) do update
    set user_id = excluded.user_id, course = excluded.course, p256dh = excluded.p256dh,
        auth = excluded.auth, user_agent = excluded.user_agent, updated_at = now();

  delete from public.push_subscriptions s
  where s.user_id = auth.uid() and s.course = v_course
    and s.endpoint not in (select s2.endpoint from public.push_subscriptions s2
                           where s2.user_id = auth.uid() and s2.course = v_course
                           order by s2.updated_at desc limit 10);
  return true;
end;
$$;

-- Student: forget this browser's subscription (they turned notifications off).
create or replace function public.delete_push_subscription(p_endpoint text)
returns boolean
language sql
volatile
security definer
set search_path = ''
as $$
  with d as (
    delete from public.push_subscriptions s
    where s.endpoint = btrim(p_endpoint) and s.user_id = auth.uid()
    returning 1
  )
  select exists (select 1 from d);
$$;

-- Admin: how many students and devices have notifications on.
create or replace function public.admin_push_summary(p_course text default null, p_term text default null)
returns table (course text, students bigint, devices bigint, instructor_devices bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select c.course,
           (select count(distinct s.user_id) from public.push_subscriptions s
            where s.course = c.course and exists (
              select 1 from public.roster r
              where r.user_id = s.user_id and r.course = c.course and r.active
                and (p_term is null or r.term = p_term))),
           (select count(*) from public.push_subscriptions s
            where s.course = c.course and exists (
              select 1 from public.roster r
              where r.user_id = s.user_id and r.course = c.course and r.active
                and (p_term is null or r.term = p_term))),
           (select count(*) from public.push_subscriptions s
            where s.course = c.course and s.user_id = auth.uid())
    from public.courses c
    where c.course = any (v_courses)
    order by c.course;
end;
$$;

-- Admin: the announcements sent for a course (newest first).
create or replace function public.admin_push_announcements(p_course text default null, p_limit integer default 50)
returns setof public.push_announcements
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select a.* from public.push_announcements a
    where a.course = any (v_courses)
    order by a.sent_at desc
    limit greatest(1, least(coalesce(p_limit, 50), 500));
end;
$$;

-- Admin (called by the `push` Edge Function with the instructor's sign-in):
-- log an announcement and return it with the devices to send it to. One
-- course at a time. Students must be active on that course's roster (in
-- p_term, when given); with p_test, only the caller's own devices.
create or replace function public.admin_push_targets(
  p_course text, p_term text, p_title text, p_body text, p_url text, p_test boolean default false
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course  text := nullif(lower(btrim(coalesce(p_course, ''))), '');
  v_term    text := nullif(btrim(coalesce(p_term, '')), '');
  v_title   text := btrim(coalesce(p_title, ''));
  v_body    text := btrim(coalesce(p_body, ''));
  v_url     text := nullif(btrim(coalesce(p_url, '')), '');
  v_id      uuid;
  v_targets jsonb;
begin
  if v_course is null then
    raise exception 'Pick a course.';
  end if;
  perform public.require_instructor(v_course);
  if v_title = '' then raise exception 'The announcement needs a title.'; end if;
  if length(v_title) > 120 then raise exception 'Keep the title to 120 characters.'; end if;
  if length(v_body) > 400 then raise exception 'Keep the message to 400 characters.'; end if;
  if v_url is not null and v_url !~ '^/' then
    raise exception 'The link must be a page on the site, starting with / (for example /syllabus.html).';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth)), '[]')
  into v_targets
  from public.push_subscriptions s
  where s.course = v_course
    and (case when coalesce(p_test, false) then s.user_id = auth.uid()
         else s.user_id = auth.uid()
           or exists (select 1 from public.roster r
                      where r.user_id = s.user_id and r.course = v_course and r.active
                        and (v_term is null or r.term = v_term))
         end);

  insert into public.push_announcements (course, term, title, body, url, test, sent_by, devices)
  values (v_course, v_term, v_title, v_body, v_url, coalesce(p_test, false),
          lower(btrim(auth.jwt() ->> 'email')), jsonb_array_length(v_targets))
  returning id into v_id;

  return jsonb_build_object('id', v_id, 'targets', v_targets);
end;
$$;

-- Admin (the `push` Edge Function): record how sending went, and remove the
-- subscriptions the push service said no longer exist.
create or replace function public.admin_push_finish(
  p_id uuid, p_ok text[], p_gone text[], p_failed integer default 0
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course  text;
  v_removed integer;
begin
  select a.course into v_course from public.push_announcements a where a.id = p_id;
  if v_course is null then raise exception 'No such announcement.'; end if;
  perform public.require_instructor(v_course);

  update public.push_subscriptions s set last_ok_at = now()
  where s.course = v_course and s.endpoint = any (coalesce(p_ok, '{}'));

  delete from public.push_subscriptions s
  where s.course = v_course and s.endpoint = any (coalesce(p_gone, '{}'));
  get diagnostics v_removed = row_count;

  update public.push_announcements a
  set delivered = coalesce(array_length(p_ok, 1), 0), removed = v_removed,
      failed = greatest(coalesce(p_failed, 0), 0)
  where a.id = p_id;
end;
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'save_push_subscription(text, text, text, text, text)', 'delete_push_subscription(text)',
    'admin_push_summary(text, text)', 'admin_push_announcements(text, integer)',
    'admin_push_targets(text, text, text, text, text, boolean)', 'admin_push_finish(uuid, text[], text[], integer)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;

-- 10. Exercise answer keys ----------------------------------------------------------
-- The answer keys to the chapter exercises live in a private Storage bucket,
-- never in the textbook or its (public) repository. Each key is stored under
-- its course, for example geog215/regression-exercise-key.Rmd. Only an
-- instructor of that course can list, download, upload, replace or delete
-- one; students and signed-out visitors can't even see the file names. The
-- admin page's Exercise keys tab uses these.
insert into storage.buckets (id, name, public, file_size_limit)
values ('exercise-keys', 'exercise-keys', false, 10485760)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists "Instructors read exercise keys" on storage.objects;
create policy "Instructors read exercise keys" on storage.objects
  for select to authenticated
  using (bucket_id = 'exercise-keys'
         and (storage.foldername(name))[1] is not null
         and public.is_instructor((storage.foldername(name))[1]));

drop policy if exists "Instructors add exercise keys" on storage.objects;
create policy "Instructors add exercise keys" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'exercise-keys'
              and (storage.foldername(name))[1] is not null
              and public.is_instructor((storage.foldername(name))[1]));

drop policy if exists "Instructors replace exercise keys" on storage.objects;
create policy "Instructors replace exercise keys" on storage.objects
  for update to authenticated
  using (bucket_id = 'exercise-keys'
         and (storage.foldername(name))[1] is not null
         and public.is_instructor((storage.foldername(name))[1]))
  with check (bucket_id = 'exercise-keys'
              and (storage.foldername(name))[1] is not null
              and public.is_instructor((storage.foldername(name))[1]));

drop policy if exists "Instructors delete exercise keys" on storage.objects;
create policy "Instructors delete exercise keys" on storage.objects
  for delete to authenticated
  using (bucket_id = 'exercise-keys'
         and (storage.foldername(name))[1] is not null
         and public.is_instructor((storage.foldername(name))[1]));

-- 11. Weekly quiz leaderboard ------------------------------------------------------
-- After a student finishes a chapter or unit quiz, the quiz page shows the top
-- 10 quiz scores in their course and term for the current week. Weeks end on
-- Friday: each one runs from Saturday 00:00 to Friday 23:59, Eastern time
-- (America/New_York). A student's weekly score is the total score of every
-- quiz session they started that week (finished or not), using the same
-- points as the Quiz scores tab (section 5c).
--
-- Privacy: other students never see names unless the student turns on "Show
-- my name" under the leaderboard (roster.show_on_leaderboard, per course and
-- term, off by default). Then classmates see their first name and last
-- initial ("Ada L."); everyone else is shown as "Classmate". Each student sees
-- their own row as "You". The admin page's Weekly quiz tab shows every
-- student's full name and weekly score to instructors.

alter table public.roster add column if not exists show_on_leaderboard boolean not null default false;

create index if not exists chapter_quiz_sessions_week_idx
  on public.chapter_quiz_sessions (course, term, started_at);

-- The Saturday that starts the quiz week holding p_at (Eastern time).
create or replace function public.quiz_week_start(p_at timestamptz default now())
returns date
language sql
stable
set search_path = ''
as $$
  select (p_at at time zone 'America/New_York')::date
         - ((extract(dow from (p_at at time zone 'America/New_York'))::int + 1) % 7);
$$;

grant execute on function public.quiz_week_start(timestamptz) to authenticated;

-- Every student's quiz totals for one course, term and week (internal: the
-- two functions below check who is asking first). p_week can be any day of
-- the week; it is moved back to that week's Saturday.
create or replace function public.quiz_week_totals(p_course text, p_term text, p_week date)
returns table (
  code text, user_id uuid, student_name text, active boolean, show_on_leaderboard boolean,
  score bigint, quizzes bigint, completed bigint, correct bigint, incorrect bigint,
  best_streak integer, first_at timestamptz, last_at timestamptz, chapters text
)
language sql
stable
security definer
set search_path = ''
as $$
  with w as (
    select d as week_start,
           (d::timestamp at time zone 'America/New_York') as t0,
           ((d + 7)::timestamp at time zone 'America/New_York') as t1
    from (select public.quiz_week_start((p_week::timestamp + interval '12 hours') at time zone 'America/New_York') as d) x
  )
  select r.code, r.user_id, r.student_name, r.active, r.show_on_leaderboard,
         coalesce(sum(s.score), 0)::bigint,
         count(s.id),
         count(s.id) filter (where s.completed_at is not null),
         coalesce(sum(s.correct), 0)::bigint,
         coalesce(sum(s.incorrect), 0)::bigint,
         coalesce(max(s.best_streak), 0),
         min(s.started_at),
         max(s.last_at),
         string_agg(distinct coalesce(s.chapter_title, s.chapter), '; ')
  from public.roster r
  cross join w
  left join public.chapter_quiz_sessions s
    on s.user_id = r.user_id and s.course = r.course and s.term = r.term
   and s.started_at >= w.t0 and s.started_at < w.t1
  where r.course = p_course and r.term = p_term
  group by r.code;
$$;

revoke all on function public.quiz_week_totals(text, text, date) from public, anon, authenticated;

-- The leaderboard a student sees: the top 10 of their course and term this
-- week (or the week holding p_week), plus their own row when they're not in
-- it. Ties share a rank; the 10 shown break ties by who got there first.
-- Instructors get the course's newest term, with no "You" row, so they can
-- see what students see.
drop function if exists public.quiz_week_leaderboard(text, date);
create or replace function public.quiz_week_leaderboard(p_course text default null, p_week date default null)
returns table (
  place integer, display_name text, score bigint, quizzes bigint,
  is_me boolean, name_shown boolean, week_start date, week_end date, players bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
  v_week   date := public.quiz_week_start(coalesce(
                     (p_week::timestamp + interval '12 hours') at time zone 'America/New_York', now()));
begin
  if auth.uid() is null then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    v_course := nullif(lower(btrim(coalesce(p_course, ''))), '');
    if v_course is null or not public.is_instructor(v_course) then
      return;
    end if;
    select r.term into v_term from public.roster r
    where r.course = v_course order by r.added_at desc limit 1;
    if v_term is null then
      return;
    end if;
  end if;

  return query
    with t as (
      select x.*, x.user_id = auth.uid() as me
      from public.quiz_week_totals(v_course, v_term, v_week) x
      where x.active and x.quizzes > 0
    ),
    ranked as (
      select t.*,
             rank() over (order by t.score desc)::int as place,
             row_number() over (order by t.score desc, t.last_at, t.code) as n,
             count(*) over () as players
      from t
    )
    select k.place,
           case when k.me then 'You'
                when k.show_on_leaderboard then
                  split_part(btrim(k.student_name), ' ', 1) ||
                  case when btrim(k.student_name) like '% %'
                       then ' ' || upper(left(regexp_replace(btrim(k.student_name), '^.*\s', ''), 1)) || '.'
                       else '' end
                else 'Classmate' end,
           k.score, k.quizzes, k.me, k.show_on_leaderboard,
           v_week, v_week + 6, k.players
    from ranked k
    where k.n <= 10 or k.me
    order by k.n;
end;
$$;

revoke all on function public.quiz_week_leaderboard(text, date) from public, anon;
grant execute on function public.quiz_week_leaderboard(text, date) to authenticated;

-- "Show my name on the leaderboard" (true) or hide it (false), for the
-- student's current enrollment in the course. Returns the new setting, or
-- null when the caller isn't an active student of the course.
create or replace function public.set_leaderboard_name(p_show boolean, p_course text default null)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
begin
  if auth.uid() is null then
    return null;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return null;
  end if;
  update public.roster r set show_on_leaderboard = coalesce(p_show, false)
  where r.user_id = auth.uid() and r.course = v_course and r.term = v_term;
  return coalesce(p_show, false);
end;
$$;

revoke all on function public.set_leaderboard_name(boolean, text) from public, anon;
grant execute on function public.set_leaderboard_name(boolean, text) to authenticated;

-- Admin page, Weekly quiz tab: every student in the course and term with
-- their totals for the week holding p_week (this week when null). It replaces
-- the older version made in section 5d, whose columns differ, so drop that
-- first (otherwise re-running this file stops here).
drop function if exists public.admin_quiz_week(text, text, date);
create or replace function public.admin_quiz_week(p_course text, p_term text, p_week date default null)
returns table (
  code text, student_name text, email text, note text, active boolean, show_on_leaderboard boolean,
  score bigint, quizzes bigint, completed bigint, correct bigint, incorrect bigint,
  best_streak integer, first_at timestamptz, last_at timestamptz, chapters text,
  week_start date, week_end date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
  v_week    date := public.quiz_week_start(coalesce(
                      (p_week::timestamp + interval '12 hours') at time zone 'America/New_York', now()));
begin
  if array_length(v_courses, 1) is distinct from 1 or nullif(btrim(coalesce(p_term, '')), '') is null then
    raise exception 'Pick a course and a term to see weekly quiz scores.';
  end if;
  return query
    select t.code, t.student_name, r.email, r.note, t.active, t.show_on_leaderboard,
           t.score, t.quizzes, t.completed, t.correct, t.incorrect,
           t.best_streak, t.first_at, t.last_at, t.chapters,
           v_week, v_week + 6
    from public.quiz_week_totals(v_courses[1], p_term, v_week) t
    join public.roster r on r.code = t.code
    order by t.quizzes > 0 desc, t.score desc, t.student_name;
end;
$$;

-- The weeks with any quiz activity in a course and term (newest first), and
-- always the current week, for the Weekly quiz tab's week picker.
create or replace function public.admin_quiz_weeks(p_course text, p_term text)
returns table (week_start date, week_end date, students bigint, quizzes bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select w.d, w.d + 6, count(distinct s.user_id), count(s.id)
    from (
      select distinct public.quiz_week_start(s.started_at) as d
      from public.chapter_quiz_sessions s
      where s.course = any (v_courses) and s.term = p_term
      union
      select public.quiz_week_start(now())
    ) w
    left join public.chapter_quiz_sessions s
      on s.course = any (v_courses) and s.term = p_term
     and public.quiz_week_start(s.started_at) = w.d
    group by w.d
    order by w.d desc;
end;
$$;

revoke all on function public.admin_quiz_week(text, text, date) from public, anon;
grant execute on function public.admin_quiz_week(text, text, date) to authenticated;
revoke all on function public.admin_quiz_weeks(text, text) from public, anon;
grant execute on function public.admin_quiz_weeks(text, text) to authenticated;

-- 12. Class demo (guest access with a shared code) ---------------------------------
-- For showing the textbook in class: the instructor turns the demo on from the
-- admin page's Class demo tab, and anyone with the code (or its link,
-- /preface.html#demo=CODE) can read the gated pages without an account.
--
-- A demo guest has no Supabase account: the sign-in gate only asks
-- demo_access_ok() "is this code on for this course right now?" on each page
-- load. So no sign-in emails are sent (Resend allows 100 a day), Supabase's
-- sign-in rate limits don't apply to a room of students on one network, and
-- nothing a guest does is saved: no page visits, quiz answers, code runs,
-- quiz points or leaderboard rows, and no questions, polls or notifications
-- (those need a signed-in student). The demo stops working on the next page
-- load once it's turned off or reaches its end time.
--
-- The code is a front door like the gate itself, not a secret: it only shows
-- pages whose text is already in the downloaded HTML.
create table if not exists public.demo_access (
  course     text primary key references public.courses (course) on delete cascade,
  code       text not null check (code ~ '^[A-Z0-9-]{6,32}$'),
  enabled    boolean not null default false,
  expires_at timestamptz,                 -- null = until the instructor turns it off
  joins      integer not null default 0,  -- times the code was entered since it was turned on
  updated_at timestamptz not null default now()
);

alter table public.demo_access enable row level security;
revoke all on table public.demo_access from anon, authenticated;

-- Codes are compared without case, spaces or dashes at the ends.
create or replace function public.sds_demo_code(p_code text)
returns text
language sql
immutable
set search_path = ''
as $$
  select nullif(btrim(upper(regexp_replace(coalesce(p_code, ''), '\s+', '', 'g')), '-'), '');
$$;

revoke all on function public.sds_demo_code(text) from public, anon, authenticated;

-- "Is the demo on for this course with this code?" Anyone may ask (the gate
-- asks before anyone has signed in). p_joined = true when a person has just
-- typed the code or opened the link, which adds one to the admin page's count;
-- page loads after that pass false.
create or replace function public.demo_access_ok(
  p_code text, p_course text default 'geog215', p_joined boolean default false
)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_ok boolean;
begin
  select true into v_ok
  from public.demo_access d
  where d.course = lower(btrim(coalesce(p_course, '')))
    and d.code = public.sds_demo_code(p_code)
    and d.enabled
    and (d.expires_at is null or d.expires_at > now());
  if v_ok and p_joined then
    update public.demo_access set joins = joins + 1
    where course = lower(btrim(p_course));
  end if;
  return coalesce(v_ok, false);
end;
$$;

revoke all on function public.demo_access_ok(text, text, boolean) from public;
grant execute on function public.demo_access_ok(text, text, boolean) to anon, authenticated;

-- The demo settings for one course (or every course you teach). A course
-- with no demo yet comes back with a null code. is_on = on right now.
create or replace function public.admin_demo_access(p_course text default null)
returns table (
  course text, code text, enabled boolean, expires_at timestamptz,
  is_on boolean, joins integer, updated_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select c.course, d.code, coalesce(d.enabled, false), d.expires_at,
           coalesce(d.enabled and (d.expires_at is null or d.expires_at > now()), false),
           coalesce(d.joins, 0), d.updated_at
    from public.courses c
    left join public.demo_access d on d.course = c.course
    where c.course = any (v_courses)
    order by c.course;
end;
$$;

-- Turn the demo on (p_enabled true) for p_hours hours, or until you turn it
-- off (p_hours null), or off (false). p_code sets a code of your own (6-32
-- letters, digits or dashes); the first time, without one, a random 8-character
-- code is made. Leave p_enabled null to change only the code. Turning it on
-- from off starts the join count again.
create or replace function public.admin_set_demo_access(
  p_course text, p_enabled boolean default null, p_hours numeric default null, p_code text default null
)
returns table (
  course text, code text, enabled boolean, expires_at timestamptz,
  is_on boolean, joins integer, updated_at timestamptz
)
language plpgsql
volatile
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
  v_code   text := public.sds_demo_code(p_code);
  v_was_on boolean;
begin
  if v_course = '' then
    raise exception 'Pick a course.';
  end if;
  perform public.require_instructor(v_course);
  if p_code is not null and (v_code is null or v_code !~ '^[A-Z0-9-]{6,32}$') then
    raise exception 'A demo code needs 6 to 32 letters, digits or dashes.';
  end if;
  if p_hours is not null and (p_hours <= 0 or p_hours > 24 * 31) then
    raise exception 'Pick a time between a few minutes and a month.';
  end if;

  insert into public.demo_access as d (course, code)
  values (v_course, coalesce(v_code, public.new_access_code()))
  on conflict (course) do nothing;

  select d.enabled and (d.expires_at is null or d.expires_at > now()) into v_was_on
  from public.demo_access d where d.course = v_course;

  update public.demo_access d set
    code       = coalesce(v_code, d.code),
    enabled    = coalesce(p_enabled, d.enabled),
    expires_at = case when p_enabled then now() + p_hours * interval '1 hour'
                      else d.expires_at end,
    joins      = case when p_enabled and not v_was_on then 0 else d.joins end,
    updated_at = now()
  where d.course = v_course;

  return query select * from public.admin_demo_access(v_course);
end;
$$;

revoke all on function public.admin_demo_access(text) from public, anon;
grant execute on function public.admin_demo_access(text) to authenticated;
revoke all on function public.admin_set_demo_access(text, boolean, numeric, text) from public, anon;
grant execute on function public.admin_set_demo_access(text, boolean, numeric, text) to authenticated;

-- 13. Video viewing ------------------------------------------------------------------
-- YouTube videos embedded in the textbook report, through YouTube's player
-- API, which parts of each video a signed-in student played on this site
-- (assets/video-tracking.html). The browser saves up what was played and sends
-- it about once a minute while a video plays, and when it's paused, ends, or
-- the page is closed, so a 10-minute video is about a dozen small writes.
--
-- One row per student, course, term and video:
--   watched          the parts of the video played at least once, as ranges of
--                    seconds. Skipping ahead adds nothing, so a student who
--                    jumps to the end hasn't "watched" the part they skipped.
--   watched_seconds  the total length of those parts.
--   played_seconds   all playing time, rewatching included.
--   bins             how many times each 10-second stretch was played (bin 1 =
--                    0:00-0:10). 2 or more means that stretch was rewatched.
--   completed_at     when watched_seconds first reached 90% of the video
--                    (sds_video_done_share() below). reached_end only says the
--                    video played to its last second at least once.
-- It only knows what the player reports: a video watched on YouTube itself
-- isn't recorded, and a video playing in a muted or background tab counts.
-- Like the self-checks, it is a record of practice, not a grade.
create table if not exists public.video_views (
  user_id         uuid not null default auth.uid()
                  references auth.users (id) on delete cascade,
  course          text not null references public.courses (course) on update cascade,
  term            text not null,
  video           text not null,                     -- YouTube video id
  page            text not null,                     -- page it was last watched on
  title           text,
  duration        numeric(8,1),                      -- seconds, as the player reports it
  watched         nummultirange not null default '{}',
  watched_seconds numeric(8,1) not null default 0,
  played_seconds  numeric(9,1) not null default 0,
  bins            smallint[] not null default '{}',
  reached_end     boolean not null default false,
  completed_at    timestamptz,
  first_at        timestamptz not null default now(),
  last_at         timestamptz not null default now(),
  primary key (user_id, course, term, video)
);

alter table public.video_views enable row level security;
revoke all on table public.video_views from anon, authenticated;
grant select on table public.video_views to authenticated;

drop policy if exists "Students read their own video viewing" on public.video_views;
create policy "Students read their own video viewing"
  on public.video_views for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Share of a video that counts as finished, and the bin size in seconds.
create or replace function public.sds_video_done_share()
returns numeric language sql immutable set search_path = '' as $$ select 0.9 $$;
create or replace function public.sds_video_bin()
returns integer language sql immutable set search_path = '' as $$ select 10 $$;

-- Length in seconds of a set of ranges.
create or replace function public.sds_range_seconds(p nummultirange)
returns numeric
language sql
immutable
set search_path = ''
as $$
  select coalesce(sum(upper(r) - lower(r)), 0) from unnest(p) r;
$$;

-- What the browser sends: p_segments is a list of [start, end] pairs in
-- seconds of the video (at most 200 a call), each one stretch the student
-- played without skipping. An empty list just marks the video as started.
-- p_ended = the video played to the end. Same rule as the other record_*
-- functions: active students of the course only, never instructors.
create or replace function public.record_video_watch(
  p_video text, p_page text, p_title text, p_duration numeric,
  p_segments jsonb default '[]', p_ended boolean default false,
  p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_video    text := left(btrim(coalesce(p_video, '')), 32);
  v_page     text := public.normalize_page(left(p_page, 300));
  v_bin      integer := public.sds_video_bin();
  -- A video's length: what the player said, up to 6 hours.
  v_duration numeric := case when p_duration > 0 then round(least(p_duration, 21600), 1) end;
  v_cap      numeric;
  v_course   text;
  v_term     text;
  v_seg      jsonb;
  v_start    numeric;
  v_end      numeric;
  v_new      nummultirange := '{}';
  v_played   numeric := 0;
  v_bins     smallint[];
  v_row      public.video_views;
  v_watched  nummultirange;
  v_secs     numeric;
  i          integer;
begin
  if auth.uid() is null or public.is_instructor() or v_video !~ '^[A-Za-z0-9_-]{6,32}$' then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;

  insert into public.video_views as v (user_id, course, term, video, page, title, duration)
  values (auth.uid(), v_course, v_term, v_video, v_page, left(p_title, 300), v_duration)
  on conflict (user_id, course, term, video) do update
    set page     = excluded.page,
        title    = coalesce(excluded.title, v.title),
        duration = coalesce(excluded.duration, v.duration),
        last_at  = now()
  returning * into v_row;

  v_cap  := coalesce(v_row.duration, 21600);
  v_bins := v_row.bins;
  if jsonb_typeof(p_segments) = 'array' then
    for v_seg in select s from jsonb_array_elements(p_segments) with ordinality as t(s, n) where n <= 200 loop
      begin
        v_start := round(greatest((v_seg ->> 0)::numeric, 0), 1);
        v_end   := round(least((v_seg ->> 1)::numeric, v_cap), 1);
      exception when others then
        continue;   -- not a pair of numbers
      end;
      if v_start is null or v_end is null or v_end <= v_start then
        continue;
      end if;
      v_new    := v_new + nummultirange(numrange(v_start, v_end));
      v_played := v_played + (v_end - v_start);
      -- One more play for each 10-second stretch whose middle this stretch
      -- covers. Stretches split where the browser sent them don't count twice.
      for i in floor(v_start / v_bin)::int .. ceil(v_end / v_bin)::int - 1 loop
        if v_start <= i * v_bin + v_bin / 2.0 and i * v_bin + v_bin / 2.0 < v_end then
          while coalesce(array_length(v_bins, 1), 0) < i + 1 loop
            v_bins := v_bins || 0::smallint;
          end loop;
          v_bins[i + 1] := least(v_bins[i + 1] + 1, 32767);
        end if;
      end loop;
    end loop;
  end if;

  v_watched := v_row.watched + v_new;
  v_secs    := round(public.sds_range_seconds(v_watched), 1);
  update public.video_views v set
    watched         = v_watched,
    watched_seconds = v_secs,
    played_seconds  = v.played_seconds + v_played,
    bins            = v_bins,
    reached_end     = v.reached_end or coalesce(p_ended, false),
    completed_at    = coalesce(v.completed_at,
                        case when v.duration > 0 and v_secs >= public.sds_video_done_share() * v.duration
                             then now() end)
  where v.user_id = v_row.user_id and v.course = v_row.course
    and v.term = v_row.term and v.video = v_row.video;
end;
$$;

revoke all on function public.sds_range_seconds(nummultirange) from public, anon, authenticated;
revoke all on function public.record_video_watch(text, text, text, numeric, jsonb, boolean, text) from public, anon;
grant execute on function public.record_video_watch(text, text, text, numeric, jsonb, boolean, text) to authenticated;

-- Admin page, Videos tab: one row per video the class has played, with how
-- many students started and finished it, and for each 10-second stretch how
-- many students played it (viewers) and played it twice or more (rewatchers).
create or replace function public.admin_videos(p_course text default null, p_term text default null)
returns table (
  course text, video text, title text, page text, duration numeric,
  students bigint, completed bigint, reached_end bigint,
  avg_watched_seconds numeric, played_seconds numeric,
  viewers integer[], rewatchers integer[], last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    with v as (
      select v.*
      from public.video_views v
      join public.roster r on r.user_id = v.user_id and r.course = v.course and r.term = v.term
      where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    ),
    b as (
      select v.course, v.video, x.n,
             count(*) filter (where x.plays >= 1)::int as viewers,
             count(*) filter (where x.plays >= 2)::int as rewatchers
      from v cross join lateral unnest(v.bins) with ordinality as x(plays, n)
      group by v.course, v.video, x.n
    ),
    ba as (
      select b.course, b.video,
             array_agg(b.viewers order by b.n) as viewers,
             array_agg(b.rewatchers order by b.n) as rewatchers
      from b group by b.course, b.video
    )
    select v.course, v.video,
           (array_agg(v.title order by v.last_at desc))[1],
           (array_agg(v.page order by v.last_at desc))[1],
           max(v.duration),
           count(*), count(v.completed_at), count(*) filter (where v.reached_end),
           round(avg(v.watched_seconds), 1), sum(v.played_seconds),
           coalesce(min(ba.viewers), '{}'), coalesce(min(ba.rewatchers), '{}'),
           max(v.last_at)
    from v
    left join ba on ba.course = v.course and ba.video = v.video
    group by v.course, v.video
    order by min(v.page), min(v.first_at);
end;
$$;

-- Every student's viewing (or one enrollment's, p_code), with the parts they
-- watched as [start, end] pairs.
create or replace function public.admin_video_views(
  p_code text default null, p_limit integer default 20000,
  p_course text default null, p_term text default null)
returns table (
  student_name text, code text, video text, title text, page text, duration numeric,
  watched jsonb, watched_seconds numeric, played_seconds numeric, bins smallint[],
  reached_end boolean, completed_at timestamptz, first_at timestamptz, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.code, v.video, v.title, v.page, v.duration,
           coalesce((select jsonb_agg(jsonb_build_array(lower(x), upper(x)) order by lower(x))
                     from unnest(v.watched) x), '[]'::jsonb),
           v.watched_seconds, v.played_seconds, v.bins,
           v.reached_end, v.completed_at, v.first_at, v.last_at
    from public.video_views v
    join public.roster r on r.user_id = v.user_id and r.course = v.course and r.term = v.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and (p_code is null or r.code = upper(btrim(p_code)))
    order by v.last_at desc
    limit least(greatest(coalesce(p_limit, 20000), 1), 50000);
end;
$$;

revoke all on function public.admin_videos(text, text) from public, anon;
grant execute on function public.admin_videos(text, text) to authenticated;
revoke all on function public.admin_video_views(text, integer, text, text) from public, anon;
grant execute on function public.admin_video_views(text, integer, text, text) to authenticated;

-- Removing a student from a course and term (admin_delete_student, or deleting
-- the roster row by hand) removes their video viewing there too.
create or replace function public.sds_delete_video_views()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.video_views v
    where v.user_id = old.user_id and v.course = old.course and v.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_video_views() from public, anon, authenticated;

drop trigger if exists sds_delete_video_views on public.roster;
create trigger sds_delete_video_views
  after delete on public.roster
  for each row execute function public.sds_delete_video_views();

-- 14. Course data consent ---------------------------------------------------------
-- The first time a student signs in to a course's site (and again whenever the
-- privacy policy changes), the site shows a short summary of what it stores,
-- with a link to the privacy page, and asks them to agree, or to use the PDF
-- textbook on Canvas instead (assets/auth-gate.html). This is consent for the
-- course to run the site. Research consent is a separate form, not this.
--
--   courses.consent_version  the privacy policy version students must agree to
--                            (e.g. '1.5'). Change it (admin page, Consent tab)
--                            after you change the privacy page, and everyone is
--                            asked again on their next page. Null = no consent
--                            step for that course.
--   course_consents          every choice a student made: who, course, term,
--                            version, agree or decline, and when. Nothing is
--                            ever updated, so it is a full history.
--
-- Until a student has agreed to the current version, nothing about their use
-- of the site is recorded: this section replaces current_enrollment() (section
-- 4), which every record_* function uses, so the database itself refuses to
-- save their activity, whatever the browser does. Signing in still works, so
-- the site can ask them.
alter table public.courses add column if not exists consent_version text;
do $$
begin
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.courses'::regclass and conname = 'courses_consent_version_check') then
    alter table public.courses add constraint courses_consent_version_check
      check (consent_version ~ '^[0-9A-Za-z][0-9A-Za-z.-]{0,19}$');
  end if;
end;
$$;

-- The versions on each site's privacy page when this section was written.
-- Only fills in a course that has no version yet, so re-running this file
-- never undoes a version you set on the admin page.
update public.courses set consent_version = '1.5' where course = 'geog215' and consent_version is null;
update public.courses set consent_version = '1.1' where course in ('geog370', 'geog491') and consent_version is null;

create table if not exists public.course_consents (
  id         bigint generated always as identity primary key,
  user_id    uuid not null default auth.uid()
             references auth.users (id) on delete cascade,
  course     text not null references public.courses (course) on update cascade,
  term       text not null,
  version    text not null,
  agreed     boolean not null,               -- false = chose the PDF instead
  decided_at timestamptz not null default now()
);

create index if not exists course_consents_enrollment_idx
  on public.course_consents (user_id, course, term, decided_at desc);

alter table public.course_consents enable row level security;
revoke all on table public.course_consents from anon, authenticated;

-- The caller's newest active enrollment, whether or not they have agreed yet
-- (what section 4's current_enrollment() used to be).
create or replace function public.sds_enrollment(p_course text default null)
returns table (course text, term text)
language sql
stable
security definer
set search_path = ''
as $$
  select r.course, r.term
  from public.roster r
  where r.user_id = auth.uid() and r.active
    and (p_course is null or r.course = lower(btrim(p_course)))
  order by r.added_at desc, r.code
  limit 1;
$$;

revoke all on function public.sds_enrollment(text) from public, anon, authenticated;

-- A student's latest choice in one course and term.
create or replace function public.sds_latest_consent(p_user uuid, p_course text, p_term text)
returns public.course_consents
language sql
stable
security definer
set search_path = ''
as $$
  select k.* from public.course_consents k
  where k.user_id = p_user and k.course = p_course and k.term = p_term
  order by k.decided_at desc, k.id desc
  limit 1;
$$;

revoke all on function public.sds_latest_consent(uuid, text, text) from public, anon, authenticated;

-- Has this student agreed to the version their course asks for now? (Always
-- true for a course with no consent_version.)
create or replace function public.sds_has_consent(p_user uuid, p_course text, p_term text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select c.consent_version is null
        or exists (select 1 from public.sds_latest_consent(p_user, c.course, p_term) k
                   where k.agreed and k.version = c.consent_version)
    from public.courses c where c.course = p_course), false);
$$;

revoke all on function public.sds_has_consent(uuid, text, text) from public, anon, authenticated;

-- Replaces section 4's version: the enrollment the record_* functions file
-- activity under, but only once the student has agreed. Without it they get
-- no rows, and the record_* functions save nothing.
create or replace function public.current_enrollment(p_course text default null)
returns table (course text, term text)
language sql
stable
security definer
set search_path = ''
as $$
  select e.course, e.term
  from public.sds_enrollment(p_course) e
  where public.sds_has_consent(auth.uid(), e.course, e.term);
$$;

revoke all on function public.current_enrollment(text) from public, anon, authenticated;

-- Replaces section 4's version: an active student may still sign in before
-- agreeing (so the site can ask them).
create or replace function public.is_current_user_approved(p_course text default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.sds_enrollment(p_course))
      or public.is_instructor(p_course);
$$;

revoke all on function public.is_current_user_approved(text) from public, anon;
grant execute on function public.is_current_user_approved(text) to authenticated;

-- What the sign-in screen needs to know about the signed-in user:
--   needed       true = show the consent step (they haven't agreed to
--                `version` yet). False for instructors and courses with no
--                consent_version.
--   version      the version to agree to.
--   agreed / choice_version / decided_at   their latest choice, if any.
create or replace function public.my_consent(p_course text default null)
returns table (needed boolean, version text, agreed boolean, choice_version text, decided_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course  text;
  v_term    text;
  v_version text;
  v_k       public.course_consents;
begin
  if auth.uid() is null then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.sds_enrollment(p_course) e;
  if v_course is null then
    -- Not a student of this course (an instructor, or nobody): no step.
    return query select false, null::text, null::boolean, null::text, null::timestamptz;
    return;
  end if;
  select c.consent_version into v_version from public.courses c where c.course = v_course;
  v_k := public.sds_latest_consent(auth.uid(), v_course, v_term);
  return query select
    v_version is not null and not (coalesce(v_k.agreed, false) and v_k.version = v_version),
    v_version, v_k.agreed, v_k.version, v_k.decided_at;
end;
$$;

revoke all on function public.my_consent(text) from public, anon;
grant execute on function public.my_consent(text) to authenticated;

-- The student's choice. p_version must be the version they were shown; if it
-- changed in the meantime they are asked to read the new one.
create or replace function public.record_consent(p_version text, p_agree boolean, p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course  text;
  v_term    text;
  v_version text;
begin
  if auth.uid() is null or p_agree is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  select e.course, e.term into v_course, v_term from public.sds_enrollment(p_course) e;
  if v_course is null then
    raise exception 'You are not an active student in this course.' using errcode = '42501';
  end if;
  select c.consent_version into v_version from public.courses c where c.course = v_course;
  if v_version is null or v_version is distinct from btrim(p_version) then
    raise exception 'The privacy policy has changed. Reload the page to read the new version.';
  end if;
  insert into public.course_consents (user_id, course, term, version, agreed)
  values (auth.uid(), v_course, v_term, v_version, p_agree);
end;
$$;

revoke all on function public.record_consent(text, boolean, text) from public, anon;
grant execute on function public.record_consent(text, boolean, text) to authenticated;

-- Admin page, Consent tab: the version each course asks for now.
create or replace function public.admin_consent_version(p_course text)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
  v_version text;
begin
  select c.consent_version into v_version from public.courses c where c.course = v_courses[1];
  return v_version;
end;
$$;

-- Change the version (after changing the privacy page). Everyone in the
-- course is asked again on their next page, and nothing is recorded for a
-- student until they agree. Null or '' turns the consent step off.
create or replace function public.admin_set_consent_version(p_course text, p_version text)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
  v_version text := nullif(btrim(coalesce(p_version, '')), '');
begin
  if p_course is null or cardinality(v_courses) <> 1 then
    raise exception 'Pick one course.';
  end if;
  if v_version is not null and v_version !~ '^[0-9A-Za-z][0-9A-Za-z.-]{0,19}$' then
    raise exception 'A version is letters, digits, dots and dashes, e.g. 1.5.';
  end if;
  update public.courses c set consent_version = v_version where c.course = v_courses[1];
  return v_version;
end;
$$;

-- One row per enrollment in the course (and term): their latest choice, and
-- every choice they've made (history: [{agreed, version, at}], newest first).
create or replace function public.admin_consents(p_course text default null, p_term text default null)
returns table (
  code text, course text, term text, student_name text, email text, note text,
  active boolean, signed_in boolean, current_version text,
  agreed boolean, version text, decided_at timestamptz, history jsonb
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, r.course, r.term, r.student_name, r.email, r.note,
           r.active, r.user_id is not null, c.consent_version,
           k.agreed, k.version, k.decided_at,
           coalesce((select jsonb_agg(jsonb_build_object('agreed', h.agreed, 'version', h.version,
                                                         'at', h.decided_at)
                                      order by h.decided_at desc, h.id desc)
                     from public.course_consents h
                     where h.user_id = r.user_id and h.course = r.course and h.term = r.term), '[]'::jsonb)
    from public.roster r
    join public.courses c on c.course = r.course
    left join lateral public.sds_latest_consent(r.user_id, r.course, r.term) k on k.id is not null
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    order by r.student_name, r.term;
end;
$$;

revoke all on function public.admin_consent_version(text) from public, anon;
grant execute on function public.admin_consent_version(text) to authenticated;
revoke all on function public.admin_set_consent_version(text, text) from public, anon;
grant execute on function public.admin_set_consent_version(text, text) to authenticated;
revoke all on function public.admin_consents(text, text) from public, anon;
grant execute on function public.admin_consents(text, text) to authenticated;

-- Removing a student from a course and term (admin_delete_student, or deleting
-- the roster row by hand) removes their consent choices there too.
create or replace function public.sds_delete_consents()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.course_consents k
    where k.user_id = old.user_id and k.course = old.course and k.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_consents() from public, anon, authenticated;

drop trigger if exists sds_delete_consents on public.roster;
create trigger sds_delete_consents
  after delete on public.roster
  for each row execute function public.sds_delete_consents();

-- 15. Daily quiz streaks -----------------------------------------------------------
-- Like Duolingo: a student's daily streak is how many days in a row they have
-- finished at least one chapter or unit quiz. Days are Eastern time
-- (America/New_York). A streak is still alive until the end of the day after
-- the last quiz day, so a 5-day streak shows 5 all of the next day, and
-- becomes 6 when they finish a quiz that day; a day with no finished quiz ends
-- it. Each course and term has its own streaks. When a student finishes their
-- first quiz of the day, the quiz page shows the new streak with an animated
-- number (assets/quiz/quiz.js). The admin page's Quiz scores tab shows every
-- student's current and longest streak. Nothing new is stored: streaks are
-- worked out from chapter_quiz_sessions.completed_at.

create index if not exists chapter_quiz_sessions_completed_idx
  on public.chapter_quiz_sessions (course, term, user_id, completed_at)
  where completed_at is not null;

-- Every student's day streaks for one course and term, or for one student
-- when p_user is given (internal: the two functions below check who is asking
-- first). Only students who have finished at least one quiz get a row.
create or replace function public.quiz_day_streaks(p_course text, p_term text, p_user uuid default null)
returns table (
  user_id uuid, day_streak integer, best_day_streak integer, quiz_days integer,
  last_quiz_day date, today_quizzes integer, recent_days date[]
)
language sql
stable
security definer
set search_path = ''
as $$
  with today as (
    select (now() at time zone 'America/New_York')::date as t
  ),
  days as (
    select s.user_id, (s.completed_at at time zone 'America/New_York')::date as d, count(*)::int as n
    from public.chapter_quiz_sessions s
    where s.course = p_course and s.term = p_term and s.completed_at is not null
      and (p_user is null or s.user_id = p_user)
    group by 1, 2
  ),
  -- Days in a row share the same day minus their row number.
  runs as (
    select x.user_id, min(x.d) as first_d, max(x.d) as last_d, count(*)::int as len
    from (select dd.*, dd.d - (row_number() over (partition by dd.user_id order by dd.d))::int as grp
          from days dd) x
    group by x.user_id, x.grp
  )
  select u.user_id,
         coalesce((select r.len from runs r cross join today
                   where r.user_id = u.user_id and r.last_d >= today.t - 1), 0),
         (select max(r.len) from runs r where r.user_id = u.user_id),
         (select count(*)::int from days dd where dd.user_id = u.user_id),
         (select max(dd.d) from days dd where dd.user_id = u.user_id),
         coalesce((select dd.n from days dd cross join today
                   where dd.user_id = u.user_id and dd.d = today.t), 0),
         (select coalesce(array_agg(dd.d order by dd.d), '{}') from days dd cross join today
          where dd.user_id = u.user_id and dd.d > today.t - 7)
  from (select distinct dd.user_id from days dd) u;
$$;

revoke all on function public.quiz_day_streaks(text, text, uuid) from public, anon, authenticated;

-- The signed-in student's own streak in their current enrollment for the
-- course: day_streak (today included), best_day_streak, today_quizzes (quizzes
-- finished today; 1 right after the first one), recent_days (quiz days in the
-- last 7, for the week of dots) and today (Eastern). No row for instructors,
-- guests, or anyone who isn't an active student of the course.
create or replace function public.quiz_day_streak(p_course text default null)
returns table (
  day_streak integer, best_day_streak integer, quiz_days integer,
  today_quizzes integer, recent_days date[], today date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
begin
  if auth.uid() is null or public.is_instructor() then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  return query
    select coalesce(k.day_streak, 0), coalesce(k.best_day_streak, 0), coalesce(k.quiz_days, 0),
           coalesce(k.today_quizzes, 0), coalesce(k.recent_days, '{}'::date[]),
           (now() at time zone 'America/New_York')::date
    from (select 1) one
    left join public.quiz_day_streaks(v_course, v_term, auth.uid()) k on true;
end;
$$;

revoke all on function public.quiz_day_streak(text) from public, anon;
grant execute on function public.quiz_day_streak(text) to authenticated;

-- Admin page, Quiz scores tab: every student's day streaks (by roster code)
-- in the course, for one term or every term when p_term is null.
create or replace function public.admin_quiz_day_streaks(p_course text default null, p_term text default null)
returns table (
  code text, day_streak integer, best_day_streak integer, quiz_days integer, last_quiz_day date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, k.day_streak, k.best_day_streak, k.quiz_days, k.last_quiz_day
    from (select distinct r0.course, r0.term from public.roster r0
          where r0.course = any (v_courses) and (p_term is null or r0.term = p_term)) ct
    cross join lateral public.quiz_day_streaks(ct.course, ct.term) k
    join public.roster r on r.user_id = k.user_id and r.course = ct.course and r.term = ct.term;
end;
$$;

revoke all on function public.admin_quiz_day_streaks(text, text) from public, anon;
grant execute on function public.admin_quiz_day_streaks(text, text) to authenticated;

-- Everyday tasks (the admin page at geog215.org/admin/ does most of these) --
--
-- Add students to a course and term (they can sign in with that email
-- straight away):
--
--   insert into public.roster (course, term, student_name, email) values
--     ('geog215', 'Spring 2027', 'Ada Lovelace', 'ada@unc.edu'),
--     ('geog215', 'Spring 2027', 'Grace Hopper', 'grace@unc.edu');
--
-- Add a class (then give its site SDS_COURSE = 'geog370'; see README.md):
--
--   insert into public.courses (course, title, site_url)
--   values ('geog370', 'GEOG 370: Intro to GIS', 'https://geog370.org');
--
-- Limit an instructor to some classes (null = every class):
--
--   update public.instructors set courses = '{geog370}' where email = 'ta@unc.edu';
--
-- See everyone and whether they have signed in yet:
--
--   select course, term, student_name, email, user_id is not null as signed_in, active
--   from public.roster order by course, term, student_name;
--
-- Lock a student out of a course (on their next page load) / let them back in:
--
--   update public.roster set active = false
--   where course = 'geog215' and term = 'Fall 2026' and email = 'ada@unc.edu';
--
-- End of term: lock out last term's students in one go:
--
--   update public.roster set active = false where course = 'geog215' and term = 'Fall 2026';
--
-- Who has opened what:
--
--   select * from public.instructor_progress order by course, term, student_name, page;


-- 16. Course tutor ------------------------------------------------------------------
-- An "Ask the tutor" chat on the site, for signed-in students who have agreed
-- to the current privacy policy (section 14). The `tutor` Edge Function
-- (supabase/functions/tutor/) answers with Claude, using passages of the
-- site's own pages that match the question.
--
--   courses.tutor_enabled      off until you turn it on (admin page, or the
--                              SQL under "Everyday tasks"). Instructors can
--                              always use it, so you can test it first.
--   courses.tutor_daily_limit  messages a student can send per day (Eastern
--                              time). Default 30.
--   tutor_chunks               the site's pages split into short passages,
--                              loaded by the deploy (scripts/build-tutor-index.py)
--                              with a secret key. Students can't read the table;
--                              the function searches it for them.
--   tutor_messages             every student message and tutor reply: who,
--                              course, term, conversation, page, flags
--                              ('safety', 'referred', 'declined', 'error') and
--                              tokens used. Students see only their own; the
--                              admin page's Tutor tab shows everyone's.
--
-- How a question flows: the Edge Function calls tutor_start() as the student
-- (it checks enrollment, consent, the on/off switch and the daily limit, and
-- saves the question), then tutor_search() and tutor_history() as the
-- student, calls Claude, and saves the reply with tutor_save_reply(), which
-- only the function's secret key can call.

alter table public.courses add column if not exists tutor_enabled boolean not null default false;
alter table public.courses add column if not exists tutor_daily_limit integer not null default 30;
do $$
begin
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.courses'::regclass and conname = 'courses_tutor_daily_limit_check') then
    alter table public.courses add constraint courses_tutor_daily_limit_check
      check (tutor_daily_limit between 0 and 500);
  end if;
end;
$$;

-- 16a. Passages of the site's pages ---------------------------------------------
create table if not exists public.tutor_chunks (
  id         bigint generated always as identity primary key,
  course     text not null references public.courses (course) on update cascade on delete cascade,
  page       text not null,                  -- e.g. '/chapters/joins' (as normalize_page writes it)
  page_title text not null default '',
  section    text not null default '',       -- the ## heading the passage sits under
  url        text not null default '',       -- full link, with #anchor when there is one
  seq        integer not null default 0,     -- order within the page
  body       text not null check (length(body) <= 20000),
  tsv        tsvector generated always as (
               setweight(to_tsvector('english', coalesce(page_title, '') || ' ' || coalesce(section, '')), 'A')
               || setweight(to_tsvector('english', body), 'B')) stored,
  loaded_at  timestamptz not null default now()
);

create index if not exists tutor_chunks_tsv_idx on public.tutor_chunks using gin (tsv);
create index if not exists tutor_chunks_page_idx on public.tutor_chunks (course, page, seq);

alter table public.tutor_chunks enable row level security;
revoke all on table public.tutor_chunks from anon, authenticated;

-- Replaces every passage of one course in one go (the deploy calls this with
-- a secret key after each push to main). p_chunks is a JSON array of
-- {page, page_title, section, url, seq, body}. Returns how many were loaded.
create or replace function public.tutor_load_chunks(p_course text, p_chunks jsonb)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
  v_n      integer;
begin
  if not exists (select 1 from public.courses c where c.course = v_course) then
    raise exception 'No course has the code %.', p_course;
  end if;
  if jsonb_typeof(p_chunks) is distinct from 'array' then
    raise exception 'p_chunks must be a JSON array.';
  end if;
  delete from public.tutor_chunks t where t.course = v_course;
  insert into public.tutor_chunks (course, page, page_title, section, url, seq, body)
  select v_course,
         public.normalize_page(x ->> 'page'),
         left(coalesce(x ->> 'page_title', ''), 300),
         left(coalesce(x ->> 'section', ''), 300),
         left(coalesce(x ->> 'url', ''), 500),
         coalesce((x ->> 'seq')::integer, 0),
         left(x ->> 'body', 20000)
  from jsonb_array_elements(p_chunks) x
  where nullif(btrim(coalesce(x ->> 'body', '')), '') is not null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

revoke all on function public.tutor_load_chunks(text, jsonb) from public, anon, authenticated;
grant execute on function public.tutor_load_chunks(text, jsonb) to service_role;

-- 16b. The chat log ---------------------------------------------------------------
create table if not exists public.tutor_messages (
  id              bigint generated always as identity primary key,
  user_id         uuid not null references auth.users (id) on delete cascade,
  course          text not null references public.courses (course) on update cascade,
  term            text not null,
  from_instructor boolean not null default false,  -- an instructor testing the tutor
  conversation_id uuid not null,
  role            text not null check (role in ('student', 'tutor')),
  content         text not null check (length(content) <= 12000),
  page            text,
  flags           text[] not null default '{}',
  model           text,
  input_tokens    integer,
  output_tokens   integer,
  created_at      timestamptz not null default now()
);

create index if not exists tutor_messages_conversation_idx
  on public.tutor_messages (conversation_id, id);
create index if not exists tutor_messages_daily_idx
  on public.tutor_messages (user_id, course, created_at) where role = 'student';
create index if not exists tutor_messages_admin_idx
  on public.tutor_messages (course, term, created_at desc);

alter table public.tutor_messages enable row level security;
revoke all on table public.tutor_messages from anon, authenticated;

-- Start of today, Eastern time (the daily limit resets at midnight there).
create or replace function public.tutor_day_start()
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select ((now() at time zone 'America/New_York')::date)::timestamp at time zone 'America/New_York';
$$;

revoke all on function public.tutor_day_start() from public, anon, authenticated;

-- Called by the Edge Function as the student. Checks that they may use the
-- tutor now and, if so, saves their message. Always returns one row:
--   ok = false with reason 'not_signed_in', 'not_enrolled' (includes no
--   consent yet), 'off', 'limit' or 'empty'; or ok = true with the message id,
--   the conversation id (a new one when p_conversation is null or isn't
--   theirs), course, term, and how many messages they have sent today.
create or replace function public.tutor_start(
  p_course text, p_message text, p_page text default null, p_conversation uuid default null)
returns table (
  ok boolean, reason text, message_id bigint, conversation_id uuid,
  course text, term text, used_today integer, daily_limit integer
)
language plpgsql
volatile
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course     text;
  v_term       text;
  v_instructor boolean := false;
  v_enabled    boolean;
  v_limit      integer;
  v_used       integer;
  v_conv       uuid := p_conversation;
  v_id         bigint;
  v_msg        text := btrim(coalesce(p_message, ''));
begin
  if auth.uid() is null then
    return query select false, 'not_signed_in', null::bigint, null::uuid, null::text, null::text, 0, 0;
    return;
  end if;

  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    v_course := nullif(lower(btrim(coalesce(p_course, ''))), '');
    if v_course is null or not public.is_instructor(v_course) then
      return query select false, 'not_enrolled', null::bigint, null::uuid, null::text, null::text, 0, 0;
      return;
    end if;
    v_instructor := true;
    select r.term into v_term from public.roster r
    where r.course = v_course order by r.added_at desc limit 1;
    v_term := coalesce(v_term, 'Test');
  end if;

  select c.tutor_enabled, c.tutor_daily_limit into v_enabled, v_limit
  from public.courses c where c.course = v_course;

  select count(*)::int into v_used from public.tutor_messages m
  where m.user_id = auth.uid() and m.course = v_course and m.role = 'student'
    and m.created_at >= public.tutor_day_start();

  if not coalesce(v_enabled, false) and not v_instructor then
    return query select false, 'off', null::bigint, null::uuid, v_course, v_term, v_used, v_limit;
    return;
  end if;
  if not v_instructor and v_used >= v_limit then
    return query select false, 'limit', null::bigint, null::uuid, v_course, v_term, v_used, v_limit;
    return;
  end if;
  if v_msg = '' then
    return query select false, 'empty', null::bigint, null::uuid, v_course, v_term, v_used, v_limit;
    return;
  end if;

  -- Only continue a conversation that is this student's own.
  if v_conv is not null and not exists (
       select 1 from public.tutor_messages m
       where m.conversation_id = v_conv and m.user_id = auth.uid()) then
    v_conv := null;
  end if;
  v_conv := coalesce(v_conv, gen_random_uuid());

  insert into public.tutor_messages (user_id, course, term, from_instructor, conversation_id,
                                     role, content, page)
  values (auth.uid(), v_course, v_term, v_instructor, v_conv,
          'student', left(v_msg, 4000), public.normalize_page(p_page))
  returning id into v_id;

  return query select true, null::text, v_id, v_conv, v_course, v_term, v_used + 1, v_limit;
end;
$$;

revoke all on function public.tutor_start(text, text, text, uuid) from public, anon;
grant execute on function public.tutor_start(text, text, text, uuid) to authenticated;

-- Called by the Edge Function as the student: the passages that best match
-- the question, for the student's course. kind = 'match' (up to p_limit best
-- matches anywhere), 'page' (up to 2 best from the page they asked on, when
-- not already matched), or 'staff' (the Office Hours page, always included so
-- the tutor can give current emails and hours).
create or replace function public.tutor_search(
  p_course text, p_query text, p_page text default null, p_limit integer default 6)
returns table (
  kind text, page text, page_title text, section text, url text, body text, rank real
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text := nullif(lower(btrim(coalesce(p_course, ''))), '');
  v_page   text := public.normalize_page(p_page);
  v_q      tsquery;
  v_limit  integer := least(greatest(coalesce(p_limit, 6), 1), 12);
begin
  if not public.is_current_user_approved(v_course) then
    raise exception 'Not signed in to this course.' using errcode = '42501';
  end if;

  -- Any word of the question can match (OR), ranked by how well they match.
  select to_tsquery('english', string_agg(quote_literal(w.lexeme) || ':*', ' | '))
    into v_q
  from unnest(to_tsvector('english', left(coalesce(p_query, ''), 2000))) w
  where length(w.lexeme) > 1;

  return query
  with matched as (
    select t.id, t.page, t.page_title, t.section, t.url, t.body, t.seq,
           ts_rank_cd(t.tsv, v_q, 1)::real as rank
    from public.tutor_chunks t
    where v_q is not null and t.course = v_course and t.tsv @@ v_q
    order by rank desc, t.id
    limit v_limit
  ),
  on_page as (
    select t.id, t.page, t.page_title, t.section, t.url, t.body, t.seq,
           (case when v_q is null then 0 else ts_rank_cd(t.tsv, v_q, 1) end)::real as rank
    from public.tutor_chunks t
    where t.course = v_course and t.page = v_page
      and t.id not in (select m.id from matched m)
    order by rank desc, t.seq
    limit 2
  ),
  staff as (
    select t.id, t.page, t.page_title, t.section, t.url, t.body, t.seq, 0::real as rank
    from public.tutor_chunks t
    where t.course = v_course and t.page = '/office-hours'
      and t.id not in (select m.id from matched m union all select p.id from on_page p)
  )
  select 'match', m.page, m.page_title, m.section, m.url, m.body, m.rank from matched m
  union all
  select 'page', p.page, p.page_title, p.section, p.url, p.body, p.rank from on_page p
  union all
  select 'staff', s.page, s.page_title, s.section, s.url, s.body, s.rank
  from (select * from staff order by seq) s;
end;
$$;

revoke all on function public.tutor_search(text, text, text, integer) from public, anon;
grant execute on function public.tutor_search(text, text, text, integer) to authenticated;

-- Called by the Edge Function as the student: the last p_limit messages of
-- one of their own conversations, oldest first. Also lets the chat panel
-- show a conversation again after a page change.
create or replace function public.tutor_history(p_conversation uuid, p_limit integer default 12)
returns table (id bigint, role text, content text, page text, created_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select x.id, x.role, x.content, x.page, x.created_at
  from (
    select m.id, m.role, m.content, m.page, m.created_at
    from public.tutor_messages m
    where m.conversation_id = p_conversation and m.user_id = auth.uid()
    order by m.id desc
    limit least(greatest(coalesce(p_limit, 12), 1), 50)
  ) x
  order by x.id;
$$;

revoke all on function public.tutor_history(uuid, integer) from public, anon;
grant execute on function public.tutor_history(uuid, integer) to authenticated;

-- Called by the Edge Function with its secret key (never by a browser): saves
-- the tutor's reply to the student message p_message_id, and adds p_flags to
-- that student message too, so the admin page can filter on them.
create or replace function public.tutor_save_reply(
  p_message_id bigint, p_content text, p_flags text[] default '{}',
  p_model text default null, p_input_tokens integer default null, p_output_tokens integer default null)
returns bigint
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  q     public.tutor_messages;
  v_id  bigint;
  v_fl  text[] := coalesce(array(
          select distinct f from unnest(coalesce(p_flags, '{}')) f
          where f in ('safety', 'referred', 'declined', 'error')), '{}');
begin
  select * into q from public.tutor_messages m where m.id = p_message_id and m.role = 'student';
  if q.id is null then
    raise exception 'No student message %.', p_message_id;
  end if;
  update public.tutor_messages m
     set flags = array(select distinct f from unnest(m.flags || v_fl) f)
   where m.id = q.id;
  insert into public.tutor_messages (user_id, course, term, from_instructor, conversation_id,
                                     role, content, page, flags, model, input_tokens, output_tokens)
  values (q.user_id, q.course, q.term, q.from_instructor, q.conversation_id,
          'tutor', left(coalesce(p_content, ''), 12000), q.page, v_fl, left(p_model, 100),
          p_input_tokens, p_output_tokens)
  returning id into v_id;
  return v_id;
end;
$$;

revoke all on function public.tutor_save_reply(bigint, text, text[], text, integer, integer)
  from public, anon, authenticated;
grant execute on function public.tutor_save_reply(bigint, text, text[], text, integer, integer)
  to service_role;

-- 16c. Admin page: Tutor tab -------------------------------------------------------
-- The tutor's switch and daily limit for a course.
create or replace function public.admin_tutor_settings(p_course text)
returns table (course text, tutor_enabled boolean, tutor_daily_limit integer,
               chunks integer, pages integer, index_loaded_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select c.course, c.tutor_enabled, c.tutor_daily_limit,
           (select count(*)::int from public.tutor_chunks t where t.course = c.course),
           (select count(distinct t.page)::int from public.tutor_chunks t where t.course = c.course),
           (select max(t.loaded_at) from public.tutor_chunks t where t.course = c.course)
    from public.courses c where c.course = any (v_courses)
    order by c.course;
end;
$$;

revoke all on function public.admin_tutor_settings(text) from public, anon;
grant execute on function public.admin_tutor_settings(text) to authenticated;

create or replace function public.admin_set_tutor(
  p_course text, p_enabled boolean default null, p_daily_limit integer default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  if p_course is null then
    raise exception 'Pick a course.';
  end if;
  update public.courses c
     set tutor_enabled = coalesce(p_enabled, c.tutor_enabled),
         tutor_daily_limit = coalesce(p_daily_limit, c.tutor_daily_limit)
   where c.course = any (v_courses);
end;
$$;

revoke all on function public.admin_set_tutor(text, boolean, integer) from public, anon;
grant execute on function public.admin_set_tutor(text, boolean, integer) to authenticated;

-- Every message, newest first, with the student's name. p_flag limits it to
-- conversations with that flag (e.g. 'safety'); p_code to one student.
create or replace function public.admin_tutor_messages(
  p_course text default null, p_term text default null, p_flag text default null,
  p_code text default null, p_limit integer default 1000)
returns table (
  id bigint, course text, term text, student_name text, email text, code text,
  from_instructor boolean, conversation_id uuid, role text, content text, page text,
  flags text[], model text, input_tokens integer, output_tokens integer, created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select m.id, m.course, m.term,
           coalesce(r.student_name, case when m.from_instructor then 'Instructor (test)' end, u.email),
           coalesce(r.email, lower(u.email)), r.code, m.from_instructor,
           m.conversation_id, m.role, m.content, m.page, m.flags, m.model,
           m.input_tokens, m.output_tokens, m.created_at
    from public.tutor_messages m
    left join auth.users u on u.id = m.user_id
    left join lateral (
      select r.student_name, r.email, r.code from public.roster r
      where r.user_id = m.user_id and r.course = m.course and r.term = m.term
      order by r.added_at desc limit 1) r on true
    where m.course = any (v_courses) and (p_term is null or m.term = p_term)
      and (p_code is null or r.code = p_code)
      and (p_flag is null or m.conversation_id in (
             select f.conversation_id from public.tutor_messages f
             where f.course = m.course and p_flag = any (f.flags)))
    order by m.created_at desc, m.id desc
    limit least(greatest(coalesce(p_limit, 1000), 1), 20000);
end;
$$;

revoke all on function public.admin_tutor_messages(text, text, text, text, integer) from public, anon;
grant execute on function public.admin_tutor_messages(text, text, text, text, integer) to authenticated;

-- Totals per student for the term: messages, conversations, flags, tokens.
create or replace function public.admin_tutor_usage(p_course text default null, p_term text default null)
returns table (
  code text, student_name text, questions integer, conversations integer,
  safety integer, referred integer, input_tokens bigint, output_tokens bigint,
  first_at timestamptz, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, r.student_name,
           count(*) filter (where m.role = 'student')::int,
           count(distinct m.conversation_id)::int,
           count(*) filter (where m.role = 'student' and 'safety' = any (m.flags))::int,
           count(*) filter (where m.role = 'student' and 'referred' = any (m.flags))::int,
           coalesce(sum(m.input_tokens), 0)::bigint,
           coalesce(sum(m.output_tokens), 0)::bigint,
           min(m.created_at), max(m.created_at)
    from public.tutor_messages m
    join public.roster r on r.user_id = m.user_id and r.course = m.course and r.term = m.term
    where m.course = any (v_courses) and (p_term is null or m.term = p_term)
    group by r.code, r.student_name
    order by r.student_name;
end;
$$;

revoke all on function public.admin_tutor_usage(text, text) from public, anon;
grant execute on function public.admin_tutor_usage(text, text) to authenticated;

-- Delete a term's chats (for example, one semester after it ends, as the
-- privacy page promises). Returns how many messages were deleted.
create or replace function public.admin_delete_tutor_messages(p_course text, p_term text)
returns integer
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
  v_n integer;
begin
  if p_course is null or p_term is null then
    raise exception 'Pick a course and a term.';
  end if;
  delete from public.tutor_messages m where m.course = any (v_courses) and m.term = p_term;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

revoke all on function public.admin_delete_tutor_messages(text, text) from public, anon;
grant execute on function public.admin_delete_tutor_messages(text, text) to authenticated;

-- Removing a student from a course and term (admin_delete_student, or deleting
-- the roster row by hand) removes their tutor chats there too.
create or replace function public.sds_delete_tutor_messages()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.tutor_messages m
    where m.user_id = old.user_id and m.course = old.course and m.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_tutor_messages() from public, anon, authenticated;

drop trigger if exists sds_delete_tutor_messages on public.roster;
create trigger sds_delete_tutor_messages
  after delete on public.roster
  for each row execute function public.sds_delete_tutor_messages();


-- 17. Exercise release (hide exercises until the instructor approves them) ---------
-- Every exercise page (/chapters/<name>-exercise) starts hidden. Students (and
-- class demo guests) who open a hidden one see a "being tested, coming soon"
-- page that points them to Canvas; instructors always see the whole page, with
-- a banner saying it's hidden. The admin page's Exercises tab releases a page
-- (or hides it again); the change shows on the next page load.
--
-- Like the sign-in gate itself, this is a front door, not a lock: the page's
-- text is in the downloaded HTML, and the public daveparr.com copy of the
-- book is not gated at all.
--
--   exercise_releases   one row per course and exercise page: title, book
--                       order, released or not, when and by whom.
--   exercise_status()   what the site asks on each exercise page: which pages
--                       of this course are released, and is the reader an
--                       instructor. Anyone may ask (demo guests aren't signed
--                       in). When an instructor opens an exercise page that
--                       has no row yet (a new exercise), it adds one, hidden.
--   admin_exercise_releases() / admin_set_exercise_release()   the admin tab.
create table if not exists public.exercise_releases (
  course      text not null references public.courses (course) on update cascade on delete cascade,
  page        text not null check (page ~ '^/chapters/[a-z0-9-]+-exercise$'),  -- as normalize_page writes it
  title       text not null default '',
  seq         integer not null default 0,     -- order in the book
  released    boolean not null default false,
  released_at timestamptz,
  released_by text,
  created_at  timestamptz not null default now(),
  primary key (course, page)
);

alter table public.exercise_releases enable row level security;
revoke all on table public.exercise_releases from anon, authenticated;

-- The exercises that were in each book on Dec 24 2026, all hidden. Re-running
-- this file never changes a page you've already released or hidden.
insert into public.exercise_releases (course, page, title, seq)
select v.course, v.page, v.title, v.seq
from (values
    ('geog215', '/chapters/r-rstudio-rmarkdown-exercise', 'R, RStudio, and R Markdown', 1),
    ('geog215', '/chapters/r-basics-exercise', 'R Basics', 2),
    ('geog215', '/chapters/indexing-vectors-data-frames-exercise', 'Indexing Vectors and Data Frames', 3),
    ('geog215', '/chapters/blocks-loops-functions-exercise', 'Blocks, Loops, and Functions', 4),
    ('geog215', '/chapters/tidyverse-filter-pipe-exercise', 'Into the Tidyverse: glimpse, filter, and the Pipe', 5),
    ('geog215', '/chapters/tidyverse-arrange-select-mutate-exercise', 'Into the Tidyverse: arrange, distinct, select, and mutate', 6),
    ('geog215', '/chapters/tidyverse-summarize-group-by-exercise', 'Into the Tidyverse: summarize, group_by, and drop_na', 7),
    ('geog215', '/chapters/tidyverse-ggplot-exercise', 'Into the Tidyverse: Graphs with ggplot2', 8),
    ('geog215', '/chapters/thematic-maps-tmap-exercise', 'Thematic Maps with tmap', 9),
    ('geog215', '/chapters/geographic-information-exercise', 'What Is Geographic Data?', 10),
    ('geog215', '/chapters/location-coordinate-systems-exercise', 'Location and Coordinate Systems', 11),
    ('geog215', '/chapters/census-data-apis-exercise', 'Census Data and APIs', 12),
    ('geog215', '/chapters/arcpullr-exercise', 'ArcGIS Data with arcpullr', 13),
    ('geog215', '/chapters/joins-exercise', 'Joins: Attribute and Spatial', 14),
    ('geog215', '/chapters/esda-exercise', 'Exploratory Spatial Data Analysis', 15),
    ('geog215', '/chapters/spatial-statistics-exercise', 'Spatial Descriptive Statistics', 16),
    ('geog215', '/chapters/anova-exercise', 'Comparing Groups: p-values and ANOVA', 17),
    ('geog215', '/chapters/regression-exercise', 'Linear Regression', 18),
    ('geog215', '/chapters/distance-neighborhoods-exercise', 'Distance and Neighborhoods', 19),
    ('geog215', '/chapters/spatial-autocorrelation-exercise', 'Spatial Clustering and Spatial Autocorrelation', 20),
    ('geog370', '/chapters/what-is-geographic-data-exercise', 'Exploring Vector and Raster Data', 1),
    ('geog370', '/chapters/location-and-coordinates-exercise', 'Coordinates, Precision, and Datums', 2),
    ('geog370', '/chapters/map-projections-exercise', 'Measuring North Carolina in Different Projections', 3),
    ('geog370', '/chapters/attribute-queries-exercise', 'Asking Questions of a Table', 4),
    ('geog370', '/chapters/database-joins-exercise', 'Joining Census and Place-Name Tables to Counties', 5),
    ('geog370', '/chapters/spatial-joins-exercise', 'Counting and Matching Features by Location', 6),
    ('geog370', '/chapters/data-classing-exercise', 'One Variable, Four Maps', 7),
    ('geog370', '/chapters/census-data-exercise', 'Mapping Income and Its Margin of Error by Census Tract', 8),
    ('geog370', '/chapters/federal-data-exercise', 'Water and Elevation from The National Map', 9),
    ('geog370', '/chapters/osm-data-quality-exercise', 'How Good Is OpenStreetMap in Orange County?', 10),
    ('geog370', '/chapters/uncertainty-exercise', 'Is Wake Really the Richest County? Mapping Uncertainty', 11),
    ('geog370', '/chapters/digital-elevation-models-exercise', 'Slope, Aspect, Hillshade, and Viewshed around Chapel Hill', 12),
    ('geog370', '/chapters/spatial-analysis-exercise', 'Stream Buffers in Chapel Hill and Carrboro', 13),
    ('geog370', '/chapters/geocoding-georeferencing-exercise', 'Geocoding Addresses and Georeferencing a 1946 Topographic Map', 14),
    ('geog370', '/chapters/density-exercise', 'The Density of Named Places in North Carolina', 15),
    ('geog370', '/chapters/raster-exercise', 'Map Algebra on the Chapel Hill Quadrangle', 16),
    ('geog370', '/chapters/interpolation-exercise', 'Interpolating Elevation from Spot Heights', 17),
    ('geog370', '/chapters/kriging-exercise', 'Kriging Elevation and Mapping Its Uncertainty', 18),
    ('geog370', '/chapters/suitability-modeling-exercise', 'Siting a Community Garden near Chapel Hill and Carrboro', 19),
    ('geog370', '/chapters/risk-analysis-exercise', 'A Flood Risk Index for Orange County Census Tracts', 20),
    ('geog491', '/chapters/giscience-foundations-exercise', 'Recap and Representation', 1),
    ('geog491', '/chapters/geodesy-datums-projections-exercise', 'A Datum and Projection Audit of North Carolina', 2),
    ('geog491', '/chapters/data-models-topology-exercise', 'Fixing a Broken Parcel Layer', 3),
    ('geog491', '/chapters/geodatabases-sql-exercise', 'Who Can Walk to Frequent Transit in Durham?', 4),
    ('geog491', '/chapters/data-acquisition-exercise', 'Old Chapel Hill on Today''s Map', 5),
    ('geog491', '/chapters/vector-analysis-exercise', 'Households by Watershed and a Rain Garden Site', 6),
    ('geog491', '/chapters/raster-analysis-exercise', 'Where Could Solar Farms Go in Person County?', 7),
    ('geog491', '/chapters/cost-distance-exercise', 'A Least-Cost Greenway Corridor in the Triangle', 8),
    ('geog491', '/chapters/terrain-analysis-exercise', 'Which Buildings Along Ellerbe Creek Sit Low Enough to Flood?', 9),
    ('geog491', '/chapters/modeling-3d-exercise', 'A 3D Model of Downtown Chapel Hill', 10),
    ('geog491', '/chapters/interpolation-exercise', 'How Hot Did the Triangle Get?', 11),
    ('geog491', '/chapters/spatial-statistics-exercise', 'Where Are the Diabetes Hot Spots in the Triangle?', 12),
    ('geog491', '/chapters/network-analysis-exercise', 'Who Lives Far from a Clinic in Person, Caswell, and Orange?', 13),
    ('geog491', '/chapters/spatial-diffusion-exercise', 'How Would Word of Mouth Spread Rooftop Solar?', 14),
    ('geog491', '/chapters/agent-based-modeling-exercise', 'Mild Preferences, Sharp Divides: Schelling''s Model in ArcGIS Pro', 15),
    ('geog491', '/chapters/remote-sensing-exercise', 'How Much of the New Hope Creek Watershed Has Been Paved?', 16),
    ('geog491', '/chapters/automation-reproducibility-exercise', 'Automating Food Access Across the Triangle', 17),
    ('geog491', '/chapters/cartography-exercise', 'Mapping Broadband Gaps and Redesigning a Poor Map', 18),
    ('geog491', '/chapters/web-gis-exercise', 'A Clinic Access Dashboard for the Health Council', 19),
    ('geog491', '/chapters/ethics-geoai-exercise', 'Hidden Homes and Old Lines: Geomasking and Durham''s Redlining Map', 20)
) as v (course, page, title, seq)
join public.courses c on c.course = v.course
on conflict (course, page) do nothing;

create or replace function public.exercise_status(
  p_course text default 'geog215', p_page text default null, p_title text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course     text := lower(btrim(coalesce(p_course, '')));
  v_page       text := public.normalize_page(p_page);
  v_instructor boolean := public.is_instructor(v_course);
begin
  if v_instructor and p_page is not null and v_page ~ '^/chapters/[a-z0-9-]+-exercise$'
     and exists (select 1 from public.courses c where c.course = v_course) then
    insert into public.exercise_releases (course, page, title, seq)
    values (v_course, v_page, left(coalesce(btrim(p_title), ''), 300),
            (select coalesce(max(e.seq), 0) + 1 from public.exercise_releases e where e.course = v_course))
    on conflict (course, page) do nothing;
  end if;
  return jsonb_build_object(
    'instructor', v_instructor,
    'released', coalesce((select jsonb_agg(e.page order by e.seq)
                          from public.exercise_releases e
                          where e.course = v_course and e.released), '[]'::jsonb));
end;
$$;

revoke all on function public.exercise_status(text, text, text) from public;
grant execute on function public.exercise_status(text, text, text) to anon, authenticated;

create or replace function public.admin_exercise_releases(p_course text default null)
returns table (
  course text, page text, title text, seq integer, released boolean,
  released_at timestamptz, released_by text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select e.course, e.page, e.title, e.seq, e.released, e.released_at, e.released_by
    from public.exercise_releases e
    where e.course = any (v_courses)
    order by e.course, e.seq, e.page;
end;
$$;

-- Release (p_released true) or hide (false) one exercise page, or every
-- exercise page of the course when p_page is null.
create or replace function public.admin_set_exercise_release(
  p_course text, p_page text, p_released boolean
)
returns integer
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
  v_n      integer;
begin
  if v_course = '' then
    raise exception 'Pick a course.';
  end if;
  if p_released is null then
    raise exception 'Say whether to release or hide it.';
  end if;
  perform public.require_instructor(v_course);
  update public.exercise_releases e set
    released    = p_released,
    released_at = case when p_released then now() else null end,
    released_by = case when p_released then lower(btrim(auth.jwt() ->> 'email')) else null end
  where e.course = v_course
    and (p_page is null or e.page = public.normalize_page(p_page))
    and e.released is distinct from p_released;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

revoke all on function public.admin_exercise_releases(text) from public, anon;
grant execute on function public.admin_exercise_releases(text) to authenticated;
revoke all on function public.admin_set_exercise_release(text, text, boolean) from public, anon;
grant execute on function public.admin_set_exercise_release(text, text, boolean) to authenticated;

-- 18. Live polls (in class, Poll Everywhere style) --------------------------------
-- Questions you show one at a time on the classroom screen while students
-- answer on their phones. You write a live poll on the admin page
-- (/admin/live.html), press Present, and the screen shows the question, a QR
-- code and the join code. Students scan it or go to geog215.org/live and type
-- the code. You move through the questions, open and close voting, show the
-- results and reveal the right answer; phones follow along.
--
-- Each live poll is either
--   signed in   (anonymous = false, the default): only students in the class
--               (and instructors) can answer, signed in to geog215.org, and
--               each answer is saved with their account, so you can count
--               participation. Like the survey polls in section 8, a student
--               needs to have agreed to the course data consent (section 14).
--   anonymous   (anonymous = true): anyone with the code can answer without
--               an account; the phone makes up a random id so each phone gets
--               one answer per question. Nothing links an answer to a person,
--               even when the phone happens to be signed in.
--
-- Question kinds:
--   single     pick one option; options in `correct` are the right answer(s)
--   multi      pick any number of options; `correct` = the right set
--   scale      a number from scale_min to scale_max (at most 11 values)
--   wordcloud  one to max_words short words or phrases, shown as a word cloud
--   text       a short sentence, shown as a wall of answers
--   map        tap a point on a map (centred on map_lat/map_lng at map_zoom);
--              answer_lat/answer_lng is the right place, if there is one
--
-- Why phones check in instead of using Supabase Realtime: on the free plan,
-- Realtime allows 200 connections and 100 messages a second, which a full
-- 200-student room plus the screen would go over. Instead each phone asks
-- live_state() every few seconds while the page is open, which costs one
-- small query (when nothing has changed it answers {"unchanged": true}).
-- The presenter screen asks admin_live_results() every 2 seconds.
create table if not exists public.live_polls (
  id               uuid primary key default gen_random_uuid(),
  course           text not null references public.courses (course) on update cascade on delete cascade,
  term             text,                                  -- null: every term of the course
  title            text not null,
  code             text not null unique check (code ~ '^[A-Z0-9]{4,12}$'),
  anonymous        boolean not null default false,
  live             boolean not null default false,        -- students can join and see questions
  current_question uuid,                                  -- the question on the screen
  accepting        boolean not null default true,         -- voting open for it
  show_results     boolean not null default false,        -- phones see the results too
  show_answer      boolean not null default false,        -- right answer revealed
  version          bigint not null default 1,             -- goes up with every change
  created_at       timestamptz not null default now(),
  created_by       text,
  updated_at       timestamptz not null default now(),
  started_at       timestamptz
);

create index if not exists live_polls_course_idx on public.live_polls (course, term);

create table if not exists public.live_questions (
  id            uuid primary key default gen_random_uuid(),
  poll_id       uuid not null references public.live_polls (id) on delete cascade,
  position      integer not null default 0,
  kind          text not null check (kind in ('single', 'multi', 'scale', 'wordcloud', 'text', 'map')),
  prompt        text not null,
  options       text[] not null default '{}',
  correct       text[] not null default '{}',
  scale_min     integer not null default 1,
  scale_max     integer not null default 5,
  min_label     text,
  max_label     text,
  max_words     integer not null default 1 check (max_words between 1 and 5),
  map_lat       double precision,
  map_lng       double precision,
  map_zoom      integer,
  answer_lat    double precision,
  answer_lng    double precision,
  hidden_words  text[] not null default '{}'              -- word cloud words you hid
);

create index if not exists live_questions_poll_idx on public.live_questions (poll_id, position);

do $$
begin
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.live_polls'::regclass and conname = 'live_polls_current_question_fkey') then
    alter table public.live_polls add constraint live_polls_current_question_fkey
      foreign key (current_question) references public.live_questions (id) on delete set null;
  end if;
end;
$$;

-- One answer per person per question (answering again replaces it).
-- who = 'u:<user id>' (signed-in polls) or 'g:<random phone id>' (anonymous).
create table if not exists public.live_responses (
  id              uuid primary key default gen_random_uuid(),
  poll_id         uuid not null references public.live_polls (id) on delete cascade,
  question_id     uuid not null references public.live_questions (id) on delete cascade,
  user_id         uuid references auth.users (id) on delete cascade,   -- null in anonymous polls
  who             text not null,
  course          text not null,
  term            text,
  from_instructor boolean not null default false,
  answer          jsonb not null,
  hidden          boolean not null default false,       -- hidden from the screen by you
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (question_id, who)
);

create index if not exists live_responses_poll_idx on public.live_responses (poll_id);
create index if not exists live_responses_user_idx on public.live_responses (user_id) where user_id is not null;

alter table public.live_polls enable row level security;
alter table public.live_questions enable row level security;
alter table public.live_responses enable row level security;
-- Everything goes through the functions below; nobody reads these tables
-- directly from the browser.
revoke all on table public.live_polls from anon, authenticated;
revoke all on table public.live_questions from anon, authenticated;
revoke all on table public.live_responses from anon, authenticated;

-- Join codes are compared without case, spaces or dashes.
create or replace function public.sds_live_code(p_code text)
returns text
language sql
immutable
set search_path = ''
as $$
  select nullif(upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g')), '');
$$;

revoke all on function public.sds_live_code(text) from public, anon, authenticated;

-- A new 6-character join code that no live poll uses yet.
create or replace function public.sds_new_live_code()
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_code text;
begin
  loop
    v_code := left(public.new_access_code(), 6);
    exit when not exists (select 1 from public.live_polls p where p.code = v_code);
  end loop;
  return v_code;
end;
$$;

revoke all on function public.sds_new_live_code() from public, anon, authenticated;

-- A question as the phones and the screen see it. The right answer is
-- included only when p_answer is true.
create or replace function public.sds_live_question_json(q public.live_questions, p_answer boolean)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'id', q.id, 'position', q.position, 'kind', q.kind, 'prompt', q.prompt,
    'options', case when q.kind in ('single', 'multi') then to_jsonb(q.options) end,
    'scale_min', case when q.kind = 'scale' then q.scale_min end,
    'scale_max', case when q.kind = 'scale' then q.scale_max end,
    'min_label', case when q.kind = 'scale' then q.min_label end,
    'max_label', case when q.kind = 'scale' then q.max_label end,
    'max_words', case when q.kind = 'wordcloud' then q.max_words end,
    'map_lat', case when q.kind = 'map' then q.map_lat end,
    'map_lng', case when q.kind = 'map' then q.map_lng end,
    'map_zoom', case when q.kind = 'map' then q.map_zoom end,
    'correct', case when p_answer and q.kind in ('single', 'multi') and cardinality(q.correct) > 0
                    then to_jsonb(q.correct) end,
    'answer_lat', case when p_answer and q.kind = 'map' then q.answer_lat end,
    'answer_lng', case when p_answer and q.kind = 'map' then q.answer_lng end,
    'has_answer', (q.kind in ('single', 'multi') and cardinality(q.correct) > 0)
                  or (q.kind = 'map' and q.answer_lat is not null)
  ));
$$;

revoke all on function public.sds_live_question_json(public.live_questions, boolean) from public, anon, authenticated;

-- How a word cloud word is counted: lower case, letters, digits, spaces,
-- apostrophes and dashes only, single spaces.
create or replace function public.sds_live_word(p_word text)
returns text
language sql
immutable
set search_path = ''
as $$
  select nullif(btrim(regexp_replace(regexp_replace(lower(coalesce(p_word, '')),
           '[^[:alnum:][:space:]''-]', '', 'g'), '\s+', ' ', 'g')), '');
$$;

revoke all on function public.sds_live_word(text) from public, anon, authenticated;

-- The results of one question, ready to draw:
--   single/multi  {"total", "counts": [{"label", "n"}]} in option order
--   scale         {"total", "counts": [{"label": "1", "n"}...], "mean"}
--   wordcloud     {"total", "words": [{"word", "n"}...]} (top 100, hidden words left out)
--   text          {"total", "answers": [{"id", "text"}...]} (newest 150 not hidden)
--   map           {"total", "points": [{"id", "lat", "lng"}...]} (newest 1000 not hidden)
-- total = how many people answered.
create or replace function public.sds_live_results(p_question uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  q       public.live_questions;
  v_total integer;
  v_out   jsonb;
begin
  select * into q from public.live_questions x where x.id = p_question;
  if q.id is null then
    return null;
  end if;
  select count(*) into v_total from public.live_responses r where r.question_id = q.id;

  if q.kind in ('single', 'multi') then
    select coalesce(jsonb_agg(jsonb_build_object('label', o.label, 'n', (
             select count(*) from public.live_responses r
             where r.question_id = q.id
               and (r.answer = to_jsonb(o.label)
                    or (jsonb_typeof(r.answer) = 'array' and r.answer ? o.label))))
           order by o.ord), '[]'::jsonb)
    into v_out
    from unnest(q.options) with ordinality as o (label, ord);
    return jsonb_build_object('total', v_total, 'counts', v_out);
  elsif q.kind = 'scale' then
    select coalesce(jsonb_agg(jsonb_build_object('label', v::text, 'n', (
             select count(*) from public.live_responses r
             where r.question_id = q.id and r.answer = to_jsonb(v)))
           order by v), '[]'::jsonb)
    into v_out
    from generate_series(q.scale_min, q.scale_max) v;
    return jsonb_build_object('total', v_total, 'counts', v_out,
      'mean', (select round(avg((r.answer #>> '{}')::numeric), 2) from public.live_responses r
               where r.question_id = q.id and jsonb_typeof(r.answer) = 'number'));
  elsif q.kind = 'wordcloud' then
    select coalesce(jsonb_agg(jsonb_build_object('word', w.word, 'n', w.n) order by w.n desc, w.word), '[]'::jsonb)
    into v_out
    from (
      select public.sds_live_word(e) as word, count(distinct r.id) as n
      from public.live_responses r, jsonb_array_elements_text(r.answer) e
      where r.question_id = q.id and not r.hidden and jsonb_typeof(r.answer) = 'array'
      group by 1
      having public.sds_live_word(e) is not null
         and not (public.sds_live_word(e) = any (q.hidden_words))
      order by 2 desc, 1
      limit 100
    ) w;
    return jsonb_build_object('total', v_total, 'words', v_out);
  elsif q.kind = 'text' then
    select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'text', t.txt) order by t.created_at desc), '[]'::jsonb)
    into v_out
    from (
      select r.id, r.answer #>> '{}' as txt, r.created_at
      from public.live_responses r
      where r.question_id = q.id and not r.hidden
      order by r.created_at desc
      limit 150
    ) t;
    return jsonb_build_object('total', v_total, 'answers', v_out);
  else -- map
    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'lat', p.lat, 'lng', p.lng)), '[]'::jsonb)
    into v_out
    from (
      select r.id, (r.answer ->> 'lat')::double precision as lat, (r.answer ->> 'lng')::double precision as lng
      from public.live_responses r
      where r.question_id = q.id and not r.hidden
      order by r.created_at desc
      limit 1000
    ) p;
    return jsonb_build_object('total', v_total, 'points', v_out);
  end if;
end;
$$;

revoke all on function public.sds_live_results(uuid) from public, anon, authenticated;

-- Who is answering a live poll: 'u:<id>' with their course and term (signed-in
-- polls), or 'g:<phone id>' (anonymous polls). Returns a row with an error
-- word instead when they can't answer:
--   sign_in      a signed-in poll and they aren't signed in
--   not_in_class signed in, but not in this class and term (or no consent yet)
--   no_guest     an anonymous poll and the phone sent no id
create or replace function public.sds_live_who(p public.live_polls, p_guest text)
returns table (who text, user_id uuid, course text, term text, test boolean, problem text)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
begin
  if p.anonymous then
    if p_guest is null or p_guest !~ '^[A-Za-z0-9-]{16,64}$' then
      return query select null::text, null::uuid, p.course, p.term, false, 'no_guest'::text;
    else
      return query select 'g:' || p_guest, null::uuid, p.course, p.term, false, null::text;
    end if;
    return;
  end if;
  if auth.uid() is null then
    return query select null::text, null::uuid, p.course, p.term, false, 'sign_in'::text;
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p.course) e;
  if v_course is not null and (p.term is null or p.term = v_term) then
    return query select 'u:' || auth.uid()::text, auth.uid(), v_course, v_term, false, null::text;
  elsif public.is_instructor(p.course) then
    return query select 'u:' || auth.uid()::text, auth.uid(), p.course, p.term, true, null::text;
  else
    return query select null::text, null::uuid, p.course, p.term, false, 'not_in_class'::text;
  end if;
end;
$$;

revoke all on function public.sds_live_who(public.live_polls, text) from public, anon, authenticated;

-- What a phone asks every few seconds. p_version = the version it already
-- has: if nothing changed (and results aren't showing), the answer is just
-- {"version": n, "unchanged": true}. Anyone may ask (anonymous polls need no
-- account); a signed-in poll tells a phone that isn't signed in to sign in.
create or replace function public.live_state(
  p_code text, p_guest text default null, p_version bigint default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  p      public.live_polls;
  q      public.live_questions;
  w      record;
  v_mine jsonb;
  v_n    integer;
begin
  select * into p from public.live_polls x where x.code = public.sds_live_code(p_code);
  if p.id is null then
    return jsonb_build_object('found', false);
  end if;
  if p_version is not null and p_version = p.version and not (p.live and p.show_results) then
    return jsonb_build_object('version', p.version, 'unchanged', true);
  end if;
  if not p.live then
    return jsonb_build_object('found', true, 'live', false, 'title', p.title,
                              'anonymous', p.anonymous, 'version', p.version);
  end if;
  select * into w from public.sds_live_who(p, p_guest);
  if w.problem is not null then
    return jsonb_build_object('found', true, 'live', true, 'title', p.title,
                              'anonymous', p.anonymous, 'version', p.version, 'problem', w.problem);
  end if;
  select * into q from public.live_questions x where x.id = p.current_question and x.poll_id = p.id;
  if q.id is not null then
    select r.answer into v_mine from public.live_responses r
    where r.question_id = q.id and r.who = w.who;
    select count(*) into v_n from public.live_questions x where x.poll_id = p.id;
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'found', true, 'live', true, 'title', p.title, 'anonymous', p.anonymous,
    'version', p.version,
    'question', case when q.id is not null then public.sds_live_question_json(q, p.show_answer) end,
    'number', case when q.id is not null then
                (select count(*) from public.live_questions x
                 where x.poll_id = p.id and (x.position, x.id::text) <= (q.position, q.id::text)) end,
    'of', v_n,
    'accepting', p.accepting and q.id is not null,
    'show_results', p.show_results,
    'show_answer', p.show_answer,
    'results', case when q.id is not null and p.show_results then public.sds_live_results(q.id) end,
    'mine', v_mine
  ));
end;
$$;

revoke all on function public.live_state(text, text, bigint) from public;
grant execute on function public.live_state(text, text, bigint) to anon, authenticated;

-- A phone's answer to the question on the screen. Answering again replaces
-- the earlier answer, as long as voting is open. Returns the saved answer.
create or replace function public.live_answer(
  p_code text, p_question uuid, p_answer jsonb, p_guest text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  p      public.live_polls;
  q      public.live_questions;
  w      record;
  v_val  jsonb := p_answer;
  v_out  jsonb;
  v_txt  text;
  v_list text[] := '{}';
  v_item text;
  v_num  numeric;
  v_lat  double precision;
  v_lng  double precision;
begin
  select * into p from public.live_polls x where x.code = public.sds_live_code(p_code);
  if p.id is null or not p.live then
    raise exception 'This poll isn''t running right now.';
  end if;
  if p.current_question is distinct from p_question then
    raise exception 'The question has changed. Answer the one on the screen.';
  end if;
  if not p.accepting then
    raise exception 'Voting is closed for this question.';
  end if;
  select * into w from public.sds_live_who(p, p_guest);
  if w.problem = 'sign_in' then
    raise exception 'Sign in to geog215.org to answer this poll.' using errcode = '42501';
  elsif w.problem = 'not_in_class' then
    raise exception 'This poll is for students in the class. Open geog215.org once to finish signing in.' using errcode = '42501';
  elsif w.problem is not null then
    raise exception 'Reload the page and try again.';
  end if;
  select * into q from public.live_questions x where x.id = p_question and x.poll_id = p.id;
  if q.id is null then
    raise exception 'That question no longer exists.';
  end if;
  if v_val is null or v_val = 'null'::jsonb then
    raise exception 'Pick or type an answer first.';
  end if;

  if q.kind = 'single' then
    v_txt := v_val #>> '{}';
    if jsonb_typeof(v_val) <> 'string' or not (v_txt = any (q.options)) then
      raise exception 'Pick one of the choices.';
    end if;
    v_out := to_jsonb(v_txt);
  elsif q.kind = 'multi' then
    if jsonb_typeof(v_val) <> 'array' then
      raise exception 'Pick from the list.';
    end if;
    for v_item in select e from jsonb_array_elements_text(v_val) e loop
      if not (v_item = any (q.options)) then
        raise exception 'Pick from the list.';
      end if;
      if not (v_item = any (v_list)) then
        v_list := v_list || v_item;
      end if;
    end loop;
    if cardinality(v_list) = 0 then
      raise exception 'Pick at least one.';
    end if;
    -- Keep them in option order.
    select to_jsonb(array_agg(o order by n)) into v_out
    from unnest(q.options) with ordinality as t (o, n) where o = any (v_list);
  elsif q.kind = 'scale' then
    if jsonb_typeof(v_val) <> 'number' then
      raise exception 'Pick a number.';
    end if;
    v_num := (v_val #>> '{}')::numeric;
    if v_num <> trunc(v_num) or v_num < q.scale_min or v_num > q.scale_max then
      raise exception 'Pick a number from % to %.', q.scale_min, q.scale_max;
    end if;
    v_out := to_jsonb(v_num::integer);
  elsif q.kind = 'wordcloud' then
    if jsonb_typeof(v_val) = 'string' then
      v_val := jsonb_build_array(v_val);
    end if;
    if jsonb_typeof(v_val) <> 'array' then
      raise exception 'Type a word or two.';
    end if;
    for v_item in select btrim(regexp_replace(e, '\s+', ' ', 'g')) from jsonb_array_elements_text(v_val) e loop
      continue when v_item = '' or lower(v_item) = any (select lower(x) from unnest(v_list) x);
      if length(v_item) > 40 then
        raise exception 'Keep each entry to 40 characters or fewer.';
      end if;
      v_list := v_list || v_item;
    end loop;
    if cardinality(v_list) = 0 then
      raise exception 'Type a word or two.';
    end if;
    if cardinality(v_list) > q.max_words then
      raise exception 'Up to % entries, please.', q.max_words;
    end if;
    v_out := to_jsonb(v_list);
  elsif q.kind = 'text' then
    v_txt := btrim(v_val #>> '{}');
    if jsonb_typeof(v_val) <> 'string' or v_txt = '' then
      raise exception 'Type an answer first.';
    end if;
    if length(v_txt) > 280 then
      raise exception 'Keep it to 280 characters or fewer.';
    end if;
    v_out := to_jsonb(v_txt);
  else -- map
    begin
      v_lat := (v_val ->> 'lat')::double precision;
      v_lng := (v_val ->> 'lng')::double precision;
    exception when others then
      raise exception 'Tap a place on the map.';
    end;
    if v_lat is null or v_lng is null or v_lat not between -90 and 90 then
      raise exception 'Tap a place on the map.';
    end if;
    -- The map wraps around: bring the longitude back to -180..180.
    v_lng := v_lng - 360 * floor((v_lng + 180) / 360);
    v_out := jsonb_build_object('lat', round(v_lat::numeric, 5), 'lng', round(v_lng::numeric, 5));
  end if;

  insert into public.live_responses as r
    (poll_id, question_id, user_id, who, course, term, from_instructor, answer)
  values (p.id, q.id, w.user_id, w.who, w.course, w.term, w.test, v_out)
  on conflict (question_id, who) do update
    set answer = excluded.answer, updated_at = now(), hidden = false;
  return v_out;
end;
$$;

revoke all on function public.live_answer(text, uuid, jsonb, text) from public;
grant execute on function public.live_answer(text, uuid, jsonb, text) to anon, authenticated;

-- Admin: the live polls of a course (all courses you teach when null), for a
-- term (polls for every term are always listed).
create or replace function public.admin_live_polls(p_course text default null, p_term text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', p.id, 'course', p.course, 'term', p.term, 'title', p.title, 'code', p.code,
             'anonymous', p.anonymous, 'live', p.live, 'updated_at', p.updated_at,
             'started_at', p.started_at,
             'questions', (select count(*) from public.live_questions q where q.poll_id = p.id),
             'responses', (select count(*) from public.live_responses r where r.poll_id = p.id),
             'people', (select count(distinct r.who) from public.live_responses r where r.poll_id = p.id))
           order by p.live desc, p.updated_at desc)
    from public.live_polls p
    where p.course = any (v_courses)
      and (p_term is null or p.term is null or p.term = p_term)
  ), '[]'::jsonb);
end;
$$;

-- Admin: one live poll with its questions (right answers included) and its
-- current state, for the editor and the presenter screen.
create or replace function public.admin_live_poll(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  p public.live_polls;
begin
  select * into p from public.live_polls x where x.id = p_id;
  if p.id is null then
    raise exception 'That live poll no longer exists.';
  end if;
  perform public.require_instructor(p.course);
  return jsonb_build_object(
    'id', p.id, 'course', p.course, 'term', p.term, 'title', p.title, 'code', p.code,
    'anonymous', p.anonymous, 'live', p.live, 'current_question', p.current_question,
    'accepting', p.accepting, 'show_results', p.show_results, 'show_answer', p.show_answer,
    'version', p.version, 'updated_at', p.updated_at, 'started_at', p.started_at,
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', q.id, 'position', q.position, 'kind', q.kind, 'prompt', q.prompt,
               'options', to_jsonb(q.options), 'correct', to_jsonb(q.correct),
               'scale_min', q.scale_min, 'scale_max', q.scale_max,
               'min_label', q.min_label, 'max_label', q.max_label, 'max_words', q.max_words,
               'map_lat', q.map_lat, 'map_lng', q.map_lng, 'map_zoom', q.map_zoom,
               'answer_lat', q.answer_lat, 'answer_lng', q.answer_lng,
               'hidden_words', to_jsonb(q.hidden_words),
               'responses', (select count(*) from public.live_responses r where r.question_id = q.id))
             order by q.position, q.id)
      from public.live_questions q where q.poll_id = p.id), '[]'::jsonb));
end;
$$;

-- Admin: create (no "id") or update a live poll and its questions, as JSON:
-- {"id", "course", "term", "title", "anonymous",
--  "questions": [{"id" (to keep an existing question), "kind", "prompt", ...}]}
-- Questions left out are deleted with their answers. Changing a question's
-- kind deletes its answers. Returns admin_live_poll().
create or replace function public.admin_save_live_poll(p_poll jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id      uuid := nullif(p_poll ->> 'id', '')::uuid;
  v_course  text := lower(btrim(coalesce(p_poll ->> 'course', '')));
  v_term    text := nullif(btrim(coalesce(p_poll ->> 'term', '')), '');
  v_title   text := btrim(coalesce(p_poll ->> 'title', ''));
  v_anon    boolean := coalesce((p_poll ->> 'anonymous')::boolean, false);
  v_old     public.live_polls;
  v_q       jsonb;
  v_qid     uuid;
  v_kind    text;
  v_prompt  text;
  v_opts    text[];
  v_corr    text[];
  v_smin    integer;
  v_smax    integer;
  v_words   integer;
  v_keep    uuid[] := '{}';
  v_pos     integer := 0;
  v_lat     double precision;
  v_lng     double precision;
  v_alat    double precision;
  v_alng    double precision;
  v_zoom    integer;
  v_email   text := lower(btrim(auth.jwt() ->> 'email'));
begin
  if v_title = '' then
    raise exception 'Give the poll a title.';
  end if;
  if jsonb_typeof(coalesce(p_poll -> 'questions', '[]'::jsonb)) <> 'array' then
    raise exception 'questions must be a list.';
  end if;
  if v_id is not null then
    select * into v_old from public.live_polls x where x.id = v_id;
    if v_old.id is null then
      raise exception 'That live poll no longer exists.';
    end if;
    perform public.require_instructor(v_old.course);
    if v_course = '' then
      v_course := v_old.course;
    end if;
    if v_old.anonymous <> v_anon and exists (select 1 from public.live_responses r where r.poll_id = v_id) then
      raise exception 'This poll already has answers, so it can''t switch between signed-in and anonymous. Clear its answers or make a copy.';
    end if;
  end if;
  if v_course = '' then
    raise exception 'Pick a course.';
  end if;
  perform public.require_instructor(v_course);

  if v_id is null then
    insert into public.live_polls (course, term, title, code, anonymous, created_by)
    values (v_course, v_term, left(v_title, 200), public.sds_new_live_code(), v_anon, v_email)
    returning id into v_id;
  else
    update public.live_polls set
      course = v_course, term = v_term, title = left(v_title, 200), anonymous = v_anon,
      updated_at = now(), version = version + 1
    where id = v_id;
  end if;

  for v_q in select e from jsonb_array_elements(coalesce(p_poll -> 'questions', '[]'::jsonb)) e loop
    v_pos := v_pos + 1;
    v_kind := coalesce(v_q ->> 'kind', '');
    v_prompt := btrim(coalesce(v_q ->> 'prompt', ''));
    if v_kind not in ('single', 'multi', 'scale', 'wordcloud', 'text', 'map') then
      raise exception 'Question %: pick a question type.', v_pos;
    end if;
    if v_prompt = '' then
      raise exception 'Question %: type the question.', v_pos;
    end if;
    select coalesce(array_agg(x order by n), '{}') into v_opts from (
      select distinct on (btrim(e)) btrim(e) as x, n
      from jsonb_array_elements_text(coalesce(v_q -> 'options', '[]'::jsonb)) with ordinality as t (e, n)
      where btrim(e) <> '' order by btrim(e), n) o;
    select coalesce(array_agg(distinct btrim(e)), '{}') into v_corr
    from jsonb_array_elements_text(coalesce(v_q -> 'correct', '[]'::jsonb)) e
    where btrim(e) <> '';
    if v_kind in ('single', 'multi') then
      if cardinality(v_opts) < 2 or cardinality(v_opts) > 12 then
        raise exception 'Question %: give 2 to 12 choices.', v_pos;
      end if;
      if not (v_corr <@ v_opts) then
        raise exception 'Question %: a right answer must be one of the choices.', v_pos;
      end if;
      if v_kind = 'single' and cardinality(v_corr) > 1 then
        raise exception 'Question %: a pick-one question has at most one right answer.', v_pos;
      end if;
    else
      v_opts := '{}';
      v_corr := '{}';
    end if;
    v_smin := coalesce((v_q ->> 'scale_min')::integer, 1);
    v_smax := coalesce((v_q ->> 'scale_max')::integer, 5);
    if v_kind = 'scale' and (v_smin >= v_smax or v_smax - v_smin > 10) then
      raise exception 'Question %: a scale runs from a low number to a higher one, with at most 11 steps.', v_pos;
    end if;
    v_words := coalesce((v_q ->> 'max_words')::integer, 1);
    if v_words not between 1 and 5 then
      raise exception 'Question %: each student can give 1 to 5 words.', v_pos;
    end if;
    v_lat := (v_q ->> 'map_lat')::double precision;
    v_lng := (v_q ->> 'map_lng')::double precision;
    v_zoom := (v_q ->> 'map_zoom')::integer;
    v_alat := (v_q ->> 'answer_lat')::double precision;
    v_alng := (v_q ->> 'answer_lng')::double precision;
    if v_kind = 'map' then
      -- Default view: the whole world.
      v_lat := coalesce(v_lat, 20);
      v_lng := coalesce(v_lng, 0);
      v_zoom := least(greatest(coalesce(v_zoom, 2), 1), 18);
      if v_lat not between -85 and 85 or v_lng not between -180 and 180 then
        raise exception 'Question %: the map centre is off the map.', v_pos;
      end if;
      if (v_alat is null) <> (v_alng is null)
         or v_alat not between -90 and 90 or v_alng not between -180 and 180 then
        raise exception 'Question %: the right place needs a latitude and a longitude.', v_pos;
      end if;
    else
      v_lat := null; v_lng := null; v_zoom := null; v_alat := null; v_alng := null;
    end if;

    v_qid := nullif(v_q ->> 'id', '')::uuid;
    if v_qid is not null and exists (select 1 from public.live_questions x where x.id = v_qid and x.poll_id = v_id) then
      if exists (select 1 from public.live_questions x where x.id = v_qid and x.kind <> v_kind) then
        delete from public.live_responses r where r.question_id = v_qid;
      end if;
      update public.live_questions set
        position = v_pos, kind = v_kind, prompt = left(v_prompt, 500), options = v_opts, correct = v_corr,
        scale_min = v_smin, scale_max = v_smax,
        min_label = nullif(btrim(coalesce(v_q ->> 'min_label', '')), ''),
        max_label = nullif(btrim(coalesce(v_q ->> 'max_label', '')), ''),
        max_words = v_words, map_lat = v_lat, map_lng = v_lng, map_zoom = v_zoom,
        answer_lat = v_alat, answer_lng = v_alng
      where id = v_qid;
    else
      insert into public.live_questions
        (poll_id, position, kind, prompt, options, correct, scale_min, scale_max, min_label, max_label,
         max_words, map_lat, map_lng, map_zoom, answer_lat, answer_lng)
      values (v_id, v_pos, v_kind, left(v_prompt, 500), v_opts, v_corr, v_smin, v_smax,
              nullif(btrim(coalesce(v_q ->> 'min_label', '')), ''),
              nullif(btrim(coalesce(v_q ->> 'max_label', '')), ''),
              v_words, v_lat, v_lng, v_zoom, v_alat, v_alng)
      returning id into v_qid;
    end if;
    v_keep := v_keep || v_qid;
  end loop;

  delete from public.live_questions x where x.poll_id = v_id and not (x.id = any (v_keep));
  return public.admin_live_poll(v_id);
end;
$$;

-- Admin: run a live poll. p_action:
--   start          students can join; shows p_question (else the current or first)
--   stop           ends it: phones say the poll is over (answers are kept)
--   show           puts p_question on the screen, voting open, results hidden
--   voting         p_value 'on' / 'off': open or close voting
--   results        p_value 'on' / 'off': show the results on phones too
--   answer         p_value 'on' / 'off': reveal the right answer (closes voting)
--   clear          deletes every answer to p_question (or the whole poll when null)
--   hide_word      hides word p_value from p_question's word cloud
--   unhide_words   shows p_question's hidden words again
--   hide_response  hides answer p_value (its id) from the screen
--   new_code       gives the poll a new join code
-- Returns admin_live_poll().
create or replace function public.admin_live_control(
  p_id uuid, p_action text, p_question uuid default null, p_value text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  p     public.live_polls;
  v_q   uuid;
  v_on  boolean := lower(coalesce(p_value, '')) in ('on', 'true', '1', 'yes');
begin
  select * into p from public.live_polls x where x.id = p_id for update;
  if p.id is null then
    raise exception 'That live poll no longer exists.';
  end if;
  perform public.require_instructor(p.course);
  if p_question is not null and not exists (
       select 1 from public.live_questions q where q.id = p_question and q.poll_id = p.id) then
    raise exception 'That question isn''t in this poll.';
  end if;

  if p_action = 'start' then
    v_q := coalesce(p_question, p.current_question,
                    (select q.id from public.live_questions q where q.poll_id = p.id
                     order by q.position, q.id limit 1));
    update public.live_polls set live = true, current_question = v_q,
      accepting = case when v_q is distinct from p.current_question or not p.live then true else accepting end,
      show_results = case when v_q is distinct from p.current_question then false else show_results end,
      show_answer = case when v_q is distinct from p.current_question then false else show_answer end,
      started_at = case when p.live then started_at else now() end
    where id = p.id;
  elsif p_action = 'stop' then
    update public.live_polls set live = false where id = p.id;
  elsif p_action = 'show' then
    if p_question is null then
      raise exception 'Pick a question to show.';
    end if;
    update public.live_polls set current_question = p_question, accepting = true,
      show_results = false, show_answer = false
    where id = p.id;
  elsif p_action = 'voting' then
    update public.live_polls set accepting = v_on where id = p.id;
  elsif p_action = 'results' then
    update public.live_polls set show_results = v_on where id = p.id;
  elsif p_action = 'answer' then
    update public.live_polls set show_answer = v_on,
      accepting = case when v_on then false else accepting end
    where id = p.id;
  elsif p_action = 'clear' then
    delete from public.live_responses r
    where r.poll_id = p.id and (p_question is null or r.question_id = p_question);
  elsif p_action = 'hide_word' then
    if p_question is null or public.sds_live_word(p_value) is null then
      raise exception 'Pick a word to hide.';
    end if;
    update public.live_questions set hidden_words = array_append(
      array_remove(hidden_words, public.sds_live_word(p_value)), public.sds_live_word(p_value))
    where id = p_question;
  elsif p_action = 'unhide_words' then
    update public.live_questions set hidden_words = '{}' where id = p_question;
  elsif p_action = 'hide_response' then
    update public.live_responses set hidden = true
    where poll_id = p.id and id = nullif(p_value, '')::uuid;
  elsif p_action = 'new_code' then
    update public.live_polls set code = public.sds_new_live_code() where id = p.id;
  else
    raise exception 'Unknown action %.', p_action;
  end if;

  update public.live_polls set version = version + 1, updated_at = now() where id = p.id;
  return public.admin_live_poll(p.id);
end;
$$;

-- Admin: what the presenter screen asks every 2 seconds: the poll's state
-- (version, live, current question, toggles) and the current question's
-- results.
create or replace function public.admin_live_results(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  p public.live_polls;
begin
  select * into p from public.live_polls x where x.id = p_id;
  if p.id is null then
    raise exception 'That live poll no longer exists.';
  end if;
  perform public.require_instructor(p.course);
  return jsonb_build_object(
    'version', p.version, 'code', p.code, 'live', p.live, 'current_question', p.current_question,
    'accepting', p.accepting, 'show_results', p.show_results, 'show_answer', p.show_answer,
    'results', case when p.current_question is not null then public.sds_live_results(p.current_question) end,
    'people', (select count(distinct r.who) from public.live_responses r where r.poll_id = p.id));
end;
$$;

-- Admin: every answer to a live poll, for the participation table and the
-- CSV download. Signed-in polls give the student's name and email; anonymous
-- polls give only a made-up "Phone 1", "Phone 2"... per phone.
create or replace function public.admin_live_responses(p_id uuid)
returns table (
  question_id uuid, question_no integer, prompt text, kind text,
  person text, student_name text, email text, term text, from_instructor boolean,
  answer jsonb, correct boolean, hidden boolean, answered_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  p public.live_polls;
begin
  select * into p from public.live_polls x where x.id = p_id;
  if p.id is null then
    raise exception 'That live poll no longer exists.';
  end if;
  perform public.require_instructor(p.course);
  return query
    with qs as (
      select q.*, row_number() over (order by q.position, q.id)::integer as no
      from public.live_questions q where q.poll_id = p.id
    ), people as (
      select r.who, 'Phone ' || dense_rank() over (order by min(r.created_at), r.who) as label
      from public.live_responses r where r.poll_id = p.id group by r.who
    )
    select qs.id, qs.no, qs.prompt, qs.kind,
           case when p.anonymous then pe.label else r.who end,
           coalesce(ro.student_name, case when r.from_instructor then 'Instructor (test)' end, u.email),
           coalesce(ro.email, lower(u.email)), r.term, r.from_instructor, r.answer,
           case
             when qs.kind = 'single' and cardinality(qs.correct) > 0 then (r.answer #>> '{}') = any (qs.correct)
             when qs.kind = 'multi' and cardinality(qs.correct) > 0 then
               (select coalesce(array_agg(e order by e), '{}') from jsonb_array_elements_text(r.answer) e)
               = (select array_agg(c order by c) from unnest(qs.correct) c)
           end,
           r.hidden, r.updated_at
    from public.live_responses r
    join qs on qs.id = r.question_id
    left join people pe on pe.who = r.who
    left join auth.users u on u.id = r.user_id
    left join lateral (
      select ro.student_name, ro.email from public.roster ro
      where ro.user_id = r.user_id and ro.course = r.course and ro.term = r.term
      order by ro.added_at desc limit 1) ro on true
    where r.poll_id = p.id
    order by qs.no, r.updated_at;
end;
$$;

-- Admin: delete a live poll with all of its questions and answers, or make
-- a copy of one (questions only, a new join code, not running).
create or replace function public.admin_delete_live_poll(p_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select p.course into v_course from public.live_polls p where p.id = p_id;
  if v_course is null then
    return;
  end if;
  perform public.require_instructor(v_course);
  delete from public.live_polls p where p.id = p_id;
end;
$$;

create or replace function public.admin_copy_live_poll(p_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  p     public.live_polls;
  v_new uuid;
begin
  select * into p from public.live_polls x where x.id = p_id;
  if p.id is null then
    raise exception 'That live poll no longer exists.';
  end if;
  perform public.require_instructor(p.course);
  insert into public.live_polls (course, term, title, code, anonymous, created_by)
  values (p.course, p.term, left('Copy of ' || p.title, 200), public.sds_new_live_code(), p.anonymous,
          lower(btrim(auth.jwt() ->> 'email')))
  returning id into v_new;
  insert into public.live_questions
    (poll_id, position, kind, prompt, options, correct, scale_min, scale_max, min_label, max_label,
     max_words, map_lat, map_lng, map_zoom, answer_lat, answer_lng)
  select v_new, q.position, q.kind, q.prompt, q.options, q.correct, q.scale_min, q.scale_max,
         q.min_label, q.max_label, q.max_words, q.map_lat, q.map_lng, q.map_zoom, q.answer_lat, q.answer_lng
  from public.live_questions q where q.poll_id = p.id;
  return public.admin_live_poll(v_new);
end;
$$;

revoke all on function public.admin_live_polls(text, text) from public, anon;
grant execute on function public.admin_live_polls(text, text) to authenticated;
revoke all on function public.admin_live_poll(uuid) from public, anon;
grant execute on function public.admin_live_poll(uuid) to authenticated;
revoke all on function public.admin_save_live_poll(jsonb) from public, anon;
grant execute on function public.admin_save_live_poll(jsonb) to authenticated;
revoke all on function public.admin_live_control(uuid, text, uuid, text) from public, anon;
grant execute on function public.admin_live_control(uuid, text, uuid, text) to authenticated;
revoke all on function public.admin_live_results(uuid) from public, anon;
grant execute on function public.admin_live_results(uuid) to authenticated;
revoke all on function public.admin_live_responses(uuid) from public, anon;
grant execute on function public.admin_live_responses(uuid) to authenticated;
revoke all on function public.admin_delete_live_poll(uuid) from public, anon;
grant execute on function public.admin_delete_live_poll(uuid) to authenticated;
revoke all on function public.admin_copy_live_poll(uuid) from public, anon;
grant execute on function public.admin_copy_live_poll(uuid) to authenticated;

-- Removing a student from a course and term removes their live poll answers
-- there too (anonymous answers have no account, so they stay).
create or replace function public.sds_delete_live_responses()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.live_responses r
    where r.user_id = old.user_id and r.course = old.course and r.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_live_responses() from public, anon, authenticated;

drop trigger if exists sds_delete_live_responses on public.roster;
create trigger sds_delete_live_responses
  after delete on public.roster
  for each row execute function public.sds_delete_live_responses();

-- An example to start from (a draft, not running): one question of each kind.
-- Re-running this file doesn't add it again, even after you delete it.
do $$
declare
  v_id uuid;
begin
  if exists (select 1 from public.courses c where c.course = 'geog215')
     and to_regclass('public.sds_seeded') is not null
     and not exists (select 1 from public.sds_seeded s where s.key = 'live-poll-example') then
    insert into public.live_polls (course, term, title, code, anonymous, created_by)
    values ('geog215', null, 'Example live poll (try it, then edit or delete)', public.sds_new_live_code(), false, 'setup.sql')
    returning id into v_id;
    insert into public.live_questions (poll_id, position, kind, prompt, options, correct) values
      (v_id, 1, 'single', 'Which of these is a raster data model?',
       '{"A shapefile of county boundaries","A satellite image","A table of street addresses","A GeoJSON of bus stops"}',
       '{"A satellite image"}');
    insert into public.live_questions (poll_id, position, kind, prompt, max_words) values
      (v_id, 2, 'wordcloud', 'In a word or two: what comes to mind when you hear "spatial data"?', 2);
    insert into public.live_questions (poll_id, position, kind, prompt, scale_min, scale_max, min_label, max_label) values
      (v_id, 3, 'scale', 'How confident do you feel about joins right now?', 1, 5, 'Lost', 'I could teach it');
    insert into public.live_questions (poll_id, position, kind, prompt, map_lat, map_lng, map_zoom, answer_lat, answer_lng) values
      (v_id, 4, 'map', 'Tap where you think the Old Well is.', 35.9105, -79.0504, 15, 35.91204, -79.05121);
    insert into public.live_questions (poll_id, position, kind, prompt) values
      (v_id, 5, 'text', 'What is still muddy from today''s class?');
    insert into public.sds_seeded (key) values ('live-poll-example');
  end if;
end;
$$;


-- 19. My progress page ------------------------------------------------------------
-- geog215.org/progress.html shows each student, in one place: which chapters
-- they have read, their self-check answers, chapter and unit quiz results,
-- total quiz points, daily quiz streak, and (from the Semester Checklist page)
-- what's due next. Everything comes from tables above; the only new data is
-- page_progress.read_at, the first time a student reached the end of a
-- chapter after reading it for a while (assets/progress-read.html decides,
-- in the browser). Before this section, the site only knew a chapter was
-- opened. Instructors open the page for one student from the admin page
-- (Students tab, "Progress"), which adds ?student=<roster code>.

alter table public.page_progress add column if not exists read_at timestamptz;

-- Same rules as record_page_visit: active students who agreed, never
-- instructors. Keeps the first time; later reads change nothing.
create or replace function public.record_page_read(p_page text, p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_page   text := public.normalize_page(left(p_page, 300));
  v_course text;
  v_term   text;
begin
  if auth.uid() is null or public.is_instructor() then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  insert into public.page_progress as p (user_id, course, term, page, read_at)
  values (auth.uid(), v_course, v_term, v_page, now())
  on conflict (user_id, course, term, page) do update
    set read_at = coalesce(p.read_at, now());
end;
$$;

revoke all on function public.record_page_read(text, text) from public, anon;
grant execute on function public.record_page_read(text, text) to authenticated;

-- Everything the progress page shows for one student, course and term, as one
-- JSON object (internal: my_progress checks who is asking first).
create or replace function public.sds_progress(p_user uuid, p_course text, p_term text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'course', p_course,
    'term', p_term,
    'pages', coalesce((
      select jsonb_agg(jsonb_build_object(
               'page', public.normalize_page(p.page), 'visits', p.visits,
               'first_visit', p.first_visit, 'last_visit', p.last_visit, 'read_at', p.read_at)
             order by p.page)
      from public.page_progress p
      where p.user_id = p_user and p.course = p_course and p.term = p_term
        and (p.page like '/chapters/%' or p.page like '/units/%')), '[]'::jsonb),
    'checks', coalesce((
      select jsonb_agg(jsonb_build_object('page', q.page, 'answered', q.answered, 'right', q.right_n))
      from (select public.normalize_page(r.page) as page, count(*)::int as answered,
                   count(*) filter (where r.ever_correct)::int as right_n
            from public.quiz_responses r
            where r.user_id = p_user and r.course = p_course and r.term = p_term
            group by 1) q), '[]'::jsonb),
    'code', coalesce((
      select jsonb_agg(jsonb_build_object('page', c.page, 'runs', c.runs))
      from (select public.normalize_page(r.page) as page, sum(r.runs)::int as runs
            from public.code_runs r
            where r.user_id = p_user and r.course = p_course and r.term = p_term
            group by 1) c), '[]'::jsonb),
    'quizzes', coalesce((
      select jsonb_agg(jsonb_build_object(
               'chapter', s.chapter, 'title', s.title, 'sessions', s.sessions,
               'finished', s.finished, 'best_score', s.best_score, 'points', s.points,
               'best_first_try', s.best_first_try, 'last_at', s.last_at)
             order by s.chapter)
      from (select x.chapter, max(x.chapter_title) as title, count(*)::int as sessions,
                   count(x.completed_at)::int as finished,
                   max(x.score) filter (where x.completed_at is not null) as best_score,
                   sum(x.score)::int as points,
                   -- best share of questions right the first time, in a finished quiz
                   max(round(100.0 * x.first_try_correct / nullif(x.questions, 0)))
                     filter (where x.completed_at is not null)::int as best_first_try,
                   max(x.last_at) as last_at
            from public.chapter_quiz_sessions x
            where x.user_id = p_user and x.course = p_course and x.term = p_term
            group by x.chapter) s), '[]'::jsonb),
    'points', (select coalesce(sum(x.score), 0)::int from public.chapter_quiz_sessions x
               where x.user_id = p_user and x.course = p_course and x.term = p_term),
    'streak', (select jsonb_build_object(
                 'day_streak', coalesce(k.day_streak, 0), 'best_day_streak', coalesce(k.best_day_streak, 0),
                 'quiz_days', coalesce(k.quiz_days, 0), 'recent_days', coalesce(k.recent_days, '{}'::date[]),
                 'today', (now() at time zone 'America/New_York')::date)
               from (select 1) one
               left join public.quiz_day_streaks(p_course, p_term, p_user) k on true)
  );
$$;

revoke all on function public.sds_progress(uuid, text, text) from public, anon, authenticated;

-- The progress page calls this. A student gets their own progress in their
-- current enrollment for the course (null if they aren't an active student
-- who agreed to the course data terms). An instructor gets
-- {"instructor": true}, or one student's progress when p_student is that
-- student's roster code in a course they teach (with "student" = their name).
create or replace function public.my_progress(p_course text default null, p_student text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
  v_user   uuid;
  v_name   text;
  v_code   text := nullif(upper(btrim(coalesce(p_student, ''))), '');
begin
  if auth.uid() is null then
    return null;
  end if;
  if public.is_instructor() then
    if v_code is null then
      return jsonb_build_object('instructor', true);
    end if;
    select r.course, r.term, r.user_id, r.student_name into v_course, v_term, v_user, v_name
    from public.roster r
    where r.code = v_code and r.course = any (public.require_instructor(p_course));
    if v_course is null then
      raise exception 'No student with that code in your courses.' using errcode = '42501';
    end if;
    return jsonb_build_object('instructor', true, 'student', v_name, 'student_code', v_code)
           || case when v_user is null
                   then jsonb_build_object('course', v_course, 'term', v_term, 'not_signed_in', true)
                   else public.sds_progress(v_user, v_course, v_term) end;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return null;
  end if;
  return public.sds_progress(auth.uid(), v_course, v_term);
end;
$$;

revoke all on function public.my_progress(text, text) from public, anon;
grant execute on function public.my_progress(text, text) to authenticated;


-- 20. Daily map puzzle (Wordle style) --------------------------------------------
-- geog215.org/puzzle.html: one puzzle a day, the same for the whole class, in
-- three rounds (assets/puzzle/puzzle.js):
--   place       name a country or U.S. state from its outline (6 guesses;
--               each wrong guess shows how far away and in which direction)
--   projection  name the map projection of a world map (4 guesses; each
--               guess shows whether its family and what it preserves match)
--   map         spot the biggest problem with a thematic map (2 guesses)
-- The day is Eastern time (America/New_York), and the puzzle changes at
-- midnight. The puzzles themselves live in the page, not here: this section
-- only keeps each student's result for each round, once (the first try
-- counts), so the page can show their stats and daily streak on any device,
-- how the class did today, and the admin page's Map puzzle tab.
-- Like the other progress tables, results need the course data consent
-- (section 14, through current_enrollment()); instructors and guests can play
-- but nothing is saved. Practice only: nothing here counts toward grades.
create table if not exists public.puzzle_results (
  user_id     uuid not null default auth.uid() references auth.users (id) on delete cascade,
  course      text not null references public.courses (course) on update cascade,
  term        text not null,
  puzzle_day  date not null,
  round       text not null check (round in ('place', 'projection', 'map')),
  answer      text not null,                         -- what the right answer was
  guesses     smallint not null check (guesses between 1 and 6),
  solved      boolean not null,
  detail      jsonb not null default '[]'::jsonb,    -- the guesses, in order
  played_at   timestamptz not null default now(),
  primary key (user_id, course, term, puzzle_day, round)
);

create index if not exists puzzle_results_day_idx on public.puzzle_results (course, term, puzzle_day);

alter table public.puzzle_results enable row level security;
-- Everything goes through the functions below.
revoke all on table public.puzzle_results from anon, authenticated;

-- Saves one round's result for the signed-in student. p_day must be today
-- (or yesterday, for a puzzle started just before midnight), Eastern time.
-- Returns true when saved, false when this round was already saved for that
-- day (the first result stands) or the user isn't an active student who has
-- agreed to the consent.
create or replace function public.record_puzzle_result(
  p_day date, p_round text, p_answer text, p_guesses integer, p_solved boolean,
  p_detail jsonb default '[]'::jsonb, p_course text default null
)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
  v_today  date := (now() at time zone 'America/New_York')::date;
  v_n      integer;
begin
  if auth.uid() is null or public.is_instructor() then
    return false;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return false;
  end if;
  if p_day is null or p_day not in (v_today, v_today - 1) then
    raise exception 'That puzzle day is over.' using errcode = '22023';
  end if;
  if p_round not in ('place', 'projection', 'map') then
    raise exception 'Unknown round %.', p_round using errcode = '22023';
  end if;
  insert into public.puzzle_results (user_id, course, term, puzzle_day, round, answer, guesses, solved, detail)
  values (auth.uid(), v_course, v_term, p_day, p_round, left(coalesce(p_answer, ''), 100),
          least(greatest(coalesce(p_guesses, 1), 1), 6), coalesce(p_solved, false),
          case when jsonb_typeof(p_detail) = 'array' and length(p_detail::text) <= 2000
               then p_detail else '[]'::jsonb end)
  on conflict do nothing;
  get diagnostics v_n = row_count;
  return v_n > 0;
end;
$$;

revoke all on function public.record_puzzle_result(date, text, text, integer, boolean, jsonb, text) from public, anon;
grant execute on function public.record_puzzle_result(date, text, text, integer, boolean, jsonb, text) to authenticated;

-- Daily puzzle streaks for one course and term, or one student when p_user is
-- given (internal). A puzzle day counts when all three rounds were played
-- (solved or not). Like the quiz streak (section 15), a streak stays alive
-- through the day after the last puzzle day.
create or replace function public.puzzle_streaks(p_course text, p_term text, p_user uuid default null)
returns table (
  user_id uuid, day_streak integer, best_day_streak integer, days_played integer,
  rounds_played integer, rounds_solved integer, last_day date
)
language sql
stable
security definer
set search_path = ''
as $$
  with today as (
    select (now() at time zone 'America/New_York')::date as t
  ),
  rounds as (
    select r.user_id, r.puzzle_day, r.solved
    from public.puzzle_results r
    where r.course = p_course and r.term = p_term and (p_user is null or r.user_id = p_user)
  ),
  days as (
    select x.user_id, x.puzzle_day as d
    from rounds x
    group by 1, 2
    having count(*) >= 3
  ),
  runs as (
    select y.user_id, max(y.d) as last_d, count(*)::int as len
    from (select dd.*, dd.d - (row_number() over (partition by dd.user_id order by dd.d))::int as grp
          from days dd) y
    group by y.user_id, y.grp
  )
  select u.user_id,
         coalesce((select r.len from runs r cross join today
                   where r.user_id = u.user_id and r.last_d >= today.t - 1), 0),
         coalesce((select max(r.len) from runs r where r.user_id = u.user_id), 0),
         (select count(*)::int from days dd where dd.user_id = u.user_id),
         (select count(*)::int from rounds x where x.user_id = u.user_id),
         (select count(*)::int from rounds x where x.user_id = u.user_id and x.solved),
         (select max(x.puzzle_day) from rounds x where x.user_id = u.user_id)
  from (select distinct x.user_id from rounds x) u;
$$;

revoke all on function public.puzzle_streaks(text, text, uuid) from public, anon, authenticated;

-- The signed-in student's own puzzle stats in their current enrollment:
-- streaks and totals, today's date (Eastern), today's saved rounds (so another
-- device shows them as played), and how many rounds they solved in 1, 2, 3...
-- guesses (guess_counts[1] = solved in one guess). No row for instructors,
-- guests, or anyone who isn't an active student who has agreed to the consent.
create or replace function public.my_puzzle_stats(p_course text default null)
returns table (
  today date, day_streak integer, best_day_streak integer, days_played integer,
  rounds_played integer, rounds_solved integer, guess_counts integer[], today_rounds jsonb
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
  v_today  date := (now() at time zone 'America/New_York')::date;
begin
  if auth.uid() is null or public.is_instructor() then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  return query
    select v_today,
           coalesce(k.day_streak, 0), coalesce(k.best_day_streak, 0), coalesce(k.days_played, 0),
           coalesce(k.rounds_played, 0), coalesce(k.rounds_solved, 0),
           (select array_agg((select count(*)::int from public.puzzle_results r
                              where r.user_id = auth.uid() and r.course = v_course and r.term = v_term
                                and r.solved and r.guesses = g) order by g)
            from generate_series(1, 6) g),
           coalesce((select jsonb_object_agg(r.round, jsonb_build_object(
                              'answer', r.answer, 'guesses', r.guesses, 'solved', r.solved, 'detail', r.detail))
                     from public.puzzle_results r
                     where r.user_id = auth.uid() and r.course = v_course and r.term = v_term
                       and r.puzzle_day = v_today), '{}'::jsonb)
    from (select 1) one
    left join public.puzzle_streaks(v_course, v_term, auth.uid()) k on true;
end;
$$;

revoke all on function public.my_puzzle_stats(text) from public, anon;
grant execute on function public.my_puzzle_stats(text) to authenticated;

-- How the class did on one day's puzzle (default today), for the page's
-- "Your class today" box: per round, how many students played, how many
-- solved it, and how many solved it in 1, 2, 3... guesses. Counts only, never
-- names. Students see their own course and term; instructors pass p_term (or
-- get every term).
create or replace function public.puzzle_class_day(
  p_course text default null, p_day date default null, p_term text default null
)
returns table (round text, players integer, solved integer, guess_counts integer[])
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
  v_day    date := coalesce(p_day, (now() at time zone 'America/New_York')::date);
begin
  if auth.uid() is null then
    return;
  end if;
  if public.is_instructor(p_course) then
    v_course := coalesce(nullif(btrim(coalesce(p_course, '')), ''), 'geog215');
    v_term := p_term;
  else
    select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
    if v_course is null then
      return;
    end if;
  end if;
  return query
    select rr.round,
           (select count(*)::int from public.puzzle_results r
            where r.course = v_course and (v_term is null or r.term = v_term)
              and r.puzzle_day = v_day and r.round = rr.round),
           (select count(*)::int from public.puzzle_results r
            where r.course = v_course and (v_term is null or r.term = v_term)
              and r.puzzle_day = v_day and r.round = rr.round and r.solved),
           (select array_agg((select count(*)::int from public.puzzle_results r
                              where r.course = v_course and (v_term is null or r.term = v_term)
                                and r.puzzle_day = v_day and r.round = rr.round
                                and r.solved and r.guesses = g) order by g)
            from generate_series(1, 6) g)
    from (values ('place', 1), ('projection', 2), ('map', 3)) rr(round, n)
    order by rr.n;
end;
$$;

revoke all on function public.puzzle_class_day(text, date, text) from public, anon;
grant execute on function public.puzzle_class_day(text, date, text) to authenticated;

-- Admin page, Map puzzle tab: every student who has played (by roster code),
-- for one term or every term when p_term is null.
create or replace function public.admin_puzzle_students(p_course text default null, p_term text default null)
returns table (
  code text, day_streak integer, best_day_streak integer, days_played integer,
  rounds_played integer, rounds_solved integer, last_day date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, k.day_streak, k.best_day_streak, k.days_played, k.rounds_played, k.rounds_solved, k.last_day
    from (select distinct r0.course, r0.term from public.roster r0
          where r0.course = any (v_courses) and (p_term is null or r0.term = p_term)) ct
    cross join lateral public.puzzle_streaks(ct.course, ct.term) k
    join public.roster r on r.user_id = k.user_id and r.course = ct.course and r.term = ct.term;
end;
$$;

revoke all on function public.admin_puzzle_students(text, text) from public, anon;
grant execute on function public.admin_puzzle_students(text, text) to authenticated;

-- Admin page, Map puzzle tab: the last p_days days (default 14), newest first,
-- with each day's answers and how many students played and solved each round.
create or replace function public.admin_puzzle_days(p_course text default null, p_term text default null, p_days integer default 14)
returns table (
  puzzle_day date, players integer,
  place_answer text, place_played integer, place_solved integer,
  projection_answer text, projection_played integer, projection_solved integer,
  map_answer text, map_played integer, map_solved integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
  v_today   date := (now() at time zone 'America/New_York')::date;
begin
  return query
    select d.d,
           (select count(distinct r.user_id)::int from public.puzzle_results r
            where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d),
           (select max(r.answer) from public.puzzle_results r where r.course = any (v_courses) and r.puzzle_day = d.d and r.round = 'place'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'place'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'place' and r.solved),
           (select max(r.answer) from public.puzzle_results r where r.course = any (v_courses) and r.puzzle_day = d.d and r.round = 'projection'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'projection'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'projection' and r.solved),
           (select max(r.answer) from public.puzzle_results r where r.course = any (v_courses) and r.puzzle_day = d.d and r.round = 'map'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'map'),
           (select count(*)::int from public.puzzle_results r where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.puzzle_day = d.d and r.round = 'map' and r.solved)
    from (select (v_today - g)::date as d from generate_series(0, greatest(least(coalesce(p_days, 14), 120), 1) - 1) g) d
    order by d.d desc;
end;
$$;

revoke all on function public.admin_puzzle_days(text, text, integer) from public, anon;
grant execute on function public.admin_puzzle_days(text, text, integer) to authenticated;

-- Removing a student from a course and term removes their puzzle results there.
create or replace function public.sds_delete_puzzle_results()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.puzzle_results p
    where p.user_id = old.user_id and p.course = old.course and p.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_puzzle_results() from public, anon, authenticated;

drop trigger if exists sds_delete_puzzle_results on public.roster;
create trigger sds_delete_puzzle_results
  after delete on public.roster
  for each row execute function public.sds_delete_puzzle_results();


-- 21. Rastie badges --------------------------------------------------------------
-- Students earn badges from Rastie (the textbooks' dragon) for milestones:
-- reading, finishing chapter and unit quizzes, daily quiz streaks, running R
-- code and drawing a first map, watching videos, asking a question, and
-- answering a poll. Every badge is worked out from what the site already
-- records (sections 5, 7, 8, 13, 15 and 18), so nothing new is collected;
-- badge_awards only keeps when each badge was first earned and whether the
-- student has seen the "New badge!" message yet. A badge stays earned even if
-- what earned it changes later. Each course and term has its own badges.
--
-- The list of badges (id, order, and how many of something it takes) is in
-- sds_badge_progress() below. Their names, descriptions and pictures are in
-- assets/badges.html; add a badge in both places. The site calls my_badges()
-- on each page load and after a quiz, code run or video, and shows Rastie
-- with any new badge; "Badges" in the bottom-right corner shows them all. The
-- admin page's Badges tab shows who has earned what.

create table if not exists public.badge_awards (
  user_id   uuid not null references auth.users (id) on delete cascade,
  course    text not null references public.courses (course) on update cascade,
  term      text not null,
  badge     text not null,                 -- e.g. streak-10 (see sds_badge_progress)
  earned_at timestamptz not null default now(),
  seen_at   timestamptz,                   -- when the student saw "New badge!"
  primary key (user_id, course, term, badge)
);

create index if not exists badge_awards_enrollment_idx on public.badge_awards (course, term);

alter table public.badge_awards enable row level security;
revoke all on table public.badge_awards from anon, authenticated;
grant select on table public.badge_awards to authenticated;

drop policy if exists "Students read their own badges" on public.badge_awards;
create policy "Students read their own badges"
  on public.badge_awards for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Number of chapter quizzes (quizzes/*.json other than unit-*.json), for the
-- "every chapter" badge. Change it when a chapter quiz is added or removed.
-- (GEOG 215's count; other courses are in sds_badge_counts below.)
create or replace function public.sds_badge_chapter_count()
returns integer language sql immutable as $$ select 21 $$;

-- Per course: how many chapter quizzes and unit quizzes its site has (for the
-- "every chapter" and "all units" badges), and whether it has R code boxes
-- (the four R code badges only exist where it does). GEOG 370 and GEOG 491
-- use ArcGIS Pro and QGIS, so they have no code badges. Change these when a
-- site adds or removes a chapter or unit quiz.
create or replace function public.sds_badge_counts(p_course text)
returns table (chapters integer, units integer, has_code boolean)
language sql immutable as $$
  select case p_course when 'geog370' then 21 when 'geog491' then 20
                       else public.sds_badge_chapter_count() end,
         case p_course when 'geog491' then 7 else 5 end,
         p_course not in ('geog370', 'geog491');
$$;

-- Every badge with how far one student has got: progress counts up to goal,
-- and the badge is earned when progress >= goal (internal: my_badges and
-- admin_badges check who is asking first).
create or replace function public.sds_badge_progress(p_user uuid, p_course text, p_term text)
returns table (badge text, sort integer, goal integer, progress integer)
language sql
stable
security definer
set search_path = ''
as $$
  with pg as (
    select count(*)::int as visits,
           count(distinct public.normalize_page(x.page))::int as pages
    from public.page_progress x
    where x.user_id = p_user and x.course = p_course and x.term = p_term
  ),
  qz as (
    select count(distinct x.chapter) filter (where x.completed_at is not null and x.chapter not like 'unit-%')::int as chapters,
           count(distinct x.chapter) filter (where x.completed_at is not null and x.chapter like 'unit-%')::int as units,
           count(*) filter (where x.completed_at is not null and x.incorrect = 0 and x.questions > 0)::int as flawless,
           coalesce(max(x.best_streak), 0)::int as best_run,
           greatest(coalesce(sum(x.score), 0), 0)::int as points
    from public.chapter_quiz_sessions x
    where x.user_id = p_user and x.course = p_course and x.term = p_term
  ),
  dy as (
    select coalesce(max(k.best_day_streak), 0)::int as best_days
    from public.quiz_day_streaks(p_course, p_term, p_user) k
  ),
  cd as (
    select count(*) filter (where x.runs > x.error_runs)::int as ok_cells,
           count(*) filter (where not x.last_error and x.last_code ~*
             '(tm_shape|tm_polygons|tm_dots|tm_borders|qtm[(]|geom_sf|mapview|leaflet[(]|plot[(][^)]*(st_|sf|geometry))')::int as maps,
           count(*) filter (where x.error_runs > 0 and not x.last_error)::int as fixed,
           coalesce(sum(x.runs), 0)::int as runs
    from public.code_runs x
    where x.user_id = p_user and x.course = p_course and x.term = p_term
  ),
  vd as (
    select count(*) filter (where x.completed_at is not null)::int as videos
    from public.video_views x
    where x.user_id = p_user and x.course = p_course and x.term = p_term
  ),
  ask as (
    select count(*)::int as questions
    from public.questions x
    where x.user_id = p_user and x.course = p_course and x.term = p_term and not x.from_instructor
  ),
  vote as (
    select (select count(*) from public.poll_responses x
            where x.user_id = p_user and x.course = p_course and x.term = p_term
              and not x.from_instructor)::int
         + (select count(distinct x.poll_id) from public.live_responses x
            where x.user_id = p_user and x.course = p_course and x.term = p_term
              and not x.from_instructor)::int as polls
  )
  select v.badge, v.sort, v.goal, v.progress
  from pg, qz, dy, cd, vd, ask, vote, public.sds_badge_counts(p_course) n,
  lateral (values
    ('hatchling',      1,  1,     least(pg.visits, 1)),
    ('explorer',       2,  25,    pg.pages),
    ('first-chapter',  3,  1,     qz.chapters),
    ('five-chapters',  4,  5,     qz.chapters),
    ('ten-chapters',   5,  10,    qz.chapters),
    ('all-chapters',   6,  n.chapters, qz.chapters),
    ('unit-quiz',      7,  1,     qz.units),
    ('all-units',      8,  n.units, qz.units),
    ('flawless',       9,  1,     qz.flawless),
    ('hot-hand',       10, 10,    qz.best_run),
    ('points',         11, 10000, qz.points),
    ('streak-3',       12, 3,     dy.best_days),
    ('streak-7',       13, 7,     dy.best_days),
    ('streak-10',      14, 10,    dy.best_days),
    ('streak-30',      15, 30,    dy.best_days),
    ('first-code',     16, 1,     cd.ok_cells),
    ('first-map',      17, 1,     cd.maps),
    ('bug-squasher',   18, 1,     cd.fixed),
    ('code-50',        19, 50,    cd.runs),
    ('first-video',    20, 1,     vd.videos),
    ('ten-videos',     21, 10,    vd.videos),
    ('curious',        22, 1,     ask.questions),
    ('voice',          23, 1,     vote.polls)
  ) as v (badge, sort, goal, progress)
  where n.has_code or v.badge not in ('first-code', 'first-map', 'bug-squasher', 'code-50');
$$;

revoke all on function public.sds_badge_progress(uuid, text, text) from public, anon, authenticated;
revoke all on function public.sds_badge_counts(text) from public, anon, authenticated;

-- The signed-in student's badges in their current enrollment for the course:
-- every badge in order, with goal and progress, earned_at once earned, and
-- is_new until they have seen it (mark_badges_seen). Awards any badge they
-- have just reached. No rows for instructors, guests, or anyone who isn't an
-- active student who has agreed to the privacy policy.
create or replace function public.my_badges(p_course text default null)
returns table (
  badge text, sort integer, goal integer, progress integer, earned_at timestamptz, is_new boolean
)
language plpgsql
volatile
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_course text;
  v_term   text;
begin
  if auth.uid() is null or public.is_instructor() then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  return query
    with b as (
      select * from public.sds_badge_progress(auth.uid(), v_course, v_term)
    ),
    added as (
      insert into public.badge_awards (user_id, course, term, badge)
      select auth.uid(), v_course, v_term, b.badge from b where b.progress >= b.goal
      on conflict do nothing
      returning badge_awards.badge, badge_awards.earned_at
    )
    select b.badge, b.sort, b.goal, b.progress,
           coalesce(a.earned_at, n.earned_at),
           n.badge is not null or (a.badge is not null and a.seen_at is null)
    from b
    left join public.badge_awards a
      on a.user_id = auth.uid() and a.course = v_course and a.term = v_term and a.badge = b.badge
    left join added n on n.badge = b.badge
    order by b.sort;
end;
$$;

revoke all on function public.my_badges(text) from public, anon;
grant execute on function public.my_badges(text) to authenticated;

-- The student has seen these new badges (so "New badge!" isn't shown again).
create or replace function public.mark_badges_seen(p_badges text[], p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
  v_term   text;
begin
  if auth.uid() is null then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  update public.badge_awards a set seen_at = now()
  where a.user_id = auth.uid() and a.course = v_course and a.term = v_term
    and a.badge = any (p_badges) and a.seen_at is null;
end;
$$;

revoke all on function public.mark_badges_seen(text[], text) from public, anon;
grant execute on function public.mark_badges_seen(text[], text) to authenticated;

-- Admin page, Badges tab: one row per student (by roster code) and badge, for
-- one term or every term when p_term is null. earned is true once the badge is
-- awarded or reached (earned_at is null until the student next opens a page).
create or replace function public.admin_badges(p_course text default null, p_term text default null)
returns table (
  code text, badge text, goal integer, progress integer, earned boolean, earned_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, b.badge, b.goal, b.progress,
           a.badge is not null or b.progress >= b.goal, a.earned_at
    from public.roster r
    cross join lateral public.sds_badge_progress(r.user_id, r.course, r.term) b
    left join public.badge_awards a
      on a.user_id = r.user_id and a.course = r.course and a.term = r.term and a.badge = b.badge
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and r.user_id is not null
    order by r.code, b.sort;
end;
$$;

revoke all on function public.admin_badges(text, text) from public, anon;
grant execute on function public.admin_badges(text, text) to authenticated;

-- Removing a student from a course and term removes their badges there too.
create or replace function public.sds_delete_badge_awards()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.badge_awards b
    where b.user_id = old.user_id and b.course = old.course and b.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_badge_awards() from public, anon, authenticated;

drop trigger if exists sds_delete_badge_awards on public.roster;
create trigger sds_delete_badge_awards
  after delete on public.roster
  for each row execute function public.sds_delete_badge_awards();

-- 22. Class map gallery (optional; off until you turn it on) -------------------------
-- Students post maps from their projects to a class gallery on the site
-- (geog215.org/gallery.html) and vote for their favorites. It is off for
-- every course until you turn it on from the admin page's map gallery page
-- (/admin/gallery.html). While it's off, students don't see the page in the
-- sidebar and the page says the gallery isn't open; instructors always see it.
--
--   courses.gallery_*   the switches, per course:
--     gallery_enabled           the gallery as a whole (default off)
--     gallery_submissions_open  students may post, edit and delete maps
--     gallery_voting_open       students may vote
--     gallery_show_votes        students see vote counts and the favorites
--     gallery_require_approval  new and edited maps wait for your OK before
--                               classmates see them (default on)
--     gallery_votes_per_project how many votes each student has per project
--     gallery_maps_per_student  how many maps a student may post per term
--   gallery_maps    one row per posted map: course, term, student, project
--                   (1-4, or 0 for "other"), title, caption, alt text, the
--                   two image files, whether to show the student's name
--                   ("First L.", off by default: classmates see "A classmate")
--                   and status (pending, approved or hidden).
--   gallery_votes   one row per student per map they voted for. Students never
--                   see who voted; the admin page shows how many votes each
--                   student cast.
--
-- The pictures are in the private Storage bucket class-maps, under
-- <course>/<student's account id>/. The page shrinks each picture in the
-- browser before it uploads it (at most 1600 pixels across, plus a 480-pixel
-- thumbnail for the grid), so a map is usually well under 1 MB. Only the
-- student, instructors of the course, and (once approved) classmates in the
-- same course and term can open a picture, through links that expire.
-- The free Supabase plan has 1 GB of file storage; the admin page shows how
-- much the gallery uses and can delete a term's maps when you're done.
alter table public.courses add column if not exists gallery_enabled boolean not null default false;
alter table public.courses add column if not exists gallery_submissions_open boolean not null default true;
alter table public.courses add column if not exists gallery_voting_open boolean not null default false;
alter table public.courses add column if not exists gallery_show_votes boolean not null default false;
alter table public.courses add column if not exists gallery_require_approval boolean not null default true;
alter table public.courses add column if not exists gallery_votes_per_project integer not null default 3;
alter table public.courses add column if not exists gallery_maps_per_student integer not null default 4;
do $$
begin
  if not exists (select 1 from pg_constraint
                 where conrelid = 'public.courses'::regclass and conname = 'courses_gallery_limits_check') then
    alter table public.courses add constraint courses_gallery_limits_check
      check (gallery_votes_per_project between 1 and 20 and gallery_maps_per_student between 1 and 20);
  end if;
end;
$$;

create table if not exists public.gallery_maps (
  id          uuid primary key default gen_random_uuid(),
  course      text not null references public.courses (course) on update cascade on delete cascade,
  term        text not null,
  user_id     uuid not null references auth.users (id) on delete cascade,
  project     smallint not null default 0 check (project between 0 and 4),   -- 0 = other
  title       text not null check (char_length(title) between 1 and 100),
  caption     text not null default '' check (char_length(caption) <= 600),
  alt_text    text not null check (char_length(alt_text) between 1 and 400),
  image_path  text not null unique,      -- names in the class-maps bucket
  thumb_path  text not null unique,
  width       integer,
  height      integer,
  bytes       integer,                   -- both files together
  show_name   boolean not null default false,
  status      text not null default 'pending' check (status in ('pending', 'approved', 'hidden')),
  note        text not null default '' check (char_length(note) <= 500),  -- your note to the student
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by text
);
create index if not exists gallery_maps_course_term_idx on public.gallery_maps (course, term, status);
create index if not exists gallery_maps_user_idx on public.gallery_maps (user_id);

create table if not exists public.gallery_votes (
  map_id     uuid not null references public.gallery_maps (id) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (map_id, user_id)
);
create index if not exists gallery_votes_user_idx on public.gallery_votes (user_id);

alter table public.gallery_maps enable row level security;
alter table public.gallery_votes enable row level security;
revoke all on table public.gallery_maps from anon, authenticated;
revoke all on table public.gallery_votes from anon, authenticated;

-- 22a. Picture files ------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('class-maps', 'class-maps', false, 5242880, '{image/jpeg,image/png,image/webp}')
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- May the signed-in user upload this file? Students: only into their own
-- folder, <course>/<their account id>/, while the gallery and posting are
-- open and they're an active student who has agreed to the consent.
-- Instructors of the course: always (to test it).
create or replace function public.gallery_can_upload(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[] := storage.foldername(p_name);
begin
  if auth.uid() is null or coalesce(array_length(v_parts, 1), 0) <> 2
     or v_parts[2] <> auth.uid()::text then
    return false;
  end if;
  if public.is_instructor(v_parts[1]) then
    return true;
  end if;
  return exists (
    select 1 from public.current_enrollment(v_parts[1]) e
    join public.courses c on c.course = e.course
    where c.gallery_enabled and c.gallery_submissions_open);
end;
$$;

-- May the signed-in user open this file? Their own files; an instructor of
-- the course; or an approved map in their own course and term while the
-- gallery is on.
create or replace function public.gallery_can_view(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[] := storage.foldername(p_name);
begin
  if auth.uid() is null or coalesce(array_length(v_parts, 1), 0) <> 2 then
    return false;
  end if;
  if v_parts[2] = auth.uid()::text or public.is_instructor(v_parts[1]) then
    return true;
  end if;
  return exists (
    select 1 from public.gallery_maps m
    join public.current_enrollment(v_parts[1]) e on e.course = m.course and e.term = m.term
    join public.courses c on c.course = m.course
    where (m.image_path = p_name or m.thumb_path = p_name)
      and m.status = 'approved' and c.gallery_enabled);
end;
$$;

revoke all on function public.gallery_can_upload(text) from public, anon;
grant execute on function public.gallery_can_upload(text) to authenticated;
revoke all on function public.gallery_can_view(text) from public, anon;
grant execute on function public.gallery_can_view(text) to authenticated;

drop policy if exists "Gallery: read maps" on storage.objects;
create policy "Gallery: read maps" on storage.objects
  for select to authenticated
  using (bucket_id = 'class-maps' and public.gallery_can_view(name));

drop policy if exists "Gallery: upload maps" on storage.objects;
create policy "Gallery: upload maps" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'class-maps' and public.gallery_can_upload(name));

-- Students delete their own files; instructors any file of their course.
-- (Nobody replaces a file: a changed picture is a new map.)
drop policy if exists "Gallery: delete maps" on storage.objects;
create policy "Gallery: delete maps" on storage.objects
  for delete to authenticated
  using (bucket_id = 'class-maps'
         and array_length(storage.foldername(name), 1) = 2
         and ((storage.foldername(name))[2] = auth.uid()::text
              or public.is_instructor((storage.foldername(name))[1])));

-- 22b. What the gallery page asks ------------------------------------------------------
-- The switches for a course, and whether the reader is an instructor. Anyone
-- may ask: the sidebar uses it to show or hide the Map gallery link.
create or replace function public.gallery_status(p_course text default 'geog215')
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'enabled', coalesce(c.gallery_enabled, false),
    'instructor', public.is_instructor(c.course),
    'submissions_open', c.gallery_submissions_open,
    'voting_open', c.gallery_voting_open,
    'show_votes', c.gallery_show_votes,
    'require_approval', c.gallery_require_approval,
    'votes_per_project', c.gallery_votes_per_project,
    'maps_per_student', c.gallery_maps_per_student)
  from public.courses c
  where c.course = lower(btrim(coalesce(p_course, '')));
$$;

revoke all on function public.gallery_status(text) from public;
grant execute on function public.gallery_status(text) to anon, authenticated;

-- How a student appears under a map they chose to sign: "First L.".
create or replace function public.sds_short_name(p_name text)
returns text
language sql
immutable
set search_path = ''
as $$
  select split_part(btrim(coalesce(p_name, '')), ' ', 1) ||
         case when btrim(coalesce(p_name, '')) like '% %'
              then ' ' || upper(left(regexp_replace(btrim(p_name), '^.*\s', ''), 1)) || '.'
              else '' end;
$$;

-- Everything the gallery page shows. A student gets the approved maps of their
-- course and term, plus their own maps whatever their status. An instructor
-- gets every map of p_term (default: the course's newest term), with pending
-- and hidden ones marked. Vote counts come only when the instructor has
-- turned on "show votes" (or the reader is an instructor).
create or replace function public.gallery_list(p_course text default 'geog215', p_term text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course     text := lower(btrim(coalesce(p_course, '')));
  v_c          public.courses;
  v_instructor boolean := public.is_instructor(v_course);
  v_term       text;
  v_counts     boolean;
begin
  select * into v_c from public.courses c where c.course = v_course;
  if v_c.course is null then
    raise exception 'No course has the code %.', p_course;
  end if;
  if v_instructor then
    v_term := nullif(btrim(coalesce(p_term, '')), '');
    if v_term is null then
      select r.term into v_term from public.roster r where r.course = v_course
      order by r.added_at desc limit 1;
    end if;
  else
    select e.term into v_term from public.current_enrollment(v_course) e;
    if v_term is null then
      raise exception 'Only students in this class who have agreed to the course data consent can open the gallery.'
        using errcode = '42501';
    end if;
  end if;
  v_counts := v_instructor or v_c.gallery_show_votes;

  return jsonb_build_object(
    'course', v_course,
    'term', v_term,
    'instructor', v_instructor,
    'enabled', v_c.gallery_enabled,
    'submissions_open', v_c.gallery_submissions_open,
    'voting_open', v_c.gallery_voting_open,
    'show_votes', v_c.gallery_show_votes,
    'require_approval', v_c.gallery_require_approval,
    'votes_per_project', v_c.gallery_votes_per_project,
    'maps_per_student', v_c.gallery_maps_per_student,
    'my_maps', (select count(*) from public.gallery_maps m
                where m.course = v_course and m.term = v_term and m.user_id = auth.uid()),
    'my_votes', coalesce((
      select jsonb_object_agg(x.project, x.n) from (
        select m.project, count(*) as n
        from public.gallery_votes v join public.gallery_maps m on m.id = v.map_id
        where v.user_id = auth.uid() and m.course = v_course and m.term = v_term
        group by m.project) x), '{}'::jsonb),
    'maps', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', m.id, 'project', m.project, 'title', m.title, 'caption', m.caption,
          'alt_text', m.alt_text, 'image_path', m.image_path, 'thumb_path', m.thumb_path,
          'width', m.width, 'height', m.height,
          'mine', m.user_id = auth.uid(),
          'show_name', m.show_name,
          'author', case when m.user_id = auth.uid() then 'You'
                         when v_instructor then coalesce(r.student_name, 'Unknown student')
                         when m.show_name and r.student_name is not null then public.sds_short_name(r.student_name)
                         else 'A classmate' end,
          'status', case when m.user_id = auth.uid() or v_instructor then m.status end,
          'note', case when m.user_id = auth.uid() or v_instructor then nullif(m.note, '') end,
          'votes', case when v_counts or m.user_id = auth.uid() and v_c.gallery_show_votes
                        then (select count(*) from public.gallery_votes v where v.map_id = m.id) end,
          'voted', exists (select 1 from public.gallery_votes v where v.map_id = m.id and v.user_id = auth.uid()),
          'created_at', m.created_at)
        order by m.project, m.created_at desc)
      from public.gallery_maps m
      left join public.roster r on r.course = m.course and r.term = m.term and r.user_id = m.user_id
      where m.course = v_course and m.term = v_term
        and (v_instructor or (v_c.gallery_enabled
                              and (m.user_id = auth.uid() or m.status = 'approved')))), '[]'::jsonb));
end;
$$;

revoke all on function public.gallery_list(text, text) from public, anon;
grant execute on function public.gallery_list(text, text) to authenticated;

-- 22c. Posting, editing and deleting maps (students) ------------------------------------
-- The page uploads the picture and its thumbnail first, then calls this.
-- Returns the new map's id.
create or replace function public.gallery_submit(
  p_course text, p_image_path text, p_thumb_path text, p_project integer,
  p_title text, p_caption text, p_alt_text text, p_show_name boolean default false,
  p_width integer default null, p_height integer default null
)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course     text := lower(btrim(coalesce(p_course, '')));
  v_c          public.courses;
  v_term       text;
  v_instructor boolean := public.is_instructor(v_course);
  v_prefix     text := v_course || '/' || coalesce(auth.uid()::text, '-') || '/';
  v_bytes      bigint;
  v_files      integer;
  v_id         uuid;
begin
  if auth.uid() is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  select * into v_c from public.courses c where c.course = v_course;
  if v_c.course is null then
    raise exception 'No course has the code %.', p_course;
  end if;
  if v_instructor then
    select r.term into v_term from public.roster r where r.course = v_course order by r.added_at desc limit 1;
    v_term := coalesce(v_term, 'Test');
  else
    select e.term into v_term from public.current_enrollment(v_course) e;
    if v_term is null then
      raise exception 'Only students in this class who have agreed to the course data consent can post maps.'
        using errcode = '42501';
    end if;
    if not v_c.gallery_enabled then
      raise exception 'The map gallery isn''t open.';
    end if;
    if not v_c.gallery_submissions_open then
      raise exception 'Posting new maps is closed right now.';
    end if;
    if (select count(*) from public.gallery_maps m
        where m.course = v_course and m.term = v_term and m.user_id = auth.uid()) >= v_c.gallery_maps_per_student then
      raise exception 'You''ve already posted % maps, the most allowed. Delete one to post another.',
        v_c.gallery_maps_per_student;
    end if;
  end if;
  if p_image_path is null or p_thumb_path is null or p_image_path = p_thumb_path
     or left(p_image_path, length(v_prefix)) <> v_prefix
     or left(p_thumb_path, length(v_prefix)) <> v_prefix then
    raise exception 'That picture isn''t in your folder.';
  end if;
  select count(*), coalesce(sum((o.metadata ->> 'size')::bigint), 0) into v_files, v_bytes
  from storage.objects o
  where o.bucket_id = 'class-maps' and o.name in (p_image_path, p_thumb_path);
  if v_files <> 2 then
    raise exception 'The picture didn''t finish uploading. Try again.';
  end if;
  if coalesce(btrim(p_alt_text), '') = '' then
    raise exception 'Describe the map for people who can''t see it (alt text).';
  end if;

  insert into public.gallery_maps (course, term, user_id, project, title, caption, alt_text,
                                   image_path, thumb_path, width, height, bytes, show_name, status)
  values (v_course, v_term, auth.uid(), coalesce(p_project, 0), btrim(coalesce(p_title, '')),
          btrim(coalesce(p_caption, '')), btrim(p_alt_text), p_image_path, p_thumb_path,
          p_width, p_height, v_bytes, coalesce(p_show_name, false),
          case when v_c.gallery_require_approval and not v_instructor then 'pending' else 'approved' end)
  returning id into v_id;
  return v_id;
end;
$$;

-- Change the words on your own map (or the name choice). If maps need your
-- OK, an approved map goes back to waiting when its words change.
create or replace function public.gallery_update(
  p_id uuid, p_project integer, p_title text, p_caption text, p_alt_text text, p_show_name boolean
)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_m public.gallery_maps;
  v_c public.courses;
  v_changed boolean;
  v_status text;
begin
  select * into v_m from public.gallery_maps m where m.id = p_id and m.user_id = auth.uid();
  if v_m.id is null then
    raise exception 'That isn''t one of your maps.';
  end if;
  select * into v_c from public.courses c where c.course = v_m.course;
  if not public.is_instructor(v_m.course) then
    if not exists (select 1 from public.current_enrollment(v_m.course) e where e.term = v_m.term) then
      raise exception 'Only students in this class can change their maps.' using errcode = '42501';
    end if;
    if not (v_c.gallery_enabled and v_c.gallery_submissions_open) then
      raise exception 'Changes are closed right now.';
    end if;
  end if;
  if coalesce(btrim(p_alt_text), '') = '' then
    raise exception 'Describe the map for people who can''t see it (alt text).';
  end if;
  v_changed := v_m.title is distinct from btrim(coalesce(p_title, ''))
            or v_m.caption is distinct from btrim(coalesce(p_caption, ''))
            or v_m.alt_text is distinct from btrim(p_alt_text)
            or v_m.project is distinct from coalesce(p_project, 0)::smallint;
  v_status := case when v_changed and v_c.gallery_require_approval and v_m.status = 'approved'
                        and not public.is_instructor(v_m.course) then 'pending'
                   else v_m.status end;
  update public.gallery_maps m set
    project = coalesce(p_project, 0), title = btrim(coalesce(p_title, '')),
    caption = btrim(coalesce(p_caption, '')), alt_text = btrim(p_alt_text),
    show_name = coalesce(p_show_name, false), status = v_status, updated_at = now()
  where m.id = p_id;
  return v_status;
end;
$$;

-- Delete your own map (an instructor may delete any map of their course).
-- Returns the two file names, which the page then deletes from Storage.
create or replace function public.gallery_delete(p_id uuid)
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_m public.gallery_maps;
begin
  select * into v_m from public.gallery_maps m where m.id = p_id;
  if v_m.id is null or not (v_m.user_id = auth.uid() or public.is_instructor(v_m.course)) then
    raise exception 'That isn''t one of your maps.';
  end if;
  delete from public.gallery_maps m where m.id = p_id;
  return array[v_m.image_path, v_m.thumb_path];
end;
$$;

-- Vote for a classmate's map (p_vote true) or take the vote back (false).
-- Each student has gallery_votes_per_project votes for each project.
create or replace function public.gallery_vote(p_id uuid, p_vote boolean)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_m    public.gallery_maps;
  v_c    public.courses;
  v_used integer;
begin
  select * into v_m from public.gallery_maps m where m.id = p_id;
  if v_m.id is null then
    raise exception 'That map isn''t in the gallery any more.';
  end if;
  select * into v_c from public.courses c where c.course = v_m.course;
  if not exists (select 1 from public.current_enrollment(v_m.course) e where e.term = v_m.term) then
    raise exception 'Only students in this class can vote.' using errcode = '42501';
  end if;
  if not (v_c.gallery_enabled and v_c.gallery_voting_open) then
    raise exception 'Voting is closed right now.';
  end if;
  if v_m.status <> 'approved' then
    raise exception 'That map isn''t in the gallery any more.';
  end if;
  if v_m.user_id = auth.uid() then
    raise exception 'You can''t vote for your own map.';
  end if;
  if coalesce(p_vote, false) then
    -- One at a time, so two quick clicks can't go over the limit.
    perform pg_advisory_xact_lock(hashtext('gallery-vote:' || auth.uid()::text));
    if not exists (select 1 from public.gallery_votes v where v.map_id = p_id and v.user_id = auth.uid()) then
      select count(*) into v_used
      from public.gallery_votes v join public.gallery_maps m on m.id = v.map_id
      where v.user_id = auth.uid() and m.course = v_m.course and m.term = v_m.term and m.project = v_m.project;
      if v_used >= v_c.gallery_votes_per_project then
        raise exception 'You''ve used all % of your votes for this project. Take one back to vote for this map.',
          v_c.gallery_votes_per_project;
      end if;
      insert into public.gallery_votes (map_id, user_id) values (p_id, auth.uid());
    end if;
  else
    delete from public.gallery_votes v where v.map_id = p_id and v.user_id = auth.uid();
  end if;
  select count(*) into v_used
  from public.gallery_votes v join public.gallery_maps m on m.id = v.map_id
  where v.user_id = auth.uid() and m.course = v_m.course and m.term = v_m.term and m.project = v_m.project;
  return jsonb_build_object(
    'voted', exists (select 1 from public.gallery_votes v where v.map_id = p_id and v.user_id = auth.uid()),
    'project', v_m.project, 'used', v_used,
    'votes', case when v_c.gallery_show_votes
                  then (select count(*) from public.gallery_votes v where v.map_id = p_id) end);
end;
$$;

revoke all on function public.gallery_submit(text, text, text, integer, text, text, text, boolean, integer, integer) from public, anon;
grant execute on function public.gallery_submit(text, text, text, integer, text, text, text, boolean, integer, integer) to authenticated;
revoke all on function public.gallery_update(uuid, integer, text, text, text, boolean) from public, anon;
grant execute on function public.gallery_update(uuid, integer, text, text, text, boolean) to authenticated;
revoke all on function public.gallery_delete(uuid) from public, anon;
grant execute on function public.gallery_delete(uuid) to authenticated;
revoke all on function public.gallery_vote(uuid, boolean) from public, anon;
grant execute on function public.gallery_vote(uuid, boolean) to authenticated;

-- 22d. Admin: the map gallery page (/admin/gallery.html) ----------------------------------
create or replace function public.admin_gallery_settings(p_course text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return (
    select jsonb_build_object(
      'course', c.course,
      'enabled', c.gallery_enabled,
      'submissions_open', c.gallery_submissions_open,
      'voting_open', c.gallery_voting_open,
      'show_votes', c.gallery_show_votes,
      'require_approval', c.gallery_require_approval,
      'votes_per_project', c.gallery_votes_per_project,
      'maps_per_student', c.gallery_maps_per_student,
      'files', (select count(*) from storage.objects o
                where o.bucket_id = 'class-maps' and o.name like c.course || '/%'),
      'bytes', (select coalesce(sum((o.metadata ->> 'size')::bigint), 0) from storage.objects o
                where o.bucket_id = 'class-maps' and o.name like c.course || '/%'),
      'all_bytes', (select coalesce(sum((o.metadata ->> 'size')::bigint), 0) from storage.objects o))
    from public.courses c where c.course = v_courses[1]);
end;
$$;

-- Change any of the switches; a null leaves that one as it is.
create or replace function public.admin_set_gallery(
  p_course text, p_enabled boolean default null, p_submissions_open boolean default null,
  p_voting_open boolean default null, p_show_votes boolean default null,
  p_require_approval boolean default null, p_votes_per_project integer default null,
  p_maps_per_student integer default null
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_courses text[];
begin
  if p_course is null then
    raise exception 'Pick a course.';
  end if;
  v_courses := public.require_instructor(p_course);
  update public.courses c set
    gallery_enabled           = coalesce(p_enabled, c.gallery_enabled),
    gallery_submissions_open  = coalesce(p_submissions_open, c.gallery_submissions_open),
    gallery_voting_open       = coalesce(p_voting_open, c.gallery_voting_open),
    gallery_show_votes        = coalesce(p_show_votes, c.gallery_show_votes),
    gallery_require_approval  = coalesce(p_require_approval, c.gallery_require_approval),
    gallery_votes_per_project = coalesce(p_votes_per_project, c.gallery_votes_per_project),
    gallery_maps_per_student  = coalesce(p_maps_per_student, c.gallery_maps_per_student)
  where c.course = any (v_courses);
end;
$$;

-- Every map of a course and term, with the student's real name and email.
create or replace function public.admin_gallery_maps(p_course text, p_term text)
returns table (
  id uuid, project smallint, title text, caption text, alt_text text,
  image_path text, thumb_path text, width integer, height integer, bytes integer,
  show_name boolean, status text, note text, student_name text, email text,
  votes bigint, created_at timestamptz, updated_at timestamptz,
  reviewed_at timestamptz, reviewed_by text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select m.id, m.project, m.title, m.caption, m.alt_text, m.image_path, m.thumb_path,
           m.width, m.height, m.bytes, m.show_name, m.status, m.note,
           coalesce(r.student_name, i.email, u.email), coalesce(r.email, u.email),
           (select count(*) from public.gallery_votes v where v.map_id = m.id),
           m.created_at, m.updated_at, m.reviewed_at, m.reviewed_by
    from public.gallery_maps m
    left join public.roster r on r.course = m.course and r.term = m.term and r.user_id = m.user_id
    left join auth.users u on u.id = m.user_id
    left join public.instructors i on i.email = lower(u.email)
    where m.course = any (v_courses) and (p_term is null or m.term = p_term)
    order by m.project, m.created_at;
end;
$$;

-- How many votes each student in the term has cast (for participation).
create or replace function public.admin_gallery_voters(p_course text, p_term text)
returns table (student_name text, email text, votes bigint, maps bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.student_name, r.email,
           (select count(*) from public.gallery_votes v join public.gallery_maps m on m.id = v.map_id
            where v.user_id = r.user_id and m.course = r.course and m.term = r.term),
           (select count(*) from public.gallery_maps m
            where m.user_id = r.user_id and m.course = r.course and m.term = r.term)
    from public.roster r
    where r.course = any (v_courses) and r.term = p_term and r.active
    order by r.student_name;
end;
$$;

-- Approve, hide or send back to waiting (status) some maps, with an optional
-- note the student sees under their own map.
create or replace function public.admin_gallery_review(p_ids uuid[], p_status text, p_note text default null)
returns integer
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_n integer;
begin
  if p_status not in ('pending', 'approved', 'hidden') then
    raise exception 'Unknown status %.', p_status;
  end if;
  if exists (select 1 from public.gallery_maps m where m.id = any (p_ids) and not public.is_instructor(m.course)) then
    raise exception 'Instructors only.' using errcode = '42501';
  end if;
  update public.gallery_maps m set
    status = p_status,
    note = case when p_note is null then m.note else left(btrim(p_note), 500) end,
    reviewed_at = now(),
    reviewed_by = lower(btrim(auth.jwt() ->> 'email'))
  where m.id = any (p_ids) and public.is_instructor(m.course);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Delete maps (their rows and votes). Returns their file names, which the
-- admin page then deletes from Storage.
create or replace function public.admin_gallery_delete(p_ids uuid[])
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_paths text[];
begin
  if exists (select 1 from public.gallery_maps m where m.id = any (p_ids) and not public.is_instructor(m.course)) then
    raise exception 'Instructors only.' using errcode = '42501';
  end if;
  with d as (
    delete from public.gallery_maps m where m.id = any (p_ids) and public.is_instructor(m.course)
    returning m.image_path, m.thumb_path)
  select coalesce(array_agg(x), '{}') into v_paths
  from d, lateral unnest(array[d.image_path, d.thumb_path]) x;
  return v_paths;
end;
$$;

-- Files in the bucket that no map uses any more (a student was removed from
-- the roster, or a delete didn't reach Storage). The admin page deletes them.
create or replace function public.admin_gallery_orphans(p_course text)
returns text[]
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return coalesce((
    select array_agg(o.name order by o.name)
    from storage.objects o
    where o.bucket_id = 'class-maps'
      and (storage.foldername(o.name))[1] = any (v_courses)
      and o.created_at < now() - interval '1 hour'    -- not one being posted right now
      and not exists (select 1 from public.gallery_maps m
                      where m.image_path = o.name or m.thumb_path = o.name)), '{}');
end;
$$;

revoke all on function public.admin_gallery_settings(text) from public, anon;
grant execute on function public.admin_gallery_settings(text) to authenticated;
revoke all on function public.admin_set_gallery(text, boolean, boolean, boolean, boolean, boolean, integer, integer) from public, anon;
grant execute on function public.admin_set_gallery(text, boolean, boolean, boolean, boolean, boolean, integer, integer) to authenticated;
revoke all on function public.admin_gallery_maps(text, text) from public, anon;
grant execute on function public.admin_gallery_maps(text, text) to authenticated;
revoke all on function public.admin_gallery_voters(text, text) from public, anon;
grant execute on function public.admin_gallery_voters(text, text) to authenticated;
revoke all on function public.admin_gallery_review(uuid[], text, text) from public, anon;
grant execute on function public.admin_gallery_review(uuid[], text, text) to authenticated;
revoke all on function public.admin_gallery_delete(uuid[]) from public, anon;
grant execute on function public.admin_gallery_delete(uuid[]) to authenticated;
revoke all on function public.admin_gallery_orphans(text) from public, anon;
grant execute on function public.admin_gallery_orphans(text) to authenticated;

-- Removing a student from a course and term removes their maps and votes there.
-- (Their picture files stay until "Delete unused files" on the admin page.)
create or replace function public.sds_delete_gallery()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.gallery_votes v
    using public.gallery_maps m
    where v.map_id = m.id and v.user_id = old.user_id and m.course = old.course and m.term = old.term;
    delete from public.gallery_maps m
    where m.user_id = old.user_id and m.course = old.course and m.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_gallery() from public, anon, authenticated;

drop trigger if exists sds_delete_gallery on public.roster;
create trigger sds_delete_gallery
  after delete on public.roster
  for each row execute function public.sds_delete_gallery();

-- 23. Stuck points (what trips students up) -----------------------------------
-- The admin page's Stuck points tab: a heat map of the chapters by how often
-- students miss quiz questions, miss self-checks, get R errors, ask about
-- highlighted text and ask the course tutor, and a list of the single
-- questions, code cells and passages that trip up the most students, so you
-- know what to reteach.
--
-- Everything comes from tables that already exist (sections 5, 7 and 16),
-- plus one new one: quiz_wrong_answers, the wrong answer a student picked or
-- typed on a chapter or unit quiz question (multiple choice, true/false,
-- fill in the blank and word tiles; not R code questions). That shows which
-- wrong answer is the popular one, which is usually the misconception to
-- reteach. assets/quiz/quiz.js sends it with record_quiz_wrong_answer() after
-- each wrong answer. Until this section has been run, that call fails quietly
-- and the quiz works as before.
create table if not exists public.quiz_wrong_answers (
  user_id  uuid not null default auth.uid()
           references auth.users (id) on delete cascade,
  course   text not null references public.courses (course) on update cascade,
  term     text not null,
  chapter  text not null,                -- the bank's id (unit-1 for a unit quiz)
  question text not null,                -- the question's id in the bank
  answer   text not null,                -- what they picked or typed (first 200 characters)
  times    integer not null default 1,
  first_at timestamptz not null default now(),
  last_at  timestamptz not null default now(),
  primary key (user_id, course, term, chapter, question, answer)
);

create index if not exists quiz_wrong_answers_question_idx
  on public.quiz_wrong_answers (course, term, chapter, question);

alter table public.quiz_wrong_answers enable row level security;
revoke all on table public.quiz_wrong_answers from anon, authenticated;
grant select on table public.quiz_wrong_answers to authenticated;

drop policy if exists "Students read their own wrong answers" on public.quiz_wrong_answers;
create policy "Students read their own wrong answers"
  on public.quiz_wrong_answers for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Same rule as the other record_* functions: active students of the course
-- only, never instructors. At most 20 different wrong answers per student and
-- question (typed answers could otherwise grow without end).
create or replace function public.record_quiz_wrong_answer(
  p_chapter text, p_question text, p_answer text, p_course text default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_chapter  text := left(btrim(coalesce(p_chapter, '')), 100);
  v_question text := left(btrim(coalesce(p_question, '')), 100);
  v_answer   text := left(regexp_replace(btrim(coalesce(p_answer, '')), '\s+', ' ', 'g'), 200);
  v_course   text;
  v_term     text;
begin
  if auth.uid() is null or public.is_instructor() or v_chapter = '' or v_question = '' or v_answer = '' then
    return;
  end if;
  select e.course, e.term into v_course, v_term from public.current_enrollment(p_course) e;
  if v_course is null then
    return;
  end if;
  if (select count(*) from public.quiz_wrong_answers w
      where w.user_id = auth.uid() and w.course = v_course and w.term = v_term
        and w.chapter = v_chapter and w.question = v_question
        and w.answer <> v_answer) >= 20 then
    return;
  end if;
  insert into public.quiz_wrong_answers as w (user_id, course, term, chapter, question, answer)
  values (auth.uid(), v_course, v_term, v_chapter, v_question, v_answer)
  on conflict (user_id, course, term, chapter, question, answer) do update
    set times = w.times + 1, last_at = now();
end;
$$;

revoke all on function public.record_quiz_wrong_answer(text, text, text, text) from public, anon;
grant execute on function public.record_quiz_wrong_answer(text, text, text, text) to authenticated;

-- Removing a student from a course and term removes their wrong answers there
-- too (admin_delete_student removes the rest of their progress).
create or replace function public.sds_delete_quiz_wrong_answers()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.user_id is not null then
    delete from public.quiz_wrong_answers w
    where w.user_id = old.user_id and w.course = old.course and w.term = old.term;
  end if;
  return old;
end;
$$;

revoke all on function public.sds_delete_quiz_wrong_answers() from public, anon, authenticated;

drop trigger if exists sds_delete_quiz_wrong_answers on public.roster;
create trigger sds_delete_quiz_wrong_answers
  after delete on public.roster
  for each row execute function public.sds_delete_quiz_wrong_answers();

-- One row per thing a student can get stuck on, for the course and term
-- (every term when p_term is null). Only students on the roster count, so
-- instructors' tests never show. kind is
--   quiz     a chapter quiz question; unit quiz answers count toward the
--            chapter the question comes from. tries = times it was asked
--            fresh, misses = of those, wrong the first time; struggled =
--            students who missed it at least once on a fresh ask;
--            still_stuck = students who answered it but never got it right;
--            details = the most common wrong answers.
--   check    a self-check question on a page. tries = attempts; struggled =
--            students who weren't right on their first try; still_stuck =
--            students whose latest answer is wrong; details = the most
--            common of those latest wrong answers.
--   code     a webR code cell. tries = runs, misses = runs that ended in an R
--            error; struggled = students who got an error at least once;
--            still_stuck = students whose last run was an error.
--   passage  a section of a page that students highlighted and asked about.
--            tries = questions; struggled = students who asked; still_stuck
--            = questions still open; details = the latest few questions.
--   tutor    a page students asked the course tutor about. tries = messages
--            students sent from it; misses = conversations; struggled =
--            students; details = the latest few messages (first 200
--            characters).
--   class    one row per course: students = students on the roster who have
--            signed in (to turn counts into shares of the class).
-- page is the page path without .html (/chapters/joins); chapter is the
-- chapter's quiz bank id (joins) for quiz rows and null otherwise.
create or replace function public.admin_stuck_points(p_course text default null, p_term text default null)
returns table (
  kind text, course text, page text, chapter text, item text, label text, section text, anchor text,
  students bigint, struggled bigint, still_stuck bigint, tries bigint, misses bigint,
  details jsonb, last_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  -- The class: students who have signed in.
  return query
    select 'class'::text, r.course, null::text, null::text, null::text, null::text, null::text, null::text,
           count(distinct r.user_id), null::bigint, null::bigint, null::bigint, null::bigint,
           null::jsonb, null::timestamptz
    from public.roster r
    where r.course = any (v_courses) and (p_term is null or r.term = p_term) and r.user_id is not null
    group by r.course;

  -- Chapter and unit quiz questions, one row per chapter question.
  return query
    with a as (
      select x.user_id, x.course, x.term,
             case when x.chapter ~ '^unit-[0-9]+$' and position('/' in x.question) > 0
                  then split_part(x.question, '/', 1) else x.chapter end as ch,
             case when x.chapter ~ '^unit-[0-9]+$' and position('/' in x.question) > 0
                  then substr(x.question, position('/' in x.question) + 1) else x.question end as q,
             x.label, x.correct, x.incorrect, x.first_try_correct, x.first_try_total, x.last_at
      from public.chapter_quiz_answers x
      join public.roster r on r.user_id = x.user_id and r.course = x.course and r.term = x.term
      where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    ),
    per_student as (
      select a.user_id, a.course, a.ch, a.q, max(a.label) as label,
             sum(a.correct) as correct, sum(a.incorrect) as incorrect,
             sum(a.first_try_correct) as ftc, sum(a.first_try_total) as ftt, max(a.last_at) as last_at
      from a group by a.user_id, a.course, a.ch, a.q
    ),
    w as (
      select x.course,
             case when x.chapter ~ '^unit-[0-9]+$' and position('/' in x.question) > 0
                  then split_part(x.question, '/', 1) else x.chapter end as ch,
             case when x.chapter ~ '^unit-[0-9]+$' and position('/' in x.question) > 0
                  then substr(x.question, position('/' in x.question) + 1) else x.question end as q,
             x.answer, x.user_id, x.times
      from public.quiz_wrong_answers x
      join public.roster r on r.user_id = x.user_id and r.course = x.course and r.term = x.term
      where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    ),
    wrong as (
      select t.course, t.ch, t.q,
             jsonb_agg(jsonb_build_object('answer', t.answer, 'students', t.students, 'times', t.times)
                       order by t.students desc, t.times desc, t.answer) filter (where t.rn <= 5) as top
      from (
        select w.course, w.ch, w.q, w.answer,
               count(distinct w.user_id) as students, sum(w.times)::bigint as times,
               row_number() over (partition by w.course, w.ch, w.q
                                  order by count(distinct w.user_id) desc, sum(w.times) desc, w.answer) as rn
        from w group by w.course, w.ch, w.q, w.answer
      ) t
      group by t.course, t.ch, t.q
    )
    select 'quiz'::text, t.course, '/chapters/' || t.ch, t.ch, t.q, t.label, null::text, null::text,
           t.students, t.struggled, t.still_stuck, t.tries, t.misses, wrong.top, t.last_at
    from (
      select s.course, s.ch, s.q, max(s.label) as label,
             count(*) as students, count(*) filter (where s.ftt > s.ftc) as struggled,
             count(*) filter (where s.correct = 0 and s.incorrect > 0) as still_stuck,
             sum(s.ftt)::bigint as tries, sum(s.ftt - s.ftc)::bigint as misses, max(s.last_at) as last_at
      from per_student s
      group by s.course, s.ch, s.q
    ) t
    left join wrong on wrong.course = t.course and wrong.ch = t.ch and wrong.q = t.q;

  -- Self-check questions.
  return query
    select 'check'::text, x.course, public.normalize_page(x.page), null::text, x.question, max(x.label),
           null::text, null::text,
           count(*),
           count(*) filter (where x.first_correct_at is null or x.first_correct_at > x.first_at),
           count(*) filter (where not x.correct),
           sum(x.attempts)::bigint,
           count(*) filter (where x.first_correct_at is null or x.first_correct_at > x.first_at),
           (select jsonb_agg(jsonb_build_object('answer', t.ans, 'students', t.n) order by t.n desc, t.ans)
            from (select y.last_answer as ans, count(*) as n
                  from public.quiz_responses y
                  join public.roster ry on ry.user_id = y.user_id and ry.course = y.course and ry.term = y.term
                  where y.course = x.course and y.page = x.page and y.question = x.question
                    and (p_term is null or y.term = p_term)
                    and not y.correct and coalesce(btrim(y.last_answer), '') <> ''
                  group by y.last_answer
                  order by count(*) desc, y.last_answer
                  limit 5) t),
           max(x.last_at)
    from public.quiz_responses x
    join public.roster r on r.user_id = x.user_id and r.course = x.course and r.term = x.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by x.course, x.page, x.question;

  -- Code cells.
  return query
    select 'code'::text, c.course, public.normalize_page(c.page), null::text, c.cell, max(c.label),
           null::text, null::text,
           count(*), count(*) filter (where c.error_runs > 0), count(*) filter (where c.last_error),
           sum(c.runs)::bigint, sum(c.error_runs)::bigint, null::jsonb, max(c.last_run)
    from public.code_runs c
    join public.roster r on r.user_id = c.user_id and r.course = c.course and r.term = c.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
    group by c.course, c.page, c.cell;

  -- Passages students highlighted and asked about.
  return query
    select 'passage'::text, q.course, public.normalize_page(q.page), null::text,
           coalesce(nullif(q.anchor, ''), '(top)'), max(q.page_title), max(q.section), max(q.anchor),
           count(distinct q.user_id), count(distinct q.user_id), count(*) filter (where q.status = 'open'),
           count(*), count(*),
           to_jsonb((array_agg(jsonb_build_object('highlighted', left(q.highlighted, 300),
                                                  'question', left(q.question, 300),
                                                  'status', q.status, 'asked_at', q.asked_at)
                               order by q.asked_at desc))[1:5]),
           max(q.asked_at)
    from public.questions q
    join public.roster r on r.user_id = q.user_id and r.course = q.course and r.term = q.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term) and not q.from_instructor
    group by q.course, public.normalize_page(q.page), coalesce(nullif(q.anchor, ''), '(top)');

  -- Pages students asked the course tutor about.
  return query
    select 'tutor'::text, m.course, public.normalize_page(m.page), null::text, null::text, null::text,
           null::text, null::text,
           count(distinct m.user_id), count(distinct m.user_id), null::bigint,
           count(*), count(distinct m.conversation_id),
           to_jsonb((array_agg(jsonb_build_object('message', left(m.content, 200), 'at', m.created_at)
                               order by m.created_at desc))[1:5]),
           max(m.created_at)
    from public.tutor_messages m
    join public.roster r on r.user_id = m.user_id and r.course = m.course and r.term = m.term
    where r.course = any (v_courses) and (p_term is null or r.term = p_term)
      and m.role = 'student' and not m.from_instructor and coalesce(m.page, '') <> ''
    group by m.course, public.normalize_page(m.page);
end;
$$;

revoke all on function public.admin_stuck_points(text, text) from public, anon;
grant execute on function public.admin_stuck_points(text, text) to authenticated;

-- 24. Tokens (each student's token balance) ----------------------------------------
-- Students start each course with a few tokens (1 in GEOG 215) and earn or
-- spend more during the term (grading.qmd#tokens). The instructor keeps the
-- balance on the admin page's Tokens tab: by hand, for one student or many at
-- once (e.g. +1 to everyone who took part on Wednesday), or by importing a
-- spreadsheet (a Canvas gradebook export, a Google Sheet saved as CSV or
-- .xlsx, or cells pasted from one) that has either each student's balance or
-- the changes to add. Students see their own balance and its history on the
-- site's "My Tokens" page, once the instructor turns that on.
--
--   token_settings     one row per course: how many tokens everyone starts
--                      with, and whether students can see their balance yet
--                      (off until the instructor turns it on).
--   token_entries      every change, one row per student and change: + earns,
--                      - spends. A balance is the starting tokens plus the sum
--                      of the student's entries for that course and term. Rows
--                      from one spreadsheet import share an import_id, so the
--                      whole import can be undone. Keyed by roster row, so
--                      removing a student from a course and term removes them.
--   my_tokens()        the signed-in student's own balance and history (never
--                      anyone else's), or { visible: false } while it's off.
--   admin_tokens() / admin_token_entries() / admin_add_tokens() /
--   admin_delete_token_entry() / admin_undo_token_import() /
--   admin_token_settings() / admin_set_token_settings()   the admin tab.
create table if not exists public.token_settings (
  course        text primary key references public.courses (course) on update cascade on delete cascade,
  start_tokens  integer not null default 1 check (start_tokens between -100 and 100),
  show_students boolean not null default false,
  updated_at    timestamptz not null default now(),
  updated_by    text
);

alter table public.token_settings enable row level security;
revoke all on table public.token_settings from anon, authenticated;

create table if not exists public.token_entries (
  id          bigint generated always as identity primary key,
  roster_code text not null references public.roster (code) on update cascade on delete cascade,
  delta       integer not null check (delta <> 0 and delta between -1000 and 1000),
  reason      text not null default '' check (length(reason) <= 300),
  entry_date  date not null default ((now() at time zone 'America/New_York')::date),
  source      text not null default 'manual' check (source in ('manual', 'import')),
  import_id   uuid,                           -- shared by the rows of one import
  import_name text check (length(import_name) <= 200),
  created_by  text,
  created_at  timestamptz not null default now()
);

create index if not exists token_entries_roster_idx on public.token_entries (roster_code, entry_date);
create index if not exists token_entries_import_idx on public.token_entries (import_id) where import_id is not null;

alter table public.token_entries enable row level security;
revoke all on table public.token_entries from anon, authenticated;

-- GEOG 215 starts everyone with 1 token (syllabus). Other courses get the
-- default (1) the first time the admin page saves their settings.
insert into public.token_settings (course, start_tokens)
select c.course, 1 from public.courses c where c.course = 'geog215'
on conflict (course) do nothing;

-- A roster row's balance: starting tokens + its entries.
create or replace function public.sds_token_balance(p_code text)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select s.start_tokens from public.token_settings s
                   join public.roster r on r.course = s.course
                   where r.code = p_code), 1)
       + coalesce((select sum(e.delta) from public.token_entries e where e.roster_code = p_code), 0)::integer;
$$;

revoke all on function public.sds_token_balance(text) from public, anon, authenticated;

-- The signed-in student's own tokens in this course (their newest active
-- enrollment). Instructors get { visible, instructor: true } so they can check
-- the page. Consent isn't needed: nothing is recorded, and the balance is the
-- instructor's record (like Canvas), not site activity.
create or replace function public.my_tokens(p_course text default 'geog215')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course  text := lower(btrim(coalesce(p_course, '')));
  v_visible boolean;
  v_start   integer;
  v_code    text;
  v_term    text;
begin
  if auth.uid() is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  select coalesce(s.show_students, false), coalesce(s.start_tokens, 1)
    into v_visible, v_start
  from public.courses c
  left join public.token_settings s on s.course = c.course
  where c.course = v_course;
  if not found then
    raise exception 'No course has the code %.', p_course;
  end if;
  if public.is_instructor(v_course) then
    return jsonb_build_object('visible', v_visible, 'instructor', true, 'start', v_start);
  end if;
  if not v_visible then
    return jsonb_build_object('visible', false);
  end if;
  select r.code, r.term into v_code, v_term
  from public.roster r
  where r.user_id = auth.uid() and r.active and r.course = v_course
  order by r.added_at desc, r.code
  limit 1;
  if v_code is null then
    return jsonb_build_object('visible', true, 'enrolled', false);
  end if;
  return jsonb_build_object(
    'visible', true, 'enrolled', true, 'term', v_term, 'start', v_start,
    'balance', public.sds_token_balance(v_code),
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object('date', e.entry_date, 'delta', e.delta, 'reason', e.reason)
                       order by e.entry_date, e.id)
      from public.token_entries e where e.roster_code = v_code), '[]'::jsonb));
end;
$$;

revoke all on function public.my_tokens(text) from public, anon;
grant execute on function public.my_tokens(text) to authenticated;

-- One row per student on the roster (this course; one term or all), with
-- their balance.
create or replace function public.admin_tokens(p_course text default null, p_term text default null)
returns table (
  code text, course text, term text, student_name text, email text, note text, active boolean,
  start_tokens integer, earned bigint, spent bigint, balance integer, entries bigint,
  last_change timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select r.code, r.course, r.term, r.student_name, r.email, r.note, r.active,
           coalesce(s.start_tokens, 1),
           coalesce(sum(e.delta) filter (where e.delta > 0), 0)::bigint,
           coalesce(-sum(e.delta) filter (where e.delta < 0), 0)::bigint,
           (coalesce(s.start_tokens, 1) + coalesce(sum(e.delta), 0))::integer,
           count(e.id),
           max(e.created_at)
    from public.roster r
    left join public.token_settings s on s.course = r.course
    left join public.token_entries e on e.roster_code = r.code
    where r.course = any (v_courses)
      and (nullif(btrim(coalesce(p_term, '')), '') is null or r.term = btrim(p_term))
    group by r.code, r.course, r.term, r.student_name, r.email, r.note, r.active, s.start_tokens
    order by r.course, r.term, lower(r.student_name), r.code;
end;
$$;

-- Every change (newest first), for one student (p_code) or everyone.
create or replace function public.admin_token_entries(
  p_course text default null, p_term text default null, p_code text default null
)
returns table (
  id bigint, code text, term text, student_name text, delta integer, reason text,
  entry_date date, source text, import_id uuid, import_name text,
  created_by text, created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_courses text[] := public.require_instructor(p_course);
begin
  return query
    select e.id, r.code, r.term, r.student_name, e.delta, e.reason, e.entry_date, e.source,
           e.import_id, e.import_name, e.created_by, e.created_at
    from public.token_entries e
    join public.roster r on r.code = e.roster_code
    where r.course = any (v_courses)
      and (nullif(btrim(coalesce(p_term, '')), '') is null or r.term = btrim(p_term))
      and (p_code is null or r.code = p_code)
    order by e.created_at desc, e.id desc
    limit 20000;
end;
$$;

-- Add token changes for one or more students of one course.
--   p_mode 'add': each row's value is a change (+2, -3).
--   p_mode 'set': each row's value is the balance the student should have
--                 now; the change is worked out here (rows already at that
--                 balance add nothing).
--   p_rows: [{ "code": roster code, "value": number, "reason": optional,
--              "date": optional YYYY-MM-DD }, ...]
--   p_reason: the reason for rows that don't have their own.
--   p_import_name: set for a spreadsheet import (e.g. its file name); the
--                  rows then share an import_id that undo can remove.
-- Returns { added, unchanged, import_id }.
create or replace function public.admin_add_tokens(
  p_course text, p_mode text, p_rows jsonb,
  p_reason text default null, p_import_name text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course    text := lower(btrim(coalesce(p_course, '')));
  v_mode      text := lower(btrim(coalesce(p_mode, '')));
  v_import    uuid := case when nullif(btrim(coalesce(p_import_name, '')), '') is null
                           then null else gen_random_uuid() end;
  v_by        text := lower(btrim(auth.jwt() ->> 'email'));
  v_today     date := (now() at time zone 'America/New_York')::date;
  v_row       jsonb;
  v_code      text;
  v_value     numeric;
  v_delta     integer;
  v_date      date;
  v_reason    text;
  v_added     integer := 0;
  v_unchanged integer := 0;
  v_seen      text[] := '{}';
begin
  if v_course = '' then
    raise exception 'Pick a course.';
  end if;
  perform public.require_instructor(v_course);
  if v_mode not in ('add', 'set') then
    raise exception 'Say whether to add changes or set balances.';
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'No students to change.';
  end if;
  if jsonb_array_length(p_rows) > 2000 then
    raise exception 'Too many rows (2,000 at most).';
  end if;
  insert into public.token_settings (course) values (v_course) on conflict (course) do nothing;

  for v_row in select * from jsonb_array_elements(p_rows) loop
    v_code := v_row ->> 'code';
    if v_code is null or not exists (select 1 from public.roster r where r.code = v_code and r.course = v_course) then
      raise exception 'A row names a student who isn''t on this course''s roster.';
    end if;
    if v_mode = 'set' and v_code = any (v_seen) then
      raise exception 'A student is in the list twice; set each balance once.';
    end if;
    v_seen := v_seen || v_code;
    begin
      v_value := (v_row ->> 'value')::numeric;
    exception when others then
      raise exception 'Every row needs a whole number of tokens.';
    end;
    if v_value is null or v_value <> trunc(v_value) or abs(v_value) > 1000 then
      raise exception 'Every row needs a whole number of tokens (-1000 to 1000).';
    end if;
    v_delta := case when v_mode = 'set' then v_value::integer - public.sds_token_balance(v_code)
                    else v_value::integer end;
    if v_delta = 0 then
      v_unchanged := v_unchanged + 1;
      continue;
    end if;
    if abs(v_delta) > 1000 then
      raise exception 'A change of % tokens is too big.', v_delta;
    end if;
    begin
      v_date := coalesce(nullif(v_row ->> 'date', '')::date, v_today);
    exception when others then
      v_date := v_today;
    end;
    v_reason := left(btrim(coalesce(nullif(btrim(v_row ->> 'reason'), ''), p_reason,
                                    case when v_mode = 'set' then 'Balance set' else '' end)), 300);
    insert into public.token_entries (roster_code, delta, reason, entry_date, source, import_id, import_name, created_by)
    values (v_code, v_delta, v_reason, v_date,
            case when v_import is null then 'manual' else 'import' end,
            v_import, left(btrim(p_import_name), 200), v_by);
    v_added := v_added + 1;
  end loop;

  return jsonb_build_object('added', v_added, 'unchanged', v_unchanged,
                            'import_id', case when v_added > 0 then v_import end);
end;
$$;

create or replace function public.admin_delete_token_entry(p_id bigint)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text;
begin
  select r.course into v_course
  from public.token_entries e join public.roster r on r.code = e.roster_code
  where e.id = p_id;
  if v_course is null then
    raise exception 'That change is already gone.';
  end if;
  perform public.require_instructor(v_course);
  delete from public.token_entries e where e.id = p_id;
end;
$$;

-- Remove every change one spreadsheet import added. Returns how many.
create or replace function public.admin_undo_token_import(p_import_id uuid)
returns integer
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_courses text[];
  v_n       integer;
begin
  select coalesce(array_agg(distinct r.course), '{}') into v_courses
  from public.token_entries e join public.roster r on r.code = e.roster_code
  where e.import_id = p_import_id;
  if v_courses = '{}' then
    raise exception 'That import is already gone.';
  end if;
  for i in 1 .. array_length(v_courses, 1) loop
    perform public.require_instructor(v_courses[i]);
  end loop;
  delete from public.token_entries e where e.import_id = p_import_id;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

create or replace function public.admin_token_settings(p_course text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
begin
  perform public.require_instructor(v_course);
  return coalesce((
    select jsonb_build_object('start_tokens', s.start_tokens, 'show_students', s.show_students,
                              'updated_at', s.updated_at, 'updated_by', s.updated_by)
    from public.token_settings s where s.course = v_course),
    jsonb_build_object('start_tokens', 1, 'show_students', false));
end;
$$;

-- Change the starting tokens and/or whether students see their balance
-- (null leaves that one as it is).
create or replace function public.admin_set_token_settings(
  p_course text, p_start_tokens integer default null, p_show_students boolean default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_course text := lower(btrim(coalesce(p_course, '')));
begin
  if v_course = '' then
    raise exception 'Pick a course.';
  end if;
  perform public.require_instructor(v_course);
  if p_start_tokens is not null and p_start_tokens not between -100 and 100 then
    raise exception 'Starting tokens must be between -100 and 100.';
  end if;
  insert into public.token_settings (course, start_tokens, show_students, updated_at, updated_by)
  values (v_course, coalesce(p_start_tokens, 1), coalesce(p_show_students, false), now(),
          lower(btrim(auth.jwt() ->> 'email')))
  on conflict (course) do update set
    start_tokens  = coalesce(p_start_tokens, public.token_settings.start_tokens),
    show_students = coalesce(p_show_students, public.token_settings.show_students),
    updated_at    = now(),
    updated_by    = excluded.updated_by;
  return public.admin_token_settings(v_course);
end;
$$;

revoke all on function public.admin_tokens(text, text) from public, anon;
grant execute on function public.admin_tokens(text, text) to authenticated;
revoke all on function public.admin_token_entries(text, text, text) from public, anon;
grant execute on function public.admin_token_entries(text, text, text) to authenticated;
revoke all on function public.admin_add_tokens(text, text, jsonb, text, text) from public, anon;
grant execute on function public.admin_add_tokens(text, text, jsonb, text, text) to authenticated;
revoke all on function public.admin_delete_token_entry(bigint) from public, anon;
grant execute on function public.admin_delete_token_entry(bigint) to authenticated;
revoke all on function public.admin_undo_token_import(uuid) from public, anon;
grant execute on function public.admin_undo_token_import(uuid) to authenticated;
revoke all on function public.admin_token_settings(text) from public, anon;
grant execute on function public.admin_token_settings(text) to authenticated;
revoke all on function public.admin_set_token_settings(text, integer, boolean) from public, anon;
grant execute on function public.admin_set_token_settings(text, integer, boolean) to authenticated;
