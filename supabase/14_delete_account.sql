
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
