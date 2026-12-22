-- 합력하여 선을 이루는 기도 · Supabase 서버 설정
-- Supabase 화면의 SQL Editor 에 이 파일 전체를 붙여 넣고 Run 을 누르면 됩니다.
-- 여러 번 실행해도 안전하도록 만들었어요.
--
-- 원칙
--  * 표(table)는 앱에서 직접 읽거나 쓸 수 없어요. 읽기는 view, 쓰기는 함수(rpc)로만 해요.
--  * view 와 함수가 "지금 로그인한 사람"(auth.uid())을 보고 보여줄 것과 할 수 있는 일을 정해요.
--  * 말못할 사연은 작성자가 누구인지(회원 번호) 밖으로 나가지 않아요. 1:1 대화는 작성자와 답한 사람만 봐요.
--  * 가장 먼저 가입한 사람이 최고 관리자가 돼요.

create extension if not exists pgcrypto;

-- ===================== 표 =====================
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nick text not null,
  show_name text not null,
  role text not null default '일반 성도',
  verified boolean not null default false,
  created_at timestamptz not null default now()
);
create table if not exists public.profile_private (
  id uuid primary key references auth.users(id) on delete cascade,
  info jsonb not null default '{}'::jsonb,
  verify text,
  warns int not null default 0,
  suspended_until timestamptz
);
create table if not exists public.staff (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('최고 관리자', '운영자', '콘텐츠 담당', '안전 담당'))
);
create table if not exists public.activity (
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null,
  minutes int not null default 0,
  prayed boolean not null default false,
  primary key (user_id, day)
);
create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 40),
  intro text not null default '',
  leader_id uuid not null references auth.users(id) on delete cascade,
  code text not null unique,
  notice text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.room_members (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (room_id, user_id)
);
create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references auth.users(id) on delete cascade,
  author_name text not null,
  board text not null check (board in ('pray', 'story', 'concern', 'tips')),
  cat text not null default '',
  room_id uuid references public.rooms(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 80),
  body text not null check (char_length(body) between 1 and 5000),
  urgent boolean not null default false,
  scope text[] not null default '{}',
  hide_after int,
  answered boolean not null default false,
  reports int not null default 0,
  reviewed boolean not null default false,
  crisis_seen boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists posts_created_idx on public.posts (created_at desc);
create table if not exists public.prayers (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  at timestamptz not null default now(),
  primary key (post_id, user_id)
);
create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  author_id uuid not null references auth.users(id) on delete cascade,
  author_name text not null,
  role text not null default '',
  text text not null check (char_length(text) between 1 and 2000),
  created_at timestamptz not null default now()
);
create table if not exists public.chats (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  responder_id uuid not null references auth.users(id) on delete cascade,
  label text,
  from_author boolean not null,
  text text not null check (char_length(text) between 1 and 2000),
  created_at timestamptz not null default now()
);
create table if not exists public.reports (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  at timestamptz not null default now(),
  primary key (post_id, user_id)
);
create table if not exists public.relays (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references public.rooms(id) on delete cascade,
  by_name text not null,
  title text not null check (char_length(title) between 1 and 60),
  descr text not null default '',
  start_day date not null,
  days int not null check (days between 1 and 60),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create table if not exists public.relay_slots (
  relay_id uuid not null references public.relays(id) on delete cascade,
  day date not null,
  slot int not null check (slot between 0 and 47),
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (relay_id, day, slot)
);
create table if not exists public.verses (
  day date primary key,
  text text not null,
  ref text not null
);
create table if not exists public.guides (
  id uuid primary key default gen_random_uuid(),
  kind text not null,
  title text not null,
  body text not null,
  created_at timestamptz not null default now()
);
create table if not exists public.blocked_log (
  id bigserial primary key,
  user_id uuid references auth.users(id) on delete cascade,
  alias text not null default '',
  text text not null,
  at timestamptz not null default now()
);

-- 표는 앱에서 직접 건드릴 수 없게 잠가요.
do $$ declare t text; begin
  foreach t in array array['profiles','profile_private','staff','activity','rooms','room_members','posts','prayers','comments','chats','reports','relays','relay_slots','verses','guides','blocked_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ===================== 도우미 함수 =====================
create or replace function public.pt_me() returns uuid language sql stable as $$ select auth.uid() $$;

create or replace function public.pt_staff_role() returns text language sql stable security definer set search_path = public as $$
  select role from staff where user_id = auth.uid()
$$;

-- area: 현황 안전 회원 콘텐츠 릴레이 운영진
create or replace function public.pt_can(area text) returns boolean language sql stable security definer set search_path = public as $$
  select case pt_staff_role()
    when '최고 관리자' then true
    when '운영자' then area <> '운영진'
    when '콘텐츠 담당' then area in ('현황', '콘텐츠', '릴레이')
    when '안전 담당' then area in ('현황', '안전', '회원')
    else false end
$$;

create or replace function public.pt_in_room(r uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from room_members where room_id = r and user_id = auth.uid())
$$;

create or replace function public.pt_require_user() returns uuid language plpgsql stable security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  if u is null then raise exception '로그인이 필요해요'; end if;
  if not exists (select 1 from profiles where id = u) then raise exception '가입을 먼저 마쳐 주세요'; end if;
  if exists (select 1 from profile_private where id = u and suspended_until > now()) then raise exception '지금은 이용이 잠시 정지된 상태예요'; end if;
  return u;
end $$;

create or replace function public.pt_require(area text) returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not pt_can(area) then raise exception '이 일을 할 권한이 없어요'; end if;
end $$;

create or replace function public.pt_name(u uuid) returns text language sql stable security definer set search_path = public as $$
  select coalesce((select show_name from profiles where id = u), '알 수 없음')
$$;

create or replace function public.pt_has_contact(t text) returns boolean language sql immutable as $$
  select t ~ '01[016789][\s.\-]?\d{3,4}[\s.\-]?\d{4}'
      or t ~* '(https?:|www\.|\.(com|net|kr|org|me|ly)\b|open\.kakao)'
      or t ~ '(카톡|카카오톡|오픈채팅|텔레그램|인스타)\s*(아이디|id|ID|:)'
$$;

-- ===================== 읽기 (view) =====================
-- 내 정보
create or replace view public.v_me as
  select p.id, p.nick, p.show_name, p.role, p.verified, p.created_at, pp.info, pp.verify, pp.warns, pp.suspended_until, s.role as staff_role
  from profiles p left join profile_private pp on pp.id = p.id left join staff s on s.user_id = p.id
  where p.id = auth.uid();

-- 글: 모임방 글은 식구만, 신고 3번 쌓인 글은 작성자와 운영진만 봐요. 작성자 회원 번호는 내보내지 않아요.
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
      from comments c where c.post_id = p.id), '[]'::json) as comments
  from posts p
  where auth.uid() is not null
    and (case when p.room_id is null then true else pt_in_room(p.room_id) end)
    and (p.author_id = auth.uid() or pt_can('안전') or (p.reports < 3 and (p.hide_after is null or p.created_at > now() - make_interval(days => p.hide_after))));

