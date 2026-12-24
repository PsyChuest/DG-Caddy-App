-- DG Caddy: a course's average score rates 5.0 (Edgar, Dec 24). Run after 011_course_library.sql.
-- "adj" moves the app's 5.0 line for the course, in strokes per hole, to where its players average. Every player counts once.
-- It starts at three players and holds in full from ten, so the first few cannot swing everyone's rating.
-- The Easy to Expert label stays a separate question: how players score here compared with elsewhere.
create function app.play_vp(d jsonb) returns float8 language sql immutable set search_path = '' as $$
  select case when app.play_x(d, true) is not null then (
    select case when count(*) = count(*) filter (where s between 1 and 30 and par > 0) then sum(s - par) end
    from (select app.num(p) par, app.num(jsonb_path_query_first(d, '$.players[*] ? (@.me == true).scores')->(i::int - 1)) s
      from jsonb_array_elements(d->'pars') with ordinality t(p, i)) h) end $$;
create or replace function app.course_stats(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare v record; s record; base float8; hard float8; adj float8; w float8;
begin
  select round(avg(stars), 1) stars, count(stars) n,
      (array['Easy', 'Moderate', 'Hard', 'Expert'])[percentile_disc(0.5) within group (order by array_position(array['Easy', 'Moderate', 'Hard', 'Expert'], diff))] diff
    into v from public.course_votes where course_id = p_id;
  with here as (
    select p.user_id, app.play_x(p.data, true) x, app.play_vp(p.data) vp, p.id from public.docs k
      join public.docs p on p.user_id = k.user_id and p.data->>'kind' = 'play' and p.data->>'courseId' = k.data->>'id'
    where k.data->>'kind' = 'course' and k.data->>'lib' = p_id::text),
  mine as (select user_id, count(*) n, avg(x) x, avg(vp) vp from here where x is not null group by user_id),
  away as (select m.user_id, avg(y.x) x from mine m
      join public.docs p on p.user_id = m.user_id and p.data->>'kind' = 'play' and not exists(select 1 from here h where h.user_id = p.user_id and h.id = p.id)
      cross join lateral (select app.play_x(p.data, false) x) y where y.x is not null group by m.user_id having count(*) >= 2)
  select coalesce(sum(m.n), 0) rounds, count(*) players, avg(m.x) x, count(m.vp) vps, avg(m.vp) vp,
      count(a.x) judges, avg(least(greatest((m.x - a.x) / 18, -.3), .5)) delta
    into s from mine m left join away a using (user_id);
  base := app.diff_adj(v.diff);
  if s.players >= 3 then
    w := least(1, s.players / 10.0);
    adj := least(greatest(w * s.x / 18 + (1 - w) * base, -.7), 1.5);
  end if;
  if s.judges >= 3 then hard := (s.delta * s.judges + base * 2) / (s.judges + 2); end if;
  update public.courses set stats_at = now(), stats = jsonb_strip_nulls(jsonb_build_object(
      'stars', v.stars, 'starsN', nullif(v.n, 0), 'rounds', nullif(s.rounds, 0), 'players', nullif(s.players, 0),
      'avg', case when s.vps >= 3 then round(s.vp::numeric, 1) end, 'adj', round(adj::numeric, 4), 'fromScores', nullif(hard is not null, false),
      'diff', case when hard is null then v.diff when hard < -.025 then 'Easy' when hard <= .05 then 'Moderate' when hard <= .15 then 'Hard' else 'Expert' end))
    where id = p_id;
end $$;
update public.courses set stats_at = '-infinity';
revoke execute on function app.play_vp, app.course_stats from public, anon, authenticated;
