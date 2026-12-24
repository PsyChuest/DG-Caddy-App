-- DG Caddy: accounts, saved data, friends and live scorecards.
-- The app ships with only the publishable key, so everything here assumes the caller may be hostile:
--   * docs is the only table the app touches directly, and row level security limits it to its owner.
--   * Every other table has no grants at all. The app reaches them through the functions below,
--     and each function checks who is calling (auth.uid()) before it reads or writes.

create schema if not exists app;
revoke all on schema app from public;

-- ---------- tables ----------
create table public.profiles(
  user_id uuid primary key references auth.users on delete cascade,
  name text not null default 'Player' check (char_length(name) between 1 and 40),
  friend_code text not null unique,
  created_at timestamptz not null default now());

-- One row per disc, course, round, throw, chat, plus profile, bags and theme. Deleted rows stay as empty markers
-- so a second phone learns about the delete.
create sequence app.docs_rev;
create table public.docs(
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  id text not null check (char_length(id) between 1 and 80),
  data jsonb,
  deleted boolean not null default false,
  rev bigint not null default 0,
  primary key(user_id, id),
  check (deleted = (data is null)),
  check (data is null or pg_column_size(data) < 1000000));
create index docs_rev_idx on public.docs(user_id, rev);
create index docs_play_idx on public.docs(user_id) where data->>'kind' = 'play';

create table public.live_rounds(
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host uuid references auth.users on delete set null,
  course jsonb not null check (jsonb_typeof(course) = 'object' and pg_column_size(course) < 300000),
  holes int not null check (holes between 1 and 72),
  created_at timestamptz not null default now());
create table public.live_players(
  id uuid primary key,
  round_id uuid not null references public.live_rounds on delete cascade,
  user_id uuid references auth.users on delete set null,
  name text not null check (char_length(name) between 1 and 40),
  joined_at timestamptz not null default clock_timestamp(),
  unique(round_id, user_id));
create index live_players_user_idx on public.live_players(user_id);
create table public.live_scores(
  round_id uuid not null references public.live_rounds on delete cascade,
  player_id uuid not null references public.live_players on delete cascade,
  hole int not null check (hole between 1 and 72),
  strokes int not null check (strokes between 0 and 99),
  at timestamptz not null,
  primary key(player_id, hole));
create index live_scores_round_idx on public.live_scores(round_id);
create table public.live_invites(
  round_id uuid not null references public.live_rounds on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  from_id uuid not null references auth.users on delete cascade,
  primary key(round_id, user_id));
create index live_invites_user_idx on public.live_invites(user_id);

-- One row per pair, smaller id first.
create table public.friendships(
  a uuid not null references auth.users on delete cascade,
  b uuid not null references auth.users on delete cascade,
  asked_by uuid not null,
  accepted boolean not null default false,
  created_at timestamptz not null default now(),
  primary key(a, b), check (a < b), check (asked_by in (a, b)));
create index friendships_b_idx on public.friendships(b);

alter table public.profiles enable row level security;
alter table public.docs enable row level security;
alter table public.live_rounds enable row level security;
alter table public.live_players enable row level security;
alter table public.live_scores enable row level security;
alter table public.live_invites enable row level security;
alter table public.friendships enable row level security;

revoke all on public.profiles, public.docs, public.live_rounds, public.live_players, public.live_scores,
  public.live_invites, public.friendships from anon, authenticated;

grant select, insert, update on public.docs to authenticated;
create policy "own docs: read" on public.docs for select to authenticated using (user_id = (select auth.uid()));
create policy "own docs: add" on public.docs for insert to authenticated with check (user_id = (select auth.uid()));
create policy "own docs: change" on public.docs for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- rev only ever goes up for one person, in commit order (the lock), so a phone can ask "what changed since rev N".
create function app.docs_stamp() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 7));
  new.rev := nextval('app.docs_rev');
  return new;
end $$;
create trigger docs_stamp before insert or update on public.docs for each row execute function app.docs_stamp();

-- ---------- helpers (not callable from the app) ----------
create function app.code(n int) returns text language sql volatile set search_path = '' as $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + get_byte(uuid_send(gen_random_uuid()), 0) % 31, 1), '')
  from generate_series(1, n) i $$;
