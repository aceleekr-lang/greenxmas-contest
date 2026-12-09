-- 꾸물냥 그림 사전공모 (선샤인 그린 크리스마스 마켓)
-- 기존 통합 Supabase 프로젝트의 SQL Editor에서 한 번 실행하세요. 모든 객체는 mg_ 접두어.

-- 1) 관리자 목록 (Supabase Auth로 로그인한 이메일)
create table if not exists public.mg_admins (
  email text primary key
);
alter table public.mg_admins enable row level security;
-- 정책 없음 = 일반 사용자는 읽기/쓰기 불가 (아래 함수에서만 확인)

create or replace function public.mg_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.mg_admins where email = auth.jwt() ->> 'email');
$$;

-- 2) 설정 (발표 공개 여부)
create table if not exists public.mg_contest_settings (
  id int primary key default 1 check (id = 1),
  published boolean not null default false,
  deadline timestamptz not null default '2026-12-16 23:59:59+09'
);
insert into public.mg_contest_settings (id) values (1) on conflict do nothing;
alter table public.mg_contest_settings enable row level security;
drop policy if exists "settings read" on public.mg_contest_settings;
create policy "settings read" on public.mg_contest_settings for select using (true);
drop policy if exists "settings admin" on public.mg_contest_settings;
create policy "settings admin" on public.mg_contest_settings for update using (public.mg_is_admin());

-- 3) 접수
create table if not exists public.mg_contest_entries (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  kind text not null check (kind in ('child','adult')),
  name text not null check (char_length(name) between 1 and 30),
  guardian_name text check (guardian_name is null or char_length(guardian_name) <= 30),
  phone text not null check (phone ~ '^01[0-9]{8,9}$'),
  sns_url text not null check (sns_url ~* '^https?://'),
  title text check (title is null or char_length(title) <= 40),
  image_path text not null,
  agree_privacy boolean not null check (agree_privacy),
  agree_display boolean not null check (agree_display),
  agree_guardian boolean not null default false,
  hidden boolean not null default false,
  selected boolean not null default false,
  check (kind = 'adult' or (guardian_name is not null and agree_guardian))
);
alter table public.mg_contest_entries enable row level security;
-- 일반 사용자: 직접 읽기/쓰기 불가 (접수는 mg_contest_submit 함수, 갤러리는 mg_contest_gallery 함수로만)
drop policy if exists "entries admin read" on public.mg_contest_entries;
create policy "entries admin read" on public.mg_contest_entries for select using (public.mg_is_admin());
drop policy if exists "entries admin update" on public.mg_contest_entries;
create policy "entries admin update" on public.mg_contest_entries for update using (public.mg_is_admin());
drop policy if exists "entries admin delete" on public.mg_contest_entries;
create policy "entries admin delete" on public.mg_contest_entries for delete using (public.mg_is_admin());

-- 같은 「이름 + 휴대폰」은 1회만 선정 (형제자매는 이름이 달라 각각 가능)
create unique index if not exists mg_contest_one_win
  on public.mg_contest_entries (name, phone) where selected;

-- 선정은 최대 10명
create or replace function public.mg_contest_check_max() returns trigger
language plpgsql as $$
begin
  if new.selected and (select count(*) from public.mg_contest_entries where selected and id <> new.id) >= 10 then
    raise exception '선정은 최대 10명까지입니다';
  end if;
  return new;
end $$;
drop trigger if exists mg_contest_max on public.mg_contest_entries;
create trigger mg_contest_max before update of selected on public.mg_contest_entries
  for each row execute function public.mg_contest_check_max();

-- 4) 접수 함수 (마감 확인 포함)
create or replace function public.mg_contest_submit(
  p_kind text, p_name text, p_guardian text, p_phone text, p_sns text, p_title text,
  p_image text, p_privacy boolean, p_display boolean, p_guardian_ok boolean
) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if now() > (select deadline from public.mg_contest_settings where id = 1) then
    raise exception '접수가 마감되었습니다';
  end if;
  if p_image !~ '^entries/[0-9a-f-]{36}\.jpg$' then
    raise exception '잘못된 그림 파일입니다';
  end if;
  insert into public.mg_contest_entries
    (kind, name, guardian_name, phone, sns_url, title, image_path, agree_privacy, agree_display, agree_guardian)
  values
    (p_kind, trim(p_name), nullif(trim(coalesce(p_guardian,'')),''), regexp_replace(p_phone,'[^0-9]','','g'),
     trim(p_sns), nullif(trim(coalesce(p_title,'')),''), p_image, p_privacy, p_display, coalesce(p_guardian_ok,false))
  returning id into v_id;
  return v_id;
end $$;
grant execute on function public.mg_contest_submit to anon, authenticated;

-- 5) 갤러리 함수 (개인정보 없이: 이름 가림, 연락처·SNS 주소 제외)
create or replace function public.mg_contest_gallery()
returns table (id uuid, created_at timestamptz, masked_name text, title text, image_path text, winner boolean)
language sql stable security definer set search_path = public as $$
  select e.id, e.created_at,
    case when char_length(e.name) <= 1 then e.name
         when char_length(e.name) = 2 then left(e.name,1) || '*'
         else left(e.name,1) || repeat('*', char_length(e.name)-2) || right(e.name,1) end,
    e.title, e.image_path,
    (e.selected and s.published)
  from public.mg_contest_entries e, public.mg_contest_settings s
  where not e.hidden and s.id = 1
  order by (e.selected and s.published) desc, e.created_at desc;
$$;
grant execute on function public.mg_contest_gallery to anon, authenticated;

-- 6) 그림 저장소 (공개 읽기, 마감 전까지 누구나 올리기만 가능)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('mg-contest', 'mg-contest', true, 5242880, array['image/jpeg'])
on conflict (id) do nothing;
drop policy if exists "mg contest upload" on storage.objects;
create policy "mg contest upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'mg-contest' and name like 'entries/%'
              and now() <= (select deadline from public.mg_contest_settings where id = 1));
drop policy if exists "mg contest admin delete" on storage.objects;
create policy "mg contest admin delete" on storage.objects for delete
  using (bucket_id = 'mg-contest' and public.mg_is_admin());

-- 7) 관리자 등록 — 아래 이메일을 실제 관리자 이메일로 바꿔 실행
--    (Supabase 대시보드 > Authentication > Users 에서 같은 이메일로 사용자를 먼저 만드세요)
-- insert into public.mg_admins (email) values ('admin@example.com');
