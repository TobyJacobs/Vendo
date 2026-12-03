-- RSVPs: the person who booked shares an invite link; their guests reply without an account, and the venue knows
-- how many people are coming.
--
-- Who sees what:
--   * Anyone with the link sees the event (occasion, date, time, venue, the host's message) and can reply.
--     The link's token is 32 random hex characters, so it can't be guessed.
--   * The host (the guest who made the booking) sees every reply: names, emails, numbers, dietary needs.
--   * The venue sees only the totals and dietary needs, never names or emails.
-- Guests change their reply with an edit key their browser keeps.

create table public.invites (
  id               uuid primary key default gen_random_uuid(),
  booking_id       uuid not null unique references public.bookings (id) on delete cascade,
  token            text not null unique default replace(gen_random_uuid()::text, '-', ''),
  host_name        text not null check (char_length(host_name) between 1 and 80),
  message          text check (message is null or char_length(message) <= 600),
  reply_by         date,
  plus_ones        smallint not null default 0 check (plus_ones between 0 and 10),  -- extra people one reply may bring
  closed           boolean not null default false,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create table public.rsvps (
  id          uuid primary key default gen_random_uuid(),
  invite_id   uuid not null references public.invites (id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 80),
  email       text check (email is null or char_length(email) <= 200),
  attending   text not null check (attending in ('yes', 'maybe', 'no')),
  party_size  smallint not null default 1 check (party_size between 0 and 11),
  dietary     text check (dietary is null or char_length(dietary) <= 200),
  note        text check (note is null or char_length(note) <= 300),
  edit_key    text not null default replace(gen_random_uuid()::text, '-', ''),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index rsvps_invite_idx on public.rsvps (invite_id);

alter table public.invites enable row level security;
alter table public.rsvps enable row level security;
-- Read only, and only the host and admins. Everything else goes through the functions below.
create policy "Hosts see their invites" on public.invites for select to authenticated
  using (exists (select 1 from public.bookings b where b.id = booking_id and b.guest_id = auth.uid()));
create policy "Admins see invites" on public.invites for select to authenticated using (public.is_admin());
-- No one reads rsvps directly: hosts use invite_replies() below, which leaves out each guest's private edit key.

-- The host creates or updates the invite for one of their bookings.
create or replace function public.save_invite(p_booking uuid, p_host_name text, p_message text, p_reply_by date,
                                              p_plus_ones int, p_closed boolean default false)
returns public.invites
language plpgsql security definer set search_path = '' as $$
declare
  inv public.invites;
begin
  if not exists (select 1 from public.bookings b where b.id = p_booking and b.guest_id = auth.uid()
                  and b.status in ('requested', 'confirmed')) then
    raise exception 'RSVP_BOOKING: You can only invite guests to your own upcoming booking.';
  end if;
  insert into public.invites (booking_id, host_name, message, reply_by, plus_ones, closed)
  values (p_booking, left(trim(p_host_name), 80), nullif(left(trim(coalesce(p_message, '')), 600), ''), p_reply_by,
          least(10, greatest(0, coalesce(p_plus_ones, 0))), coalesce(p_closed, false))
  on conflict (booking_id) do update set
    host_name = excluded.host_name, message = excluded.message, reply_by = excluded.reply_by,
    plus_ones = excluded.plus_ones, closed = excluded.closed, updated_at = now()
  returning * into inv;
  return inv;
end $$;
grant execute on function public.save_invite(uuid, text, text, date, int, boolean) to authenticated;

-- What the invite page shows. No names or contact details of anyone.
create or replace function public.get_invite(p_token text)
returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'host_name', i.host_name, 'message', i.message, 'reply_by', i.reply_by, 'plus_ones', i.plus_ones,
    'closed', i.closed or b.status not in ('requested', 'confirmed')
              or b.event_date < (now() at time zone 'Europe/London')::date
              or (i.reply_by is not null and i.reply_by < (now() at time zone 'Europe/London')::date),
    'event_label', b.event_label, 'event_date', b.event_date, 'start_time', b.start_time, 'hours', b.hours,
    'venue_name', v.name, 'venue_place', v.place, 'venue_slug', v.slug,
    'coming', (select coalesce(sum(r.party_size), 0) from public.rsvps r where r.invite_id = i.id and r.attending = 'yes'))
  from public.invites i
  join public.bookings b on b.id = i.booking_id
  join public.venues v on v.id = b.venue_id
  where i.token = p_token
$$;
grant execute on function public.get_invite(text) to anon, authenticated;

-- A guest replies, or changes their reply with the edit key they were given.
create or replace function public.submit_rsvp(p_token text, p_name text, p_email text, p_attending text, p_party int,
                                              p_dietary text, p_note text, p_edit_key text default null)
returns json
language plpgsql security definer set search_path = '' as $$
declare
  inv public.invites;
  b public.bookings;
  r public.rsvps;
  party int;
begin
  select * into inv from public.invites where token = p_token;
  if not found then raise exception 'RSVP_GONE: This invitation link isn''t valid.'; end if;
  select * into b from public.bookings where id = inv.booking_id;
  if inv.closed or b.status not in ('requested', 'confirmed') or b.event_date < (now() at time zone 'Europe/London')::date
     or (inv.reply_by is not null and inv.reply_by < (now() at time zone 'Europe/London')::date) then
    raise exception 'RSVP_CLOSED: Replies to this invitation have closed.';
  end if;
  if p_attending not in ('yes', 'maybe', 'no') then raise exception 'RSVP_INPUT: Say whether you can come.'; end if;
  if char_length(trim(coalesce(p_name, ''))) = 0 then raise exception 'RSVP_INPUT: Add your name.'; end if;
  party := case when p_attending = 'no' then 0 else least(1 + inv.plus_ones, greatest(1, coalesce(p_party, 1))) end;

  if p_edit_key is not null then
    update public.rsvps set name = left(trim(p_name), 80), email = nullif(left(trim(coalesce(p_email, '')), 200), ''),
           attending = p_attending, party_size = party, dietary = nullif(left(trim(coalesce(p_dietary, '')), 200), ''),
           note = nullif(left(trim(coalesce(p_note, '')), 300), ''), updated_at = now()
     where invite_id = inv.id and edit_key = p_edit_key
    returning * into r;
  end if;
  if r.id is null then
    if (select count(*) from public.rsvps where invite_id = inv.id) >= 500 then
      raise exception 'RSVP_FULL: This invitation has had too many replies. Ask the host.';
    end if;
    insert into public.rsvps (invite_id, name, email, attending, party_size, dietary, note)
    values (inv.id, left(trim(p_name), 80), nullif(left(trim(coalesce(p_email, '')), 200), ''), p_attending, party,
            nullif(left(trim(coalesce(p_dietary, '')), 200), ''), nullif(left(trim(coalesce(p_note, '')), 300), ''))
    returning * into r;
  end if;
  return json_build_object('id', r.id, 'edit_key', r.edit_key, 'attending', r.attending, 'party_size', r.party_size);
end $$;
grant execute on function public.submit_rsvp(text, text, text, text, int, text, text, text) to anon, authenticated;

-- A guest reopens their own reply on the same device.
create or replace function public.get_my_rsvp(p_token text, p_edit_key text)
returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object('name', r.name, 'email', r.email, 'attending', r.attending, 'party_size', r.party_size,
                           'dietary', r.dietary, 'note', r.note)
  from public.rsvps r join public.invites i on i.id = r.invite_id
  where i.token = p_token and r.edit_key = p_edit_key
$$;
grant execute on function public.get_my_rsvp(text, text) to anon, authenticated;

-- The host's list of replies for one of their bookings (no edit keys).
create or replace function public.invite_replies(p_booking uuid)
returns table (id uuid, name text, email text, attending text, party_size int, dietary text, note text, updated_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select r.id, r.name, r.email, r.attending, r.party_size::int, r.dietary, r.note, r.updated_at
  from public.rsvps r
  join public.invites i on i.id = r.invite_id
  join public.bookings b on b.id = i.booking_id
  where b.id = p_booking and (b.guest_id = auth.uid() or public.is_admin())
  order by case r.attending when 'yes' then 0 when 'maybe' then 1 else 2 end, r.updated_at desc
$$;
grant execute on function public.invite_replies(uuid) to authenticated;

-- Headcounts for a venue's upcoming events: numbers and dietary needs only, never names.
create or replace function public.venue_headcounts(p_venue uuid)
returns table (booking_id uuid, event_date date, start_time time, event_label text, booked_guests int,
               replies int, coming int, maybe int, not_coming int, dietary text[])
language sql stable security definer set search_path = '' as $$
  select b.id, b.event_date, b.start_time, b.event_label, b.guests,
         count(r.id)::int,
         coalesce(sum(r.party_size) filter (where r.attending = 'yes'), 0)::int,
         coalesce(sum(r.party_size) filter (where r.attending = 'maybe'), 0)::int,
         count(r.id) filter (where r.attending = 'no')::int,
         coalesce(array_agg(r.dietary) filter (where r.dietary is not null and r.attending <> 'no'), '{}')
  from public.bookings b
  join public.invites i on i.booking_id = b.id
  left join public.rsvps r on r.invite_id = i.id
  where b.venue_id = p_venue and (public.owns_venue(p_venue) or public.is_admin())
    and b.status in ('requested', 'confirmed') and b.event_date >= (now() at time zone 'Europe/London')::date
  group by b.id
  order by b.event_date, b.start_time
$$;
grant execute on function public.venue_headcounts(uuid) to authenticated;
