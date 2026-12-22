-- 16. 교회 릴레이 기도 권한(교회 관리자가 권한 준 성도도 열 수 있어요) + 교회 전체 기도 제목 내보내기. 여러 번 실행해도 괜찮아요.
alter table public.church_members add column if not exists can_relay boolean not null default false;

create or replace function public.pt_church_relay(c text) returns boolean language sql stable security definer set search_path = public as $$
  select pt_church_admin(c) or exists (select 1 from church_members where church_id = c and user_id = auth.uid() and status = 'ok' and can_relay)
$$;

-- 교회 목록에 "내가 릴레이를 열 수 있는지"와, 관리자에게는 성도 명단(권한 표시)을 함께 보여요
create or replace view public.v_churches as
  select c.id, c.name, c.place, c.pastor, c.logo, c.links, c.status, c.created_at,
    pt_in_church(c.id) as mine,
    exists (select 1 from church_members m where m.church_id = c.id and m.user_id = auth.uid() and m.status = 'wait') as asked,
    pt_church_admin(c.id) as owner,
    (select count(*) from church_members m where m.church_id = c.id and m.status = 'ok')::int as members,
    case when pt_church_admin(c.id) then coalesce((select json_agg(json_build_object('u', m.user_id, 'n', pt_name(m.user_id), 'at', m.joined_at) order by m.joined_at)
      from church_members m where m.church_id = c.id and m.status = 'wait'), '[]'::json) else '[]'::json end as requests,
    case when exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자')) then c.req_role || ' · ' || pt_name(c.owner_id) else '' end as req_by,
    pt_church_relay(c.id) as can_relay,
    case when pt_church_admin(c.id) then coalesce((select json_agg(json_build_object('u', m.user_id, 'n', pt_name(m.user_id), 'relay', m.can_relay) order by pt_name(m.user_id))
      from church_members m where m.church_id = c.id and m.status = 'ok' and m.user_id <> coalesce(c.owner_id, '00000000-0000-0000-0000-000000000000'::uuid)), '[]'::json) else '[]'::json end as people
  from churches c
  where auth.uid() is not null and (c.status = 'ok' or c.owner_id = auth.uid() or exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자')));


create or replace function public.church_relay_grant(p_church text, p_user uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not pt_church_admin(p_church) then raise exception '교회 관리자만 권한을 줄 수 있어요'; end if;
  update church_members set can_relay = coalesce(p_on, false) where church_id = p_church and user_id = p_user and status = 'ok';
  if not found then raise exception '이 교회에 등록된 성도가 아니에요'; end if;
end $$;

create or replace function public.church_relay_create(p_id uuid, p_church text, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not pt_church_relay(p_church) then raise exception '교회 관리자에게 릴레이 권한을 받은 분만 열 수 있어요'; end if;
  insert into relays (id, room_id, church_id, by_name, title, descr, start_day, days, created_by)
    values (coalesce(p_id, gen_random_uuid()), null, p_church, coalesce(nullif(p_by, ''), '우리 교회'), p_title, coalesce(p_descr, ''), coalesce(p_start, current_date), p_days, u)
    on conflict (id) do nothing;
end $$;

-- 교회 릴레이는 교회 관리자와, 그 릴레이를 연 사람이 고치거나 지울 수 있어요
create or replace function public.relay_delete(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from relays l where l.id = p_id and (
    (l.room_id is null and l.church_id is null and pt_can('릴레이'))
    or (l.church_id is not null and (pt_church_admin(l.church_id) or (l.created_by = auth.uid() and pt_church_relay(l.church_id))))
    or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid()));
end $$;

create or replace function public.relay_update(p_id uuid, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare l relays;
begin
  select * into l from relays where id = p_id;
  if l.id is null then raise exception '릴레이를 찾을 수 없어요'; end if;
  if not ((l.room_id is null and l.church_id is null and pt_can('릴레이'))
       or (l.church_id is not null and (pt_church_admin(l.church_id) or (l.created_by = auth.uid() and pt_church_relay(l.church_id))))
       or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid())) then
    raise exception '고칠 권한이 없어요'; end if;
  update relays set by_name = coalesce(nullif(p_by, ''), by_name), title = coalesce(nullif(p_title, ''), title), descr = coalesce(p_descr, descr),
    start_day = coalesce(p_start, start_day), days = coalesce(p_days, days) where id = p_id;
  delete from relay_slots where relay_id = p_id and (day < coalesce(p_start, l.start_day) or day > coalesce(p_start, l.start_day) + coalesce(p_days, l.days) - 1);
end $$;

-- 릴레이 목록에 "내가 연 릴레이인지" 표시를 더해요
create or replace view public.v_relays as
  select l.id, l.room_id, l.by_name, l.title, l.descr, l.start_day, l.days, l.created_at,
    coalesce((select json_object_agg(d.day, d.slots) from (
      select s.day::text as day, json_object_agg(s.slot, json_build_object('n', pt_name(s.user_id), 'me', s.user_id = auth.uid())) as slots
      from relay_slots s where s.relay_id = l.id group by s.day) d), '{}'::json) as slots,
    l.church_id,
    l.created_by = auth.uid() as mine
  from relays l
  where auth.uid() is not null and (l.room_id is null or pt_in_room(l.room_id)) and (l.church_id is null or pt_in_church(l.church_id));

grant select on public.v_churches, public.v_relays to authenticated;
revoke all on public.v_churches, public.v_relays from anon;
revoke all on function public.church_relay_grant(text, uuid, boolean) from public, anon;
grant execute on function public.church_relay_grant(text, uuid, boolean) to authenticated;
revoke all on function public.pt_church_relay(text) from public, anon;
grant execute on function public.pt_church_relay(text) to authenticated;

-- 교회 전체 기도 제목 카톡으로 내보내기: 교회 관리자는 교회에 속한 모든 소그룹방의 지금 기도 제목을 모아 받아요
-- (응답받은 제목, 숨김 기간이 지난 제목, 신고로 가려진 제목은 빠져요)
create or replace function public.church_export(p_church text) returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not pt_church_admin(p_church) then raise exception '교회 관리자만 내보낼 수 있어요'; end if;
  return coalesce((select json_agg(json_build_object('room', r.name, 'author', p.author_name, 'title', p.title, 'urgent', p.urgent, 'at', p.created_at) order by r.name, p.created_at desc)
    from posts p join rooms r on r.id = p.room_id
    where r.church_id = p_church and p.board = 'pray' and not p.answered and p.reports < 3
      and (p.hide_after is null or p.created_at + make_interval(days => p.hide_after) > now())), '[]'::json);
end $$;
revoke all on function public.church_export(text) from public, anon;
grant execute on function public.church_export(text) to authenticated;
