-- ============================================================
-- CX8 Technologies — Supabase Schema
-- Run this in the Supabase Dashboard → SQL Editor
-- ============================================================

-- ── Actuator cross-reference dataset (Tool 5) ──
-- Each row is one actuator record. The full record is stored
-- as JSONB so the client can reconstruct the exact same DB
-- array format the tool expects, without any server-side logic.

create table if not exists public.actuator_data (
  id      serial primary key,
  brand   text   not null,
  mode    text   not null check (mode in ('DA', 'SA')),
  record  jsonb  not null
);

create index if not exists actuator_data_brand_idx on public.actuator_data (brand);
create index if not exists actuator_data_mode_idx  on public.actuator_data (mode);

-- Row Level Security with no policies: the table is unreadable with the
-- public anon key, even for logged-in users. All access goes through
-- /api/tool5-data, which uses the service-role key and enforces the
-- Pro check and rate limits.
alter table public.actuator_data enable row level security;

drop policy if exists "authenticated_read" on public.actuator_data;

-- No public inserts / updates / deletes — data is seeded
-- only via the service-role key (scripts/seed-tool5.js).

-- ── Tool 5 free-preview rate limiting ──
-- One row per single-model lookup from /api/tool5-data. `visitor` is a
-- keyed hash of the requester's IP (no raw IPs stored). RLS is enabled with
-- no policies, so only the service-role API can read or write it.

create table if not exists public.preview_rate_limits (
  id            bigserial   primary key,
  visitor       text        not null,
  requested_at  timestamptz not null default now()
);

create index if not exists preview_rate_limits_visitor_idx
  on public.preview_rate_limits (visitor, requested_at);

alter table public.preview_rate_limits enable row level security;

-- ── Tool 5 pay-per-query jobs ──
-- One row per checkout for a set of models (€2 each). The LemonSqueezy
-- webhook marks it paid; paid models can be re-run for 24 hours
-- (expires_at). Paid rows this month drive the regular-user page.
-- Only the service-role API reads or writes it (RLS, no policies).

create table if not exists public.comparison_jobs (
  id            uuid        primary key default gen_random_uuid(),
  user_id       uuid        not null references auth.users (id) on delete cascade,
  models        jsonb       not null,
  model_count   int         not null,
  amount_cents  int         not null,
  status        text        not null default 'pending' check (status in ('pending', 'paid', 'refunded')),
  order_id      text,
  created_at    timestamptz not null default now(),
  paid_at       timestamptz,
  expires_at    timestamptz
);

-- Manufacturer preferences the job was paid with: during the re-run window
-- only the pressure may change, so other preferences need a new payment.
alter table public.comparison_jobs
  add column if not exists brands jsonb not null default '[]'::jsonb;

create index if not exists comparison_jobs_user_idx
  on public.comparison_jobs (user_id, status, paid_at);

alter table public.comparison_jobs enable row level security;

-- ── Supplier listing submissions (Get Listed form) ──

create table if not exists public.supplier_submissions (
  id            uuid        default gen_random_uuid() primary key,
  submitted_at  timestamptz default now(),
  company_name  text,
  contact_email text,
  data          jsonb not null
);

alter table public.supplier_submissions enable row level security;

-- Anyone (including unauthenticated visitors) can submit the form
create policy "anon_insert"
  on public.supplier_submissions
  for insert
  to anon
  with check (true);

-- No read policy: every registered user is "authenticated", so a read
-- policy would expose all submissions. View them in the Supabase dashboard.
drop policy if exists "auth_read" on public.supplier_submissions;

-- ── Profiles (table created in the dashboard) ──
-- Users may read their own row but never update it: `plan` is set only by
-- /api/lemonsqueezy-webhook with the service-role key. An update policy
-- would let anyone set their own plan to 'pro'.
drop policy if exists "Users can update own profile" on public.profiles;
drop policy if exists "users can update own profile" on public.profiles;

-- ── Community (tables and own-row policies created in the dashboard) ──
-- Users may only write the text fields. Views, upvotes and the accepted
-- answer flag are set by admins in the dashboard, so they can't be faked.
revoke insert, update on public.community_threads from anon, authenticated;
grant insert (user_id, author_name, title, body, category) on public.community_threads to authenticated;
grant update (title, body, category) on public.community_threads to authenticated;

revoke insert, update on public.community_replies from anon, authenticated;
grant insert (thread_id, user_id, author_name, body) on public.community_replies to authenticated;
grant update (body) on public.community_replies to authenticated;

-- Posts always carry the name on the poster's account (auth user metadata
-- full_name, set at registration or on first post), whatever the browser
-- sends. Accounts without a name can't post.
create or replace function public.set_community_author()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
begin
  -- Admin/dashboard inserts (no logged-in user) keep the name they give
  if auth.uid() is null then
    return new;
  end if;
  select nullif(trim(raw_user_meta_data->>'full_name'), '') into v_name
  from auth.users where id = auth.uid();
  if v_name is null then
    raise exception 'Add your name to your account before posting';
  end if;
  new.user_id := auth.uid();
  new.author_name := left(v_name, 50);
  return new;
