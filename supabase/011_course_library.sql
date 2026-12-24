-- DG Caddy: the shared course library. Run after 010_only_me_card_mates.sql.
--   * Anyone can look courses up. Only signed-in players can add to them. The app never says who mapped what.
--   * Every player's marks for a hole are kept apart (course_maps) and the hole everyone sees is worked out from them:
--     the first map until three players have mapped it, then the median.
--   * Stars are the average of everyone's. Difficulty starts from players' votes, then follows the scores people shoot.
-- Like everything but docs, these tables have no grants: the app only reaches them through the functions below.

create table app.admins(user_id uuid primary key references auth.users on delete cascade);
create table public.courses(
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  city text not null default '' check (char_length(city) <= 80),
  layout text not null default '' check (char_length(layout) <= 80),
  holes int not null check (holes between 1 and 72),
  lat float8, lon float8,
  created_by uuid references auth.users on delete set null,
  created_at timestamptz not null default now(),
  hidden boolean not null default false,
  merged_into uuid references public.courses on delete set null,
  stats jsonb not null default '{}',
  stats_at timestamptz not null default '-infinity');
create index courses_place_idx on public.courses(lat, lon);
create index courses_by_idx on public.courses(created_by, created_at);
create index courses_merged_idx on public.courses(merged_into);
-- One player's marks for one hole. If they delete their account the marks stay, without their name on them.
create table public.course_maps(
  id bigint generated always as identity primary key,
  course_id uuid not null references public.courses on delete cascade,
  hole int not null check (hole between 1 and 72),
  user_id uuid references auth.users on delete set null,
  data jsonb not null check (pg_column_size(data) < 12000),
  created_at timestamptz not null default clock_timestamp(),
  unique(course_id, hole, user_id));
create index course_maps_user_idx on public.course_maps(user_id);
create table public.course_votes(
  course_id uuid not null references public.courses on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  stars int check (stars between 1 and 5),
  diff text check (diff in ('Easy', 'Moderate', 'Hard', 'Expert')),
  primary key(course_id, user_id));
create index course_votes_user_idx on public.course_votes(user_id);
alter table app.admins enable row level security;
alter table public.courses enable row level security;
alter table public.course_maps enable row level security;
alter table public.course_votes enable row level security;
revoke all on app.admins, public.courses, public.course_maps, public.course_votes from anon, authenticated;
-- Which saved courses are linked to a shared one (for the scores).
create index docs_lib_idx on public.docs((data->>'lib')) where data->>'kind' = 'course';

-- ---------- reading what a phone sends ----------
create function app.num(j jsonb) returns float8 language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(j) = 'number' then (j #>> '{}')::numeric::float8 end $$;
create function app.ft(a float8, b float8, c float8, d float8) returns float8 language sql immutable set search_path = '' as $$
  select sqrt(((a - c) * 364567) ^ 2 + ((b - d) * 364567 * cos(radians(a))) ^ 2) $$;
create function app.pt(j jsonb) returns jsonb language sql immutable set search_path = '' as $$
  select case when app.num(j->'lat') between -85 and 85 and app.num(j->'lon') between -180 and 180
    then jsonb_build_object('lat', round(app.num(j->'lat')::numeric, 7), 'lon', round(app.num(j->'lon')::numeric, 7))
      || case when j->>'side' in ('L', 'R') then jsonb_build_object('side', j->>'side') else '{}' end end $$;
create function app.pts(j jsonb, n int) returns jsonb language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(j) = 'array' then (select coalesce(jsonb_agg(p order by i) filter (where p is not null), '[]')
    from (select app.pt(e) p, i from jsonb_array_elements(j) with ordinality t(e, i) where i <= n) x) end $$;
create function app.line(p text, n int) returns text language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g')), n) $$;
create function app.hole(j jsonb) returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'par', case when app.num(j->'par') between 2 and 9 then round(app.num(j->'par')) end,
    'dist', case when app.num(j->'dist') between 20 and 3000 then round(app.num(j->'dist')) end,
    'elevFt', case when app.num(j->'elevFt') between -500 and 500 then round(app.num(j->'elevFt')) end,
    'tee', app.pt(j->'tee'), 'basket', app.pt(j->'basket'),
    'path', app.pts(j->'path', 20), 'mandos', app.pts(j->'mandos', 10), 'drops', app.pts(j->'drops', 10),
    'ob', case when jsonb_typeof(j->'ob') = 'array' then (select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'pts', app.pts(o->'pts', 60), 'zone', coalesce(o->'zone' = 'true', false), 'label', nullif(app.line(o->>'label', 40), ''))) order by i), '[]')
      from jsonb_array_elements(j->'ob') with ordinality t(o, i) where i <= 20 and jsonb_array_length(coalesce(app.pts(o->'pts', 60), '[]')) >= 2) end)) $$;

