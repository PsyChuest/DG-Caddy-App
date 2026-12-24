-- DG Caddy: player pages, usernames, and rounds without codes. Run after 003_friends_playing.sql.
-- Every friend request starts on the player's page. People are found by a username they pick, matched exactly.
-- Live rounds are joined by invite (friends list or username) or from a player's QR code.
-- Before two people are friends, the page holds only photo, name, bio and rating. Rounds and "playing now" come from
-- friends_home, which only ever returns them for accepted friends.

-- The rating used to be saved only when someone opened their QR code.
alter table public.profiles add column rating numeric check (rating between 1 and 10);
update public.profiles p set rating = c.rating from public.player_codes c where c.user_id = p.user_id;

create function public.set_rating(p_rating numeric) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  update public.profiles set rating = case when p_rating is not null then least(greatest(p_rating, 1), 10) end where user_id = u;
end $$;

-- Usernames. Until someone picks one, their old friend code still finds them.
alter table public.profiles add column username text unique check (username ~ '^[a-z0-9_]{3,20}$');

-- Usernames can be guessed, so each account gets 30 searches, username invites and name checks an hour.
create table app.lookups(user_id uuid not null references auth.users on delete cascade, at timestamptz not null default clock_timestamp());
create index lookups_idx on app.lookups(user_id, at);
alter table app.lookups enable row level security;
-- Callers must return "not found" as a normal answer: an exception would undo the count.
create function app.count_lookup(u uuid) returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from app.lookups where user_id = u and at < now() - interval '1 hour';
  if (select count(*) from app.lookups where user_id = u) >= 30 then raise exception 'slow_down'; end if;
  insert into app.lookups(user_id) values (u);
end $$;

create function app.find_player(p_name text) returns uuid language sql stable security definer set search_path = '' as $$
  select user_id from public.profiles
  where username = lower(regexp_replace(p_name, '[@[:space:]]', '', 'g'))
     or (username is null and friend_code = upper(regexp_replace(p_name, '[^A-Za-z0-9]', '', 'g')))
  order by username nulls last limit 1 $$;

create function public.set_username(p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); n text := lower(regexp_replace(p_name, '[@[:space:]]', '', 'g'));
begin
  if n !~ '^[a-z0-9_]{3,20}$' then return jsonb_build_object('error', 'bad_username'); end if;
  perform app.count_lookup(u);
  -- Not someone's working friend code either, or it would hide them.
  if n in ('admin', 'support', 'jarvis', 'dgcaddy', 'dg_caddy')
     or exists(select 1 from public.profiles where user_id <> u and (username = n or (username is null and friend_code = upper(n))))
  then return jsonb_build_object('error', 'username_taken'); end if;
  begin
    update public.profiles set username = n where user_id = u;
  exception when unique_violation then return jsonb_build_object('error', 'username_taken'); end;
  return jsonb_build_object('username', n);
end $$;

-- Same as before, plus the username.
create or replace function public.my_account(p_name text default null) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); r public.profiles;
begin
  select * into r from public.profiles where user_id = u;
  if not found then
    for i in 1..5 loop
      insert into public.profiles(user_id, name, friend_code) values (u, app.clean(p_name), app.code(8)) on conflict do nothing;
      select * into r from public.profiles where user_id = u;
      exit when found;
    end loop;
  elsif nullif(btrim(p_name), '') is not null and app.clean(p_name) <> r.name then
    update public.profiles set name = app.clean(p_name) where user_id = u returning * into r;
  end if;
  return jsonb_build_object('name', r.name, 'code', r.friend_code, 'username', r.username);
end $$;

