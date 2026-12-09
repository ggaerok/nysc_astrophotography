-- =====================================================================
-- 채팅 웹서비스 Supabase 스키마 (v2: 소속·이름 입장, 접속자 목록, 내보내기)
-- Supabase 대시보드 > SQL Editor 에 전체를 붙여넣고 한 번 실행하세요.
-- 여러 번 실행해도 안전하며, v1 이 설치된 프로젝트에 다시 실행하면 v2 로 갱신됩니다.
-- 사용자(anon)는 테이블에 직접 접근할 수 없고, 아래 함수(RPC)로만 참여합니다.
-- =====================================================================

-- ---------- 설정 (한도 가드 값) ----------
create table if not exists public.app_settings (
  id                  int primary key default 1 check (id = 1),
  max_msgs_per_user   int     not null default 10,
  max_photos_per_user int     not null default 10,
  assumed_recipients  int     not null default 150,
  rt_message_limit    bigint  not null default 2000000,
  rt_guard_ratio      numeric not null default 0.95
);
alter table public.app_settings add column if not exists max_online int not null default 199; -- 동시 접속 상한(운영자 1명 제외)
insert into public.app_settings (id) values (1) on conflict (id) do nothing;

-- ---------- 채팅방 ----------
create table if not exists public.rooms (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 1 and 50),
  token      text not null unique check (token ~ '^[a-z0-9]{10,32}$'),
  status     text not null default 'open' check (status in ('open', 'closed')),
  created_at timestamptz not null default now(),
  closed_at  timestamptz
);
create unique index if not exists rooms_one_open on public.rooms ((true)) where status = 'open';

-- ---------- 참여자 (소속 + 이름) ----------
create table if not exists public.participants (
  room_id     uuid not null references public.rooms(id) on delete cascade,
  client_id   uuid not null,                       -- 브라우저가 가진 비밀 값 (다른 사용자에게 노출하지 않음)
  affiliation text not null check (char_length(affiliation) between 1 and 20),
  name        text not null check (char_length(name) between 1 and 20),
  status      text not null default 'in' check (status in ('in', 'left', 'kicked')),
  joined_at   timestamptz not null default now(),
  last_seen   timestamptz not null default now(),
  primary key (room_id, client_id)
);

-- ---------- 메시지 ----------
create table if not exists public.messages (
  id         bigint generated always as identity primary key,
  room_id    uuid not null references public.rooms(id) on delete cascade,
  client_id  uuid,
  sender     text not null check (sender in ('user', 'admin')),
  nickname   text not null,
  body       text not null check (char_length(body) between 1 and 300),
  created_at timestamptz not null default now()
);
alter table public.messages drop constraint if exists messages_nickname_check;
alter table public.messages add  constraint messages_nickname_check check (char_length(nickname) between 1 and 50);
create index if not exists messages_room_idx   on public.messages (room_id, id);
create index if not exists messages_client_idx on public.messages (room_id, client_id);

-- ---------- 사진 메타데이터 ----------
create table if not exists public.photos (
  id          bigint generated always as identity primary key,
  room_id     uuid not null references public.rooms(id) on delete cascade,
  client_id   uuid not null,
  nickname    text not null,
  path        text not null unique,
  thumb_path  text not null,
  size_bytes  int  not null check (size_bytes > 0 and size_bytes <= 614400),
  thumb_bytes int  not null check (thumb_bytes > 0 and thumb_bytes <= 102400),
  created_at  timestamptz not null default now()
);
alter table public.photos drop constraint if exists photos_size_bytes_check;
alter table public.photos add  constraint photos_size_bytes_check check (size_bytes > 0 and size_bytes <= 614400);
alter table public.photos drop constraint if exists photos_nickname_check;
alter table public.photos add  constraint photos_nickname_check check (char_length(nickname) between 1 and 50);
create index if not exists photos_room_idx   on public.photos (room_id, id);
create index if not exists photos_client_idx on public.photos (room_id, client_id);

-- ---------- 월별 사용량 추정 카운터 ----------
-- Supabase 결제 주기(매월 23일 시작, UTC)를 키로 사용
create or replace function public.cycle_key() returns text
language sql stable set search_path = public as $$
  select to_char(case when extract(day from (now() at time zone 'utc')) >= 23
    then date_trunc('month', now() at time zone 'utc') + interval '22 days'
    else date_trunc('month', now() at time zone 'utc') - interval '1 month' + interval '22 days' end, 'YYYY-MM-DD');
$$;

create table if not exists public.usage_monthly (
  month        text primary key,
  egress_bytes bigint not null default 0,
  rt_messages  bigint not null default 0
);
alter table public.usage_monthly add column if not exists cached_bytes bigint not null default 0;
alter table public.usage_monthly add column if not exists peak_conn int not null default 0;
alter table public.usage_monthly add column if not exists synced_at timestamptz;

-- ---------- 헬퍼 ----------
create or replace function public.is_admin() returns boolean
language sql stable as $$
  select coalesce(auth.role(), '') = 'authenticated'
     and coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) = false;
$$;

create or replace function public.is_room_open(p_room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.rooms where id = p_room and status = 'open');
$$;