create function app.uid() returns uuid language plpgsql stable set search_path = '' as $$
declare u uuid := auth.uid();
begin
  if u is null then raise exception 'sign_in' using errcode = '28000'; end if;
  return u;
end $$;
create function app.clean(p text) returns text language sql immutable set search_path = '' as $$
  select coalesce(nullif(left(btrim(regexp_replace(p, '\s+', ' ', 'g')), 40), ''), 'Player') $$;
create function app.in_round(p_round uuid, p_user uuid) returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from public.live_players where round_id = p_round and user_id = p_user) $$;
create function app.are_friends(x uuid, y uuid) returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from public.friendships where a = least(x, y) and b = greatest(x, y) and accepted) $$;
-- Tells open phones "something changed, ask again". Carries no data. A realtime hiccup never blocks a score.
create function app.poke(p_topic text) returns void language plpgsql security definer set search_path = '' as $$
begin
  perform realtime.send('{}'::jsonb, 'poke', p_topic, true);
exception when others then null;
end $$;
create function app.state(p_round uuid, p_user uuid) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', r.id, 'code', r.code, 'holes', r.holes,
    'host', r.host = p_user,
    'me', (select id from public.live_players where round_id = r.id and user_id = p_user),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'guest', p.user_id is null) order by p.joined_at, p.id), '[]')
                from public.live_players p where p.round_id = r.id),
    'scores', (select coalesce(jsonb_agg(jsonb_build_array(s.player_id, s.hole, s.strokes)), '[]')
               from public.live_scores s where s.round_id = r.id))
  from public.live_rounds r where r.id = p_round $$;
create function app.member(p_round uuid) returns uuid language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if not app.in_round(p_round, u) then raise exception 'not_in_round'; end if;
  return u;
end $$;

-- ---------- account ----------
create function public.my_account(p_name text default null) returns jsonb language plpgsql security definer set search_path = '' as $$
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
  return jsonb_build_object('name', r.name, 'code', r.friend_code);
end $$;

create function public.delete_account() returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  delete from auth.users where id = u;
end $$;

-- ---------- live rounds ----------
create function public.live_start(p_course jsonb, p_holes int, p_name text, p_me uuid, p_guests jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); rid uuid; g jsonb;
begin
  delete from public.live_rounds where created_at < now() - interval '30 days';
  if (select count(*) from public.live_rounds where host = u and created_at > now() - interval '1 day') >= 30 then raise exception 'too_many'; end if;
  if jsonb_array_length(p_guests) > 19 then raise exception 'round_full'; end if;
  for i in 1..5 loop
    insert into public.live_rounds(code, host, course, holes) values (app.code(6), u, p_course, p_holes)
      on conflict (code) do nothing returning id into rid;
    exit when rid is not null;
  end loop;
  insert into public.live_players(id, round_id, user_id, name) values (p_me, rid, u, app.clean(p_name));
  for g in select * from jsonb_array_elements(p_guests) loop
    insert into public.live_players(id, round_id, name) values ((g->>'id')::uuid, rid, app.clean(g->>'name'));
  end loop;
  return app.state(rid, u);
end $$;

-- Only someone holding the code (or an invite) can look at a round they are not in, and only for a day.
create function app.find_round(p_code text) returns public.live_rounds language sql stable security definer set search_path = '' as $$
  select * from public.live_rounds
  where code = upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g')) and created_at > now() - interval '1 day' $$;
create function public.live_peek(p_code text) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid(); r public.live_rounds;
begin
  r := app.find_round(p_code);
  if r.id is null then return null; end if;
  return jsonb_build_object('code', r.code, 'course', r.course->'name', 'layout', r.course->'layout', 'holes', r.holes,
    'joined', app.in_round(r.id, u),
    'players', (select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'guest', p.user_id is null) order by p.joined_at, p.id)
                from public.live_players p where p.round_id = r.id));
end $$;
create function public.live_join(p_code text, p_name text, p_claim uuid default null) returns jsonb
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
  end if;
  delete from public.live_invites where round_id = r.id and user_id = u;
  return app.state(r.id, u) || jsonb_build_object('course', r.course);
