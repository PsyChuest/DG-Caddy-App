-- DG Caddy: shows accepted friends who is in a live round right now. Run after 002_player_codes.sql.
-- Only that they are playing, never where. It stops when they end the round, or 2 hours after the last score.
-- Same function as in schema.sql, plus 'live'. "create or replace" keeps its permissions.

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
