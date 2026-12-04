-- Chuka Study Labs v2 — standalone Supabase foundation schema
-- This migration is designed for a NEW, DEDICATED Study Labs Supabase project.
-- It does not depend on Chuka Comrades tables or helper functions.
--
-- Storage architecture:
--   Google Drive = actual learning files (PDFs, CATs, past papers, videos).
--   Supabase    = student data, academic catalogue, metadata, assignments,
--                 moderation state, and WhatsApp notification queue.
--
-- Firebase ID tokens are trusted through Supabase Third-Party Auth. The token
-- must contain role='authenticated'; Firebase UID is read from JWT sub.

begin;

create extension if not exists pgcrypto;

-- Firebase UID is text (not UUID). Never use auth.uid() for Firebase subjects.
create or replace function public.sl_uid()
returns text
language sql
stable
as $$ select auth.jwt() ->> 'sub' $$;

-- Study Labs has its own admin allow-list, independent of Chuka Comrades admins.
create table if not exists public.sl_admins (
  user_id text primary key,
  email text not null default '',
  display_name text not null default '',
  created_at timestamptz not null default now()
);

create or replace function public.sl_is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.sl_admins a where a.user_id = public.sl_uid()
  )
$$;

-- ---------- academic catalogue ----------
create table if not exists public.sl_faculties (
  id uuid primary key default gen_random_uuid(),
  name text not null unique check (char_length(trim(name)) between 2 and 120),
  code text not null unique check (char_length(trim(code)) between 2 and 20),
  active boolean not null default true,
  sort_order integer not null default 100,
  created_at timestamptz not null default now()
);

create table if not exists public.sl_departments (
  id uuid primary key default gen_random_uuid(),
  faculty_id uuid not null references public.sl_faculties(id) on delete restrict,
  name text not null check (char_length(trim(name)) between 2 and 120),
  code text not null check (char_length(trim(code)) between 2 and 30),
  active boolean not null default true,
  sort_order integer not null default 100,
  created_at timestamptz not null default now(),
  unique (faculty_id, code),
  unique (faculty_id, name)
);

create table if not exists public.sl_programmes (
  id uuid primary key default gen_random_uuid(),
  department_id uuid not null references public.sl_departments(id) on delete restrict,
  name text not null check (char_length(trim(name)) between 3 and 180),
  code text not null unique check (char_length(trim(code)) between 2 and 40),
  duration_years smallint not null default 4 check (duration_years between 1 and 10),
  active boolean not null default true,
  sort_order integer not null default 100,
  created_at timestamptz not null default now(),
  unique (department_id, name)
);