-- What u may see of o. The username is for friends, and the id is only included once one of them has asked the other.
create function app.card(u uuid, o uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; f public.friendships; p public.profiles;
begin
  select data into d from public.docs where user_id = o and id = 'profile';
  select * into p from public.profiles where user_id = o;
  select * into f from public.friendships where a = least(u, o) and b = greatest(u, o);
  return jsonb_build_object('name', p.name, 'photo', d->'photo', 'bio', d->'bio', 'rating', p.rating,
    'username', case when f.accepted then p.username end,
    'id', case when f.a is not null then o end,
    'status', case when u = o then 'you' when f.accepted then 'friends' when f.asked_by = u then 'asked' when f.asked_by = o then 'asks' else 'none' end);
end $$;

-- The page of a friend, or of someone with an open request between you. Nobody else can be looked up by id.
create function public.player_page(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if not exists(select 1 from public.friendships where a = least(u, p_id) and b = greatest(u, p_id)) then raise exception 'no_player'; end if;
  return app.card(u, p_id);
end $$;

-- The page behind a username, before asking. Null when nobody has it.
create function public.player_find(p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); o uuid;
begin
  perform app.count_lookup(u);
  o := app.find_player(p_name);
  return case when o is not null then app.card(u, o) end;
end $$;
create function public.friend_ask(p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); o uuid;
begin
  perform app.count_lookup(u);
  o := app.find_player(p_name);
  if o is null then return jsonb_build_object('status', 'missing'); end if;
  return jsonb_build_object('status', app.befriend(u, o));
end $$;
-- Phones that have not updated yet still add by code, until that person picks a username.
create or replace function public.friend_add(p_code text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); f public.profiles;
begin
  select * into f from public.profiles where username is null and friend_code = upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g'));
  if f.user_id is null then raise exception 'no_friend'; end if;
  return jsonb_build_object('name', f.name, 'status', app.befriend(u, f.user_id));
end $$;

-- Same as before, on the shared card.
create or replace function public.qr_scan(p_token text) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid(); o uuid := app.qr_owner(p_token);
begin
  return app.card(u, o) || jsonb_build_object(
    'round', (select jsonb_build_object('code', r.code, 'course', r.course->'name', 'joined', app.in_round(r.id, u),
                'players', (select count(*) from public.live_players where round_id = r.id))
              from public.live_players p join public.live_rounds r on r.id = p.round_id
              where p.user_id = o and not p.done and r.created_at > now() - interval '12 hours'
              order by r.created_at desc limit 1));
end $$;

-- Opening your QR code still saves your rating.
create or replace function public.my_qr(p_rating numeric default null) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); c public.player_codes;
begin
  perform public.set_rating(p_rating);
  insert into public.player_codes as x (user_id, token, expires_at)
    values (u, app.code(16), now() + interval '15 minutes')
  on conflict (user_id) do update set
    token = case when x.expires_at < now() + interval '5 minutes' then excluded.token else x.token end,
    expires_at = case when x.expires_at < now() + interval '5 minutes' then excluded.expires_at else x.expires_at end
  returning * into c;
  return jsonb_build_object('token', c.token, 'left', extract(epoch from c.expires_at - now())::int);
end $$;

-- ---------- rounds without codes ----------
-- The round's code is now only a long secret that travels inside invites and QR scans. Rounds already running keep theirs.
create or replace function public.live_start(p_course jsonb, p_holes int, p_name text, p_me uuid, p_guests jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); rid uuid; g jsonb;
begin
  delete from public.live_rounds where created_at < now() - interval '30 days';
  if (select count(*) from public.live_rounds where host = u and created_at > now() - interval '1 day') >= 30 then raise exception 'too_many'; end if;
  if jsonb_array_length(p_guests) > 19 then raise exception 'round_full'; end if;
  for i in 1..5 loop
    insert into public.live_rounds(code, host, course, holes) values (app.code(20), u, p_course, p_holes)
      on conflict (code) do nothing returning id into rid;
    exit when rid is not null;
  end loop;
  insert into public.live_players(id, round_id, user_id, name) values (p_me, rid, u, app.clean(p_name));
  for g in select * from jsonb_array_elements(p_guests) loop
    insert into public.live_players(id, round_id, name) values ((g->>'id')::uuid, rid, app.clean(g->>'name'));
  end loop;
  return app.state(rid, u);
end $$;

-- "Not now" sticks: nobody can invite the same person to the same round twice.
alter table public.live_invites add column declined boolean not null default false;
create or replace function public.live_decline(p_code text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  update public.live_invites i set declined = true from public.live_rounds r where r.id = i.round_id and r.code = p_code and i.user_id = u;
end $$;

-- Invite someone who is not a friend, by exact username.
create function public.live_invite_name(p_round uuid, p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.member(p_round); o uuid;
begin
  perform app.count_lookup(u);
  o := app.find_player(p_name);
  if o is null then return jsonb_build_object('status', 'missing'); end if;
  if o = u then return jsonb_build_object('status', 'you'); end if;
  if app.in_round(p_round, o) then return jsonb_build_object('status', 'in'); end if;
  insert into public.live_invites(round_id, user_id, from_id) values (p_round, o, u) on conflict do nothing;
  perform app.poke('user:' || o);
  return jsonb_build_object('status', 'invited', 'name', (select name from public.profiles where user_id = o));
end $$;

-- Same as before, but invites say who sent them and leave out declined ones.
create or replace function public.friends_home() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  return (with f as (
    select case when a = u then b else a end as id, accepted, asked_by from public.friendships where a = u or b = u)
  select jsonb_build_object(
    'friends', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name) order by lower(p.name)), '[]')
                from f join public.profiles p on p.user_id = f.id where f.accepted),
    'live', (select coalesce(jsonb_agg(f.id), '[]') from f where f.accepted and exists(
              select 1 from public.live_players lp join public.live_rounds r on r.id = lp.round_id
              where lp.user_id = f.id and not lp.done and r.created_at > now() - interval '12 hours'
                and greatest(r.created_at, (select max(s.at) from public.live_scores s where s.round_id = r.id)) > now() - interval '2 hours')),
    'asks', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name)), '[]')
             from f join public.profiles p on p.user_id = f.id where not f.accepted and f.asked_by = f.id),
    'sent', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name)), '[]')
             from f join public.profiles p on p.user_id = f.id where not f.accepted and f.asked_by = u),
    'invites', (select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'from', p.name, 'user', p.username, 'friend', app.are_friends(u, i.from_id),
                  'course', r.course->'name')), '[]')
                from public.live_invites i join public.live_rounds r on r.id = i.round_id join public.profiles p on p.user_id = i.from_id
                where i.user_id = u and not i.declined and r.created_at > now() - interval '12 hours'),
    'rounds', (select coalesce(jsonb_agg(jsonb_build_object('who', f.id, 'name', p.name, 'id', d.id, 'course', d.data->'course', 'layout', d.data->'layout',
                 'started', d.data->'started', 'pars', d.data->'pars', 'scores', jsonb_path_query_first(d.data, '$.players[*] ? (@.me == true).scores'))), '[]')
               from f join public.profiles p on p.user_id = f.id
               cross join lateral (select o.id, o.data from public.docs o where o.user_id = f.id and o.data->>'kind' = 'play' and o.data->'done' = 'true'
                 order by case when jsonb_typeof(o.data->'started') = 'number' then (o.data->>'started')::numeric end desc nulls last limit 5) d
               where f.accepted)));
end $$;

revoke execute on all functions in schema app from public, anon, authenticated;
revoke execute on function public.set_rating, public.player_page, public.player_find, public.friend_ask, public.set_username, public.live_invite_name from public, anon;
grant execute on function public.set_rating, public.player_page, public.player_find, public.friend_ask, public.set_username, public.live_invite_name to authenticated;