-- 말못할 사연 1:1 대화: 작성자와 답한 사람(그리고 운영자가 보낸 위로 메시지)만 봐요.
create or replace view public.v_chats as
  select c.post_id, coalesce(c.label, pt_name(c.responder_id)) as with_name,
    case when c.label is not null then c.label else (select role from profiles where id = c.responder_id) end as with_role,
    c.from_author, c.text, c.created_at
  from chats c join posts p on p.id = c.post_id
  where auth.uid() is not null and (p.author_id = auth.uid() or c.responder_id = auth.uid());

-- 내가 들어간 모임방
create or replace view public.v_rooms as
  select r.id, r.name, r.intro, r.code, r.notice, r.created_at, pt_name(r.leader_id) as leader, (r.leader_id = auth.uid()) as mine,
    coalesce((select json_agg(json_build_object('n', pt_name(m.user_id),
        'last', (select max(a.day) from activity a where a.user_id = m.user_id and a.prayed),
        'w', coalesce((select sum(a.minutes) from activity a where a.user_id = m.user_id and a.day > current_date - 7), 0)) order by m.joined_at)
      from room_members m where m.room_id = r.id and m.user_id <> auth.uid()), '[]'::json) as members
  from rooms r
  where pt_in_room(r.id);

-- 릴레이 기도: 전체 릴레이와 내 모임방 릴레이
create or replace view public.v_relays as
  select l.id, l.room_id, l.by_name, l.title, l.descr, l.start_day, l.days, l.created_at,
    coalesce((select json_object_agg(d.day, d.slots) from (
      select s.day::text as day, json_object_agg(s.slot, json_build_object('n', pt_name(s.user_id), 'me', s.user_id = auth.uid())) as slots
      from relay_slots s where s.relay_id = l.id group by s.day) d), '{}'::json) as slots
  from relays l
  where auth.uid() is not null and (l.room_id is null or pt_in_room(l.room_id));

create or replace view public.v_verses as select day, text, ref from verses where auth.uid() is not null and day between current_date - 1 and current_date + 30;
create or replace view public.v_guides as select id, kind, title, body, created_at from guides where auth.uid() is not null;

-- 운영자 화면
create or replace view public.v_adm_members as
  select p.id, p.nick, p.show_name, p.role, p.verified, p.created_at, pp.info->>'real' as real_name,
    pp.info->'org' as org, pp.info->>'proof' as proof, pp.verify, pp.warns, pp.suspended_until
  from profiles p left join profile_private pp on pp.id = p.id
  where pt_can('회원') and p.id <> auth.uid();
create or replace view public.v_adm_staff as
  select s.user_id, s.role, pt_name(s.user_id) as name from staff s where pt_can('현황');
create or replace view public.v_adm_blocked as
  select b.alias, b.text, b.at, pt_name(b.user_id) as who from blocked_log b where pt_can('안전') order by b.at desc limit 100;
create or replace view public.v_adm_posts as
  select p.id, p.board, p.title, p.body, p.author_name, p.created_at, p.reports, p.reviewed, p.crisis_seen
  from posts p where pt_can('안전') and ((p.reports > 0 and not p.reviewed) or (p.board = 'concern' and not p.crisis_seen));
create or replace view public.v_adm_stats as
  with info as (select pp.info from profile_private pp)
  select
    (select count(*) from profiles)::int as members,
    (select count(*) from profiles where created_at > now() - interval '1 day')::int as members_today,
    (select count(*) from prayers)::int as prayers,
    (select coalesce(sum(minutes), 0) from activity)::int as minutes,
    (select count(*) from posts)::int as posts,
    (select count(*) from posts where created_at > now() - interval '1 day')::int as posts_today,
    (select count(*) from rooms)::int as rooms,
    (select count(*) from relay_slots)::int as relay_slots,
    (select count(distinct user_id) from activity where day = current_date)::int as active_today,
    (select json_agg(n order by w) from (select w, (select count(*) from profiles where date_trunc('week', created_at) = date_trunc('week', now()) - make_interval(weeks => w))::int as n from generate_series(7, 0, -1) w) z) as weeks,
    (select json_object_agg(k, n) from (select coalesce(info->>'gender', '') as k, count(*) as n from info group by 1) z) as gender,
    (select json_object_agg(k, n) from (select case when info->>'birth' is null then '' else
        least(6, greatest(1, floor((extract(year from age((info->>'birth')::date)))/10)))::text end as k, count(*) as n from info group by 1) z) as age,
    (select json_object_agg(k, n) from (select coalesce(info->>'sido', '') as k, count(*) as n from info group by 1) z) as region,
    (select json_object_agg(k, n) from (select coalesce(info->>'faith', '') as k, count(*) as n from info group by 1) z) as faith
  where pt_can('현황');

grant select on public.v_me, public.v_posts, public.v_chats, public.v_rooms, public.v_relays, public.v_verses, public.v_guides,
  public.v_adm_members, public.v_adm_staff, public.v_adm_blocked, public.v_adm_posts, public.v_adm_stats to authenticated;
revoke all on public.v_me, public.v_posts, public.v_chats, public.v_rooms, public.v_relays, public.v_verses, public.v_guides,
  public.v_adm_members, public.v_adm_staff, public.v_adm_blocked, public.v_adm_posts, public.v_adm_stats from anon;

-- ===================== 쓰기 (함수) =====================
-- 가입과 내 정보 저장. 가장 먼저 가입한 사람이 최고 관리자가 돼요.
create or replace function public.save_profile(p_nick text, p_show_name text, p_role text, p_info jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); was_verified boolean;
begin
  if u is null then raise exception '로그인이 필요해요'; end if;
  if char_length(coalesce(p_nick, '')) not between 1 and 20 then raise exception '닉네임을 확인해 주세요'; end if;
  if p_role not in ('일반 성도', '목회자·선교사', '상담사') then p_role := '일반 성도'; end if;
  select verified into was_verified from profiles where id = u;
  insert into profiles (id, nick, show_name, role) values (u, p_nick, coalesce(nullif(p_show_name, ''), p_nick), p_role)
    on conflict (id) do update set nick = excluded.nick, show_name = excluded.show_name,
      verified = case when profiles.role = excluded.role then profiles.verified else false end, role = excluded.role;
  insert into profile_private (id, info, verify) values (u, coalesce(p_info, '{}'::jsonb), case when p_role <> '일반 성도' then 'wait' end)
    on conflict (id) do update set info = excluded.info,
      verify = case when p_role = '일반 성도' then null when (select verified from profiles where id = u) then 'ok' else coalesce(profile_private.verify, 'wait') end;
  if not exists (select 1 from staff) then insert into staff (user_id, role) values (u, '최고 관리자'); end if;
end $$;