create table if not exists public.sl_units (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (char_length(trim(code)) between 2 and 40),
  name text not null check (char_length(trim(name)) between 2 and 180),
  description text not null default '' check (char_length(description) <= 2000),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- A unit may be shared by multiple programmes, years and semesters.
create table if not exists public.sl_programme_units (
  id uuid primary key default gen_random_uuid(),
  programme_id uuid not null references public.sl_programmes(id) on delete cascade,
  unit_id uuid not null references public.sl_units(id) on delete restrict,
  year_of_study smallint not null check (year_of_study between 1 and 10),
  semester smallint not null check (semester between 1 and 4),
  academic_year_label text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (programme_id, unit_id, year_of_study, semester)
);

create index if not exists sl_departments_faculty_idx on public.sl_departments(faculty_id, active);
create index if not exists sl_programmes_department_idx on public.sl_programmes(department_id, active);
create index if not exists sl_programme_units_lookup_idx on public.sl_programme_units(programme_id, year_of_study, semester, active);
create index if not exists sl_programme_units_unit_idx on public.sl_programme_units(unit_id);

-- ---------- student profile and academic enrollment ----------
create table if not exists public.sl_student_profiles (
  user_id text primary key,
  full_name text not null check (char_length(trim(full_name)) between 2 and 120),
  email text not null,
  whatsapp_number text not null default '',
  whatsapp_verified_at timestamptz,
  whatsapp_notifications_enabled boolean not null default false,
  profile_completed boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.sl_enrollments (
  id uuid primary key default gen_random_uuid(),
  user_id text not null references public.sl_student_profiles(user_id) on delete cascade,
  programme_id uuid not null references public.sl_programmes(id) on delete restrict,
  year_of_study smallint not null check (year_of_study between 1 and 10),
  semester smallint not null check (semester between 1 and 4),
  status text not null default 'pending_verification' check (status in ('active','pending_verification','inactive')),
  academic_year_label text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id)
);

create index if not exists sl_enrollments_group_idx
  on public.sl_enrollments(programme_id, year_of_study, semester, status);

-- ---------- Google Drive resource catalogue ----------
-- Store Drive IDs, never public Drive URLs as the source of truth.
create table if not exists public.sl_resources (
  id uuid primary key default gen_random_uuid(),
  programme_unit_id uuid not null references public.sl_programme_units(id) on delete restrict,
  resource_type text not null check (resource_type in ('lecture_note','cat','past_paper','revision','video','external_reference')),
  title text not null check (char_length(trim(title)) between 3 and 200),
  description text not null default '' check (char_length(description) <= 3000),
  drive_file_id text,
  external_url text,
  mime_type text not null default '',
  file_name text not null default '',
  file_size_bytes bigint not null default 0 check (file_size_bytes >= 0),
  source text not null default 'admin' check (source in ('admin','student','lecturer','whatsapp')),
  contributor_user_id text,
  status text not null default 'pending' check (status in ('pending','approved','rejected','archived')),
  review_note text not null default '',
  reviewed_by text,
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (drive_file_id is not null or external_url is not null)
);

create index if not exists sl_resources_unit_status_idx
  on public.sl_resources(programme_unit_id, status, resource_type, created_at desc);
create index if not exists sl_resources_contributor_idx
  on public.sl_resources(contributor_user_id, created_at desc);

-- Submission intake is separate from published resources. WhatsApp webhook/service
-- can create submissions using a server-side service role; app users create their own.
create table if not exists public.sl_resource_submissions (
  id uuid primary key default gen_random_uuid(),
  programme_unit_id uuid not null references public.sl_programme_units(id) on delete restrict,
  submitter_user_id text not null,
  submission_channel text not null check (submission_channel in ('app','whatsapp')),
  resource_type text not null check (resource_type in ('lecture_note','cat','past_paper','revision','video','external_reference')),
  title text not null check (char_length(trim(title)) between 3 and 200),
  description text not null default '' check (char_length(description) <= 3000),
  drive_file_id text,
  external_url text,
  mime_type text not null default '',
  file_name text not null default '',
  file_size_bytes bigint not null default 0 check (file_size_bytes >= 0),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  review_note text not null default '',
  reviewed_by text,
  reviewed_at timestamptz,
  published_resource_id uuid references public.sl_resources(id) on delete set null,
  created_at timestamptz not null default now(),
  check (drive_file_id is not null or external_url is not null)
);

create index if not exists sl_resource_submissions_review_idx
  on public.sl_resource_submissions(status, created_at desc);
create index if not exists sl_resource_submissions_owner_idx
  on public.sl_resource_submissions(submitter_user_id, created_at desc);

-- ---------- collaborative assignments ----------
create table if not exists public.sl_assignments (
  id uuid primary key default gen_random_uuid(),
  programme_unit_id uuid not null references public.sl_programme_units(id) on delete restrict,
  creator_user_id text not null,
  title text not null check (char_length(trim(title)) between 3 and 200),
  instructions text not null default '' check (char_length(instructions) <= 10000),
  due_at timestamptz,
  source_label text not null default 'Student submitted' check (source_label in ('Student submitted','Lecturer notice','Admin notice')),
  status text not null default 'student_submitted' check (status in ('student_submitted','verified','corrected','removed')),
  verification_note text not null default '',
  verified_by text,
  verified_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists sl_assignments_unit_idx
  on public.sl_assignments(programme_unit_id, status, due_at);
create index if not exists sl_assignments_creator_idx
  on public.sl_assignments(creator_user_id, created_at desc);

create table if not exists public.sl_assignment_attachments (
  id uuid primary key default gen_random_uuid(),
  assignment_id uuid not null references public.sl_assignments(id) on delete cascade,
  drive_file_id text not null,
  file_name text not null default '',
  mime_type text not null default '',
  file_size_bytes bigint not null default 0 check (file_size_bytes >= 0),
  created_at timestamptz not null default now()
);

-- Internal notification outbox. Only trusted server/worker code should read it.
create table if not exists public.sl_assignment_notification_outbox (
  id uuid primary key default gen_random_uuid(),
  assignment_id uuid not null references public.sl_assignments(id) on delete cascade,
  recipient_user_id text not null,
  whatsapp_number text not null,
  status text not null default 'queued' check (status in ('queued','sending','sent','failed','skipped')),
  attempts integer not null default 0,
  last_error text not null default '',
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (assignment_id, recipient_user_id)
);

create index if not exists sl_assignment_outbox_queue_idx
  on public.sl_assignment_notification_outbox(status, created_at)
  where status in ('queued','failed');

-- When a student creates an assignment, queue WhatsApp notifications for other
-- active students in the same programme/year/semester who opted in and have a number.
create or replace function public.sl_queue_assignment_notifications()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.sl_assignment_notification_outbox
    (assignment_id, recipient_user_id, whatsapp_number)
  select new.id, p.user_id, p.whatsapp_number
  from public.sl_enrollments e
  join public.sl_student_profiles p on p.user_id = e.user_id
  where e.programme_id = (
      select pu.programme_id from public.sl_programme_units pu where pu.id = new.programme_unit_id
    )
    and e.year_of_study = (
      select pu.year_of_study from public.sl_programme_units pu where pu.id = new.programme_unit_id
    )
    and e.semester = (
      select pu.semester from public.sl_programme_units pu where pu.id = new.programme_unit_id
    )
    and e.status = 'active'
    and p.user_id <> new.creator_user_id
    and p.whatsapp_notifications_enabled = true
    and p.whatsapp_number <> ''
  on conflict (assignment_id, recipient_user_id) do nothing;
  return new;
end
$$;

drop trigger if exists sl_assignment_notify_trg on public.sl_assignments;
create trigger sl_assignment_notify_trg
after insert on public.sl_assignments
for each row execute function public.sl_queue_assignment_notifications();

-- ---------- updated_at helpers ----------
create or replace function public.sl_touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end
$$;

drop trigger if exists sl_student_profiles_touch on public.sl_student_profiles;
create trigger sl_student_profiles_touch before update on public.sl_student_profiles
for each row execute function public.sl_touch_updated_at();

drop trigger if exists sl_enrollments_touch on public.sl_enrollments;
create trigger sl_enrollments_touch before update on public.sl_enrollments
for each row execute function public.sl_touch_updated_at();

drop trigger if exists sl_assignments_touch on public.sl_assignments;
create trigger sl_assignments_touch before update on public.sl_assignments
for each row execute function public.sl_touch_updated_at();

-- A student may edit their own assignment details, but cannot verify it,
-- change its academic cohort, or transfer ownership. Only admins can moderate.
create or replace function public.sl_assignment_guard()
returns trigger
language plpgsql
as $$
begin
  if not public.sl_is_admin() then
    new.creator_user_id := old.creator_user_id;
    new.programme_unit_id := old.programme_unit_id;
    new.source_label := old.source_label;
    new.status := old.status;
    new.verification_note := old.verification_note;
    new.verified_by := old.verified_by;
    new.verified_at := old.verified_at;
  end if;
  return new;
end
$$;

drop trigger if exists sl_assignment_guard_trg on public.sl_assignments;
create trigger sl_assignment_guard_trg
before update on public.sl_assignments
for each row execute function public.sl_assignment_guard();

-- WhatsApp verification must only be set by the trusted verification backend.
create or replace function public.sl_student_profile_guard()
returns trigger
language plpgsql
as $$
begin
  if not public.sl_is_admin() then
    if tg_op = 'INSERT' then
      new.whatsapp_verified_at := null;
    else
      new.user_id := old.user_id;
      new.whatsapp_verified_at := old.whatsapp_verified_at;
    end if;
  end if;
  return new;
end
$$;

drop trigger if exists sl_student_profile_guard_trg on public.sl_student_profiles;
create trigger sl_student_profile_guard_trg
before insert or update on public.sl_student_profiles
for each row execute function public.sl_student_profile_guard();

-- Students cannot activate or deactivate their own enrolment. An admin must
-- verify the registration and change its status to active.
create or replace function public.sl_enrollment_guard()
returns trigger
language plpgsql
as $$
begin
  if not public.sl_is_admin() then
    if tg_op = 'INSERT' then
      new.status := 'pending_verification';
    else
      new.user_id := old.user_id;
      new.status := old.status;
      new.programme_id := old.programme_id;
      new.year_of_study := old.year_of_study;
      new.semester := old.semester;
      new.academic_year_label := old.academic_year_label;
    end if;
  end if;
  return new;
end
$$;

drop trigger if exists sl_enrollment_guard_trg on public.sl_enrollments;
create trigger sl_enrollment_guard_trg
before insert or update on public.sl_enrollments
for each row execute function public.sl_enrollment_guard();

-- ---------- RLS ----------
alter table public.sl_admins enable row level security;
alter table public.sl_faculties enable row level security;
alter table public.sl_departments enable row level security;
alter table public.sl_programmes enable row level security;
alter table public.sl_units enable row level security;
alter table public.sl_programme_units enable row level security;
alter table public.sl_student_profiles enable row level security;
alter table public.sl_enrollments enable row level security;
alter table public.sl_resources enable row level security;
alter table public.sl_resource_submissions enable row level security;
alter table public.sl_assignments enable row level security;
alter table public.sl_assignment_attachments enable row level security;
alter table public.sl_assignment_notification_outbox enable row level security;

-- Admin list: a user can see their own admin record; existing admins can manage it.
drop policy if exists sl_admins_read on public.sl_admins;
create policy sl_admins_read on public.sl_admins for select to authenticated
using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
drop policy if exists sl_admins_manage on public.sl_admins;
create policy sl_admins_manage on public.sl_admins for all to authenticated
using ((select public.sl_is_admin())) with check ((select public.sl_is_admin()));
grant select on public.sl_admins to authenticated;
grant insert, update, delete on public.sl_admins to authenticated;

-- Catalogue is readable to app users; only admins can manage it.
do $$
declare t text;
begin
  foreach t in array array['sl_faculties','sl_departments','sl_programmes','sl_units','sl_programme_units'] loop
    execute format('drop policy if exists %I on public.%I', t || '_read', t);
    execute format('create policy %I on public.%I for select to authenticated using (active or (select public.sl_is_admin()))', t || '_read', t);
    execute format('drop policy if exists %I on public.%I', t || '_admin_all', t);
    execute format('create policy %I on public.%I for all to authenticated using ((select public.sl_is_admin())) with check ((select public.sl_is_admin()))', t || '_admin_all', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- Students can read/update their own profile only. Admin can inspect/manage all.
drop policy if exists sl_profiles_select on public.sl_student_profiles;
create policy sl_profiles_select on public.sl_student_profiles for select to authenticated
using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
drop policy if exists sl_profiles_insert on public.sl_student_profiles;
create policy sl_profiles_insert on public.sl_student_profiles for insert to authenticated
with check (user_id = (select public.sl_uid()));
drop policy if exists sl_profiles_update on public.sl_student_profiles;
create policy sl_profiles_update on public.sl_student_profiles for update to authenticated
using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()))
with check (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
grant select, insert, update on public.sl_student_profiles to authenticated;

-- Enrollment: students can see their own and create/update their own enrollment.
drop policy if exists sl_enrollments_select on public.sl_enrollments;
create policy sl_enrollments_select on public.sl_enrollments for select to authenticated
using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
drop policy if exists sl_enrollments_insert on public.sl_enrollments;
create policy sl_enrollments_insert on public.sl_enrollments for insert to authenticated
with check (user_id = (select public.sl_uid()) and status = 'pending_verification');
drop policy if exists sl_enrollments_update on public.sl_enrollments;
create policy sl_enrollments_update on public.sl_enrollments for update to authenticated
using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()))
with check (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
grant select, insert, update on public.sl_enrollments to authenticated;

-- Approved resources are shared; contributors can see their own pending/rejected items.
drop policy if exists sl_resources_select on public.sl_resources;
create policy sl_resources_select on public.sl_resources for select to authenticated
using (status = 'approved' or contributor_user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
drop policy if exists sl_resources_admin on public.sl_resources;
create policy sl_resources_admin on public.sl_resources for all to authenticated
using ((select public.sl_is_admin())) with check ((select public.sl_is_admin()));
grant select, insert, update, delete on public.sl_resources to authenticated;

-- Student submissions are private to their owner and admins.
drop policy if exists sl_submissions_select on public.sl_resource_submissions;
create policy sl_submissions_select on public.sl_resource_submissions for select to authenticated
using (submitter_user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
drop policy if exists sl_submissions_insert on public.sl_resource_submissions;
create policy sl_submissions_insert on public.sl_resource_submissions for insert to authenticated
with check (submitter_user_id = (select public.sl_uid()) and status = 'pending');
drop policy if exists sl_submissions_admin_update on public.sl_resource_submissions;
create policy sl_submissions_admin_update on public.sl_resource_submissions for update to authenticated
using ((select public.sl_is_admin())) with check ((select public.sl_is_admin()));
grant select, insert on public.sl_resource_submissions to authenticated;
grant update on public.sl_resource_submissions to authenticated;

-- Assignments are visible to students in the same academic cohort, plus creator/admin.
drop policy if exists sl_assignments_select on public.sl_assignments;
create policy sl_assignments_select on public.sl_assignments for select to authenticated
using (
  creator_user_id = (select public.sl_uid())
  or (select public.sl_is_admin())
  or exists (
    select 1
    from public.sl_enrollments viewer
    join public.sl_programme_units assignment_pu
      on assignment_pu.id = sl_assignments.programme_unit_id
     and assignment_pu.programme_id = viewer.programme_id
     and assignment_pu.year_of_study = viewer.year_of_study
     and assignment_pu.semester = viewer.semester
    where viewer.user_id = (select public.sl_uid())
      and viewer.status = 'active'
  )
);
drop policy if exists sl_assignments_insert on public.sl_assignments;
create policy sl_assignments_insert on public.sl_assignments for insert to authenticated
with check (
  creator_user_id = (select public.sl_uid())
  and status = 'student_submitted'
  and exists (
    select 1 from public.sl_programme_units pu
    join public.sl_enrollments e on e.programme_id = pu.programme_id
      and e.year_of_study = pu.year_of_study and e.semester = pu.semester
    where pu.id = programme_unit_id and e.user_id = (select public.sl_uid()) and e.status = 'active'
  )
);
drop policy if exists sl_assignments_update on public.sl_assignments;
create policy sl_assignments_update on public.sl_assignments for update to authenticated
using (creator_user_id = (select public.sl_uid()) or (select public.sl_is_admin()))
with check (creator_user_id = (select public.sl_uid()) or (select public.sl_is_admin()));
grant select, insert, update on public.sl_assignments to authenticated;

-- Assignment attachments follow assignment visibility; owner/admin may attach.
drop policy if exists sl_assignment_attachments_select on public.sl_assignment_attachments;
create policy sl_assignment_attachments_select on public.sl_assignment_attachments for select to authenticated
using (
  exists (select 1 from public.sl_assignments a where a.id = assignment_id)
);
drop policy if exists sl_assignment_attachments_insert on public.sl_assignment_attachments;
create policy sl_assignment_attachments_insert on public.sl_assignment_attachments for insert to authenticated
with check (
  exists (select 1 from public.sl_assignments a
    where a.id = assignment_id and (a.creator_user_id = (select public.sl_uid()) or (select public.sl_is_admin())))
);
grant select, insert on public.sl_assignment_attachments to authenticated;

-- Notification outbox has deliberately no client policies or grants.
-- Service-role backend/worker sends WhatsApp messages and updates delivery status.

commit;

comment on table public.sl_admins is 'Study Labs-only Firebase UID allow-list. Bootstrap the first admin from SQL Editor.';
comment on table public.sl_student_profiles is 'Study Labs student profiles keyed by Firebase UID text.';

notify pgrst, 'reload schema';
