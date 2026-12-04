-- Chuka Study Labs: WhatsApp-native student identity and unit access
-- Apply ONLY after 202611250001_study_labs_v2_standalone.sql in the dedicated
-- Chuka Study Labs Supabase project. Never apply to the main Chuka Comrades DB.
--
-- Supports a student who starts on WhatsApp without a Firebase account, and
-- later securely links that profile to Firebase for app access.

begin;

-- Retry tracking for the central WhatsApp notification worker.
alter table public.sl_assignment_notification_outbox
  add column if not exists last_attempt_at timestamptz;

-- WhatsApp-first students may not have an email at registration time. Keep
-- the field non-null for compatibility while allowing an empty value.
alter table public.sl_student_profiles
  alter column email set default '';

-- A canonical Study Labs student may have a Firebase identity, a WhatsApp
-- identity, or both. user_id remains the canonical key used by existing tables.
-- WhatsApp-only IDs are generated server-side as 'wa_' || gen_random_uuid().
create table if not exists public.sl_identity_links (
  id uuid primary key default gen_random_uuid(),
  student_id text not null references public.sl_student_profiles(user_id) on delete cascade,
  identity_type text not null check (identity_type in ('firebase','whatsapp')),
  identity_value text not null,
  verified_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (identity_type, identity_value),
  unique (student_id, identity_type)
);
create index if not exists sl_identity_links_student_idx
  on public.sl_identity_links(student_id);
alter table public.sl_identity_links enable row level security;
revoke all on public.sl_identity_links from anon, authenticated;
grant all on public.sl_identity_links to service_role;

-- Resolve a Firebase JWT subject to the canonical Study Labs student ID.
-- Existing Firebase-only profiles continue to work because of the fallback.
create or replace function public.sl_uid()
returns text
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(
    (
      select l.student_id
      from public.sl_identity_links l
      where l.identity_type = 'firebase'
        and l.identity_value = (auth.jwt() ->> 'sub')
      limit 1
    ),
    auth.jwt() ->> 'sub'
  )
$$;
grant execute on function public.sl_uid() to authenticated;

-- A shared unit may be mapped to several programmes. Resource identity must
-- therefore use sl_units.id, not programme_unit_id, so students in different
-- programmes see the same approved unit library.
alter table public.sl_resources
  add column if not exists unit_id uuid references public.sl_units(id) on delete restrict;
update public.sl_resources r
set unit_id = pu.unit_id
from public.sl_programme_units pu
where r.programme_unit_id = pu.id and r.unit_id is null;
alter table public.sl_resources alter column unit_id set not null;
create index if not exists sl_resources_shared_unit_idx
  on public.sl_resources(unit_id, status, resource_type, created_at desc);

alter table public.sl_resource_submissions
  add column if not exists unit_id uuid references public.sl_units(id) on delete restrict;
update public.sl_resource_submissions s
set unit_id = pu.unit_id
from public.sl_programme_units pu
where s.programme_unit_id = pu.id and s.unit_id is null;
alter table public.sl_resource_submissions alter column unit_id set not null;
create index if not exists sl_resource_submissions_shared_unit_idx
  on public.sl_resource_submissions(unit_id, status, created_at desc);

-- Unit membership is per student. A programme curriculum mapping does not
-- automatically mean that every student has selected every listed unit.
create table if not exists public.sl_student_units (
  id uuid primary key default gen_random_uuid(),
  user_id text not null references public.sl_student_profiles(user_id) on delete cascade,
  programme_unit_id uuid not null references public.sl_programme_units(id) on delete restrict,
  status text not null default 'pending' check (status in ('pending','active','inactive')),
  source text not null default 'student' check (source in ('student','admin','whatsapp')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, programme_unit_id)
);
create index if not exists sl_student_units_owner_idx
  on public.sl_student_units(user_id, status);
create index if not exists sl_student_units_unit_idx
  on public.sl_student_units(programme_unit_id, status);
alter table public.sl_student_units enable row level security;