end $$;

create function public.live_state(p_round uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  return app.state(p_round, app.member(p_round));
end $$;

-- p_scores: [{p: player, h: hole, s: strokes, age: ms since it was tapped}]. The latest tap wins, even if it was
-- made without signal and arrives late. Sending an age rather than a time means a phone's clock can be wrong.
create function public.live_score(p_round uuid, p_scores jsonb) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.member(p_round); n int;
begin
  if jsonb_array_length(p_scores) > 1500 then raise exception 'too_many'; end if;
  insert into public.live_scores as x (round_id, player_id, hole, strokes, at)
    select distinct on (pl.id, (e->>'h')::int) p_round, pl.id, (e->>'h')::int, (e->>'s')::int,
      now() - make_interval(secs => least(greatest(coalesce((e->>'age')::numeric, 0), 0), 172800000)::float8 / 1000)
    from jsonb_array_elements(p_scores) e
    join public.live_players pl on pl.id = (e->>'p')::uuid and pl.round_id = p_round
    join public.live_rounds r on r.id = p_round and (e->>'h')::int <= r.holes and r.created_at > now() - interval '2 days'
    order by pl.id, (e->>'h')::int, (e->>'age')::numeric
  on conflict (player_id, hole) do update set strokes = excluded.strokes, at = excluded.at where excluded.at >= x.at;
  get diagnostics n = row_count;
  if n > 0 then perform app.poke('round:' || p_round); end if;
  return app.state(p_round, u);
end $$;

create function public.live_add(p_round uuid, p_id uuid, p_name text) returns void language plpgsql security definer set search_path = '' as $$
begin
  perform app.member(p_round);
  perform 1 from public.live_rounds where id = p_round for update;
  if (select count(*) from public.live_players where round_id = p_round) >= 20 then raise exception 'round_full'; end if;
  insert into public.live_players(id, round_id, name) values (p_id, p_round, app.clean(p_name)) on conflict (id) do nothing;
  perform app.poke('round:' || p_round);
end $$;
-- Anyone in the round can take out a typed-in name. Only the host can take out a person with an account.
create function public.live_remove(p_round uuid, p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.member(p_round);
begin
  delete from public.live_players p using public.live_rounds r
    where p.id = p_id and p.round_id = p_round and r.id = p_round and (p.user_id is null or p.user_id = u or r.host = u);
  if found then perform app.poke('round:' || p_round); end if;
end $$;
create function public.live_leave(p_round uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  delete from public.live_players where round_id = p_round and user_id = u;
  if not exists(select 1 from public.live_players where round_id = p_round and user_id is not null) then
    delete from public.live_rounds where id = p_round;
  else perform app.poke('round:' || p_round); end if;
end $$;
create function public.live_invite(p_round uuid, p_friend uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.member(p_round);
begin
  if not app.are_friends(u, p_friend) then raise exception 'not_friends'; end if;
  if app.in_round(p_round, p_friend) then return; end if;
  insert into public.live_invites(round_id, user_id, from_id) values (p_round, p_friend, u) on conflict do nothing;
  perform app.poke('user:' || p_friend);
end $$;
create function public.live_decline(p_code text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  delete from public.live_invites i using public.live_rounds r where r.id = i.round_id and r.code = p_code and i.user_id = u;
end $$;

-- ---------- friends ----------
create function app.befriend(u uuid, f uuid) returns text language plpgsql security definer set search_path = '' as $$
declare x public.friendships;
begin
  if f = u then raise exception 'thats_you'; end if;
  if (select count(*) from public.friendships where asked_by = u and not accepted) >= 100 then raise exception 'too_many'; end if;
  insert into public.friendships(a, b, asked_by) values (least(u, f), greatest(u, f), u) on conflict do nothing;
  select * into x from public.friendships where a = least(u, f) and b = greatest(u, f) for update;
  if not x.accepted and x.asked_by = f then
    update public.friendships set accepted = true where a = x.a and b = x.b;
    x.accepted := true;
  end if;
  perform app.poke('user:' || f);
  return case when x.accepted then 'friends' else 'asked' end;
end $$;
create function public.friend_add(p_code text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); f public.profiles;
begin
  select * into f from public.profiles where friend_code = upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g'));
  if f.user_id is null then raise exception 'no_friend'; end if;
  return jsonb_build_object('name', f.name, 'status', app.befriend(u, f.user_id));
end $$;
-- Add someone from a live round you are both in.
create function public.friend_add_player(p_player uuid) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); p public.live_players;
begin
  select * into p from public.live_players where id = p_player;
  if p.user_id is null or not app.in_round(p.round_id, u) then raise exception 'no_friend'; end if;
  return jsonb_build_object('name', p.name, 'status', app.befriend(u, p.user_id));
end $$;
create function public.friend_answer(p_friend uuid, p_yes boolean) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if p_yes then update public.friendships set accepted = true where a = least(u, p_friend) and b = greatest(u, p_friend) and asked_by = p_friend;
  else delete from public.friendships where a = least(u, p_friend) and b = greatest(u, p_friend); end if;
  if found then perform app.poke('user:' || p_friend); end if;
end $$;

-- Everything the Friends card needs. A friend sees finished rounds as course, pars and that friend's own scores:
-- no card mates, GPS, notes or discs.
create function public.friends_home() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  return (with f as (
    select case when a = u then b else a end as id, accepted, asked_by from public.friendships where a = u or b = u)
  select jsonb_build_object(
    'friends', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name) order by lower(p.name)), '[]')
                from f join public.profiles p on p.user_id = f.id where f.accepted),
    'asks', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name)), '[]')
             from f join public.profiles p on p.user_id = f.id where not f.accepted and f.asked_by = f.id),
    'sent', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', p.name)), '[]')
             from f join public.profiles p on p.user_id = f.id where not f.accepted and f.asked_by = u),
    'invites', (select coalesce(jsonb_agg(jsonb_build_object('code', r.code, 'from', p.name, 'course', r.course->'name')), '[]')
                from public.live_invites i join public.live_rounds r on r.id = i.round_id join public.profiles p on p.user_id = i.from_id
                where i.user_id = u and r.created_at > now() - interval '12 hours'),
    'rounds', (select coalesce(jsonb_agg(jsonb_build_object('who', f.id, 'name', p.name, 'id', d.id, 'course', d.data->'course', 'layout', d.data->'layout',
                 'started', d.data->'started', 'pars', d.data->'pars', 'scores', jsonb_path_query_first(d.data, '$.players[*] ? (@.me == true).scores'))), '[]')
               from f join public.profiles p on p.user_id = f.id
               cross join lateral (select o.id, o.data from public.docs o where o.user_id = f.id and o.data->>'kind' = 'play' and o.data->'done' = 'true'
                 order by case when jsonb_typeof(o.data->'started') = 'number' then (o.data->>'started')::numeric end desc nulls last limit 5) d
               where f.accepted)));
end $$;

-- ---------- who may listen to pokes ----------
create function public.can_listen(p_topic text) returns boolean language sql stable security definer set search_path = '' as $$
  select p_topic = 'user:' || auth.uid()
    or exists(select 1 from public.live_players where user_id = auth.uid() and 'round:' || round_id = p_topic) $$;
create policy "listen to own rounds" on realtime.messages for select to authenticated
  using (extension = 'broadcast' and (select public.can_listen((select realtime.topic()))));

-- ---------- only signed-in people can call the functions; helpers stay private ----------
revoke execute on all functions in schema app from public, anon, authenticated;
revoke execute on function public.my_account, public.delete_account, public.live_start, public.live_peek, public.live_join,
  public.live_state, public.live_score, public.live_add, public.live_remove, public.live_leave, public.live_invite, public.live_decline,
  public.friend_add, public.friend_add_player, public.friend_answer, public.friends_home, public.can_listen from public, anon;
grant execute on function public.my_account, public.delete_account, public.live_start, public.live_peek, public.live_join,
  public.live_state, public.live_score, public.live_add, public.live_remove, public.live_leave, public.live_invite, public.live_decline,
  public.friend_add, public.friend_add_player, public.friend_answer, public.friends_home, public.can_listen to authenticated;