-- 스토리지 업로드 권한 확인: 폴더 경로 = <방id>/<참여자id>/ 이고, 열린 방의 입장 완료 참여자여야 함
create or replace function public.can_upload(p_room text, p_client text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if p_room is null or p_client is null
     or p_room   !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     or p_client !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return false;
  end if;
  return exists (
    select 1 from public.participants pa join public.rooms r on r.id = pa.room_id
    where pa.room_id = p_room::uuid and pa.client_id = p_client::uuid
      and pa.status = 'in' and r.status = 'open'
  );
end;
$$;
drop function if exists public.is_room_open_text(text);

-- ---------- 사용자용 RPC ----------
-- 방 확인 (토큰)
create or replace function public.get_open_room(p_token text)
returns table (id uuid, name text)
language sql stable security definer set search_path = public as $$
  select r.id, r.name from public.rooms r where r.token = p_token and r.status = 'open' limit 1;
$$;

-- 입장: 소속·이름을 모두 입력해야 참여 가능. 반환: ok | closed | invalid | kicked | full
create or replace function public.join_room(p_room uuid, p_client uuid, p_affil text, p_name text)
returns text language plpgsql security definer set search_path = public as $$
declare
  a text := btrim(coalesce(p_affil, ''));
  n text := btrim(coalesce(p_name, ''));
  s public.app_settings;
  online int;
begin
  if not public.is_room_open(p_room) then return 'closed'; end if;
  if char_length(a) < 1 or char_length(a) > 20 or char_length(n) < 1 or char_length(n) > 20 then return 'invalid'; end if;
  if p_client is null then return 'invalid'; end if;

  -- 내보내진 사람은 같은 기기 또는 같은 소속·이름으로 재입장 불가
  if exists (
    select 1 from public.participants
    where room_id = p_room and status = 'kicked'
      and (client_id = p_client or (lower(affiliation) = lower(a) and lower(name) = lower(n)))
  ) then return 'kicked'; end if;

  select * into s from public.app_settings where id = 1;
  select count(*) into online from public.participants
    where room_id = p_room and status = 'in' and last_seen > now() - interval '60 seconds' and client_id <> p_client;
  if online >= s.max_online then return 'full'; end if;

  insert into public.participants (room_id, client_id, affiliation, name)
  values (p_room, p_client, a, n)
  on conflict (room_id, client_id) do update
    set affiliation = excluded.affiliation, name = excluded.name, status = 'in', last_seen = now()
    where public.participants.status <> 'kicked';

  -- 이번 결제주기 동시 접속 최고치 기록 (접속자 + 운영자 1)
  insert into public.usage_monthly (month, peak_conn) values (public.cycle_key(), online + 2)
  on conflict (month) do update
    set peak_conn = greatest(public.usage_monthly.peak_conn, excluded.peak_conn);
  return 'ok';
end;
$$;

-- 접속 유지 신호(약 25초마다). 반환: ok | closed | kicked | unknown
create or replace function public.heartbeat(p_room uuid, p_client uuid) returns text
language plpgsql security definer set search_path = public as $$
declare st text;
begin
  if not public.is_room_open(p_room) then return 'closed'; end if;
  select status into st from public.participants where room_id = p_room and client_id = p_client;
  if st is null then return 'unknown'; end if;
  if st = 'kicked' then return 'kicked'; end if;
  update public.participants set last_seen = now(), status = 'in' where room_id = p_room and client_id = p_client;
  return 'ok';
end;
$$;

create or replace function public.leave_room(p_room uuid, p_client uuid) returns void
language sql security definer set search_path = public as $$
  update public.participants set status = 'left', last_seen = now()
  where room_id = p_room and client_id = p_client and status = 'in';
$$;

-- 메시지 전송 (입장 완료 + 한도 검사는 트리거에서)
create or replace function public.send_message(p_room uuid, p_client uuid, p_body text) returns json
language plpgsql security definer set search_path = public as $$
declare mid bigint; nick text;
begin
  if not public.is_room_open(p_room) then raise exception 'room_closed'; end if;
  insert into public.messages (room_id, client_id, sender, nickname, body)
  values (p_room, p_client, 'user', '-', btrim(coalesce(p_body, '')))
  returning id, nickname into mid, nick;
  return json_build_object('id', mid, 'nick', nick);
end;
$$;

-- 최근 대화 60건 (입장 완료 참여자만). client_id 는 노출하지 않고 mine 만 반환
create or replace function public.get_history(p_room uuid, p_client uuid) returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from public.participants where room_id = p_room and client_id = p_client and status = 'in')
     or not public.is_room_open(p_room) then
    return '[]'::json;
  end if;
  return (
    select coalesce(json_agg(t order by t.id), '[]'::json) from (
      select id, sender, nickname, body, (client_id = p_client) as mine
      from public.messages where room_id = p_room order by id desc limit 60
    ) t
  );
end;
$$;

-- 사진 등록 (파일 업로드 후 호출). 경로는 반드시 <방id>/<참여자id>/ 로 시작
create or replace function public.register_photo(
  p_room uuid, p_client uuid, p_path text, p_thumb text, p_size int, p_tsize int
) returns void language plpgsql security definer set search_path = public as $$
declare prefix text := p_room::text || '/' || p_client::text || '/';
begin
  if not public.is_room_open(p_room) then raise exception 'room_closed'; end if;
  if left(p_path, length(prefix)) <> prefix or left(p_thumb, length(prefix)) <> prefix then
    raise exception 'bad_path';
  end if;
  insert into public.photos (room_id, client_id, nickname, path, thumb_path, size_bytes, thumb_bytes)
  values (p_room, p_client, '-', p_path, p_thumb, p_size, p_tsize);
end;
$$;

-- ---------- 트리거: 메시지 ----------
create or replace function public.messages_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s    public.app_settings;
  p    public.participants;
  cnt  int;
  used bigint;
  m    text := public.cycle_key();
