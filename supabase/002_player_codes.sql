-- DG Caddy: player QR codes. Run after schema.sql.
-- A QR code holds a random token that stops working after 15 minutes, so a photo of someone's screen is soon useless.
-- While it works, a signed-in player who scans it sees that person's photo, name, bio and rating, can ask to be friends,
-- and gets the code of the live round that person is playing, which any player in a round can already share.

create table public.player_codes(
  user_id uuid primary key references auth.users on delete cascade,
  token text not null unique,
  rating numeric check (rating between 1 and 10),
  expires_at timestamptz not null);
alter table public.player_codes enable row level security;
revoke all on public.player_codes from anon, authenticated;

-- Set when someone ends the round on their phone, so their QR code stops offering it.
alter table public.live_players add column done boolean not null default false;

create function public.my_qr(p_rating numeric default null) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); c public.player_codes;
begin
  insert into public.player_codes as x (user_id, token, rating, expires_at)
    values (u, app.code(16), case when p_rating is not null then least(greatest(p_rating, 1), 10) end, now() + interval '15 minutes')
  on conflict (user_id) do update set rating = excluded.rating,
    token = case when x.expires_at < now() + interval '5 minutes' then excluded.token else x.token end,
    expires_at = case when x.expires_at < now() + interval '5 minutes' then excluded.expires_at else x.expires_at end
  returning * into c;
  return jsonb_build_object('token', c.token, 'left', extract(epoch from c.expires_at - now())::int);
end $$;

create function app.qr_owner(p_token text) returns uuid language plpgsql stable security definer set search_path = '' as $$
declare o uuid;
begin
  select user_id into o from public.player_codes where token = p_token and expires_at > now();
  if o is null then raise exception 'old_qr'; end if;
  return o;
end $$;

create function public.qr_scan(p_token text) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid(); o uuid := app.qr_owner(p_token); d jsonb; f public.friendships;
begin
  select data into d from public.docs where user_id = o and id = 'profile';
  select * into f from public.friendships where a = least(u, o) and b = greatest(u, o);
  return jsonb_build_object(
    'name', (select name from public.profiles where user_id = o),
    'photo', d->'photo', 'bio', d->'bio',
    'rating', (select rating from public.player_codes where user_id = o),
    'status', case when u = o then 'you' when f.accepted then 'friends' when f.asked_by = u then 'asked' when f.asked_by = o then 'asks' else 'none' end,
    'round', (select jsonb_build_object('code', r.code, 'course', r.course->'name', 'joined', app.in_round(r.id, u),
                'players', (select count(*) from public.live_players where round_id = r.id))
              from public.live_players p join public.live_rounds r on r.id = p.round_id
              where p.user_id = o and not p.done and r.created_at > now() - interval '12 hours'
              order by r.created_at desc limit 1));
end $$;

create function public.friend_add_qr(p_token text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); o uuid := app.qr_owner(p_token);
begin
  return jsonb_build_object('name', (select name from public.profiles where user_id = o), 'status', app.befriend(u, o));
end $$;

create function public.live_done(p_round uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  update public.live_players set done = true where round_id = p_round and user_id = u;
end $$;

-- Same as before, plus: coming back to a round you ended opens it again.
create or replace function public.live_join(p_code text, p_name text, p_claim uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); r public.live_rounds;
begin
  r := app.find_round(p_code);
  if r.id is null then raise exception 'no_round'; end if;
  perform 1 from public.live_rounds where id = r.id for update;
  if not app.in_round(r.id, u) then
    if p_claim is not null then
      update public.live_players set user_id = u, name = app.clean(p_name) where id = p_claim and round_id = r.id and user_id is null;
      if not found then raise exception 'spot_taken'; end if;
    else
      if (select count(*) from public.live_players where round_id = r.id) >= 20 then raise exception 'round_full'; end if;
      insert into public.live_players(id, round_id, user_id, name) values (gen_random_uuid(), r.id, u, app.clean(p_name));
    end if;
    perform app.poke('round:' || r.id);
  else
    update public.live_players set done = false where round_id = r.id and user_id = u and done;
  end if;
  delete from public.live_invites where round_id = r.id and user_id = u;
  return app.state(r.id, u) || jsonb_build_object('course', r.course);
end $$;

revoke execute on all functions in schema app from public, anon, authenticated;
revoke execute on function public.my_qr, public.qr_scan, public.friend_add_qr, public.live_done from public, anon;
grant execute on function public.my_qr, public.qr_scan, public.friend_add_qr, public.live_done to authenticated;