-- 기도 시간, 출석 (모임방 얼굴과 주간 기도 시간에 쓰여요)
create or replace function public.log_activity(p_day date, p_minutes int, p_prayed boolean) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_day < current_date - 60 or p_day > current_date + 1 then return; end if;
  insert into activity (user_id, day, minutes, prayed) values (u, p_day, greatest(0, least(p_minutes, 1440)), p_prayed)
    on conflict (user_id, day) do update set minutes = excluded.minutes, prayed = excluded.prayed;
end $$;

create or replace function public.create_post(p_id uuid, p_board text, p_cat text, p_room uuid, p_title text, p_body text, p_urgent boolean, p_scope text[], p_hide_after int, p_author text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); me profiles; nm text;
begin
  select * into me from profiles where id = u;
  if p_room is not null and not pt_in_room(p_room) then raise exception '모임방 식구만 글을 올릴 수 있어요'; end if;
  if p_board = 'concern' then
    nm := trim(coalesce(p_author, ''));
    if nm = '' or nm = me.nick or nm = me.show_name or nm = (select info->>'real' from profile_private where id = u) then raise exception '평소 닉네임이나 실명과 다른 별명을 써 주세요'; end if;
    if pt_has_contact(p_title || ' ' || p_body) then
      raise exception '전화번호, 카톡 아이디, 링크는 쓸 수 없어요';
    end if;
    if coalesce(array_length(p_scope, 1), 0) = 0 then raise exception '답글을 달 수 있는 분을 골라 주세요'; end if;
  elsif p_author = '익명의 성도' then nm := '익명의 성도';
  else nm := me.show_name; end if;
  insert into posts (id, author_id, author_name, board, cat, room_id, title, body, urgent, scope, hide_after)
    values (coalesce(p_id, gen_random_uuid()), u, nm, p_board, case when p_room is null then coalesce(p_cat, '') else '' end, p_room, p_title, p_body,
      coalesce(p_urgent, false), case when p_board = 'concern' then p_scope else '{}' end, case when p_board = 'concern' then p_hide_after end);
end $$;