begin
  select * into s from public.app_settings where id = 1;

  if new.sender = 'user' then
    select * into p from public.participants where room_id = new.room_id and client_id = new.client_id;
    if not found or p.status <> 'in' then raise exception 'not_participant'; end if;
    new.nickname := left(p.affiliation || ' · ' || p.name, 50);   -- 표시 이름은 서버가 확정

    select count(*) into cnt from public.messages
      where room_id = new.room_id and client_id = new.client_id and sender = 'user';
    if cnt >= s.max_msgs_per_user then raise exception 'message_limit_user'; end if;

    select coalesce(rt_messages, 0) into used from public.usage_monthly where month = m;
    if coalesce(used, 0) + s.assumed_recipients + 1 > s.rt_message_limit * s.rt_guard_ratio then
      raise exception 'message_limit_month';
    end if;
  end if;

  insert into public.usage_monthly (month, egress_bytes, rt_messages)
  values (
    m,
    (octet_length(new.body) + octet_length(new.nickname) + 200)::bigint * s.assumed_recipients,
    s.assumed_recipients + 1
  )
  on conflict (month) do update
    set egress_bytes = public.usage_monthly.egress_bytes + excluded.egress_bytes,
        rt_messages  = public.usage_monthly.rt_messages  + excluded.rt_messages;
  return new;
end;
$$;
drop trigger if exists trg_messages_guard on public.messages;
create trigger trg_messages_guard before insert on public.messages
  for each row execute function public.messages_guard();

-- ---------- 트리거: 사진 ----------
create or replace function public.photos_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s   public.app_settings;
  p   public.participants;
  cnt int;
  m   text := public.cycle_key();
begin
  select * into s from public.app_settings where id = 1;
  select * into p from public.participants where room_id = new.room_id and client_id = new.client_id;
  if not found or p.status <> 'in' then raise exception 'not_participant'; end if;
  new.nickname := left(p.affiliation || ' · ' || p.name, 50);

  select count(*) into cnt from public.photos where room_id = new.room_id and client_id = new.client_id;
  if cnt >= s.max_photos_per_user then raise exception 'photo_limit'; end if;

  insert into public.usage_monthly (month, rt_messages) values (m, 1)
  on conflict (month) do update set rt_messages = public.usage_monthly.rt_messages + 1;
  return new;
end;
$$;
drop trigger if exists trg_photos_guard on public.photos;
create trigger trg_photos_guard before insert on public.photos
  for each row execute function public.photos_guard();

-- ---------- 운영자 전용 RPC ----------
create or replace function public.add_egress(p_bytes bigint) returns void
language plpgsql security definer set search_path = public as $$
declare m text := public.cycle_key();
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if p_bytes is null or p_bytes <= 0 or p_bytes > 5000000000 then return; end if;
  insert into public.usage_monthly (month, egress_bytes) values (m, p_bytes)
  on conflict (month) do update set egress_bytes = public.usage_monthly.egress_bytes + excluded.egress_bytes;
end;
$$;

create or replace function public.get_usage() returns json
language plpgsql security definer set search_path = public, storage as $$
declare
  m  text := public.cycle_key();
  u  public.usage_monthly;
  s  public.app_settings;
  st bigint;
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  select * into u from public.usage_monthly where month = m;
  select * into s from public.app_settings where id = 1;
  select coalesce(sum((metadata ->> 'size')::bigint), 0) into st
    from storage.objects where bucket_id = 'photos';
  return json_build_object(
    'month', m,
    'egress_bytes', coalesce(u.egress_bytes, 0),
    'cached_bytes', coalesce(u.cached_bytes, 0),
    'rt_messages', coalesce(u.rt_messages, 0),
    'peak_conn', coalesce(u.peak_conn, 0),
    'online_now', (select count(*) from public.participants where status = 'in' and last_seen > now() - interval '60 seconds'),
    'synced_at', u.synced_at,
    'storage_bytes', st,
    'db_bytes', pg_database_size(current_database()),
    'rt_limit', s.rt_message_limit,
    'max_msgs', s.max_msgs_per_user,
    'max_photos', s.max_photos_per_user
  );
end;
$$;

create or replace function public.reset_usage() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  delete from public.usage_monthly where month = public.cycle_key();
end;
$$;

-- 접속자 목록 (최근 60초 이내 신호가 있으면 '접속중')
create or replace function public.get_participants(p_room uuid) returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  return (
    select coalesce(json_agg(json_build_object(
        'client_id', client_id, 'affiliation', affiliation, 'name', name, 'status', status,
        'online', (status = 'in' and last_seen > now() - interval '60 seconds')
      ) order by (status = 'in' and last_seen > now() - interval '60 seconds') desc, joined_at), '[]'::json)
    from public.participants where room_id = p_room
  );
end;
$$;

