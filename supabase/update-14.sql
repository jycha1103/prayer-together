-- 새로 가입한 성도를 세상의빛 교회에 자동으로 넣던 것을 멈춰요.
-- 이제는 앱에서 "교회 모임방에 등록할까요?"를 물어보고, 교회 관리자가 수락해야 들어가요.
-- 이미 들어가 있는 성도는 그대로 둬요.
drop trigger if exists pt_join_default_church on public.profiles;
drop function if exists public.pt_join_default_church();

-- 교회 개설 신청 때 주소와 담임목사를 꼭 받아요.
create or replace function public.pt_church_req_check() returns trigger language plpgsql set search_path = public as $$
begin
  if new.status = 'wait' and (coalesce(trim(new.place), '') = '' or coalesce(trim(new.pastor), '') = '') then
    raise exception '교회 주소와 담임목사를 적어 주세요';
  end if;
  return new;
end $$;
drop trigger if exists pt_church_req_check on public.churches;
create trigger pt_church_req_check before insert on public.churches for each row execute function public.pt_church_req_check();