create or replace function public.log_blocked(p_alias text, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin insert into blocked_log (user_id, alias, text) values (u, left(coalesce(p_alias, ''), 20), left(p_text, 60)); end $$;

create or replace function public.delete_post(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  delete from posts where id = p_id and (author_id = u or pt_can('안전'));
end $$;

create or replace function public.set_answered(p_id uuid, p_on boolean) returns void
language sql security definer set search_path = public as $$
  update posts set answered = p_on where id = p_id and author_id = auth.uid();
$$;

create or replace function public.toggle_pray(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from v_posts where id = p_id) then raise exception '글을 찾을 수 없어요'; end if;
  if exists (select 1 from prayers where post_id = p_id and user_id = u) then
    delete from prayers where post_id = p_id and user_id = u; return false;
  end if;
  insert into prayers (post_id, user_id) values (p_id, u); return true;
end $$;

create or replace function public.add_comment(p_id uuid, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); me profiles; b text;
begin
  select * into me from profiles where id = u;
  select board into b from v_posts where id = p_id;
  if b is null then raise exception '글을 찾을 수 없어요'; end if;
  if b = 'concern' then raise exception '사연에는 1:1 대화로만 답할 수 있어요'; end if;
  insert into comments (post_id, author_id, author_name, role, text) values (p_id, u, me.show_name, (case when me.verified then me.role else '일반 성도' end), p_text);
end $$;

-- 1:1 대화. 작성자는 p_with(상대 이름)로, 답하는 사람은 자기 자신으로 보내요.
create or replace function public.send_chat(p_id uuid, p_with text, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); p posts; me profiles; rid uuid;
begin
  select * into p from posts where id = p_id;
  if p.id is null or p.board <> 'concern' then raise exception '글을 찾을 수 없어요'; end if;
  if pt_has_contact(p_text) then raise exception '전화번호, 카톡 아이디, 링크는 보낼 수 없어요'; end if;
  select * into me from profiles where id = u;
  if p.author_id = u then
    select c.responder_id into rid from chats c where c.post_id = p_id and coalesce(c.label, pt_name(c.responder_id)) = p_with limit 1;
    if rid is null then raise exception '대화 상대를 찾을 수 없어요'; end if;
    insert into chats (post_id, responder_id, label, from_author, text)
      values (p_id, rid, (select label from chats where post_id = p_id and responder_id = rid and label is not null limit 1), true, p_text);
  else
    if not ((case when me.verified then me.role else '일반 성도' end) = any (p.scope) or '전체' = any (p.scope) or pt_can('안전')) then raise exception '이 사연은 고른 분들만 답할 수 있어요'; end if;
    insert into chats (post_id, responder_id, from_author, text) values (p_id, u, false, p_text);
  end if;
end $$;

create or replace function public.report_post(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from v_posts where id = p_id) then return; end if;
  insert into reports (post_id, user_id) values (p_id, u) on conflict do nothing;
  if found then update posts set reports = reports + 1, reviewed = false where id = p_id; end if;
end $$;

-- 모임방
create or replace function public.room_create(p_id uuid, p_name text, p_intro text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  insert into rooms (id, name, intro, leader_id, code) values (coalesce(p_id, gen_random_uuid()), p_name, coalesce(p_intro, ''), u, upper(p_code));
  insert into room_members (room_id, user_id) values (coalesce(p_id, (select id from rooms where code = upper(p_code))), u);
end $$;

create or replace function public.room_join(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); r uuid;
begin
  select id into r from rooms where code = upper(trim(p_code));
  if r is null then return null; end if;
  insert into room_members (room_id, user_id) values (r, u) on conflict do nothing;
  return r;
end $$;

create or replace function public.room_leave(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid();
begin
  if exists (select 1 from rooms where id = p_id and leader_id = u) then delete from rooms where id = p_id;
  else delete from room_members where room_id = p_id and user_id = u; end if;
end $$;

create or replace function public.room_notice(p_id uuid, p_text text) returns void
language sql security definer set search_path = public as $$
  update rooms set notice = coalesce(p_text, '') where id = p_id and leader_id = auth.uid();
$$;

-- 릴레이 기도
create or replace function public.relay_create(p_id uuid, p_room uuid, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_room is null then perform pt_require('릴레이');
  elsif not exists (select 1 from rooms where id = p_room and leader_id = u) then raise exception '방장만 모임 릴레이를 열 수 있어요'; end if;
  insert into relays (id, room_id, by_name, title, descr, start_day, days, created_by)
    values (coalesce(p_id, gen_random_uuid()), p_room, coalesce(nullif(p_by, ''), '운영자'), p_title, coalesce(p_descr, ''), coalesce(p_start, current_date), p_days, u);
end $$;

create or replace function public.relay_delete(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from relays l where l.id = p_id and ((l.room_id is null and pt_can('릴레이')) or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid()));
end $$;

create or replace function public.relay_slot_toggle(p_id uuid, p_day date, p_slot int) returns boolean
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); l relays; who uuid;
begin
  select * into l from relays where id = p_id;
  if l.id is null or (l.room_id is not null and not pt_in_room(l.room_id)) then raise exception '릴레이를 찾을 수 없어요'; end if;
  if p_day < l.start_day or p_day > l.start_day + l.days - 1 then raise exception '기간이 아닌 날이에요'; end if;
  select user_id into who from relay_slots where relay_id = p_id and day = p_day and slot = p_slot;
  if who = u then delete from relay_slots where relay_id = p_id and day = p_day and slot = p_slot; return false; end if;
  if who is not null then raise exception '이미 다른 분이 예약한 시간이에요'; end if;
  insert into relay_slots (relay_id, day, slot, user_id) values (p_id, p_day, p_slot, u); return true;
end $$;

-- 운영자
create or replace function public.adm_review(p_id uuid, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare a uuid;
begin
  perform pt_require('안전');
  select author_id into a from posts where id = p_id;
  if p_action = 'keep' then update posts set reports = 0, reviewed = true where id = p_id; delete from reports where post_id = p_id;
  elsif p_action = 'crisis' then update posts set crisis_seen = true where id = p_id;
  elsif p_action in ('delete', 'warn') then
    if p_action = 'warn' then update profile_private set warns = warns + 1 where id = a; end if;
    delete from posts where id = p_id;
  end if;
end $$;

create or replace function public.adm_comfort(p_id uuid, p_text text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('안전');
  update posts set crisis_seen = true where id = p_id;
  insert into chats (post_id, responder_id, label, from_author, text) values (p_id, auth.uid(), '운영자', false, p_text);
end $$;

create or replace function public.adm_member(p_user uuid, p_action text, p_days int default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('회원');
  if p_action = 'verify-ok' then update profiles set verified = true where id = p_user; update profile_private set verify = 'ok' where id = p_user;
  elsif p_action = 'verify-no' then update profiles set verified = false where id = p_user; update profile_private set verify = 'no' where id = p_user;
  elsif p_action = 'warn' then update profile_private set warns = warns + 1 where id = p_user;
  elsif p_action = 'suspend' then update profile_private set suspended_until = now() + make_interval(days => greatest(1, least(coalesce(p_days, 7), 365))) where id = p_user;
  elsif p_action = 'free' then update profile_private set suspended_until = null where id = p_user;
  end if;
end $$;

create or replace function public.adm_verse(p_day date, p_text text, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('콘텐츠');
  if coalesce(p_text, '') = '' then delete from verses where day = p_day;
  else insert into verses (day, text, ref) values (p_day, p_text, p_ref) on conflict (day) do update set text = excluded.text, ref = excluded.ref; end if;
end $$;

create or replace function public.adm_guide(p_id uuid, p_kind text, p_title text, p_body text, p_delete boolean default false) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('콘텐츠');
  if p_delete then delete from guides where id = p_id; return; end if;
  insert into guides (id, kind, title, body) values (coalesce(p_id, gen_random_uuid()), p_kind, p_title, p_body)
    on conflict (id) do update set kind = excluded.kind, title = excluded.title, body = excluded.body;
end $$;

create or replace function public.adm_staff(p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('운영진');
  if p_role is null then
    if p_user = auth.uid() then raise exception '나 자신은 뺄 수 없어요'; end if;
    delete from staff where user_id = p_user;
  else
    if p_user = auth.uid() and p_role <> '최고 관리자' and not exists (select 1 from staff where role = '최고 관리자' and user_id <> p_user) then
      raise exception '최고 관리자가 한 명은 있어야 해요'; end if;
    insert into staff (user_id, role) values (p_user, p_role) on conflict (user_id) do update set role = excluded.role;
  end if;
end $$;

-- 함수 실행 권한: 로그인한 사람만
do $$ declare f text; begin
  foreach f in array array['save_profile(text,text,text,jsonb)','log_activity(date,int,boolean)',
    'create_post(uuid,text,text,uuid,text,text,boolean,text[],int,text)','log_blocked(text,text)','delete_post(uuid)','set_answered(uuid,boolean)',
    'toggle_pray(uuid)','add_comment(uuid,text)','send_chat(uuid,text,text)','report_post(uuid)',
    'room_create(uuid,text,text,text)','room_join(text)','room_leave(uuid)','room_notice(uuid,text)',
    'relay_create(uuid,uuid,text,text,text,date,int)','relay_delete(uuid)','relay_slot_toggle(uuid,date,int)',
    'adm_review(uuid,text)','adm_comfort(uuid,text)','adm_member(uuid,text,int)','adm_verse(date,text,text)','adm_guide(uuid,text,text,text,boolean)','adm_staff(uuid,text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- 처음 시작할 때 보일 기도의 모든 것 (원하면 운영자 화면에서 지우거나 고칠 수 있어요)
insert into public.guides (kind, title, body)
select * from (values
  ('따라하는 기도', '주기도문으로 기도하기', '하늘에 계신 우리 아버지여, 이름이 거룩히 여김을 받으시오며 나라가 임하시오며 뜻이 하늘에서 이루어진 것 같이 땅에서도 이루어지이다. 한 구절씩 천천히 읽고, 그 구절에 내 삶을 담아 기도해 보세요.'),
  ('기도의 방법', '감사 기도: 오늘 받은 은혜 세 가지 세기', '기도를 시작할 때 오늘 받은 은혜 세 가지를 구체적으로 떠올리고 감사로 고백해 보세요. 문제를 말하기 전에 감사로 마음을 여는 연습이에요.')
) v(kind, title, body)
where not exists (select 1 from public.guides);

create table if not exists public.feedback (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete cascade,
  kind text not null default '불편해요',
  body text not null,
  answer text not null default '',
  done boolean not null default false,
  created_at timestamptz not null default now(),
  answered_at timestamptz
);
alter table public.feedback enable row level security;
revoke all on public.feedback from anon, authenticated;

-- 내가 보낸 의견과 답
create or replace view public.v_my_feedback as
  select f.id, f.kind, f.body, f.answer, f.done, f.created_at, f.answered_at
  from feedback f where f.user_id = auth.uid() order by f.created_at desc limit 50;
-- 운영진이 보는 의견 목록 (운영진 누구나)
create or replace view public.v_adm_feedback as
  select f.id, f.kind, f.body, f.answer, f.done, f.created_at, f.answered_at, pt_name(f.user_id) as who
  from feedback f where pt_can('현황') order by f.done, f.created_at desc limit 200;
grant select on public.v_my_feedback, public.v_adm_feedback to authenticated;
revoke all on public.v_my_feedback, public.v_adm_feedback from anon;

create or replace function public.send_feedback(p_kind text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if coalesce(trim(p_body), '') = '' then raise exception '내용을 적어 주세요'; end if;
  if (select count(*) from feedback where user_id = u and created_at > now() - interval '1 hour') >= 10 then raise exception '잠시 뒤에 다시 보내 주세요'; end if;
  insert into feedback (user_id, kind, body) values (u, left(coalesce(nullif(p_kind, ''), '기타'), 10), left(p_body, 1000));
end $$;

create or replace function public.adm_feedback(p_id uuid, p_answer text, p_done boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('현황');
  update feedback set answer = left(coalesce(p_answer, ''), 1000), done = coalesce(p_done, done),
    answered_at = case when coalesce(p_answer, '') <> '' then now() else answered_at end
  where id = p_id;
end $$;

revoke all on function public.send_feedback(text, text) from public, anon;
grant execute on function public.send_feedback(text, text) to authenticated;
revoke all on function public.adm_feedback(uuid, text, boolean) from public, anon;
grant execute on function public.adm_feedback(uuid, text, boolean) to authenticated;

create table if not exists public.user_state (
  user_id uuid primary key references auth.users(id) on delete cascade,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.user_state enable row level security;
revoke all on public.user_state from anon, authenticated;

create or replace view public.v_my_state as
  select s.data, s.updated_at from user_state s where s.user_id = auth.uid();
grant select on public.v_my_state to authenticated;
revoke all on public.v_my_state from anon;

create or replace function public.save_state(p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then raise exception '저장할 내용이 올바르지 않아요'; end if;
  if pg_column_size(p_data) > 1000000 then raise exception '기록이 너무 많아서 저장하지 못했어요'; end if;
  insert into user_state (user_id, data, updated_at) values (u, p_data, now())
  on conflict (user_id) do update set data = excluded.data, updated_at = now();
end $$;
revoke all on function public.save_state(jsonb) from public, anon;
grant execute on function public.save_state(jsonb) to authenticated;

alter table public.posts add column if not exists images text[] not null default '{}';
alter table public.guides add column if not exists images text[] not null default '{}';

-- 보이는 글의 사진 (글을 볼 수 있는 사람만)
create or replace view public.v_post_pics as
  select v.id, p.images from public.v_posts v join public.posts p on p.id = v.id where cardinality(p.images) > 0;
create or replace view public.v_guides as select id, kind, title, body, created_at, images from guides where auth.uid() is not null;
grant select on public.v_post_pics, public.v_guides to authenticated;
revoke all on public.v_post_pics, public.v_guides from anon;

create or replace function public.pt_pics_ok(p_images text[], p_owner uuid) returns boolean language sql immutable as $$
  select coalesce(cardinality(p_images), 0) <= 3
    and not exists (select 1 from unnest(coalesce(p_images, '{}')) x
      where x !~ '^https?://' or position('/storage/v1/object/public/pics/' in x) = 0
        or (p_owner is not null and position('/pics/' || p_owner::text || '/' in x) = 0))
$$;

create or replace function public.set_post_images(p_id uuid, p_images text[]) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); p posts;
begin
  select * into p from posts where id = p_id;
  if p.id is null or p.author_id <> u then raise exception '내 글에만 사진을 붙일 수 있어요'; end if;
  if not (p.board = 'pray' and p.cat = '선교지 편지') then raise exception '사진은 선교지 편지에만 붙일 수 있어요'; end if;
  if not pt_pics_ok(p_images, u) then raise exception '사진은 3장까지 올릴 수 있어요'; end if;
  update posts set images = coalesce(p_images, '{}') where id = p_id;
end $$;

create or replace function public.adm_guide_images(p_id uuid, p_images text[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform pt_require('콘텐츠');
  if not pt_pics_ok(p_images, null) then raise exception '사진은 3장까지 올릴 수 있어요'; end if;
  update guides set images = coalesce(p_images, '{}') where id = p_id;
end $$;

revoke all on function public.set_post_images(uuid, text[]) from public, anon;
grant execute on function public.set_post_images(uuid, text[]) to authenticated;
revoke all on function public.adm_guide_images(uuid, text[]) from public, anon;
grant execute on function public.adm_guide_images(uuid, text[]) to authenticated;

-- 사진 보관함(pics): 누구나 볼 수 있고, 로그인한 사람은 자기 폴더에만 올리고 지울 수 있어요.
do $$ begin
  if to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('pics', 'pics', true, 600000, array['image/jpeg', 'image/png', 'image/webp'])
    on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists "pics upload own folder" on storage.objects';
    execute $p$create policy "pics upload own folder" on storage.objects for insert to authenticated
      with check (bucket_id = 'pics' and (storage.foldername(name))[1] = auth.uid()::text)$p$;
    execute 'drop policy if exists "pics delete own" on storage.objects';
    execute $p$create policy "pics delete own" on storage.objects for delete to authenticated
      using (bucket_id = 'pics' and (storage.foldername(name))[1] = auth.uid()::text)$p$;
  end if;
end $$;

create or replace function public.set_post_images(p_id uuid, p_images text[]) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); p posts;
begin
  select * into p from posts where id = p_id;
  if p.id is null or p.author_id <> u then raise exception '내 글에만 사진을 붙일 수 있어요'; end if;
  if not (p.board = 'tips' or (p.board = 'pray' and p.cat = '선교지 편지')) then raise exception '사진은 선교지 편지와 기도 노하우에만 붙일 수 있어요'; end if;
  if not pt_pics_ok(p_images, u) then raise exception '사진은 3장까지 올릴 수 있어요'; end if;
  update posts set images = coalesce(p_images, '{}') where id = p_id;
end $$;

-- 오픈 기도 모임방: 방장이 "오픈"으로 열면 누구나 가입 신청하고, 방장이 수락하면 들어가요.
-- 여러 번 실행해도 괜찮아요.
alter table public.rooms add column if not exists is_open boolean not null default false;

create table if not exists public.room_requests (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (room_id, user_id)
);
alter table public.room_requests enable row level security;
revoke all on public.room_requests from anon, authenticated;

-- 내가 들어간 모임방 (방장에게는 가입 신청 목록도 보여요)
create or replace view public.v_rooms as
  select r.id, r.name, r.intro, r.code, r.notice, r.created_at, pt_name(r.leader_id) as leader, (r.leader_id = auth.uid()) as mine,
    coalesce((select json_agg(json_build_object('n', pt_name(m.user_id),
        'last', (select max(a.day) from activity a where a.user_id = m.user_id and a.prayed),
        'w', coalesce((select sum(a.minutes) from activity a where a.user_id = m.user_id and a.day > current_date - 7), 0)) order by m.joined_at)
      from room_members m where m.room_id = r.id and m.user_id <> auth.uid()), '[]'::json) as members,
    r.is_open,
    case when r.leader_id = auth.uid() then coalesce((select json_agg(json_build_object('u', q.user_id, 'n', pt_name(q.user_id), 'at', q.created_at) order by q.created_at)
      from room_requests q where q.room_id = r.id), '[]'::json) else '[]'::json end as requests
  from rooms r
  where pt_in_room(r.id);

-- 아직 들어가지 않은 오픈 모임방 목록
create or replace view public.v_open_rooms as
  select r.id, r.name, r.intro, pt_name(r.leader_id) as leader,
    (select count(*) from room_members m where m.room_id = r.id)::int as members,
    exists (select 1 from room_requests q where q.room_id = r.id and q.user_id = auth.uid()) as requested
  from rooms r
  where r.is_open and auth.uid() is not null and not pt_in_room(r.id)
  order by r.created_at desc;
grant select on public.v_rooms, public.v_open_rooms to authenticated;
revoke all on public.v_open_rooms from anon;

create or replace function public.room_set_open(p_id uuid, p_open boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  update rooms set is_open = coalesce(p_open, false) where id = p_id and leader_id = auth.uid();
  if not found then raise exception '방장만 바꿀 수 있어요'; end if;
end $$;

create or replace function public.room_request(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from rooms where id = p_id and is_open) then raise exception '신청할 수 없는 모임방이에요'; end if;
  if pt_in_room(p_id) then return; end if;
  insert into room_requests (room_id, user_id) values (p_id, u) on conflict do nothing;
end $$;

create or replace function public.room_request_cancel(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from room_requests where room_id = p_id and user_id = auth.uid();
end $$;

create or replace function public.room_decide(p_room uuid, p_user uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from rooms where id = p_room and leader_id = auth.uid()) then raise exception '방장만 수락할 수 있어요'; end if;
  if not exists (select 1 from room_requests where room_id = p_room and user_id = p_user) then return; end if;
  delete from room_requests where room_id = p_room and user_id = p_user;
  if p_ok then insert into room_members (room_id, user_id) values (p_room, p_user) on conflict do nothing; end if;
end $$;

do $$ declare f text; begin
  foreach f in array array['room_set_open(uuid,boolean)','room_request(uuid)','room_request_cancel(uuid)','room_decide(uuid,uuid,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- 기도 제목 태그와 글마다 남기는 마음 표현(🤗 💪 👍 🥹 🙌). 여러 번 실행해도 괜찮아요.
alter table public.posts add column if not exists tag text not null default '';

create table if not exists public.post_reacts (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('comfort','cheer','like','moved','praise')),
  created_at timestamptz not null default now(),
  primary key (post_id, user_id, kind)
);
alter table public.post_reacts enable row level security;
revoke all on public.post_reacts from anon, authenticated;

-- 내가 볼 수 있는 글의 태그와 마음 표현 숫자
create or replace view public.v_post_extras as
  select v.id, p.tag,
    coalesce((select json_object_agg(x.kind, x.n) from (select r.kind, count(*) as n from post_reacts r where r.post_id = v.id group by r.kind) x), '{}'::json) as reacts,
    coalesce((select array_agg(r.kind) from post_reacts r where r.post_id = v.id and r.user_id = auth.uid()), '{}') as my
  from public.v_posts v join public.posts p on p.id = v.id
  where p.tag <> '' or exists (select 1 from post_reacts r where r.post_id = v.id);
grant select on public.v_post_extras to authenticated;
revoke all on public.v_post_extras from anon;

create or replace function public.set_post_tag(p_id uuid, p_tag text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if coalesce(p_tag, '') not in ('', '건강', '가정', '자녀', '직장', '진로', '결혼', '경제', '관계', '학업', '신앙', '마음', '비전') then raise exception '태그를 다시 골라 주세요'; end if;
  update posts set tag = coalesce(p_tag, '') where id = p_id and author_id = u;
end $$;

create or replace function public.toggle_react(p_id uuid, p_kind text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if not exists (select 1 from v_posts where id = p_id) then raise exception '글을 찾을 수 없어요'; end if;
  delete from post_reacts where post_id = p_id and user_id = u and kind = p_kind;
  if not found then insert into post_reacts (post_id, user_id, kind) values (p_id, u, p_kind); end if;
end $$;

do $$ declare f text; begin
  foreach f in array array['set_post_tag(uuid,text)','toggle_react(uuid,text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- 내가 올린 글의 제목과 내용을 고칠 수 있게 해요. 여러 번 실행해도 괜찮아요.
create or replace function public.edit_post(p_id uuid, p_title text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user(); b text;
begin
  select board into b from posts where id = p_id and author_id = u;
  if b is null then raise exception '내가 올린 글만 고칠 수 있어요'; end if;
  if coalesce(trim(p_title), '') = '' or coalesce(trim(p_body), '') = '' then raise exception '제목과 내용을 모두 적어 주세요'; end if;
  if b = 'concern' and pt_has_contact(p_title || ' ' || p_body) then raise exception '전화번호, 카톡 아이디, 링크는 쓸 수 없어요'; end if;
  update posts set title = p_title, body = p_body where id = p_id and author_id = u;
end $$;
revoke all on function public.edit_post(uuid, text, text) from public, anon;
grant execute on function public.edit_post(uuid, text, text) to authenticated;

-- 운영자 현황: 오늘 숫자, 종류별 새 글, 메뉴별 하루 방문자 수. 여러 번 실행해도 괜찮아요.
-- 날짜는 한국 시간 기준이에요.
create or replace function public.pt_today() returns date language sql stable as $$ select (now() at time zone 'Asia/Seoul')::date $$;

-- 기도 완료(체크)를 누른 날을 기도 시간과 따로 알 수 있게 해요
alter table public.activity add column if not exists checked boolean not null default false;
create or replace function public.log_check(p_day date, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_day < current_date - 60 or p_day > current_date + 1 then return; end if;
  insert into activity (user_id, day, checked) values (u, p_day, coalesce(p_on, false))
    on conflict (user_id, day) do update set checked = excluded.checked;
end $$;

-- 메뉴별 방문: 한 사람이 하루에 여러 번 들어와도 한 번만 남아요. 90일이 지나면 지워요.
create table if not exists public.page_visits (
  day date not null,
  page text not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (day, page, user_id)
);
alter table public.page_visits enable row level security;
revoke all on public.page_visits from anon, authenticated;
create or replace function public.log_visit(p_page text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_page not in ('home', 'pray', 'diary-items', 'diary-time', 'diary-letter', 'diary-scrap', 'concern', 'story', 'rooms', 'relay', 'guide', 'tips') then return; end if;
  insert into page_visits (day, page, user_id) values (pt_today(), p_page, u) on conflict do nothing;
  if random() < 0.02 then delete from page_visits where day < pt_today() - 90; end if;
end $$;

create or replace view public.v_adm_visits as
  with v as (select * from page_visits where day > pt_today() - 8)
  select page, day, n from (
    select page, day, count(*)::int as n from v group by 1, 2
    union all select 'diary', day, count(distinct user_id)::int from v where page like 'diary-%' group by 2
    union all select 'all', day, count(distinct user_id)::int from v group by 2
  ) z where pt_can('현황');

create or replace view public.v_adm_today as
  with k as (select pt_today() as d, extract(epoch from (pt_today()::timestamp at time zone 'Asia/Seoul')) * 1000 as ms),
  pr as (select user_id from prayers, k where (at at time zone 'Asia/Seoul')::date = k.d)
  select
    (select count(*) from profiles, k where (created_at at time zone 'Asia/Seoul')::date = k.d)::int as joined,
    (select count(*) from activity, k where day = k.d and checked)::int as checked,
    (select count(*) from activity, k where day = k.d and minutes > 0)::int as timed,
    (select count(distinct user_id) from pr)::int as interceders,
    (select count(*) from pr)::int as intercessions,
    (select count(*) from (select user_id from activity, k where day = k.d and (checked or prayed or minutes > 0) union select user_id from pr) z)::int as prayed,
    (select coalesce(sum((select count(*) from jsonb_array_elements(case when jsonb_typeof(s.data->'items') = 'array' then s.data->'items' else '[]'::jsonb end) x
        where (x->>'made') ~ '^[0-9]+$' and (x->>'made')::bigint >= k.ms)), 0) from user_state s, k)::int as items,
    (select json_object_agg(board, n) from (select board, count(*) as n from posts, k where room_id is null and (created_at at time zone 'Asia/Seoul')::date = k.d group by 1) z) as boards
  where pt_can('현황');

grant select on public.v_adm_visits, public.v_adm_today to authenticated;
revoke all on public.v_adm_visits, public.v_adm_today from anon;
revoke all on function public.log_check(date, boolean) from public, anon;
grant execute on function public.log_check(date, boolean) to authenticated;
revoke all on function public.log_visit(text) from public, anon;
grant execute on function public.log_visit(text) to authenticated;
-- 골방 기도: 운영자 현황에서 골방 기도를 쓴 사람 수를 볼 수 있게 해요. 여러 번 실행해도 괜찮아요.
create or replace function public.log_visit(p_page text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  if p_page not in ('home', 'pray', 'diary-items', 'diary-time', 'diary-letter', 'diary-scrap', 'concern', 'story', 'rooms', 'relay', 'guide', 'tips',
                    'closet', 'closet-pray', 'closet-note', 'closet-music', 'howto') then return; end if;
  insert into page_visits (day, page, user_id) values (pt_today(), p_page, u) on conflict do nothing;
  if random() < 0.02 then delete from page_visits where day < pt_today() - 90; end if;
end $$;

-- 릴레이 기도 수정: 전체 릴레이는 릴레이 권한이 있는 운영진이, 모임 릴레이는 방장이 고칠 수 있어요. 여러 번 실행해도 괜찮아요.
create or replace function public.relay_update(p_id uuid, p_by text, p_title text, p_descr text, p_start date, p_days int) returns void
language plpgsql security definer set search_path = public as $$
declare l relays;
begin
  select * into l from relays where id = p_id;
  if l.id is null then raise exception '릴레이를 찾을 수 없어요'; end if;
  if not ((l.room_id is null and pt_can('릴레이')) or exists (select 1 from rooms r where r.id = l.room_id and r.leader_id = auth.uid())) then
    raise exception '고칠 권한이 없어요'; end if;
  update relays set by_name = coalesce(nullif(p_by, ''), by_name), title = coalesce(nullif(p_title, ''), title), descr = coalesce(p_descr, descr),
    start_day = coalesce(p_start, start_day), days = coalesce(p_days, days) where id = p_id;
  delete from relay_slots where relay_id = p_id and (day < coalesce(p_start, l.start_day) or day > coalesce(p_start, l.start_day) + coalesce(p_days, l.days) - 1);
end $$;
grant execute on function public.relay_update(uuid, text, text, text, date, int) to authenticated;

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

-- 회원 탈퇴: 앱 안에서 스스로 탈퇴할 수 있어요 (앱스토어·플레이스토어 필수). 여러 번 실행해도 괜찮아요.
-- 탈퇴하면 회원 정보, 내가 쓴 글·댓글·기도 기록, 개인 기도 노트가 모두 지워져요.
-- 내가 방장인 모임방은 다른 멤버가 있으면 가장 먼저 들어온 멤버가 방장을 이어받고, 혼자 있던 방은 지워져요.
create or replace function public.delete_account(p_confirm text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); r record; heir uuid;
begin
  if u is null then raise exception '로그인이 필요해요'; end if;
  if coalesce(trim(p_confirm), '') <> '탈퇴' then raise exception '"탈퇴"라고 적어 주세요'; end if;
  if exists (select 1 from staff where user_id = u and role = '최고 관리자')
     and not exists (select 1 from staff where user_id <> u and role = '최고 관리자')
     and exists (select 1 from profiles where id <> u) then
    raise exception '최고 관리자는 다른 분께 최고 관리자를 넘긴 뒤 탈퇴할 수 있어요';
  end if;
  for r in select id from rooms where leader_id = u loop
    select m.user_id into heir from room_members m where m.room_id = r.id and m.user_id <> u order by m.joined_at limit 1;
    if heir is not null then update rooms set leader_id = heir where id = r.id; end if;
  end loop;
  delete from auth.users where id = u;
end $$;
revoke all on function public.delete_account(text) from public, anon;
grant execute on function public.delete_account(text) to authenticated;

-- 푸시 알림 (스토어 앱): 앱을 닫아 둬도 폰에 알림이 와요. 여러 번 실행해도 괜찮아요.
-- 1) 앱이 폰의 알림 번호(토큰)를 push_tokens에 저장해요.
-- 2) 댓글, 함께 기도, 모임방 공지·기도 제목 요청·새 글, 사연 답장이 생기면 push_queue에 보낼 알림이 쌓여요.
-- 3) Edge Function "push"가 쌓인 알림을 Firebase로 보내요.

create table if not exists public.push_tokens (
  token text primary key check (char_length(token) between 20 and 4096),
  user_id uuid not null references auth.users(id) on delete cascade,
  platform text not null default '' check (platform in ('', 'ios', 'android')),
  updated_at timestamptz not null default now()
);
create index if not exists push_tokens_user on public.push_tokens(user_id);
create table if not exists public.push_queue (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  title text not null,
  body text not null default '',
  link text not null default '',
  created_at timestamptz not null default now(),
  sent_at timestamptz
);
create index if not exists push_queue_wait on public.push_queue(created_at) where sent_at is null;
alter table public.push_tokens enable row level security;
alter table public.push_queue enable row level security;
revoke all on public.push_tokens, public.push_queue from anon, authenticated;

create or replace function public.push_register(p_token text, p_platform text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := pt_require_user();
begin
  insert into push_tokens (token, user_id, platform) values (p_token, u, coalesce(p_platform, ''))
    on conflict (token) do update set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
end $$;

create or replace function public.push_unregister(p_token text) returns void
language sql security definer set search_path = public as $$
  delete from push_tokens where token = p_token and user_id = auth.uid();
$$;

-- 알림을 쌓아요. 앱을 설치한(토큰이 있는) 사람에게만 쌓고, 같은 알림이 짧은 시간에 여러 번 쌓이지 않게 해요.
create or replace function public.pt_push(p_user uuid, p_title text, p_body text, p_link text, p_quiet interval default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_user is null or p_user = auth.uid() then return; end if;
  if not exists (select 1 from push_tokens where user_id = p_user) then return; end if;
  if p_quiet is not null and exists (select 1 from push_queue where user_id = p_user and link = p_link and title = p_title and created_at > now() - p_quiet) then return; end if;
  insert into push_queue (user_id, title, body, link) values (p_user, left(p_title, 80), left(coalesce(p_body, ''), 140), coalesce(p_link, ''));
end $$;

-- 내 글에 댓글
create or replace function public.pt_push_comment() returns trigger language plpgsql security definer set search_path = public as $$
declare p posts;
begin
  select * into p from posts where id = new.post_id;
  if p.id is not null then perform pt_push(p.author_id, '내 기도 제목에 댓글이 달렸어요', new.author_name || ': ' || new.text, 'post:' || p.id); end if;
  return new;
end $$;
drop trigger if exists pt_push_comment on public.comments;
create trigger pt_push_comment after insert on public.comments for each row execute function public.pt_push_comment();

-- 내 글에 함께 기도 (같은 글은 6시간에 한 번만)
create or replace function public.pt_push_prayer() returns trigger language plpgsql security definer set search_path = public as $$
declare p posts; n int;
begin
  select * into p from posts where id = new.post_id;
  if p.id is null then return new; end if;
  select count(*) into n from prayers where post_id = p.id;
  perform pt_push(p.author_id, '성도들이 함께 기도하고 있어요', '"' || left(p.title, 30) || '"에 ' || n || '명이 함께 기도했어요', 'post:' || p.id, interval '6 hours');
  return new;
end $$;
drop trigger if exists pt_push_prayer on public.prayers;
create trigger pt_push_prayer after insert on public.prayers for each row execute function public.pt_push_prayer();

-- 사연 1:1 대화 답장 (내용은 알림에 넣지 않아요)
create or replace function public.pt_push_chat() returns trigger language plpgsql security definer set search_path = public as $$
declare p posts;
begin
  select * into p from posts where id = new.post_id;
  if p.id is null then return new; end if;
  if new.from_author then perform pt_push(new.responder_id, '사연에 답장이 왔어요', '앱에서 확인해 주세요', 'post:' || p.id, interval '10 minutes');
  else perform pt_push(p.author_id, '내 사연에 답이 왔어요', '앱에서 확인해 주세요', 'post:' || p.id, interval '10 minutes'); end if;
  return new;
end $$;
drop trigger if exists pt_push_chat on public.chats;
create trigger pt_push_chat after insert on public.chats for each row execute function public.pt_push_chat();

-- 모임방 새 글 (같은 방은 30분에 한 번만)
create or replace function public.pt_push_room_post() returns trigger language plpgsql security definer set search_path = public as $$
declare r rooms; m record;
begin
  if new.room_id is null then return new; end if;
  select * into r from rooms where id = new.room_id;
  for m in select user_id from room_members where room_id = new.room_id and user_id <> new.author_id loop
    perform pt_push(m.user_id, r.name || '에 새 기도 제목', new.author_name || ': ' || new.title, 'room:' || r.id, interval '30 minutes');
  end loop;
  return new;
end $$;
drop trigger if exists pt_push_room_post on public.posts;
create trigger pt_push_room_post after insert on public.posts for each row execute function public.pt_push_room_post();

-- 모임방 공지
create or replace function public.pt_push_room_notice() returns trigger language plpgsql security definer set search_path = public as $$
declare r rooms; m record;
begin
  select * into r from rooms where id = new.room_id;
  for m in select user_id from room_members where room_id = new.room_id and user_id <> r.leader_id loop
    perform pt_push(m.user_id, r.name || ' 공지', new.text, 'room:' || r.id);
  end loop;
  return new;
end $$;
drop trigger if exists pt_push_room_notice on public.room_notices;
create trigger pt_push_room_notice after insert on public.room_notices for each row execute function public.pt_push_room_notice();

-- 이번 주 기도 제목 요청
create or replace function public.pt_push_room_ask() returns trigger language plpgsql security definer set search_path = public as $$
declare m record;
begin
  if new.ask_at is null or new.ask_at is not distinct from old.ask_at then return new; end if;
  for m in select user_id from room_members where room_id = new.id and user_id <> new.leader_id loop
    perform pt_push(m.user_id, '이번 주 기도 제목을 나눠 주세요', pt_name(new.leader_id) || '님이 ' || new.name || ' 기도 제목을 모으고 있어요', 'room:' || new.id);
  end loop;
  return new;
end $$;
drop trigger if exists pt_push_room_ask on public.rooms;
create trigger pt_push_room_ask after update of ask_at on public.rooms for each row execute function public.pt_push_room_ask();

-- Edge Function "push"만 쓰는 함수 (서버 키로만 실행돼요)
create or replace function public.push_claim(p_limit int default 200) returns table (id bigint, token text, platform text, title text, body text, link text)
language plpgsql security definer set search_path = public as $$
declare ids bigint[];
begin
  delete from push_queue where created_at < now() - interval '3 days';
  with q as (
    update push_queue set sent_at = now() where push_queue.id in (
      select x.id from push_queue x where x.sent_at is null order by x.id limit greatest(1, least(p_limit, 500)) for update skip locked)
    returning push_queue.id, push_queue.user_id, push_queue.title, push_queue.body, push_queue.link)
  select array_agg(q.id) into ids from q;
  return query select q2.id, t.token, t.platform, q2.title, q2.body, q2.link
    from push_queue q2 join push_tokens t on t.user_id = q2.user_id where q2.id = any (coalesce(ids, '{}'));
end $$;
create or replace function public.push_drop_tokens(p_tokens text[]) returns void
language sql security definer set search_path = public as $$
  delete from push_tokens where token = any (p_tokens);
$$;

revoke all on function public.pt_push(uuid, text, text, text, interval) from public, anon, authenticated;
revoke all on function public.push_claim(int) from public, anon, authenticated;
revoke all on function public.push_drop_tokens(text[]) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.push_claim(int) to service_role;
    grant execute on function public.push_drop_tokens(text[]) to service_role;
  end if;
end $$;
revoke all on function public.push_register(text, text) from public, anon;
grant execute on function public.push_register(text, text) to authenticated;
revoke all on function public.push_unregister(text) from public, anon;
grant execute on function public.push_unregister(text) to authenticated;

-- 16. 교회 릴레이 기도: 교회를 개설한 사람(교회 관리자)이 권한을 준 성도도 릴레이를 열 수 있어요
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
