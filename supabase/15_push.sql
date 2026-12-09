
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