-- ---------- one hole out of many players' marks (arrays are in the order people mapped) ----------
create function app.mid_num(a float8[]) returns float8 language sql immutable set search_path = '' as $$
  select case when cardinality(a) < 3 then a[1] else (select percentile_cont(0.5) within group (order by v) from unnest(a) v) end $$;
-- Marks more than 100 ft from the rest are probably another pin position, so they are counted ("far") and left out.
create function app.mid_point(a jsonb) returns jsonb language sql immutable set search_path = '' as $$
  with p as (select app.num(e->'lat') lat, app.num(e->'lon') lon, i from jsonb_array_elements(a) with ordinality t(e, i)),
  best as (select x.i, x.lat, x.lon from p x join p y on app.ft(x.lat, x.lon, y.lat, y.lon) <= 100 group by x.i, x.lat, x.lon order by count(*) desc, x.i limit 1),
  near as (select p.* from best join p on app.ft(best.lat, best.lon, p.lat, p.lon) <= 100)
  select case when jsonb_array_length(a) = 0 then null when jsonb_array_length(a) < 3 then jsonb_build_object('p', a->0, 'far', 0)
    else (select jsonb_build_object('p', jsonb_build_object('lat', round((percentile_cont(0.5) within group (order by lat))::numeric, 7),
      'lon', round((percentile_cont(0.5) within group (order by lon))::numeric, 7)), 'far', jsonb_array_length(a) - count(*)) from near) end $$;
-- Shapes have no middle: once three players have drawn, the most common number of lines wins, and the first map that has it.
create function app.mid_shape(a jsonb) returns jsonb language sql immutable set search_path = '' as $$
  with s as (select e, i, jsonb_array_length(e) n, count(*) over () k from jsonb_array_elements(a) with ordinality t(e, i)),
  m as (select n from s group by n order by count(*) desc, min(i) limit 1)
  select e from s, m where s.k < 3 or s.n = m.n order by i limit 1 $$;
create function app.course_holes(p_id uuid) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_agg(coalesce(x.o, '{}') order by g.i) from public.courses c cross join generate_series(1, c.holes) g(i)
  left join lateral (
    select jsonb_strip_nulls(jsonb_build_object('n', count(*),
        'par', round(app.mid_num(array_agg(app.num(data->'par')) filter (where data ? 'par'))),
        'dist', round(app.mid_num(array_agg(app.num(data->'dist')) filter (where data ? 'dist'))),
        'elevFt', round(app.mid_num(array_agg(app.num(data->'elevFt')) filter (where data ? 'elevFt'))),
        'tee', app.mid_point(jsonb_agg(data->'tee') filter (where data ? 'tee'))->'p',
        'basket', app.mid_point(jsonb_agg(data->'basket') filter (where data ? 'basket'))->'p',
        'pins', nullif(app.mid_point(jsonb_agg(data->'basket') filter (where data ? 'basket'))->'far', '0'),
        'path', app.mid_shape(jsonb_agg(data->'path') filter (where data ? 'path')),
        'mandos', app.mid_shape(jsonb_agg(data->'mandos') filter (where data ? 'mandos')),
        'drops', app.mid_shape(jsonb_agg(data->'drops') filter (where data ? 'drops')),
        'ob', app.mid_shape(jsonb_agg(data->'ob') filter (where data ? 'ob')))) o
    from (select data from public.course_maps m where m.course_id = c.id and m.hole = g.i order by m.created_at, m.id) q
    having count(*) > 0) x on true
  where c.id = p_id $$;

-- ---------- difficulty from scores ----------
create function app.diff_adj(p text) returns float8 language sql immutable set search_path = '' as $$
  select case p when 'Easy' then -.05 when 'Hard' then .1 when 'Expert' then .2 else 0 end::float8 $$;
