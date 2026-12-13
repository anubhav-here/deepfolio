-- Apply only after reviewing existing Deepfolio access policies.
-- Invite accounts through Supabase Auth, then insert their UUIDs and display names
-- into public.santa_members as an administrator. Do not commit participant details.
begin;
create schema if not exists santa_internal;
revoke all on schema santa_internal from public;
grant usage on schema santa_internal to authenticated;

create table public.santa_members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null check (char_length(btrim(display_name)) between 1 and 80)
);
alter table public.santa_members enable row level security;

create function santa_internal.is_member() returns boolean
language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.santa_members where user_id = (select auth.uid())); $$;
revoke all on function santa_internal.is_member() from public, anon, authenticated;
grant execute on function santa_internal.is_member() to authenticated;

create table public.santa_wishes (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.santa_members(user_id) on delete cascade,
  title text not null check (char_length(btrim(title)) between 1 and 160),
  price numeric(10,2) check (price >= 0),
  url text check (url is null or (char_length(url) <= 2000 and url ~* '^https?://')),
  notes text not null default '' check (char_length(notes) <= 1000),
  created_at timestamptz not null default now()
);
create index santa_wishes_owner on public.santa_wishes(owner_id);
alter table public.santa_wishes enable row level security;

create table public.santa_claims (
  wish_id uuid primary key references public.santa_wishes(id) on delete cascade,
  claimed_by uuid not null default auth.uid() references public.santa_members(user_id) on delete cascade,
  created_at timestamptz not null default now()
);
create index santa_claims_by on public.santa_claims(claimed_by);
alter table public.santa_claims enable row level security;

revoke all on public.santa_members, public.santa_wishes, public.santa_claims from public, anon, authenticated;
grant select on public.santa_members to authenticated;
grant select, delete on public.santa_wishes to authenticated;
grant insert (title, price, url, notes), update (title, price, url, notes) on public.santa_wishes to authenticated;
grant select, delete on public.santa_claims to authenticated;
grant insert (wish_id) on public.santa_claims to authenticated;

create policy santa_members_read on public.santa_members for select to authenticated
using ((select santa_internal.is_member()));
create policy santa_wishes_read on public.santa_wishes for select to authenticated
using ((select santa_internal.is_member()));
create policy santa_wishes_add on public.santa_wishes for insert to authenticated
with check ((select santa_internal.is_member()) and owner_id = (select auth.uid()));
create policy santa_wishes_edit on public.santa_wishes for update to authenticated
using ((select santa_internal.is_member()) and owner_id = (select auth.uid()))
with check ((select santa_internal.is_member()) and owner_id = (select auth.uid()));
create policy santa_wishes_delete on public.santa_wishes for delete to authenticated
using ((select santa_internal.is_member()) and owner_id = (select auth.uid()));

-- The recipient never sees any claim for their own wishlist, even via the API.
create policy santa_claims_read on public.santa_claims for select to authenticated
using ((select santa_internal.is_member()) and exists (
  select 1 from public.santa_wishes w where w.id = wish_id and w.owner_id <> (select auth.uid())
));
create policy santa_claims_add on public.santa_claims for insert to authenticated
with check ((select santa_internal.is_member()) and claimed_by = (select auth.uid()) and exists (
  select 1 from public.santa_wishes w where w.id = wish_id and w.owner_id <> (select auth.uid())
));
create policy santa_claims_release on public.santa_claims for delete to authenticated
using ((select santa_internal.is_member()) and claimed_by = (select auth.uid()) and exists (
  select 1 from public.santa_wishes w where w.id = wish_id and w.owner_id <> (select auth.uid())
));

-- Email allowlist lives in a non-exposed schema. Seed separately, never in Git.
create table santa_internal.invites (
 email text primary key check (email = lower(email)),
 display_name text not null
);
alter table santa_internal.invites enable row level security;
revoke all on santa_internal.invites from public, anon, authenticated;
create function santa_internal.join_verified() returns boolean
language plpgsql security definer set search_path = '' as $santa$
declare uid uuid := auth.uid(); invited_name text;
begin
 if uid is null then return false; end if;
 select i.display_name into invited_name from santa_internal.invites i
 join auth.users u on lower(u.email)=i.email
 where u.id=uid and u.email_confirmed_at is not null;
 if invited_name is null then return false; end if;
 insert into public.santa_members(user_id,display_name) values(uid,invited_name)
 on conflict(user_id) do nothing;
 return true;
end; $santa$;
revoke all on function santa_internal.join_verified() from public, anon, authenticated;
grant execute on function santa_internal.join_verified() to authenticated;
create function public.santa_join() returns boolean
language sql security invoker set search_path = '' as $santa$ select santa_internal.join_verified(); $santa$;
revoke all on function public.santa_join() from public, anon, authenticated;
grant execute on function public.santa_join() to authenticated;

commit;