drop policy if exists sl_student_units_select on public.sl_student_units;
create policy sl_student_units_select on public.sl_student_units
  for select to authenticated
  using (user_id = (select public.sl_uid()) or (select public.sl_is_admin()));

drop policy if exists sl_student_units_insert on public.sl_student_units;
create policy sl_student_units_insert on public.sl_student_units
  for insert to authenticated
  with check (
    user_id = (select public.sl_uid())
    and status = 'pending'
    and source = 'student'
    and exists (
      select 1 from public.sl_enrollments e
      join public.sl_programme_units pu on pu.programme_id = e.programme_id
      where e.user_id = (select public.sl_uid())
        and e.status = 'active'
        and pu.id = programme_unit_id
        and pu.year_of_study = e.year_of_study
        and pu.semester = e.semester
        and pu.active = true
    )
  );

drop policy if exists sl_student_units_admin_update on public.sl_student_units;
create policy sl_student_units_admin_update on public.sl_student_units
  for all to authenticated
  using ((select public.sl_is_admin()))
  with check ((select public.sl_is_admin()));
grant select, insert on public.sl_student_units to authenticated;
grant update, delete on public.sl_student_units to authenticated;

-- WhatsApp registration state is server-owned. The provider's verified sender
-- ID supplies phone_e164; never accept a phone number typed into chat as proof.
create table if not exists public.sl_whatsapp_registration_sessions (
  phone_e164 text primary key,
  state text not null default 'started'
    check (state in ('started','collecting','awaiting_confirmation','completed','expired')),
  registration_data jsonb not null default '{}'::jsonb,
  student_id text references public.sl_student_profiles(user_id) on delete set null,
  expires_at timestamptz not null default (now() + interval '24 hours'),
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.sl_whatsapp_registration_sessions enable row level security;
revoke all on public.sl_whatsapp_registration_sessions from anon, authenticated;
grant all on public.sl_whatsapp_registration_sessions to service_role;

-- One-time link codes are stored as hashes only. Trusted server code validates
-- the code and provider sender/Firebase UID, then inserts the identity mapping.
create table if not exists public.sl_whatsapp_link_codes (
  id uuid primary key default gen_random_uuid(),
  code_hash text not null unique,
  student_id text not null references public.sl_student_profiles(user_id) on delete cascade,
  purpose text not null check (purpose in ('link_whatsapp','link_firebase')),
  expected_phone_e164 text,
  expected_firebase_uid text,
  attempts smallint not null default 0 check (attempts between 0 and 10),
  expires_at timestamptz not null default (now() + interval '10 minutes'),
  consumed_at timestamptz,
  created_at timestamptz not null default now(),
  check (
    (purpose = 'link_whatsapp' and expected_phone_e164 is not null and expected_firebase_uid is null)
    or
    (purpose = 'link_firebase' and expected_phone_e164 is null)
  )
);
create index if not exists sl_whatsapp_link_codes_expiry_idx
  on public.sl_whatsapp_link_codes(expires_at) where consumed_at is null;
alter table public.sl_whatsapp_link_codes enable row level security;
revoke all on public.sl_whatsapp_link_codes from anon, authenticated;
grant all on public.sl_whatsapp_link_codes to service_role;

-- Idempotency and audit record for WhatsApp file intake. The actual file is
-- stored in Google Drive by the trusted agent/backend, never in this table.
create table if not exists public.sl_whatsapp_upload_intake (
  id uuid primary key default gen_random_uuid(),
  provider_message_id text not null unique,
  student_id text not null references public.sl_student_profiles(user_id) on delete cascade,
  programme_unit_id uuid references public.sl_programme_units(id) on delete set null,
  submission_id uuid references public.sl_resource_submissions(id) on delete set null,
  status text not null default 'received'
    check (status in ('received','awaiting_details','stored','submitted','failed','rejected')),
  provider_media_id text,
  file_name text not null default '',
  mime_type text not null default '',
  file_size_bytes bigint not null default 0 check (file_size_bytes >= 0),
  error_message text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists sl_whatsapp_upload_intake_student_idx
  on public.sl_whatsapp_upload_intake(student_id, created_at desc);
alter table public.sl_whatsapp_upload_intake enable row level security;
revoke all on public.sl_whatsapp_upload_intake from anon, authenticated;
grant all on public.sl_whatsapp_upload_intake to service_role;

-- Trusted backend updates must be able to mark the provider-verified WhatsApp
-- number. Browser users still cannot self-assert verification timestamps.
create or replace function public.sl_student_profile_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.sl_is_admin() then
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

-- A trusted WhatsApp worker can create/activate records through the service
-- role. App students still cannot self-approve their academic enrollment.
create or replace function public.sl_enrollment_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.sl_is_admin() then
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

-- Only students actively registered for a unit (or admins) can browse its
-- approved documents. Pending/rejected submissions remain private to owners.
drop policy if exists sl_resources_select on public.sl_resources;
create policy sl_resources_select on public.sl_resources
  for select to authenticated
  using (
    (status = 'approved' and exists (
      select 1 from public.sl_student_units su
      join public.sl_programme_units pu on pu.id = su.programme_unit_id
      where su.user_id = (select public.sl_uid())
        and pu.unit_id = sl_resources.unit_id
        and su.status = 'active'
    ))
    or contributor_user_id = (select public.sl_uid())
    or (select public.sl_is_admin())
  );

drop policy if exists sl_submissions_insert on public.sl_resource_submissions;
create policy sl_submissions_insert on public.sl_resource_submissions
  for insert to authenticated
  with check (
    submitter_user_id = (select public.sl_uid())
    and status = 'pending'
    and exists (
      select 1 from public.sl_student_units su
      join public.sl_programme_units pu on pu.id = su.programme_unit_id
      where su.user_id = (select public.sl_uid())
        and su.programme_unit_id = sl_resource_submissions.programme_unit_id
        and pu.unit_id = sl_resource_submissions.unit_id
        and su.status = 'active'
    )
  );

-- Only send assignment notifications to verified WhatsApp identities.
create or replace function public.sl_queue_assignment_notifications()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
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
    and p.whatsapp_verified_at is not null
    and p.whatsapp_number <> ''
    and exists (
      select 1 from public.sl_identity_links l
      where l.student_id = p.user_id
        and l.identity_type = 'whatsapp'
        and l.identity_value = p.whatsapp_number
    )
  on conflict (assignment_id, recipient_user_id) do nothing;
  return new;
end
$$;

-- Updated-at maintenance for the new server-managed records.
create or replace function public.sl_touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end
$$;

drop trigger if exists sl_student_units_touch on public.sl_student_units;
create trigger sl_student_units_touch before update on public.sl_student_units
for each row execute function public.sl_touch_updated_at();
drop trigger if exists sl_whatsapp_registration_touch on public.sl_whatsapp_registration_sessions;
create trigger sl_whatsapp_registration_touch before update on public.sl_whatsapp_registration_sessions
for each row execute function public.sl_touch_updated_at();
drop trigger if exists sl_whatsapp_upload_touch on public.sl_whatsapp_upload_intake;
create trigger sl_whatsapp_upload_touch before update on public.sl_whatsapp_upload_intake
for each row execute function public.sl_touch_updated_at();

notify pgrst, 'reload schema';
commit;

comment on table public.sl_identity_links is 'Trusted mapping between Firebase/WhatsApp identities and one canonical Study Labs student profile.';
comment on table public.sl_student_units is 'Student-selected units; admin approval activates access to the shared unit resource library.';
comment on table public.sl_whatsapp_registration_sessions is 'Private server-side state for WhatsApp-first student registration.';
comment on table public.sl_whatsapp_link_codes is 'Hashed, expiring, one-time codes used to link WhatsApp and Firebase identities.';
comment on table public.sl_whatsapp_upload_intake is 'WhatsApp media intake audit and idempotency records; actual files live in Google Drive.';
