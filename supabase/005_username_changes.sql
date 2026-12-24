-- DG Caddy: a username can be changed once every three months. Run after 004_player_pages.sql.
-- The first pick is not a change, so a typo can be fixed right away.
alter table public.profiles add column username_changed_at timestamptz;

create or replace function public.set_username(p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); r public.profiles; n text := lower(regexp_replace(p_name, '[@[:space:]]', '', 'g'));
begin
  if n !~ '^[a-z0-9_]{3,20}$' then return jsonb_build_object('error', 'bad_username'); end if;
  select * into r from public.profiles where user_id = u for update;
  if r.username = n then return jsonb_build_object('username', n); end if;
  if r.username_changed_at > now() - interval '3 months' then
    return jsonb_build_object('error', 'too_soon', 'next', r.username_changed_at + interval '3 months');
  end if;
  perform app.count_lookup(u);
  -- Not someone's working friend code either, or it would hide them.
  if n in ('admin', 'support', 'jarvis', 'dgcaddy', 'dg_caddy')
     or exists(select 1 from public.profiles where user_id <> u and (username = n or (username is null and friend_code = upper(n))))
  then return jsonb_build_object('error', 'username_taken'); end if;
  begin
    update public.profiles set username = n, username_changed_at = case when r.username is not null then now() end where user_id = u;
  exception when unique_violation then return jsonb_build_object('error', 'username_taken'); end;
  return jsonb_build_object('username', n);
end $$;

-- Same as before, plus the date the username can change again, when there is a wait.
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
  return jsonb_build_object('name', r.name, 'code', r.friend_code, 'username', r.username,
    'username_next', case when r.username_changed_at > now() - interval '3 months' then r.username_changed_at + interval '3 months' end);
end $$;
