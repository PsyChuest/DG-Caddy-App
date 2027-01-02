-- DG Caddy: plan a round ahead of time, invite friends, and see it on a calendar. Run after 011_course_library.sql.
-- Only the person who planned it and the friends they invited can see a plan: course, time, pace, who is invited and their answers.
-- The start is kept as an exact moment plus the planner's time zone, so everyone reads the same clock time.
create table public.plans(
  id uuid primary key default gen_random_uuid(),
  host uuid not null references auth.users on delete cascade,
  course text not null check (char_length(course) between 1 and 80),
  city text not null default '' check (char_length(city) <= 80),
  layout text not null default '' check (char_length(layout) <= 80),
  lib uuid,
  holes int not null check (holes between 1 and 72),
  pace int not null check (pace between 1 and 30),
  starts timestamptz not null,
  tz text not null check (char_length(tz) between 1 and 64),
  cancelled boolean not null default false,
  created_at timestamptz not null default now());
create index plans_host_idx on public.plans(host, starts);
-- answer: null while waiting, then yes or no. moved: the course or start changed after they were asked, so they are asked again.
create table public.plan_people(
  plan_id uuid not null references public.plans on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  answer boolean,
  moved boolean not null default false,
  primary key(plan_id, user_id));
create index plan_people_user_idx on public.plan_people(user_id);
alter table public.plans enable row level security;
alter table public.plan_people enable row level security;
revoke all on public.plans, public.plan_people from public, anon, authenticated;

create function app.poke_plan(p_id uuid) returns void language sql security definer set search_path = '' as $$
  select app.poke('user:' || user_id) from public.plan_people where plan_id = p_id $$;

-- New plan (p_id null) or a change to your own. p_friends is the whole guest list: anyone left out is uninvited.
create function public.plan_save(p_id uuid, p_course text, p_city text, p_layout text, p_lib uuid, p_holes int, p_pace int, p_starts timestamptz, p_tz text, p_friends uuid[])
returns uuid language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); o public.plans; pid uuid := p_id; f uuid[] := array(select distinct x from unnest(p_friends) x where x is not null and x <> u); gone uuid[]; g uuid;
  nm text := left(btrim(regexp_replace(p_course, '\s+', ' ', 'g')), 80); ct text := left(btrim(coalesce(p_city, '')), 80); ly text := left(btrim(coalesce(p_layout, '')), 80);
begin
  if cardinality(f) > 19 then raise exception 'round_full'; end if;
  if coalesce(p_starts < now() - interval '5 minutes' or p_starts > now() + interval '400 days', true) then raise exception 'bad_time'; end if;
  if pid is null then
    perform pg_advisory_xact_lock(hashtextextended(u::text, 13));
    delete from public.plans where host = u and starts < now() - interval '60 days';
    if (select count(*) from public.plans where host = u and created_at > now() - interval '1 day') >= 30 then raise exception 'too_many'; end if;
    insert into public.plans(host, course, city, layout, lib, holes, pace, starts, tz) values (u, nm, ct, ly, p_lib, p_holes, p_pace, p_starts, p_tz) returning id into pid;
  else
    select * into o from public.plans where id = pid and host = u and not cancelled for update;
    if not found then raise exception 'no_plan'; end if;
    update public.plans set course = nm, city = ct, layout = ly, lib = p_lib, holes = p_holes, pace = p_pace, starts = p_starts, tz = p_tz where id = pid;
    if (o.course, o.layout, date_trunc('minute', o.starts)) is distinct from (nm, ly, date_trunc('minute', p_starts)) then
      update public.plan_people set answer = null, moved = true where plan_id = pid and answer is distinct from false;
    end if;
    with d as (delete from public.plan_people where plan_id = pid and user_id <> all(f) returning user_id) select array_agg(user_id) into gone from d;
  end if;
  foreach g in array f loop
    if exists(select 1 from public.plan_people where plan_id = pid and user_id = g) then continue; end if;
    if not app.are_friends(u, g) then raise exception 'not_friends'; end if;
    insert into public.plan_people(plan_id, user_id) values (pid, g);
  end loop;
  perform app.poke_plan(pid);
  perform app.poke('user:' || x) from unnest(gone) x;
  return pid;
end $$;

create function public.plan_answer(p_id uuid, p_yes boolean) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid(); h uuid;
begin
  if p_yes is null then raise exception 'no_plan'; end if;
  update public.plan_people pp set answer = p_yes, moved = false from public.plans p
    where p.id = p_id and pp.plan_id = p.id and pp.user_id = u and (not p.cancelled or not p_yes) returning p.host into h;
  if h is null then raise exception 'no_plan'; end if;
  perform app.poke('user:' || h);
  perform app.poke_plan(p_id);
end $$;

-- Called off: guests keep seeing it as cancelled, so nobody drives out for nothing. With no guests it is just removed.
create function public.plan_cancel(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  delete from public.plans where id = p_id and host = u and not exists(select 1 from public.plan_people where plan_id = p_id and answer is distinct from false);
  if found then return; end if;
  update public.plans set cancelled = true where id = p_id and host = u;
  if not found then raise exception 'no_plan'; end if;
  perform app.poke_plan(p_id);
end $$;

-- Your plans from the last 30 days on. Guests see names and answers, not account ids. An unanswered invite from someone who is no longer a friend is hidden.
create function public.plans_home() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare u uuid := app.uid();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'mine', p.host = u, 'host', h.name, 'course', p.course, 'city', p.city, 'layout', p.layout, 'lib', p.lib,
      'holes', p.holes, 'pace', p.pace, 'at', floor(extract(epoch from p.starts) * 1000), 'tz', p.tz, 'off', p.cancelled, 'answer', m.answer, 'moved', coalesce(m.moved, false),
      'people', (select coalesce(jsonb_agg(jsonb_build_object('name', n.name, 'a', x.answer, 'me', x.user_id = u) || case when p.host = u then jsonb_build_object('id', x.user_id) else '{}' end order by lower(n.name)), '[]')
                 from public.plan_people x join public.profiles n on n.user_id = x.user_id where x.plan_id = p.id)) order by p.starts), '[]')
    from public.plans p join public.profiles h on h.user_id = p.host left join public.plan_people m on m.plan_id = p.id and m.user_id = u
    where p.starts > now() - interval '30 days'
      and ((p.host = u and not p.cancelled) or (m.user_id is not null and (m.answer or (m.answer is null and app.are_friends(u, p.host)) or (not m.answer and not p.cancelled)))));
end $$;

revoke execute on all functions in schema app from public, anon, authenticated;
revoke execute on function public.plan_save, public.plan_answer, public.plan_cancel, public.plans_home from public, anon;
grant execute on function public.plan_save, public.plan_answer, public.plan_cancel, public.plans_home to authenticated;