-- Strokes per 18 against the app's "5.0" line (holeExp in the app). Null for team rounds, rounds left out of stats,
-- rounds marked only me, and rounds under 9 holes. p_flat leaves the course's own difficulty out.
create function app.play_x(d jsonb, p_flat boolean) returns float8 language sql immutable set search_path = '' as $$
  select case when d->'done' = 'true' and coalesce(d->'teams', 'false') <> 'true' and coalesce(d->'noStats', 'false') <> 'true' and coalesce(d->>'vis', '') <> 'me' then (
    select case when count(*) >= 9 then sum(s - case when ft > 0 then least(1.75 + ft / 500, par + .2) else par - 12.0 / 18 end
        - case when p_flat then 0 else app.diff_adj(d->>'diff') end) * 18 / count(*) - 12 end
    from (select app.num(v) s, coalesce(nullif(app.num(d->'pars'->(i::int - 1)), 0), 3) par, app.num(d->'dists'->(i::int - 1)) ft
      from jsonb_array_elements(case when jsonb_typeof(jsonb_path_query_first(d, '$.players[*] ? (@.me == true).scores')) = 'array'
        then jsonb_path_query_first(d, '$.players[*] ? (@.me == true).scores') else '[]' end) with ordinality t(v, i)) h
    where s between 1 and 30) end $$;
-- Each player counts once, however often they play. A player only says something about how hard a course is when they
-- have rounds elsewhere to compare with. Scores take over from votes slowly, and never before three such players.
create function app.course_stats(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare v record; s record; base float8; adj float8;
begin
  select round(avg(stars), 1) stars, count(stars) n, count(diff) dn,
      (array['Easy', 'Moderate', 'Hard', 'Expert'])[percentile_disc(0.5) within group (order by array_position(array['Easy', 'Moderate', 'Hard', 'Expert'], diff))] diff
    into v from public.course_votes where course_id = p_id;
  with here as (
    select p.user_id, app.play_x(p.data, true) x, p.id from public.docs k
      join public.docs p on p.user_id = k.user_id and p.data->>'kind' = 'play' and p.data->>'courseId' = k.data->>'id'
    where k.data->>'kind' = 'course' and k.data->>'lib' = p_id::text),
  mine as (select user_id, count(*) n, percentile_cont(0.5) within group (order by x) x from here where x is not null group by user_id),
  away as (select m.user_id, percentile_cont(0.5) within group (order by y.x) x from mine m
      join public.docs p on p.user_id = m.user_id and p.data->>'kind' = 'play' and not exists(select 1 from here h where h.user_id = p.user_id and h.id = p.id)
      cross join lateral (select app.play_x(p.data, false) x) y where y.x is not null group by m.user_id having count(*) >= 2)
  select coalesce(sum(m.n), 0) rounds, count(*) players, count(a.x) judges, avg(least(greatest((m.x - a.x) / 18, -.3), .5)) delta
    into s from mine m left join away a using (user_id);
  base := app.diff_adj(v.diff);
  if s.judges >= 3 then adj := least(greatest((s.delta * s.judges + base * 2) / (s.judges + 2), -.15), .3); end if;
  update public.courses set stats_at = now(), stats = jsonb_strip_nulls(jsonb_build_object(
      'stars', v.stars, 'starsN', nullif(v.n, 0), 'rounds', nullif(s.rounds, 0), 'players', nullif(s.players, 0), 'adj', round(adj::numeric, 3), 'fromScores', nullif(adj is not null, false),
      'diff', case when adj is null then v.diff when adj < -.025 then 'Easy' when adj <= .05 then 'Moderate' when adj <= .15 then 'Hard' else 'Expert' end))
    where id = p_id;
end $$;

-- ---------- looking courses up (signed in or not) ----------
create function app.course_card(c public.courses) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', c.id, 'name', c.name, 'city', c.city, 'layout', c.layout, 'nholes', c.holes, 'lat', c.lat, 'lon', c.lon, 'stats', c.stats,
    'mapped', (select count(distinct hole) from public.course_maps where course_id = c.id and data ? 'tee' and data ? 'basket'),
    'isNew', c.created_at > now() - interval '14 days') $$;
create function public.lib_search(p_q text default '', p_lat float8 default null, p_lon float8 default null) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(app.course_card(x.c) order by x.o), '[]') from (
    select c, row_number() over (order by app.ft(c.lat, c.lon, p_lat, p_lon) nulls last, lower(c.name), c.id) o
    from public.courses c, (select lower(app.line(p_q, 60)) q) t
    where not c.hidden and c.merged_into is null
      and case when q <> '' then strpos(lower(c.name || ' ' || c.city || ' ' || c.layout), q) > 0
        else c.lat between p_lat - 1 and p_lat + 1 and app.ft(c.lat, c.lon, p_lat, p_lon) < 60 * 5280 end
    order by o limit 40) x $$;
