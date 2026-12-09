
-- 교회·모임방 기능을 서버에 연결해요. 여러 번 실행해도 괜찮아요.
-- 그동안 폰에만 저장되던 6가지: 모임방 공지, 이번 주 기도 제목 요청, 교회 릴레이 기도,
-- 간증 "우리 교회에만", 교회 정보와 교회 모임방 소속, 모임방 "오늘 함께 기도" 체크.

-- ===================== 교회 =====================
create table if not exists public.churches (
  id text primary key default ('c' || replace(gen_random_uuid()::text, '-', '')),
  name text not null check (char_length(name) between 1 and 60),
  place text not null default '',
  pastor text not null default '',
  logo text not null default '' check (char_length(logo) < 200000),
  links jsonb not null default '{}'::jsonb,
  status text not null default 'wait' check (status in ('ok', 'wait')),
  is_default boolean not null default false,
  owner_id uuid references auth.users(id) on delete set null,
  req_role text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.church_members (
  church_id text not null references public.churches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'wait' check (status in ('ok', 'wait')),
  joined_at timestamptz not null default now(),
  primary key (church_id, user_id)
);
alter table public.churches enable row level security;
alter table public.church_members enable row level security;
revoke all on public.churches, public.church_members from anon, authenticated;

-- 지금 앱의 교회(세상의빛 교회)를 처음 교회로 넣고, 지금 회원은 모두 이 교회 성도로 넣어요.
insert into public.churches (id, name, logo, status, is_default, owner_id)
  values ('c1', '세상의빛 교회', 'church-logo0.webp', 'ok', true, (select user_id from public.staff where role = '최고 관리자' order by user_id limit 1))
  on conflict (id) do nothing;
insert into public.church_members (church_id, user_id, status)
  select 'c1', p.id, 'ok' from public.profiles p on conflict do nothing;

-- 새로 가입한 성도는 기본 교회에 들어가요
create or replace function public.pt_join_default_church() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into church_members (church_id, user_id, status) select c.id, new.id, 'ok' from churches c where c.is_default on conflict do nothing;
  return new;
end $$;
drop trigger if exists pt_join_default_church on public.profiles;
create trigger pt_join_default_church after insert on public.profiles for each row execute function public.pt_join_default_church();

create or replace function public.pt_in_church(c text) returns boolean language sql stable security definer set search_path = public as $$
  select c is not null and exists (select 1 from church_members where church_id = c and user_id = auth.uid() and status = 'ok')
$$;
-- 교회 관리자: 교회를 개설한 성도, 그리고 앱 최고 관리자·운영자
create or replace function public.pt_church_admin(c text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from churches where id = c and owner_id = auth.uid())
      or exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자'))
$$;

-- 교회 목록: 확인된 교회는 모두에게, 확인 중인 교회는 신청한 사람과 운영자에게만 보여요
create or replace view public.v_churches as
  select c.id, c.name, c.place, c.pastor, c.logo, c.links, c.status, c.created_at,
    pt_in_church(c.id) as mine,
    exists (select 1 from church_members m where m.church_id = c.id and m.user_id = auth.uid() and m.status = 'wait') as asked,
    pt_church_admin(c.id) as owner,
    (select count(*) from church_members m where m.church_id = c.id and m.status = 'ok')::int as members,
    case when pt_church_admin(c.id) then coalesce((select json_agg(json_build_object('u', m.user_id, 'n', pt_name(m.user_id), 'at', m.joined_at) order by m.joined_at)
      from church_members m where m.church_id = c.id and m.status = 'wait'), '[]'::json) else '[]'::json end as requests,
    case when exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자')) then c.req_role || ' · ' || pt_name(c.owner_id) else '' end as req_by
  from churches c
  where auth.uid() is not null and (c.status = 'ok' or c.owner_id = auth.uid() or exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자')));

create or replace function public.church_request(p_name text, p_place text, p_pastor text, p_role text, p_logo text, p_links jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); cid text;
begin
  if coalesce(trim(p_name), '') = '' then raise exception '교회 이름을 적어 주세요'; end if;
  if (select count(*) from churches where owner_id = u and status = 'wait') >= 3 then raise exception '확인 중인 신청이 이미 있어요'; end if;
  insert into churches (name, place, pastor, logo, links, req_role, owner_id)
    values (trim(p_name), coalesce(p_place, ''), coalesce(p_pastor, ''), coalesce(p_logo, ''), coalesce(p_links, '{}'::jsonb), coalesce(p_role, ''), u) returning id into cid;
  insert into church_members (church_id, user_id, status) values (cid, u, 'ok') on conflict do nothing;
  return cid;
end $$;

create or replace function public.church_decide(p_id text, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from staff where user_id = auth.uid() and role in ('최고 관리자', '운영자')) then raise exception '운영자만 확인할 수 있어요'; end if;
  if p_ok then update churches set status = 'ok' where id = p_id;
  else delete from churches where id = p_id and status = 'wait'; end if;
end $$;

create or replace function public.church_update(p_id text, p_name text, p_place text, p_pastor text, p_logo text, p_links jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not pt_church_admin(p_id) then raise exception '교회 관리자만 고칠 수 있어요'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception '교회 이름을 적어 주세요'; end if;
  update churches set name = trim(p_name), place = coalesce(p_place, ''), pastor = coalesce(p_pastor, ''), logo = coalesce(p_logo, ''), links = coalesce(p_links, '{}'::jsonb) where id = p_id;
end $$;

create or replace function public.church_join(p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from churches where id = p_id and status = 'ok') then raise exception '교회를 찾을 수 없어요'; end if;
  insert into church_members (church_id, user_id, status) values (p_id, u, 'wait') on conflict do nothing;
end $$;

create or replace function public.church_member_decide(p_id text, p_user uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not pt_church_admin(p_id) then raise exception '교회 관리자만 수락할 수 있어요'; end if;
  if p_ok then update church_members set status = 'ok' where church_id = p_id and user_id = p_user;
  else delete from church_members where church_id = p_id and user_id = p_user and status = 'wait'; end if;
end $$;

-- ===================== 모임방: 교회 소속, 공지, 기도 제목 요청, 오늘 함께 기도 =====================
alter table public.rooms add column if not exists church_id text references public.churches(id) on delete set null;
alter table public.rooms add column if not exists ask_at timestamptz;
-- 교회 구분 기능 전에 교회에서 만든 방
update public.rooms set church_id = 'c1' where church_id is null and replace(name, ' ', '') in ('최민경소그룹', '예배중보기도팀');

create table if not exists public.room_notices (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  text text not null check (char_length(text) between 1 and 300),
  created_at timestamptz not null default now()
);
create table if not exists public.room_ask_ok (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  ask_at timestamptz not null,
  primary key (room_id, user_id)
);
create table if not exists public.room_pray (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null,
  primary key (room_id, user_id, day)
);
alter table public.room_notices enable row level security;
alter table public.room_ask_ok enable row level security;
alter table public.room_pray enable row level security;
revoke all on public.room_notices, public.room_ask_ok, public.room_pray from anon, authenticated;

-- 내가 들어간 모임방 (앞의 칸은 그대로 두고 뒤에 칸을 더했어요)
create or replace view public.v_rooms as
  select r.id, r.name, r.intro, r.code, r.notice, r.created_at, pt_name(r.leader_id) as leader, (r.leader_id = auth.uid()) as mine,
    coalesce((select json_agg(json_build_object('n', pt_name(m.user_id),
        'last', (select max(a.day) from activity a where a.user_id = m.user_id and a.prayed),
        'w', coalesce((select sum(a.minutes) from activity a where a.user_id = m.user_id and a.day > current_date - 7), 0),
        'rp', (select max(p.day) from room_pray p where p.room_id = r.id and p.user_id = m.user_id),
        'ok', (r.ask_at is not null and exists (select 1 from room_ask_ok k where k.room_id = r.id and k.user_id = m.user_id and k.ask_at = r.ask_at))) order by m.joined_at)
      from room_members m where m.room_id = r.id and m.user_id <> auth.uid()), '[]'::json) as members,
    r.is_open,
    case when r.leader_id = auth.uid() then coalesce((select json_agg(json_build_object('u', q.user_id, 'n', pt_name(q.user_id), 'at', q.created_at) order by q.created_at)
      from room_requests q where q.room_id = r.id), '[]'::json) else '[]'::json end as requests,
    r.church_id, r.ask_at,
    (r.ask_at is not null and exists (select 1 from room_ask_ok k where k.room_id = r.id and k.user_id = auth.uid() and k.ask_at = r.ask_at)) as ask_ok,
    (select max(p.day) from room_pray p where p.room_id = r.id and p.user_id = auth.uid()) as my_rp,
    coalesce((select json_agg(json_build_object('id', n.id, 't', n.text, 'at', n.created_at) order by n.created_at desc)
      from room_notices n where n.room_id = r.id), '[]'::json) as notices
  from rooms r
  where pt_in_room(r.id);

create or replace function public.room_set_church(p_id uuid, p_church text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from rooms where id = p_id and leader_id = auth.uid()) then raise exception '방장만 바꿀 수 있어요'; end if;
  if p_church is not null and not pt_in_church(p_church) then raise exception '내가 등록된 교회로만 옮길 수 있어요'; end if;
  update rooms set church_id = p_church where id = p_id;
end $$;

create or replace function public.room_note_add(p_id uuid, p_room uuid, p_text text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from rooms where id = p_room and leader_id = auth.uid()) then raise exception '방장만 공지를 올릴 수 있어요'; end if;
  if coalesce(trim(p_text), '') = '' then raise exception '공지 내용을 적어 주세요'; end if;
  insert into room_notices (id, room_id, text) values (coalesce(p_id, gen_random_uuid()), p_room, trim(p_text)) on conflict (id) do nothing;
end $$;

create or replace function public.room_note_del(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from room_notices n where n.id = p_id and exists (select 1 from rooms r where r.id = n.room_id and r.leader_id = auth.uid());
end $$;

-- 방장이 이번 주 기도 제목을 요청해요. 7일 안에 다시 누르면 요청 시간은 그대로예요.
create or replace function public.room_ask(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from rooms where id = p_id and leader_id = auth.uid()) then raise exception '방장만 요청할 수 있어요'; end if;
  update rooms set ask_at = now() where id = p_id and (ask_at is null or ask_at < now() - interval '7 days');
end $$;

-- 멤버가 "그대로예요"나 "다 됐어요"를 눌렀어요
create or replace function public.room_ask_done(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); a timestamptz;
begin
  if not pt_in_room(p_id) then raise exception '모임방 식구만 할 수 있어요'; end if;
  select ask_at into a from rooms where id = p_id;
  if a is null then return; end if;
  insert into room_ask_ok (room_id, user_id, ask_at) values (p_id, u, a) on conflict (room_id, user_id) do update set ask_at = excluded.ask_at;
end $$;

-- 모임방에서 "오늘 함께 기도" 체크
create or replace function public.room_pray_set(p_id uuid, p_day date, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not pt_in_room(p_id) then raise exception '모임방 식구만 할 수 있어요'; end if;
  if p_day < current_date - 2 or p_day > current_date + 1 then return; end if;
  if p_on then insert into room_pray (room_id, user_id, day) values (p_id, u, p_day) on conflict do nothing;
  else delete from room_pray where room_id = p_id and user_id = u and day = p_day; end if;
  if random() < 0.02 then delete from room_pray where day < current_date - 30; end if;
end $$;

-- ===================== 교회 릴레이 기도 =====================
alter table public.relays add column if not exists church_id text references public.churches(id) on delete cascade;

create or replace view public.v_relays as
  select l.id, l.room_id, l.by_name, l.title, l.descr, l.start_day, l.days, l.created_at,
    coalesce((select json_object_agg(d.day, d.slots) from (
      select s.day::text as day, json_object_agg(s.slot, json_build_object('n', pt_name(s.user_id), 'me', s.user_id = auth.uid())) as slots
      from relay_slots s where s.relay_id = l.id group by s.day) d), '{}'::json) as slots,
    l.church_id
  from relays l
  where auth.uid() is not null and (l.room_id is null or pt_in_room(l.room_id)) and (l.church_id is null or pt_in_church(l.church_id));

create or replace function public.church_relay_create(p_id uuid, p_church text, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not pt_church_admin(p_church) then raise exception '교회 관리자만 교회 릴레이를 열 수 있어요'; end if;
  insert into relays (id, room_id, church_id, by_name, title, descr, start_day, days, created_by)
    values (coalesce(p_id, gen_random_uuid()), null, p_church, coalesce(nullif(p_by, ''), '우리 교회'), p_title, coalesce(p_descr, ''), coalesce(p_start, current_date), p_days, u)
    on conflict (id) do nothing;
end $$;

create or replace function public.relay_delete(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from relays l where l.id = p_id and (
    (l.room_id is null and l.church_id is null and pt_can('릴레이'))
    or (l.church_id is not null and pt_church_admin(l.church_id))
    or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid()));
end $$;

create or replace function public.relay_update(p_id uuid, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare l relays;
begin
  select * into l from relays where id = p_id;
  if l.id is null then raise exception '릴레이를 찾을 수 없어요'; end if;
  if not ((l.room_id is null and l.church_id is null and pt_can('릴레이'))
       or (l.church_id is not null and pt_church_admin(l.church_id))
       or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid())) then
    raise exception '고칠 권한이 없어요'; end if;
  update relays set by_name = coalesce(nullif(p_by, ''), by_name), title = coalesce(nullif(p_title, ''), title), descr = coalesce(p_descr, descr),
    start_day = coalesce(p_start, start_day), days = coalesce(p_days, days) where id = p_id;
  delete from relay_slots where relay_id = p_id and (day < coalesce(p_start, l.start_day) or day > coalesce(p_start, l.start_day) + coalesce(p_days, l.days) - 1);
end $$;

create or replace function public.relay_slot_toggle(p_id uuid, p_day date, p_slot int) returns boolean
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); l relays; who uuid;
begin
  select * into l from relays where id = p_id;
  if l.id is null or (l.room_id is not null and not pt_in_room(l.room_id)) or (l.church_id is not null and not pt_in_church(l.church_id)) then raise exception '릴레이를 찾을 수 없어요'; end if;
  if p_day < l.start_day or p_day > l.start_day + l.days - 1 then raise exception '기간이 아닌 날이에요'; end if;
  select user_id into who from relay_slots where relay_id = p_id and day = p_day and slot = p_slot;
  if who = u then delete from relay_slots where relay_id = p_id and day = p_day and slot = p_slot; return false; end if;
  if who is not null then raise exception '이미 다른 분이 예약한 시간이에요'; end if;
  insert into relay_slots (relay_id, day, slot, user_id) values (p_id, p_day, p_slot, u); return true;
end $$;

-- ===================== 글: 교회에 공유, 간증 "우리 교회에만" =====================
-- church_id가 있으면: 모임방 글은 그 교회 성도들도 함께 봐요(교회 공유).
-- church_only가 켜진 글은 그 교회 성도들만 봐요(간증 "우리 교회에만").
alter table public.posts add column if not exists church_id text references public.churches(id) on delete set null;
alter table public.posts add column if not exists church_only boolean not null default false;

create or replace view public.v_posts as
  select p.id, p.board, p.cat, p.room_id, p.title, p.body, p.urgent, p.scope, p.hide_after, p.answered, p.author_name, p.created_at,
    (p.author_id = auth.uid()) as mine,
    (select count(*) from prayers x where x.post_id = p.id)::int as prayers,
    exists (select 1 from prayers x where x.post_id = p.id and x.user_id = auth.uid()) as prayed,
    exists (select 1 from reports x where x.post_id = p.id and x.user_id = auth.uid()) as reported,
    case when pt_can('안전') then p.reports else 0 end as reports,
    case when pt_can('안전') then p.reviewed else false end as reviewed,
    case when pt_can('안전') then p.crisis_seen else false end as crisis_seen,
    coalesce((select json_agg(json_build_object('author', c.author_name, 'role', c.role, 'text', c.text, 'created', c.created_at) order by c.created_at)
      from comments c where c.post_id = p.id), '[]'::json) as comments,
    p.church_id, p.church_only
  from posts p
  where auth.uid() is not null
    and (p.author_id = auth.uid()
      or (case when p.room_id is not null then pt_in_room(p.room_id) or pt_in_church(p.church_id)
               when p.church_only then pt_in_church(p.church_id) or pt_can('안전')
               else true end))
    and (p.author_id = auth.uid() or pt_can('안전') or (p.reports < 3 and (p.hide_after is null or p.created_at > now() - make_interval(days => p.hide_after))));

create or replace function public.post_set_church(p_id uuid, p_church text, p_only boolean) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from posts where id = p_id and author_id = u) then raise exception '내가 올린 글만 바꿀 수 있어요'; end if;
  if p_church is not null and not pt_in_church(p_church) then raise exception '내가 등록된 교회에만 나눌 수 있어요'; end if;
  update posts set church_id = p_church, church_only = (p_church is not null and coalesce(p_only, false)) where id = p_id;
end $$;

-- 교회에 나누는 글을 한 번에 올려요 (올리는 순간부터 교회 성도에게만 보이게)
create or replace function public.create_post_in(p_id uuid, p_board text, p_cat text, p_room uuid, p_title text, p_body text, p_urgent boolean, p_scope text[], p_hide_after int, p_author text, p_church text, p_only boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_id is null then raise exception '글 번호가 필요해요'; end if;
  if p_church is not null and not pt_in_church(p_church) then raise exception '내가 등록된 교회에만 나눌 수 있어요'; end if;
  perform create_post(p_id, p_board, p_cat, p_room, p_title, p_body, p_urgent, p_scope, p_hide_after, p_author);
  update posts set church_id = p_church, church_only = (p_church is not null and coalesce(p_only, false)) where id = p_id;
end $$;

-- ===================== 권한 =====================
grant select on public.v_churches, public.v_rooms, public.v_relays, public.v_posts to authenticated;
revoke all on public.v_churches from anon;
do $$ declare f text; begin
  foreach f in array array['church_request(text,text,text,text,text,jsonb)', 'church_decide(text,boolean)', 'church_update(text,text,text,text,text,jsonb)',
    'church_join(text)', 'church_member_decide(text,uuid,boolean)', 'room_set_church(uuid,text)', 'room_note_add(uuid,uuid,text)', 'room_note_del(uuid)',
    'room_ask(uuid)', 'room_ask_done(uuid)', 'room_pray_set(uuid,date,boolean)', 'church_relay_create(uuid,text,text,text,text,date,int)',
    'relay_delete(uuid)', 'relay_update(uuid,text,text,text,date,int)', 'relay_slot_toggle(uuid,date,int)', 'post_set_church(uuid,text,boolean)',
    'create_post_in(uuid,text,text,uuid,text,text,boolean,text[],int,text,text,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.pt_join_default_church() from public, anon, authenticated;