end;
$$;

drop trigger if exists community_threads_author on public.community_threads;
create trigger community_threads_author before insert on public.community_threads
  for each row execute function public.set_community_author();

drop trigger if exists community_replies_author on public.community_replies;
create trigger community_replies_author before insert on public.community_replies
  for each row execute function public.set_community_author();

-- ── Tool 5 free-access codes (e.g. for events) ──
-- A valid code gives the user Pro-level access to Tool 5 until the code's
-- fixed `access_ends`, or, when that is empty, for `days` days counted from
-- when they enter it. It can't be used before `starts_at`. Add or switch
-- off codes in the table editor. Only the service-role API reads or writes these tables (RLS, no
-- policies). Codes are stored in capitals and matched case-insensitively.
create table if not exists public.access_codes (
  code         text primary key check (code = upper(code) and length(code) between 3 and 40),
  days         int not null default 7 check (days > 0),
  redeem_until timestamptz not null,       -- last moment the code can be entered
  max_uses     int check (max_uses > 0),   -- null = no limit
  uses         int not null default 0,
  active       boolean not null default true,
  created_at   timestamptz not null default now()
);
alter table public.access_codes enable row level security;
alter table public.access_codes add column if not exists starts_at   timestamptz;  -- first moment the code works
alter table public.access_codes add column if not exists access_ends timestamptz;  -- fixed end of free access for everyone

-- One row per user per code: a code can't be used twice by the same person
create table if not exists public.code_redemptions (
  user_id      uuid not null references auth.users on delete cascade,
  code         text not null references public.access_codes (code) on delete cascade,
  redeemed_at  timestamptz not null default now(),
  access_until timestamptz not null,
  primary key (user_id, code)
);
alter table public.code_redemptions enable row level security;

-- Wrong codes entered per user. After 3 the user is blocked for good and is
-- asked to contact sales; delete their row here to unblock them.
create table if not exists public.code_attempts (
  user_id    uuid primary key references auth.users on delete cascade,
  failed     int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.code_attempts enable row level security;

-- The account's email at the time, so uses and blocked users can be read
-- in the table editor without looking up each user_id
alter table public.code_redemptions add column if not exists email text;
alter table public.code_attempts    add column if not exists email text;

-- Checks and redeems a code in one step. The row lock on the code keeps the
-- usage limit exact when several people enter it at the same moment.
-- Returns {status, access_until?, tries_left?, starts_at?}; status is one of
-- ok, invalid, blocked, not_started, expired, full, used.
drop function if exists public.redeem_access_code(uuid, text);
create or replace function public.redeem_access_code(p_user uuid, p_code text, p_email text default null)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_code   public.access_codes%rowtype;
  v_failed int;
  v_until  timestamptz;
begin
  select failed into v_failed from code_attempts where user_id = p_user;
  if coalesce(v_failed, 0) >= 3 then
    return jsonb_build_object('status', 'blocked');
  end if;

  select * into v_code from access_codes where code = upper(trim(p_code)) for update;
  if not found then
    insert into code_attempts (user_id, failed, email) values (p_user, 1, p_email)
    on conflict (user_id) do update
      set failed = code_attempts.failed + 1, updated_at = now(),
          email = coalesce(excluded.email, code_attempts.email)
    returning failed into v_failed;
    if v_failed >= 3 then
      return jsonb_build_object('status', 'blocked');
    end if;
    return jsonb_build_object('status', 'invalid', 'tries_left', 3 - v_failed);
  end if;

  if exists (select 1 from code_redemptions where user_id = p_user and code = v_code.code) then
    return jsonb_build_object('status', 'used');
  end if;
  if v_code.starts_at is not null and now() < v_code.starts_at then
    return jsonb_build_object('status', 'not_started', 'starts_at', v_code.starts_at);
  end if;
  if not v_code.active or now() > v_code.redeem_until
     or (v_code.access_ends is not null and now() >= v_code.access_ends) then
    return jsonb_build_object('status', 'expired');
  end if;
  if v_code.max_uses is not null and v_code.uses >= v_code.max_uses then
    return jsonb_build_object('status', 'full');
  end if;

  v_until := coalesce(v_code.access_ends, now() + make_interval(days => v_code.days));
  insert into code_redemptions (user_id, code, access_until, email) values (p_user, v_code.code, v_until, p_email);
  update access_codes set uses = uses + 1 where code = v_code.code;
  return jsonb_build_object('status', 'ok', 'access_until', v_until);
end;
$$;

revoke all on function public.redeem_access_code(uuid, text, text) from public, anon, authenticated;
grant execute on function public.redeem_access_code(uuid, text, text) to service_role;

-- Fill in emails for rows made before the email columns existed
update public.code_redemptions r set email = u.email from auth.users u where u.id = r.user_id and r.email is null;
update public.code_attempts    a set email = u.email from auth.users u where u.id = a.user_id and a.email is null;