-- Follows merges, so a phone holding a duplicate's id moves over to the course that was kept.
create function app.course_of(p_id uuid) returns public.courses language sql stable security definer set search_path = '' as $$
  select k from public.courses c join public.courses k on k.id = coalesce(c.merged_into, c.id) where c.id = p_id $$;
create function public.lib_get(p_id uuid) returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.courses := app.course_of(p_id); ad boolean := exists(select 1 from app.admins where user_id = auth.uid());
begin
  if c.id is null or (c.hidden and not ad) then return null; end if;
  if auth.uid() is not null and c.stats_at < now() - interval '10 minutes' then
    perform app.course_stats(c.id);
    c := app.course_of(c.id);
  end if;
  return app.course_card(c) || jsonb_build_object('holes', app.course_holes(c.id), 'hidden', c.hidden, 'admin', ad);
end $$;

-- ---------- adding to courses ----------
create function app.plain(p text) returns text language sql immutable set search_path = '' as $$
  select regexp_replace(regexp_replace(lower(coalesce(p, '')), '\m(disc|golf|course|dgc|park|the|at)\M', '', 'g'), '[^a-z0-9]+', '', 'g') $$;
-- "Is it one of these?": anything within half a mile, or a matching name in the same town or within 25 miles.
create function public.lib_similar(p_name text, p_city text default '', p_lat float8 default null, p_lon float8 default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare n text := app.plain(app.line(p_name, 80)); t text := app.plain(split_part(app.line(p_city, 80), ',', 1));
begin
  perform app.uid();
  return (select coalesce(jsonb_agg(app.course_card(x.c)), '[]') from (
    select c from public.courses c, lateral (select app.ft(c.lat, c.lon, p_lat, p_lon) d, app.plain(c.name) m) k
    where not c.hidden and c.merged_into is null and (d < 2640
      or (n <> '' and m <> '' and (strpos(m, n) > 0 or strpos(n, m) > 0)
        and case when d is not null then d < 25 * 5280 else t = '' or c.city = '' or app.plain(split_part(c.city, ',', 1)) = t end))
    order by d nulls last limit 6) x);
end $$;
create function app.put_maps(u uuid, p_id uuid, p_holes jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare e jsonb; h int; d jsonb; c public.courses; p jsonb;
begin
  select * into c from public.courses where id = p_id for update;
  if jsonb_typeof(p_holes) is distinct from 'array' or jsonb_array_length(p_holes) > 72 then return; end if;
  for e in select * from jsonb_array_elements(p_holes) loop
    h := app.num(e->'h')::int; d := app.hole(e->'d');
    if h is null or h < 1 or h > c.holes then continue; end if;
    p := coalesce(d->'tee', d->'basket');
    if p is not null then
      if c.lat is null then
        c.lat := app.num(p->'lat'); c.lon := app.num(p->'lon');
        update public.courses set lat = c.lat, lon = c.lon where id = c.id;
      end if;
      -- A mark miles away is a mistake (or mapping from the couch).
      if app.ft(c.lat, c.lon, app.num(p->'lat'), app.num(p->'lon')) > 3 * 5280 then raise exception 'too_far'; end if;
    end if;
    if d->'tee' is not null and d->'basket' is not null
      and app.ft(app.num(d->'tee'->'lat'), app.num(d->'tee'->'lon'), app.num(d->'basket'->'lat'), app.num(d->'basket'->'lon')) > 3000 then raise exception 'too_far'; end if;
    if d = '{}' then delete from public.course_maps where course_id = p_id and hole = h and user_id = u;
    else insert into public.course_maps(course_id, hole, user_id, data) values (p_id, h, u, d)
      on conflict (course_id, hole, user_id) do update set data = excluded.data; end if;
  end loop;
end $$;
create function app.put_vote(u uuid, p_id uuid, p_stars int, p_diff text) returns void language plpgsql security definer set search_path = '' as $$
begin
  p_stars := case when p_stars between 1 and 5 then p_stars end;
  p_diff := case when p_diff in ('Easy', 'Moderate', 'Hard', 'Expert') then p_diff end;
  if p_stars is null and p_diff is null then delete from public.course_votes where course_id = p_id and user_id = u;
  else insert into public.course_votes(course_id, user_id, stars, diff) values (p_id, u, p_stars, p_diff)
    on conflict (course_id, user_id) do update set stars = excluded.stars, diff = excluded.diff; end if;
end $$;
-- p_holes: [{h: hole number, d: this player's marks for it}]. An empty d takes their marks back.
create function public.lib_put(p_id uuid, p_holes jsonb default '[]', p_stars int default null, p_diff text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); c public.courses := app.course_of(p_id);
begin
  if c.id is null or c.hidden then return null; end if;
  perform app.put_maps(u, c.id, p_holes);
  perform app.put_vote(u, c.id, p_stars, p_diff);
  perform app.course_stats(c.id);
  return public.lib_get(c.id);
end $$;
create function public.lib_new(p_name text, p_city text, p_layout text, p_n int, p_lat float8 default null, p_lon float8 default null,
  p_holes jsonb default '[]', p_stars int default null, p_diff text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); cid uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(u::text, 11));
  if (select count(*) from public.courses where created_by = u and created_at > now() - interval '1 day') >= 10 then raise exception 'too_many'; end if;
  insert into public.courses(name, city, layout, holes, lat, lon, created_by)
    values (app.line(p_name, 80), app.line(p_city, 80), app.line(p_layout, 80), p_n,
      case when p_lat between -85 and 85 and p_lon between -180 and 180 then p_lat end, case when p_lat between -85 and 85 and p_lon between -180 and 180 then p_lon end, u)
    returning id into cid;
  return public.lib_put(cid, p_holes, p_stars, p_diff);
end $$;

-- ---------- keeping it tidy (people in app.admins only) ----------
create function public.lib_admin(p_id uuid, p_do text, p_into uuid default null) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if not exists(select 1 from app.admins where user_id = u) then raise exception 'not_allowed'; end if;
  if p_do in ('hide', 'show') then update public.courses set hidden = p_do = 'hide' where id = p_id;
  elsif p_do = 'merge' then
    if p_id = p_into or not exists(select 1 from public.courses a join public.courses b on b.id = p_into and b.holes = a.holes and b.merged_into is null and not b.hidden
      where a.id = p_id and a.merged_into is null) then raise exception 'no_merge'; end if;
    insert into public.course_maps(course_id, hole, user_id, data, created_at) select p_into, hole, user_id, data, created_at from public.course_maps where course_id = p_id
      on conflict (course_id, hole, user_id) do nothing;
    insert into public.course_votes(course_id, user_id, stars, diff) select p_into, user_id, stars, diff from public.course_votes where course_id = p_id on conflict do nothing;
    update public.courses set merged_into = p_into where id = p_id or merged_into = p_id;
    perform app.course_stats(p_into);
  end if;
end $$;

-- ---------- friends' pages: round ratings use the same course difficulty the friend's phone does ----------
create or replace function public.friend_profile(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if not app.are_friends(u, p_id) then raise exception 'no_player'; end if;
  return app.card(u, p_id) || jsonb_build_object(
    'discs', (select count(*) from public.docs where user_id = p_id and data->>'kind' = 'disc'),
    'rounds', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'courseId', d.data->'courseId', 'course', d.data->'course', 'layout', d.data->'layout', 'teams', d.data->'teams', 'noStats', d.data->'noStats',
        'started', d.data->'started', 'updated', d.data->'updated', 'pars', d.data->'pars', 'dists', d.data->'dists', 'diff', d.data->'diff',
        'scores', jsonb_path_query_first(d.data, '$.players[*] ? (@.me == true).scores'))), '[]')
      from (select o.id, o.data from public.docs o where o.user_id = p_id and o.data->>'kind' = 'play' and o.data->'done' = 'true' and app.shows(u, o.data)
            order by case when jsonb_typeof(o.data->'started') = 'number' then (o.data->>'started')::numeric end desc nulls last limit 300) d),
    'courses', (select coalesce(jsonb_agg(jsonb_build_object('id', c.data->'id', 'diff', c.data->'diff', 'adj', c.data->'com'->'adj',
        'dists', jsonb_path_query_array(c.data, '$.holes[*].dist'))), '[]')
      from public.docs c where c.user_id = p_id and c.data->>'kind' = 'course'
        and exists(select 1 from public.docs o where o.user_id = p_id and o.data->>'kind' = 'play' and o.data->'done' = 'true' and app.shows(u, o.data) and o.data->>'courseId' = c.data->>'id')));
end $$;

revoke execute on all functions in schema app from public, anon, authenticated;
revoke execute on function public.lib_search, public.lib_get, public.lib_similar, public.lib_put, public.lib_new, public.lib_admin from public, anon, authenticated;
grant execute on function public.lib_search, public.lib_get to anon, authenticated;
grant execute on function public.lib_similar, public.lib_put, public.lib_new, public.lib_admin to authenticated;
