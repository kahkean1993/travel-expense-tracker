-- Hardening from a code review.
--
-- Run this once in the Supabase SQL Editor, AFTER 20261024000000_extras.sql.
--
-- What changes
-- - accept_invite(): a name that belongs to someone with a real account
--   (an email sign-in) can no longer be claimed by another person. Names
--   held by guests (join-by-name) can still be re-claimed, which is how a
--   friend rejoins on a new phone.
-- - accept_invite(): the 20-member limit is checked under a lock on the
--   trip, so two people joining at the same moment cannot exceed it.
-- - expenses: the payer and everyone in the split must be travellers of
--   the same trip as the expense (settlements and receipts already check this).

-- ---------------------------------------------------------------------
-- accept_invite: don't take over a signed-in member's name, lock the count
-- ---------------------------------------------------------------------

create or replace function public.accept_invite(
  p_token text,
  p_traveller_id uuid default null,
  p_new_traveller_name text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_trip uuid;
  v_owner uuid;
  v_old uuid;
  v_name text := nullif(btrim(p_new_traveller_name), '');
begin
  if v_user is null then
    raise exception 'Sign in to join this trip';
  end if;

  select i.trip_id, t.owner_id into v_trip, v_owner
  from public.trip_invites i
  join public.trips t on t.id = i.trip_id
  where i.token = p_token and i.revoked_at is null and i.expires_at > now() and t.deleted_at is null;
  if v_trip is null then
    raise exception 'This invite link is invalid, expired or was revoked';
  end if;

  -- Joins to the same trip take turns, so the member count below is accurate.
  perform 1 from public.trips t where t.id = v_trip for update;

  if not exists (select 1 from public.trip_members m where m.trip_id = v_trip and m.user_id = v_user)
     and (select count(*) from public.trip_members m where m.trip_id = v_trip) >= 20 then
    raise exception 'This trip already has the maximum number of members';
  end if;

  if p_traveller_id is not null then
    select tr.user_id into v_old
    from public.travellers tr
    where tr.id = p_traveller_id and tr.trip_id = v_trip and tr.deleted_at is null
    for update;
    if not found then
      raise exception 'That name is no longer on this trip. Go back and pick again';
    end if;
    if v_old is not null and v_old = v_owner and v_old <> v_user then
      raise exception 'That name belongs to the person who owns this trip';
    end if;
    -- Only guests can be replaced (a friend rejoining on a new phone).
    if v_old is not null and v_old <> v_user and not exists (
      select 1 from auth.users u where u.id = v_old and coalesce(u.is_anonymous, false)
    ) then
      raise exception 'That name already belongs to a signed-in member of this trip';
    end if;
  elsif v_name is not null and char_length(v_name) > 100 then
    raise exception 'Keep the name under 100 characters';
  end if;

  insert into public.trip_members (trip_id, user_id, role, email)
  values (v_trip, v_user, 'member', nullif((select auth.jwt()) ->> 'email', ''))
  on conflict do nothing;

  if p_traveller_id is not null then
    -- One traveller per person.
    update public.travellers set user_id = null
    where trip_id = v_trip and user_id = v_user and id <> p_traveller_id;
    update public.travellers set user_id = v_user where id = p_traveller_id;
    -- Rejoining on a new phone: drop the old no-email membership of that name.
    if v_old is not null and v_old <> v_user then
      delete from public.trip_members m
      using auth.users u
      where m.trip_id = v_trip and m.user_id = v_old and m.role <> 'owner'
        and u.id = v_old and coalesce(u.is_anonymous, false);
    end if;
  elsif v_name is not null then
    update public.travellers set user_id = null where trip_id = v_trip and user_id = v_user;
    insert into public.travellers (id, trip_id, display_name, user_id)
    values (gen_random_uuid(), v_trip, v_name, v_user);
  end if;

  return v_trip;
end;
$$;

revoke execute on function public.accept_invite(text, uuid, text) from public, anon;
grant execute on function public.accept_invite(text, uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- Expenses: payer and split people must be on the same trip
-- ---------------------------------------------------------------------

create function private.guard_expense_people()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.travellers t where t.id = new.payer_traveller_id and t.trip_id = new.trip_id
  ) then
    raise exception 'The payer must be on this trip';
  end if;
  if exists (
    select 1 from jsonb_array_elements(new.shares) s
    where not exists (
      select 1 from public.travellers t
      where t.id::text = s ->> 'travellerId' and t.trip_id = new.trip_id
    )
  ) then
    raise exception 'Everyone in the split must be on this trip';
  end if;
  return new;
end;
$$;

revoke execute on function private.guard_expense_people() from public, anon, authenticated;

create trigger expenses_people before insert or update on public.expenses
  for each row execute function private.guard_expense_people();