-- 내보내기 (같은 기기·같은 소속+이름은 재입장 불가)
create or replace function public.kick_participant(p_room uuid, p_client uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  s public.app_settings;
  m text := public.cycle_key();
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  select * into s from public.app_settings where id = 1;
  update public.participants set status = 'kicked' where room_id = p_room and client_id = p_client;
  -- 내보내기 알림 방송 1건(수신자 포함) 추정치 반영
  insert into public.usage_monthly (month, rt_messages) values (m, s.assumed_recipients + 1)
  on conflict (month) do update set rt_messages = public.usage_monthly.rt_messages + excluded.rt_messages;
end;
$$;

-- 채팅 종료: 방을 닫고 채팅·접속자 기록 삭제
create or replace function public.close_room(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  -- 방(이름 포함)을 삭제하면 messages / participants / photos 가 on delete cascade 로 함께 삭제됨.
  -- usage_monthly(사용량 누적)는 방과 무관하므로 유지됨.
  delete from public.rooms where id = p_room;
end;
$$;

-- ---------- 권한 ----------
revoke all on function public.add_egress(bigint)           from public, anon;
revoke all on function public.get_usage()                  from public, anon;
revoke all on function public.reset_usage()                from public, anon;
revoke all on function public.close_room(uuid)             from public, anon;
revoke all on function public.get_participants(uuid)       from public, anon;
revoke all on function public.kick_participant(uuid, uuid) from public, anon;
grant execute on function public.add_egress(bigint)           to authenticated;
grant execute on function public.get_usage()                  to authenticated;
grant execute on function public.reset_usage()                to authenticated;
grant execute on function public.close_room(uuid)             to authenticated;
grant execute on function public.get_participants(uuid)       to authenticated;
grant execute on function public.kick_participant(uuid, uuid) to authenticated;

grant execute on function public.get_open_room(text)                          to anon, authenticated;
grant execute on function public.join_room(uuid, uuid, text, text)            to anon, authenticated;
grant execute on function public.heartbeat(uuid, uuid)                        to anon, authenticated;
grant execute on function public.leave_room(uuid, uuid)                       to anon, authenticated;
grant execute on function public.send_message(uuid, uuid, text)               to anon, authenticated;
grant execute on function public.get_history(uuid, uuid)                      to anon, authenticated;
grant execute on function public.register_photo(uuid, uuid, text, text, int, int) to anon, authenticated;
grant execute on function public.is_room_open(uuid)                           to anon, authenticated;
grant execute on function public.can_upload(text, text)                       to anon, authenticated;
grant execute on function public.is_admin()                                   to anon, authenticated;

grant usage on schema public to anon, authenticated;
-- v1 에서 열어 둔 사용자(anon) 직접 접근 권한 회수 → 사용자는 함수로만 참여
revoke all on public.messages from anon;
revoke all on public.photos   from anon;
grant usage, select on all sequences in schema public to authenticated;
grant select, insert, update, delete on public.rooms, public.messages, public.photos, public.participants to authenticated;

-- ---------- RLS ----------
alter table public.rooms         enable row level security;
alter table public.participants  enable row level security;
alter table public.messages      enable row level security;
alter table public.photos        enable row level security;
alter table public.app_settings  enable row level security;
alter table public.usage_monthly enable row level security;

drop policy if exists rooms_admin on public.rooms;
create policy rooms_admin on public.rooms for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists participants_admin on public.participants;
create policy participants_admin on public.participants for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists msg_admin on public.messages;
create policy msg_admin on public.messages for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists msg_anon_select on public.messages;
drop policy if exists msg_anon_insert on public.messages;

drop policy if exists photos_admin on public.photos;
create policy photos_admin on public.photos for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists photos_anon_insert on public.photos;

-- ---------- Storage: 비공개 버킷 'photos' ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', false, 614400, array['image/jpeg'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "photos anon upload" on storage.objects;
create policy "photos anon upload" on storage.objects for insert to anon
  with check (
    bucket_id = 'photos'
    and public.can_upload((storage.foldername(name))[1], (storage.foldername(name))[2])
  );

drop policy if exists "photos admin all" on storage.objects;
create policy "photos admin all" on storage.objects for all to authenticated
  using (bucket_id = 'photos' and public.is_admin())
  with check (bucket_id = 'photos' and public.is_admin());
-- anon 에는 SELECT 정책이 없으므로 업로드만 가능하고 읽을 수 없다.

-- ---------- Realtime ----------
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'photos'
  ) then
    alter publication supabase_realtime add table public.photos;
  end if;
end $$;


-- ===== v3: 채팅방 최대 5개 (방 번호 1~5 고정), 한 계정으로 PC 여러 대가 각자 다른 방을 운영 =====
-- 운영자 구분: 로그인 접속 식별값(JWT session_id). 방을 열면 방에 기록되고, 그 방의 관리 동작은 그 접속만 가능.
-- 무료 플랜 사용량(usage_monthly)은 모든 방이 공유한다.

alter table public.rooms add column if not exists slot smallint;
alter table public.rooms add column if not exists owner_session text;
alter table public.rooms add column if not exists owner_seen timestamptz not null default now();

-- 예전 방식의 종료된 방 기록 정리, 열려 있던 방은 번호 부여
delete from public.rooms where status <> 'open';
update public.rooms r set slot = x.n
  from (select id, row_number() over (order by created_at)::smallint as n from public.rooms where slot is null) x
  where r.id = x.id;
alter table public.rooms alter column slot set not null;
alter table public.rooms drop constraint if exists rooms_slot_check;
alter table public.rooms add  constraint rooms_slot_check check (slot between 1 and 5);
drop index if exists public.rooms_one_open;
create unique index if not exists rooms_slot_open on public.rooms (slot) where status = 'open';

-- ---------- 운영자 식별 ----------
create or replace function public.my_session() returns text
language sql stable set search_path = public as $$
  select nullif(auth.jwt() ->> 'session_id', '');
$$;

create or replace function public.is_room_owner(p_room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin()
     and exists (select 1 from public.rooms r
                 where r.id = p_room and r.owner_session is not null and r.owner_session = public.my_session());
$$;

create or replace function public.is_room_owner_path(p_room text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if p_room is null or p_room !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return false; end if;
  return public.is_room_owner(p_room::uuid);
end;
$$;

-- 방의 실시간 수신자 수 추정(접속 중인 사용자, 최소 1) — 사용량 추정에 사용
create or replace function public.room_recipients(p_room uuid) returns int
language sql stable security definer set search_path = public as $$
  select greatest(1, count(*))::int from public.participants
  where room_id = p_room and status = 'in' and last_seen > now() - interval '90 seconds';
$$;

-- ---------- 방 5칸 현황 / 열기 / 이어받기 / 소유 유지 ----------
create or replace function public.list_rooms() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  return (
    select json_agg(json_build_object(
        'slot', s.n,
        'room_id', r.id,
        'name', r.name,
        'created_at', r.created_at,
        'online', (select count(*) from public.participants p
                   where p.room_id = r.id and p.status = 'in' and p.last_seen > now() - interval '60 seconds'),
        'owner_active', coalesce(r.owner_seen > now() - interval '60 seconds', false),
        'mine', coalesce(r.owner_session = public.my_session(), false)
      ) order by s.n)
    from generate_series(1, 5) as s(n)
    left join public.rooms r on r.slot = s.n and r.status = 'open'
  );
end;
$$;

create or replace function public.open_room(p_slot int, p_name text, p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare
  r  public.rooms;
  nm text := btrim(coalesce(p_name, ''));
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if public.my_session() is null then raise exception 'no_session'; end if;
  if p_slot is null or p_slot < 1 or p_slot > 5 then raise exception 'bad_slot'; end if;
  if char_length(nm) < 1 or char_length(nm) > 50 then raise exception 'bad_name'; end if;
  begin
    insert into public.rooms (name, token, slot, owner_session, owner_seen)
    values (nm, p_token, p_slot::smallint, public.my_session(), now())
    returning * into r;
  exception when unique_violation then
    raise exception 'slot_taken';
  end;
  return row_to_json(r);
end;
$$;

create or replace function public.claim_room(p_room uuid, p_force boolean default false) returns json
language plpgsql security definer set search_path = public as $$
declare r public.rooms;
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if public.my_session() is null then raise exception 'no_session'; end if;
  select * into r from public.rooms where id = p_room and status = 'open' for update;
  if not found then return json_build_object('ok', false, 'reason', 'gone'); end if;
  if r.owner_session is distinct from public.my_session()
     and r.owner_seen > now() - interval '60 seconds'
     and not coalesce(p_force, false) then
    return json_build_object('ok', false, 'reason', 'busy');
  end if;
  update public.rooms set owner_session = public.my_session(), owner_seen = now()
    where id = p_room returning * into r;
  return json_build_object('ok', true, 'room', row_to_json(r));
end;
$$;

create or replace function public.touch_room(p_room uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  update public.rooms set owner_seen = now() where id = p_room and owner_session = public.my_session();
  if found then return 'ok'; end if;
  if exists (select 1 from public.rooms where id = p_room) then return 'lost'; end if;
  return 'gone';
end;
$$;

-- ---------- 방 단위 관리 동작: 그 방의 운영자만 ----------
create or replace function public.get_participants(p_room uuid) returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_room_owner(p_room) then raise exception 'forbidden'; end if;
  return (
    select coalesce(json_agg(json_build_object(
        'client_id', client_id, 'affiliation', affiliation, 'name', name, 'status', status,
        'online', (status = 'in' and last_seen > now() - interval '60 seconds')
      ) order by (status = 'in' and last_seen > now() - interval '60 seconds') desc, joined_at), '[]'::json)
    from public.participants where room_id = p_room
  );
end;
$$;

create or replace function public.kick_participant(p_room uuid, p_client uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m text := public.cycle_key();
begin
  if not public.is_room_owner(p_room) then raise exception 'forbidden'; end if;
  update public.participants set status = 'kicked' where room_id = p_room and client_id = p_client;
  insert into public.usage_monthly (month, rt_messages) values (m, public.room_recipients(p_room) + 1)
  on conflict (month) do update set rt_messages = public.usage_monthly.rt_messages + excluded.rt_messages;
end;
$$;

-- 종료: 그 방의 채팅·참가자·사진 기록·방 이름을 모두 삭제(cascade). usage_monthly 는 유지.
create or replace function public.close_room(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_room_owner(p_room) then raise exception 'forbidden'; end if;
  delete from public.rooms where id = p_room;
end;
$$;

-- ---------- 사용량: 모든 방 합산, 수신자 수는 실제 접속 인원 기준 ----------
create or replace function public.messages_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s    public.app_settings;
  p    public.participants;
  cnt  int;
  used bigint;
  rc   int := public.room_recipients(new.room_id);
  m    text := public.cycle_key();
begin
  select * into s from public.app_settings where id = 1;

  if new.sender = 'user' then
    select * into p from public.participants where room_id = new.room_id and client_id = new.client_id;
    if not found or p.status <> 'in' then raise exception 'not_participant'; end if;
    new.nickname := left(p.affiliation || ' · ' || p.name, 50);

    select count(*) into cnt from public.messages
      where room_id = new.room_id and client_id = new.client_id and sender = 'user';
    if cnt >= s.max_msgs_per_user then raise exception 'message_limit_user'; end if;

    select coalesce(rt_messages, 0) into used from public.usage_monthly where month = m;
    if coalesce(used, 0) + rc + 1 > s.rt_message_limit * s.rt_guard_ratio then
      raise exception 'message_limit_month';
    end if;
  end if;

  insert into public.usage_monthly (month, egress_bytes, rt_messages)
  values (m, (octet_length(new.body) + octet_length(new.nickname) + 200)::bigint * rc, rc + 1)
  on conflict (month) do update
    set egress_bytes = public.usage_monthly.egress_bytes + excluded.egress_bytes,
        rt_messages  = public.usage_monthly.rt_messages  + excluded.rt_messages;
  return new;
end;
$$;

-- 입장: 동시 접속 정원은 모든 방 합산(max_online), 최고 기록은 접속자 + 활성 운영자
create or replace function public.join_room(p_room uuid, p_client uuid, p_affil text, p_name text)
returns text language plpgsql security definer set search_path = public as $$
declare
  a text := btrim(coalesce(p_affil, ''));
  n text := btrim(coalesce(p_name, ''));
  s public.app_settings;
  online int;
  admins int;
begin
  if not public.is_room_open(p_room) then return 'closed'; end if;
  if char_length(a) < 1 or char_length(a) > 20 or char_length(n) < 1 or char_length(n) > 20 then return 'invalid'; end if;
  if p_client is null then return 'invalid'; end if;

  if exists (
    select 1 from public.participants
    where room_id = p_room and status = 'kicked'
      and (client_id = p_client or (lower(affiliation) = lower(a) and lower(name) = lower(n)))
  ) then return 'kicked'; end if;

  select * into s from public.app_settings where id = 1;
  select count(*) into online from public.participants
    where status = 'in' and last_seen > now() - interval '60 seconds'
      and not (room_id = p_room and client_id = p_client);
  select greatest(1, count(*)) into admins from public.rooms
    where status = 'open' and owner_seen > now() - interval '60 seconds';
  if online + admins >= 200 or online >= s.max_online then return 'full'; end if;

  insert into public.participants (room_id, client_id, affiliation, name)
  values (p_room, p_client, a, n)
  on conflict (room_id, client_id) do update
    set affiliation = excluded.affiliation, name = excluded.name, status = 'in', last_seen = now()
    where public.participants.status <> 'kicked';

  insert into public.usage_monthly (month, peak_conn) values (public.cycle_key(), online + 1 + admins)
  on conflict (month) do update
    set peak_conn = greatest(public.usage_monthly.peak_conn, excluded.peak_conn);
  return 'ok';
end;
$$;

create or replace function public.get_usage() returns json
language plpgsql security definer set search_path = public, storage as $$
declare
  m  text := public.cycle_key();
  u  public.usage_monthly;
  s  public.app_settings;
  st bigint;
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  select * into u from public.usage_monthly where month = m;
  select * into s from public.app_settings where id = 1;
  select coalesce(sum((metadata ->> 'size')::bigint), 0) into st
    from storage.objects where bucket_id = 'photos';
  return json_build_object(
    'month', m,
    'egress_bytes', coalesce(u.egress_bytes, 0),
    'cached_bytes', coalesce(u.cached_bytes, 0),
    'rt_messages', coalesce(u.rt_messages, 0),
    'peak_conn', coalesce(u.peak_conn, 0),
    'online_now', (select count(*) from public.participants where status = 'in' and last_seen > now() - interval '60 seconds'),
    'admins_now', (select count(*) from public.rooms where status = 'open' and owner_seen > now() - interval '60 seconds'),
    'rooms_open', (select count(*) from public.rooms where status = 'open'),
    'synced_at', u.synced_at,
    'storage_bytes', st,
    'db_bytes', pg_database_size(current_database()),
    'rt_limit', s.rt_message_limit,
    'max_msgs', s.max_msgs_per_user,
    'max_photos', s.max_photos_per_user
  );
end;
$$;

-- ---------- 권한 규칙(RLS): 방 단위로 그 방의 운영자만 ----------
drop policy if exists rooms_admin on public.rooms;
drop policy if exists rooms_owner_select on public.rooms;
create policy rooms_owner_select on public.rooms for select to authenticated
  using (public.is_room_owner(id));

drop policy if exists participants_admin on public.participants;
drop policy if exists participants_owner on public.participants;
create policy participants_owner on public.participants for all to authenticated
  using (public.is_room_owner(room_id)) with check (public.is_room_owner(room_id));

drop policy if exists msg_admin on public.messages;
drop policy if exists msg_owner on public.messages;
create policy msg_owner on public.messages for all to authenticated
  using (public.is_room_owner(room_id)) with check (public.is_room_owner(room_id));

drop policy if exists photos_admin on public.photos;
drop policy if exists photos_owner on public.photos;
create policy photos_owner on public.photos for all to authenticated
  using (public.is_room_owner(room_id)) with check (public.is_room_owner(room_id));

drop policy if exists "photos admin all" on storage.objects;
drop policy if exists "photos owner all" on storage.objects;
create policy "photos owner all" on storage.objects for all to authenticated
  using (bucket_id = 'photos' and public.is_room_owner_path((storage.foldername(name))[1]))
  with check (bucket_id = 'photos' and public.is_room_owner_path((storage.foldername(name))[1]));

-- ---------- 실행 권한 ----------
revoke all on function public.list_rooms()                        from public, anon;
revoke all on function public.open_room(int, text, text)          from public, anon;
revoke all on function public.claim_room(uuid, boolean)           from public, anon;
revoke all on function public.touch_room(uuid)                    from public, anon;
revoke all on function public.is_room_owner(uuid)                 from public, anon;
revoke all on function public.is_room_owner_path(text)            from public, anon;
revoke all on function public.my_session()                        from public, anon;
revoke all on function public.room_recipients(uuid)               from public, anon;
grant execute on function public.list_rooms()                     to authenticated;
grant execute on function public.open_room(int, text, text)       to authenticated;
grant execute on function public.claim_room(uuid, boolean)        to authenticated;
grant execute on function public.touch_room(uuid)                 to authenticated;
grant execute on function public.is_room_owner(uuid)              to authenticated;
grant execute on function public.is_room_owner_path(text)         to authenticated;
grant execute on function public.my_session()                     to authenticated;
grant execute on function public.room_recipients(uuid)            to authenticated;
revoke execute on function public.messages_guard() from public, anon, authenticated;
grant execute on function public.join_room(uuid, uuid, text, text) to anon, authenticated;
revoke all on function public.get_usage()                         from public, anon;
grant execute on function public.get_usage()                      to authenticated;
revoke all on function public.get_participants(uuid)              from public, anon;
grant execute on function public.get_participants(uuid)           to authenticated;
revoke all on function public.kick_participant(uuid, uuid)        from public, anon;
grant execute on function public.kick_participant(uuid, uuid)     to authenticated;
revoke all on function public.close_room(uuid)                    from public, anon;
grant execute on function public.close_room(uuid)                 to authenticated;

-- 사용량 초기화 기능은 사용하지 않음(여러 운영자가 공유하는 카운터 보호)
revoke execute on function public.reset_usage() from public, anon, authenticated;

-- v3.1: 운영자 이름 (방 목록 표시용)
alter table public.rooms add column if not exists operator_name text not null default '';
drop function if exists public.open_room(integer, text, text);
create or replace function public.open_room(p_slot integer, p_name text, p_operator text, p_token text)
returns json language plpgsql security definer set search_path to 'public' as $$
declare
  r  public.rooms;
  nm text := btrim(coalesce(p_name, ''));
  op text := btrim(coalesce(p_operator, ''));
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if public.my_session() is null then raise exception 'no_session'; end if;
  if p_slot is null or p_slot < 1 or p_slot > 5 then raise exception 'bad_slot'; end if;
  if char_length(nm) < 1 or char_length(nm) > 50 then raise exception 'bad_name'; end if;
  if char_length(op) < 1 or char_length(op) > 30 then raise exception 'bad_operator'; end if;
  begin
    insert into public.rooms (name, operator_name, token, slot, owner_session, owner_seen)
    values (nm, op, p_token, p_slot::smallint, public.my_session(), now())
    returning * into r;
  exception when unique_violation then
    raise exception 'slot_taken';
  end;
  return row_to_json(r);
end;
$$;
revoke execute on function public.open_room(integer, text, text, text) from public, anon;
grant execute on function public.open_room(integer, text, text, text) to authenticated;
-- list_rooms()는 'operator' 필드를 추가로 반환 (라이브 DB의 정의가 최신)

-- v3.2: 운영자 제어 (채팅 금지 / 사진 전송 중지 / 입장 금지 / 전체 퇴장)
alter table public.rooms
  add column if not exists chat_locked  boolean not null default false,
  add column if not exists photo_locked boolean not null default false,
  add column if not exists entry_locked boolean not null default false;
alter table public.participants drop constraint if exists participants_status_check;
alter table public.participants add constraint participants_status_check check (status = any (array['in','left','kicked','removed']));

create or replace function public.send_message(p_room uuid, p_client uuid, p_body text)
returns json language plpgsql security definer set search_path to 'public' as $$
declare mid bigint; nick text;
begin
  if not public.is_room_open(p_room) then raise exception 'room_closed'; end if;
  if exists (select 1 from public.rooms where id = p_room and chat_locked) then raise exception 'chat_locked'; end if;
  insert into public.messages (room_id, client_id, sender, nickname, body)
  values (p_room, p_client, 'user', '-', btrim(coalesce(p_body, '')))
  returning id, nickname into mid, nick;
  return json_build_object('id', mid, 'nick', nick);
end;
$$;

create or replace function public.register_photo(p_room uuid, p_client uuid, p_path text, p_thumb text, p_size integer, p_tsize integer)
returns void language plpgsql security definer set search_path to 'public' as $$
declare prefix text := p_room::text || '/' || p_client::text || '/';
begin
  if not public.is_room_open(p_room) then raise exception 'room_closed'; end if;
  if exists (select 1 from public.rooms where id = p_room and photo_locked) then raise exception 'photo_locked'; end if;
  if left(p_path, length(prefix)) <> prefix or left(p_thumb, length(prefix)) <> prefix then
    raise exception 'bad_path';
  end if;
  insert into public.photos (room_id, client_id, nickname, path, thumb_path, size_bytes, thumb_bytes)
  values (p_room, p_client, '-', p_path, p_thumb, p_size, p_tsize);
end;
$$;

create or replace function public.can_upload(p_room text, p_client text)
returns boolean language plpgsql stable security definer set search_path to 'public' as $$
begin
  if p_room is null or p_client is null
     or p_room   !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     or p_client !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return false;
  end if;
  return exists (
    select 1 from public.participants pa join public.rooms r on r.id = pa.room_id
    where pa.room_id = p_room::uuid and pa.client_id = p_client::uuid
      and pa.status = 'in' and r.status = 'open' and not r.photo_locked
  );
end;
$$;

create or replace function public.heartbeat(p_room uuid, p_client uuid)
returns text language plpgsql security definer set search_path to 'public' as $$
declare st text;
begin
  if not public.is_room_open(p_room) then return 'closed'; end if;
  select status into st from public.participants where room_id = p_room and client_id = p_client;
  if st is null then return 'unknown'; end if;
  if st = 'kicked' then return 'kicked'; end if;
  if st = 'removed' then return 'removed'; end if;
  update public.participants set last_seen = now(), status = 'in' where room_id = p_room and client_id = p_client;
  return 'ok';
end;
$$;

create or replace function public.join_room(p_room uuid, p_client uuid, p_affil text, p_name text)
returns text language plpgsql security definer set search_path to 'public' as $$
declare
  a text := btrim(coalesce(p_affil, ''));
  n text := btrim(coalesce(p_name, ''));
  s public.app_settings;
  online int;
  admins int;
  locked boolean;
begin
  if not public.is_room_open(p_room) then return 'closed'; end if;
  if char_length(a) < 1 or char_length(a) > 20 or char_length(n) < 1 or char_length(n) > 20 then return 'invalid'; end if;
  if p_client is null then return 'invalid'; end if;
  if exists (
    select 1 from public.participants
    where room_id = p_room and status = 'kicked'
      and (client_id = p_client or (lower(affiliation) = lower(a) and lower(name) = lower(n)))
  ) then return 'kicked'; end if;
  select entry_locked into locked from public.rooms where id = p_room;
  if locked and not exists (
    select 1 from public.participants where room_id = p_room and client_id = p_client and status in ('in','left')
  ) then return 'locked'; end if;
  select * into s from public.app_settings where id = 1;
  select count(*) into online from public.participants
    where status = 'in' and last_seen > now() - interval '60 seconds'
      and not (room_id = p_room and client_id = p_client);
  select greatest(1, count(*)) into admins from public.rooms
    where status = 'open' and owner_seen > now() - interval '60 seconds';
  if online + admins >= 200 or online >= s.max_online then return 'full'; end if;
  insert into public.participants (room_id, client_id, affiliation, name)
  values (p_room, p_client, a, n)
  on conflict (room_id, client_id) do update
    set affiliation = excluded.affiliation, name = excluded.name, status = 'in', last_seen = now()
    where public.participants.status <> 'kicked';
  insert into public.usage_monthly (month, peak_conn) values (public.cycle_key(), online + 1 + admins)
  on conflict (month) do update
    set peak_conn = greatest(public.usage_monthly.peak_conn, excluded.peak_conn);
  return 'ok';
end;
$$;

create or replace function public.room_flags(p_room uuid)
returns json language sql stable security definer set search_path to 'public' as $$
  select json_build_object('chat_locked', r.chat_locked, 'photo_locked', r.photo_locked)
  from public.rooms r where r.id = p_room and r.status = 'open';
$$;

create or replace function public.set_room_flags(p_room uuid, p_chat boolean default null, p_photo boolean default null, p_entry boolean default null)
returns json language plpgsql security definer set search_path to 'public' as $$
declare r public.rooms;
begin
  if not public.is_room_owner(p_room) then raise exception 'forbidden'; end if;
  update public.rooms set
    chat_locked  = coalesce(p_chat,  chat_locked),
    photo_locked = coalesce(p_photo, photo_locked),
    entry_locked = coalesce(p_entry, entry_locked)
  where id = p_room and status = 'open' returning * into r;
  if not found then raise exception 'gone'; end if;
  insert into public.usage_monthly (month, rt_messages) values (public.cycle_key(), public.room_recipients(p_room) + 1)
  on conflict (month) do update set rt_messages = public.usage_monthly.rt_messages + excluded.rt_messages;
  return json_build_object('chat_locked', r.chat_locked, 'photo_locked', r.photo_locked, 'entry_locked', r.entry_locked);
end;
$$;

create or replace function public.kick_all(p_room uuid)
returns integer language plpgsql security definer set search_path to 'public' as $$
declare c integer;
begin
  if not public.is_room_owner(p_room) then raise exception 'forbidden'; end if;
  update public.participants set status = 'removed' where room_id = p_room and status = 'in';
  get diagnostics c = row_count;
  insert into public.usage_monthly (month, rt_messages) values (public.cycle_key(), public.room_recipients(p_room) + 1)
  on conflict (month) do update set rt_messages = public.usage_monthly.rt_messages + excluded.rt_messages;
  return c;
end;
$$;

revoke execute on function public.set_room_flags(uuid, boolean, boolean, boolean) from public, anon;
grant  execute on function public.set_room_flags(uuid, boolean, boolean, boolean) to authenticated;
revoke execute on function public.kick_all(uuid) from public, anon;
grant  execute on function public.kick_all(uuid) to authenticated;
revoke execute on function public.room_flags(uuid) from public;
grant  execute on function public.room_flags(uuid) to anon, authenticated;

-- v3.3: 사진 보관함 + 새 방 기본값(채팅 금지)
-- 새 방은 '채팅 금지' 상태로 시작 (사진 전송·입장은 허용)
alter table public.rooms alter column chat_locked set default true;

-- 보관한 사진: 채팅 종료/사진 일괄 삭제에서 제외되며 로그인 후 방 목록 화면에서 내려받기·삭제 가능
create table if not exists public.photo_archive (
  id            bigint generated always as identity primary key,
  path          text not null unique,          -- photos 버킷 안의 archive/ 폴더
  thumb_path    text not null,
  nickname      text not null,
  group_name    text,
  operator_name text,
  slot          smallint,
  size_bytes    int not null,
  thumb_bytes   int not null,
  photo_at      timestamptz not null,
  archived_at   timestamptz not null default now()
);
alter table public.photo_archive enable row level security;
revoke all on public.photo_archive from anon;
grant select, delete on public.photo_archive to authenticated;
drop policy if exists archive_admin on public.photo_archive;
create policy archive_admin on public.photo_archive for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- archive/ 폴더의 파일은 로그인한 운영자 누구나 이동·열람·삭제
drop policy if exists "photos archive admin" on storage.objects;
create policy "photos archive admin" on storage.objects for all to authenticated
  using (bucket_id = 'photos' and (storage.foldername(name))[1] = 'archive' and public.is_admin())
  with check (bucket_id = 'photos' and (storage.foldername(name))[1] = 'archive' and public.is_admin());

-- 사진 한 장을 보관함으로: (파일은 클라이언트가 먼저 archive/ 로 이동) 기록만 옮긴다
create or replace function public.archive_photo(p_photo bigint, p_path text, p_thumb text)
returns bigint language plpgsql security definer set search_path = public as $$
declare p public.photos; r public.rooms; aid bigint;
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  select * into p from public.photos where id = p_photo;
  if not found then raise exception 'not_found'; end if;
  if not public.is_room_owner(p.room_id) then raise exception 'forbidden'; end if;
  if p_path !~ '^archive/[A-Za-z0-9_.-]+$' or p_thumb !~ '^archive/[A-Za-z0-9_.-]+$' then raise exception 'bad_path'; end if;
  select * into r from public.rooms where id = p.room_id;
  insert into public.photo_archive (path, thumb_path, nickname, group_name, operator_name, slot, size_bytes, thumb_bytes, photo_at)
  values (p_path, p_thumb, p.nickname, r.name, r.operator_name, r.slot, p.size_bytes, p.thumb_bytes, p.created_at)
  returning id into aid;
  delete from public.photos where id = p_photo;
  return aid;
end;
$$;
revoke all on function public.archive_photo(bigint, text, text) from public, anon;
grant execute on function public.archive_photo(bigint, text, text) to authenticated;
