-- DG Caddy: a friend's page looks like your own profile. Run after 005_username_changes.sql.
-- Only for accepted friends: the small card, how many discs they have, and their finished rounds with their own scores.
-- Never sent: card mates, GPS (throws, tees, steps), city, hole notes, course ratings, the discs themselves, or chats.
-- Hole lengths and difficulty come along because the round ratings are worked out from them.
create function public.friend_profile(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  if not app.are_friends(u, p_id) then raise exception 'no_player'; end if;
  return app.card(u, p_id) || jsonb_build_object(
    'discs', (select count(*) from public.docs where user_id = p_id and data->>'kind' = 'disc'),
    'rounds', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'courseId', d.data->'courseId', 'course', d.data->'course', 'layout', d.data->'layout',
        'started', d.data->'started', 'updated', d.data->'updated', 'pars', d.data->'pars', 'dists', d.data->'dists', 'diff', d.data->'diff',
        'scores', jsonb_path_query_first(d.data, '$.players[*] ? (@.me == true).scores'))), '[]')
      from (select o.id, o.data from public.docs o where o.user_id = p_id and o.data->>'kind' = 'play' and o.data->'done' = 'true'
            order by case when jsonb_typeof(o.data->'started') = 'number' then (o.data->>'started')::numeric end desc nulls last limit 300) d),
    'courses', (select coalesce(jsonb_agg(jsonb_build_object('id', c.data->'id', 'diff', c.data->'diff',
        'dists', jsonb_path_query_array(c.data, '$.holes[*].dist'))), '[]')
      from public.docs c where c.user_id = p_id and c.data->>'kind' = 'course'
        and exists(select 1 from public.docs o where o.user_id = p_id and o.data->>'kind' = 'play' and o.data->'done' = 'true' and o.data->>'courseId' = c.data->>'id')));
end $$;
revoke execute on function public.friend_profile from public, anon;
grant execute on function public.friend_profile to authenticated;
