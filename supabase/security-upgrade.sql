-- 3件のセキュリティ修正。管理者SQL Editorで全文を一度に実行する。
-- 元ファイル変更時は同じ順序で再生成し、test:securityで一致を検証する。
begin;
-- Source: write-limits.sql
-- comments.sql / private-feedback.sql / visits.sql より先に適用する。
-- 匿名利用者が変更できない、サイト全体の書き込み予算。
create schema if not exists site_private;
revoke all on schema site_private from public, anon, authenticated;

create table if not exists site_private.write_events (
  action text not null check (action in ('comment', 'like', 'feedback', 'visit')),
  created_at timestamptz not null default clock_timestamp()
);
create index if not exists write_events_action_created_idx
  on site_private.write_events (action, created_at);
alter table site_private.write_events enable row level security;
revoke all on site_private.write_events from public, anon, authenticated;

-- RPCの所有者だけが、固定action名で呼ぶ。ブラウザ識別子は使わない。
-- ロックは成功したINSERTまで同じトランザクションで保持する。
create or replace function site_private.allow_site_write(p_action text)
returns boolean
language plpgsql
security invoker
set search_path = ''
as $$
declare
  minute_limit integer;
  day_limit integer;
  row_limit integer;
  stored_rows bigint;
  v_now timestamptz := clock_timestamp();
begin
  case p_action
    when 'comment' then minute_limit := 10; day_limit := 100; row_limit := 20000;
    when 'like' then minute_limit := 60; day_limit := 1000; row_limit := 100000;
    when 'feedback' then minute_limit := 5; day_limit := 50; row_limit := 10000;
    when 'visit' then minute_limit := 120; day_limit := 5000; row_limit := 250000;
    else raise exception 'unknown write action';
  end case;

  -- 同時呼び出しは待機せず拒否する。UUID・page_idを変えても同じロック。
  if not pg_catalog.pg_try_advisory_xact_lock(178314, pg_catalog.hashtext(p_action)) then
    return false;
  end if;
  delete from site_private.write_events
  where action = p_action and created_at < v_now - interval '24 hours';
  if (select count(*) from site_private.write_events
      where action = p_action and created_at >= v_now - interval '1 minute') >= minute_limit
    or (select count(*) from site_private.write_events where action = p_action) >= day_limit then
    return false;
  end if;

  -- 長期間続けても保存件数が無制限に増えない。既存データは原則削除しない。
  case p_action
    when 'comment' then select count(*) into stored_rows from public.site_comments;
    -- GOOD解除は満杯でも許可する。追加側だけtoggle関数内で同じロック下に検査。
    when 'like' then stored_rows := 0;
    when 'feedback' then select count(*) into stored_rows from public.site_feedback;
    when 'visit' then
      select count(*) into stored_rows from public.site_visits;
      if stored_rows >= row_limit then
        delete from public.site_visits where created_at < v_now - interval '2 years';
        select count(*) into stored_rows from public.site_visits;
      end if;
  end case;
  if stored_rows >= row_limit then return false; end if;

  insert into site_private.write_events (action, created_at) values (p_action, v_now);
  return true;
end;
$$;
revoke all on function site_private.allow_site_write(text) from public, anon, authenticated;

-- 禁止語照合用の正規化。長さ検証の後にだけ呼び出す。
create or replace function site_private.normalize_for_moderation(p_text text)
returns text
language sql
immutable
security invoker
set search_path = ''
as $$
  select lower(
    normalize(
      regexp_replace(
        trim(coalesce(p_text, '')),
        U&'[\200B-\200F\202A-\202E\2060-\2064\FEFF\00AD\0001-\001F\007F]+',
        '',
        'g'
      ),
      NFKC
    )
  );
$$;

-- バックリファレンス正規表現を使わず線形時間で過度な同一文字連続を検出する。
create or replace function site_private.has_excessive_repetition(p_text text, p_limit integer default 20)
returns boolean
language plpgsql
immutable
security invoker
set search_path = ''
as $$
declare
  v_len integer := char_length(coalesce(p_text, ''));
  v_i integer := 2;
  v_run integer := 1;
  v_prev text;
  v_curr text;
begin
  if v_len < p_limit then return false; end if;
  v_prev := substr(p_text, 1, 1);
  while v_i <= v_len loop
    v_curr := substr(p_text, v_i, 1);
    if v_curr = v_prev then
      v_run := v_run + 1;
      if v_run >= p_limit then return true; end if;
    else
      v_prev := v_curr;
      v_run := 1;
    end if;
    v_i := v_i + 1;
  end loop;
  return false;
end;
$$;

revoke all on function site_private.normalize_for_moderation(text) from public, anon, authenticated;
revoke all on function site_private.has_excessive_repetition(text, integer) from public, anon, authenticated;

-- Source: comments.sql
-- 先に write-limits.sql を適用してください。
-- 匿名コメント・返信・記事ごとのGOOD機能
-- Supabase Dashboard > SQL Editor でこのファイルを一度だけ実行してください。

create extension if not exists pgcrypto;

create table if not exists public.site_comments (
  id uuid primary key default gen_random_uuid(),
  page_id text not null,
  author_name text not null,
  body text not null,
  parent_id uuid references public.site_comments(id) on delete cascade,
  status text not null default 'approved'
    check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now()
);

create index if not exists site_comments_page_status_created_idx
  on public.site_comments (page_id, status, created_at);

create table if not exists public.site_likes (
  id bigint generated always as identity primary key,
  page_id text not null,
  voter_key uuid not null,
  created_at timestamptz not null default now(),
  unique (page_id, voter_key)
);

create index if not exists site_likes_page_idx
  on public.site_likes (page_id);

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'site_comments_page_id_len_chk'
      and conrelid = 'public.site_comments'::regclass
  ) then
    alter table public.site_comments
      add constraint site_comments_page_id_len_chk check (char_length(page_id) <= 200);
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'site_likes_page_id_len_chk'
      and conrelid = 'public.site_likes'::regclass
  ) then
    alter table public.site_likes
      add constraint site_likes_page_id_len_chk check (char_length(page_id) <= 200);
  end if;
end $$;

alter table public.site_comments enable row level security;
alter table public.site_likes enable row level security;

revoke all on public.site_comments from anon, authenticated;
revoke all on public.site_likes from anon, authenticated;

drop function if exists public.get_site_comments(text);

create or replace function public.get_site_comments(
  p_page_id text,
  p_limit integer default 50,
  p_after_created_at timestamptz default null,
  p_after_id uuid default null
)
returns table (
  id uuid,
  author_name text,
  body text,
  parent_id uuid,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    c.id,
    c.author_name,
    c.body,
    c.parent_id,
    c.created_at
  from public.site_comments as c
  where p_page_id is not null
    and char_length(p_page_id) <= 200
    and p_page_id ~ '^blog/[[:alnum:]ぁ-んァ-ヶ一-龠々ー%._-]+$'
    and c.page_id = p_page_id
    and c.status = 'approved'
    and (
      p_after_created_at is null
      or (c.created_at, c.id) > (
        p_after_created_at,
        coalesce(p_after_id, '00000000-0000-0000-0000-000000000000'::uuid)
      )
    )
  order by c.created_at asc, c.id asc
  limit least(greatest(coalesce(p_limit, 50), 1), 100);
$$;

create or replace function public.submit_site_comment(
  p_page_id text,
  p_author_name text,
  p_body text,
  p_parent_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_id uuid;
  clean_author text;
  clean_body text;
  normalized_author text;
  normalized_body text;
  blocked_terms text[] := array[
    '死ね',
    '殺す',
    '消えろ',
    '個人情報晒し',
    '住所特定'
  ];
  blocked_term text;
  normalized_term text;
begin
  if p_page_id is null
    or char_length(p_page_id) > 200
    or p_page_id !~ '^blog/[[:alnum:]ぁ-んァ-ヶ一-龠々ー%._-]+$' then
    raise exception 'このページには投稿できません';
  end if;

  if p_author_name is null or octet_length(p_author_name) > 256 then
    raise exception '名前は1〜40文字で入力してください';
  end if;

  if p_body is null or octet_length(p_body) > 4500 then
    raise exception 'コメントは1〜1000文字で入力してください';
  end if;

  clean_author := trim(p_author_name);
  clean_body := trim(p_body);

  if char_length(clean_author) not between 1 and 40 then
    raise exception '名前は1〜40文字で入力してください';
  end if;

  if char_length(clean_body) not between 1 and 1000 then
    raise exception 'コメントは1〜1000文字で入力してください';
  end if;

  normalized_author := site_private.normalize_for_moderation(clean_author);
  normalized_body := site_private.normalize_for_moderation(clean_body);

  if clean_author ~* 'https?://' or normalized_author ~* 'https?://' then
    raise exception '名前にURLは含められません';
  end if;

  if (select count(*) from regexp_matches(clean_body, 'https?://', 'gi')) > 3 then
    raise exception 'コメントに含められるURLは3件までです';
  end if;

  foreach blocked_term in array blocked_terms loop
    normalized_term := site_private.normalize_for_moderation(blocked_term);
    if position(normalized_term in normalized_body) > 0
      or position(normalized_term in normalized_author) > 0 then
      raise exception '投稿できない表現が含まれています';
    end if;
  end loop;

  if site_private.has_excessive_repetition(clean_author, 20)
    or site_private.has_excessive_repetition(normalized_author, 20)
    or site_private.has_excessive_repetition(clean_body, 20)
    or site_private.has_excessive_repetition(normalized_body, 20) then
    raise exception '同じ文字を過度に繰り返す投稿は送信できません';
  end if;

  if p_parent_id is not null and not exists (
    select 1
    from public.site_comments
    where id = p_parent_id
      and page_id = p_page_id
      and status = 'approved'
  ) then
    raise exception '返信先のコメントが見つかりません';
  end if;

  if not site_private.allow_site_write('comment') then
    raise exception '投稿が混み合っています。時間を置いてからお試しください';
  end if;

  if (select count(*) from public.site_comments where page_id = p_page_id and status = 'approved') >= 500 then
    raise exception 'この記事のコメント受付は上限に達しました';
  end if;

  insert into public.site_comments (
    page_id,
    author_name,
    body,
    parent_id,
    status
  )
  values (
    p_page_id,
    clean_author,
    clean_body,
    p_parent_id,
    'approved'
  )
  returning id into new_id;

  return new_id;
end;
$$;

create or replace function public.get_site_like_state(
  p_page_id text,
  p_voter_key uuid
)
returns table (like_count bigint, liked boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select
    count(*)::bigint,
    bool_or(l.voter_key = p_voter_key)
  from public.site_likes as l
  where p_page_id is not null
    and char_length(p_page_id) <= 200
    and p_page_id ~ '^blog/[[:alnum:]ぁ-んァ-ヶ一-龠々ー%._-]+$'
    and l.page_id = p_page_id;
$$;

create or replace function public.toggle_site_like(
  p_page_id text,
  p_voter_key uuid
)
returns table (like_count bigint, liked boolean)
language plpgsql
security definer
set search_path = ''
as $$
declare
  is_liked boolean;
begin
  if p_page_id is null
    or char_length(p_page_id) > 200
    or p_page_id !~ '^blog/[[:alnum:]ぁ-んァ-ヶ一-龠々ー%._-]+$' then
    raise exception 'このページにはGOODできません';
  end if;

  if p_voter_key is null then raise exception 'GOODの識別子が正しくありません'; end if;
  if not site_private.allow_site_write('like') then
    raise exception 'GOODが混み合っています。時間を置いてからお試しください';
  end if;

  delete from public.site_likes
  where page_id = p_page_id and voter_key = p_voter_key;

  if found then
    is_liked := false;
  else
    if (select count(*) from public.site_likes) >= 100000 then
      raise exception 'GOODの受付が混み合っています。時間を置いてからお試しください';
    end if;
    insert into public.site_likes (page_id, voter_key)
    values (p_page_id, p_voter_key);
    is_liked := true;
  end if;

  return query
  select count(*)::bigint, is_liked
  from public.site_likes
  where page_id = p_page_id;
end;
$$;

revoke execute on function public.get_site_comments(text, integer, timestamptz, uuid) from public;
revoke execute on function public.submit_site_comment(text, text, text, uuid) from public;
revoke execute on function public.get_site_like_state(text, uuid) from public;
revoke execute on function public.toggle_site_like(text, uuid) from public;

grant execute on function public.get_site_comments(text, integer, timestamptz, uuid) to anon, authenticated;
grant execute on function public.submit_site_comment(text, text, text, uuid) to anon, authenticated;
grant execute on function public.get_site_like_state(text, uuid) to anon, authenticated;
grant execute on function public.toggle_site_like(text, uuid) to anon, authenticated;

-- Source: private-feedback.sql
-- 先に write-limits.sql を適用してください。
-- 管理者だけが読める非公開の意見ボックス
-- Supabase Dashboard > SQL Editor で comments.sql の後に実行してください。

create extension if not exists pgcrypto;

create table if not exists public.site_feedback (
  id uuid primary key default gen_random_uuid(),
  category text not null default 'other'
    check (category in ('improvement', 'topic', 'impression', 'other')),
  author_name text not null default '匿名',
  body text not null,
  status text not null default 'new'
    check (status in ('new', 'read', 'archived')),
  created_at timestamptz not null default now()
);

create index if not exists site_feedback_status_created_idx
  on public.site_feedback (status, created_at desc);

create table if not exists public.site_feedback_rate_limits (
  id bigint generated always as identity primary key,
  client_hash text not null,
  created_at timestamptz not null default now()
);

create index if not exists site_feedback_rate_limits_client_created_idx
  on public.site_feedback_rate_limits (client_hash, created_at desc);

alter table public.site_feedback enable row level security;
alter table public.site_feedback_rate_limits enable row level security;
revoke all on public.site_feedback from anon, authenticated;
revoke all on public.site_feedback_rate_limits from anon, authenticated;

drop function if exists public.submit_private_feedback(text, text, text);

create or replace function public.submit_private_feedback(
  p_category text,
  p_author_name text,
  p_body text,
  p_client_key uuid
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_id uuid;
  clean_author text;
  clean_body text;
  normalized_author text;
  normalized_body text;
  v_client_hash text;
  blocked_terms text[] := array['死ね', '殺す', '消えろ', '個人情報晒し', '住所特定'];
  blocked_term text;
  normalized_term text;
begin
  if p_client_key is null then raise exception '送信識別子が正しくありません'; end if;
  if p_category is null or p_category not in ('improvement', 'topic', 'impression', 'other') then
    raise exception '意見の種類が正しくありません';
  end if;
  if p_author_name is not null and octet_length(p_author_name) > 256 then
    raise exception '名前は40文字以内で入力してください';
  end if;
  if p_body is null or octet_length(p_body) > 9000 then
    raise exception '意見は1〜2000文字で入力してください';
  end if;

  clean_author := coalesce(nullif(trim(p_author_name), ''), '匿名');
  clean_body := trim(p_body);

  if char_length(clean_author) > 40 then
    raise exception '名前は40文字以内で入力してください';
  end if;
  if char_length(clean_body) not between 1 and 2000 then
    raise exception '意見は1〜2000文字で入力してください';
  end if;

  normalized_author := site_private.normalize_for_moderation(clean_author);
  normalized_body := site_private.normalize_for_moderation(clean_body);

  if clean_author ~* 'https?://' or normalized_author ~* 'https?://' then
    raise exception '名前にURLは含められません';
  end if;
  if (select count(*) from regexp_matches(clean_body, 'https?://', 'gi')) > 3 then
    raise exception '意見に含められるURLは3件までです';
  end if;
  foreach blocked_term in array blocked_terms loop
    normalized_term := site_private.normalize_for_moderation(blocked_term);
    if position(normalized_term in normalized_body) > 0
      or position(normalized_term in normalized_author) > 0 then
      raise exception '送信できない表現が含まれています';
    end if;
  end loop;
  if site_private.has_excessive_repetition(clean_author, 20)
    or site_private.has_excessive_repetition(normalized_author, 20)
    or site_private.has_excessive_repetition(clean_body, 20)
    or site_private.has_excessive_repetition(normalized_body, 20) then
    raise exception '同じ文字を過度に繰り返す内容は送信できません';
  end if;

  -- 全体予算が主制御。以下のUUID上限は通常ブラウザ向けの補助制御。
  if not site_private.allow_site_write('feedback') then
    raise exception '意見の受付が混み合っています。時間を置いてからお試しください';
  end if;

  v_client_hash := encode(extensions.digest(p_client_key::text, 'sha256'), 'hex');
  -- 同じブラウザからの同時送信を直列化し、1時間5件までに制限する。
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_client_hash, 0));
  delete from public.site_feedback_rate_limits
  where created_at < now() - interval '24 hours';
  if (
    select count(*)
    from public.site_feedback_rate_limits
    where client_hash = v_client_hash
      and created_at >= now() - interval '1 hour'
  ) >= 5 then
    raise exception '送信回数が多すぎます。時間を置いてからお試しください';
  end if;

  insert into public.site_feedback (category, author_name, body)
  values (p_category, clean_author, clean_body)
  returning id into new_id;

  insert into public.site_feedback_rate_limits (client_hash)
  values (v_client_hash);

  return new_id;
end;
$$;

revoke execute on function public.submit_private_feedback(text, text, text, uuid) from public;
grant execute on function public.submit_private_feedback(text, text, text, uuid)
  to anon, authenticated;

-- Source: visits.sql
-- 先に write-limits.sql を適用してください。
-- アクセスログ(地域 / 参照元 / 端末 / 回線 / 再訪 / 滞在時間)
-- Supabase Dashboard > SQL Editor で comments.sql・private-feedback.sql の後に実行してください。
-- 既存のデータベースに何度実行しても安全です(列は足りないものだけ追加します)。
--
-- 記録するのは、ページのパス、IP から引いた粗い地域と回線の提供元、参照元のドメイン、
-- 端末・ブラウザ・OS の種類、言語、再訪かどうか、滞在秒数です。
-- IP アドレス、User-Agent の原文、参照元の URL 全体、個人を追跡する識別子は保存しません。

create extension if not exists pgcrypto;

create table if not exists public.site_visits (
  id bigint generated always as identity primary key,
  page_path text not null,
  country text,
  country_code text,
  -- region は API が返す英字表記(例: Nara)。region_code は ISO 3166-2 の
  -- 都道府県番号(例: 29)で、日本語の県名へ変換するときに使う。
  region text,
  region_code text,
  city text,
  created_at timestamptz not null default now()
);

-- 追加の項目(既存テーブルにも足す)
alter table public.site_visits add column if not exists referrer_host text;
alter table public.site_visits add column if not exists device text;
alter table public.site_visits add column if not exists browser text;
alter table public.site_visits add column if not exists os text;
alter table public.site_visits add column if not exists language text;
alter table public.site_visits add column if not exists network text;
alter table public.site_visits add column if not exists asn bigint;
-- is_landing: そのセッションで最初に開いたページ。訪問数・参照元・再訪はこの行で数える。
-- is_returning: このブラウザが以前の別セッションでも来ていたか(ブラウザ内の記録だけで判定)。
alter table public.site_visits add column if not exists is_landing boolean;
alter table public.site_visits add column if not exists is_returning boolean;
alter table public.site_visits add column if not exists duration_seconds integer;
-- 滞在秒数を後から書き足すための使い捨ての値。閲覧したブラウザだけが知っている。
alter table public.site_visits add column if not exists visit_token uuid;

create unique index if not exists site_visits_token_idx
  on public.site_visits (visit_token);

create index if not exists site_visits_created_idx
  on public.site_visits (created_at desc);

create index if not exists site_visits_region_idx
  on public.site_visits (country_code, region_code);

-- 同じブラウザからの連投でテーブルが膨らまないようにするための記録
create table if not exists public.site_visit_rate_limits (
  id bigint generated always as identity primary key,
  client_hash text not null,
  created_at timestamptz not null default now()
);

create index if not exists site_visit_rate_limits_client_created_idx
  on public.site_visit_rate_limits (client_hash, created_at desc);

-- 管理ページの合言葉(SHA-256 ハッシュだけを置く)
create table if not exists public.site_admin_keys (
  name text primary key,
  key_hash text not null,
  created_at timestamptz not null default now()
);

alter table public.site_visits enable row level security;
alter table public.site_visit_rate_limits enable row level security;
alter table public.site_admin_keys enable row level security;

revoke all on public.site_visits from anon, authenticated;
revoke all on public.site_visit_rate_limits from anon, authenticated;
revoke all on public.site_admin_keys from anon, authenticated;

-- 合言葉の登録(必ず自分のものへ書き換えて実行してください)
-- insert into public.site_admin_keys (name, key_hash)
-- values ('visits', encode(extensions.digest('ここに長い合言葉', 'sha256'), 'hex'))
-- on conflict (name) do update set key_hash = excluded.key_hash;

-- 閲覧の記録。ブラウザの公開キーから呼べるのは記録用の関数だけで、読み出しはできない。
-- 引数が増えたため古い版を消してから作り直す(古い7引数の呼び出しも既定値で動く)。
drop function if exists public.record_site_visit(text, text, text, text, text, text, uuid);

create or replace function public.record_site_visit(
  p_page_path text,
  p_country text,
  p_country_code text,
  p_region text,
  p_region_code text,
  p_city text,
  p_client_key uuid,
  p_referrer_host text default null,
  p_device text default null,
  p_browser text default null,
  p_os text default null,
  p_language text default null,
  p_network text default null,
  p_asn bigint default null,
  p_is_landing boolean default null,
  p_is_returning boolean default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_client_hash text;
  v_path text;
  v_referrer text;
  v_token uuid := gen_random_uuid();
begin
  if p_page_path is null or octet_length(p_page_path) > 800 then
    return null;
  end if;
  v_path := trim(p_page_path);
  -- サイト内のパスだけを受け付ける(URL や長大な文字列を弾く)
  if v_path is null or char_length(v_path) > 200 or v_path !~ '^/[[:alnum:]ぁ-んァ-ヶ一-龠々ー%._~/-]*$' then
    return null;
  end if;

  if p_client_key is null then return null; end if;
  if not site_private.allow_site_write('visit') then return null; end if;

  v_client_hash := encode(extensions.digest(p_client_key::text, 'sha256'), 'hex');
  v_referrer := lower(trim(coalesce(p_referrer_host, '')));

  -- ブラウザUUIDによる補助制御。全体予算は上で別途検査する。
  -- 1時間あたり120件まで。連投・いたずらでテーブルが膨らむのを防ぐ。
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_client_hash, 1));
  delete from public.site_visit_rate_limits
  where created_at < now() - interval '24 hours';
  if (
    select count(*)
    from public.site_visit_rate_limits
    where client_hash = v_client_hash
      and created_at >= now() - interval '1 hour'
  ) >= 120 then
    return null;
  end if;

  -- 参照元はドメイン名だけを受け付ける(パスやクエリは保存しない)
  if v_referrer !~ '^[a-z0-9.-]{1,120}$' then
    v_referrer := '';
  end if;

  insert into public.site_visits (
    page_path, country, country_code, region, region_code, city,
    referrer_host, device, browser, os, language, network, asn,
    is_landing, is_returning, visit_token
  )
  values (
    v_path,
    nullif(left(trim(coalesce(p_country, '')), 80), ''),
    nullif(upper(left(trim(coalesce(p_country_code, '')), 2)), ''),
    nullif(left(trim(coalesce(p_region, '')), 80), ''),
    nullif(left(trim(coalesce(p_region_code, '')), 8), ''),
    nullif(left(trim(coalesce(p_city, '')), 80), ''),
    nullif(v_referrer, ''),
    case when p_device in ('mobile', 'tablet', 'desktop') then p_device end,
    nullif(left(trim(coalesce(p_browser, '')), 30), ''),
    nullif(left(trim(coalesce(p_os, '')), 30), ''),
    case when p_language ~ '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$' then lower(p_language) end,
    nullif(left(trim(coalesce(p_network, '')), 120), ''),
    case when p_asn between 1 and 4294967295 then p_asn end,
    p_is_landing,
    p_is_returning,
    v_token
  );

  insert into public.site_visit_rate_limits (client_hash) values (v_client_hash);

  -- たまに古い記録を掃除する(2年より前は残さない)
  if random() < 0.005 then
    delete from public.site_visits where created_at < now() - interval '2 years';
  end if;

  return v_token;
end;
$$;

-- 滞在秒数の書き足し。記録時に受け取った visit_token を知っているブラウザだけが、
-- 記録から6時間以内に限って、その1行の秒数を増やせる(行は増えない)。
create or replace function public.update_site_visit_duration(
  p_visit_token uuid,
  p_seconds integer
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_visit_token is null or p_seconds is null or p_seconds < 0 then return; end if;
  update public.site_visits
  set duration_seconds = greatest(coalesce(duration_seconds, 0), least(p_seconds, 6 * 3600))
  where visit_token = p_visit_token
    and created_at >= now() - interval '6 hours';
end;
$$;

-- サイト全体の失敗回数。匿名ロールには直接権限を与えない。
create schema if not exists site_private;
revoke all on schema site_private from public, anon, authenticated;
create table if not exists site_private.visit_auth_guard (
  id boolean primary key default true check (id),
  failures integer not null default 0,
  locked_until timestamptz
);
alter table site_private.visit_auth_guard enable row level security;
revoke all on site_private.visit_auth_guard from public, anon, authenticated;
insert into site_private.visit_auth_guard(id) values (true) on conflict (id) do nothing;

-- 集計の読み出し。合言葉が一致したときだけ結果を返す。
create or replace function public.get_site_visit_report(
  p_admin_key text,
  p_days integer default 30
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash text := encode(extensions.digest(coalesce(p_admin_key, ''), 'sha256'), 'hex');
  v_days integer := least(greatest(coalesce(p_days, 30), 1), 730);
  v_since timestamptz;
  v_result jsonb;
  v_failures integer;
  v_locked_until timestamptz;
begin
  select failures, locked_until into v_failures, v_locked_until
    from site_private.visit_auth_guard where id = true for update;
  if not found then
    return jsonb_build_object('error', 'locked');
  end if;
  if v_locked_until > clock_timestamp() then
    return jsonb_build_object('error', 'locked');
  end if;
  if v_locked_until is not null then
    v_failures := 0;
    update site_private.visit_auth_guard set failures = 0, locked_until = null where id = true;
  end if;
  if not exists (
    select 1 from public.site_admin_keys
    where name = 'visits' and key_hash = v_hash
  ) then
    update site_private.visit_auth_guard
      set failures = v_failures + 1,
          locked_until = case when v_failures + 1 >= 5 then clock_timestamp() + interval '15 minutes' else null end
      where id = true;
    return jsonb_build_object('error', 'invalid_key');
  end if;
  update site_private.visit_auth_guard set failures = 0, locked_until = null where id = true;

  v_since := now() - make_interval(days => v_days);

  select jsonb_build_object(
    'days', v_days,
    'total', (
      select count(*) from public.site_visits where created_at >= v_since
    ),
    -- 訪問(セッション)数と、その中の新規・再訪。項目追加前の行は数えない。
    'sessions', (
      select jsonb_build_object(
        'total', count(*),
        'returning', count(*) filter (where is_returning),
        'new', count(*) filter (where is_returning = false)
      )
      from public.site_visits
      where created_at >= v_since and is_landing
    ),
    'avg_duration', (
      select round(avg(duration_seconds))
      from public.site_visits
      where created_at >= v_since and duration_seconds is not null
    ),
    'referrers', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select referrer_host, count(*) as visits
        from public.site_visits
        where created_at >= v_since and is_landing
        group by 1
        order by count(*) desc
        limit 30
      ) t
    ),
    'devices', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select device, count(*) as visits
        from public.site_visits
        where created_at >= v_since and device is not null
        group by 1
        order by count(*) desc
      ) t
    ),
    'browsers', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select browser, os, count(*) as visits
        from public.site_visits
        where created_at >= v_since and (browser is not null or os is not null)
        group by 1, 2
        order by count(*) desc
        limit 30
      ) t
    ),
    'languages', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select language, count(*) as visits
        from public.site_visits
        where created_at >= v_since and language is not null
        group by 1
        order by count(*) desc
        limit 20
      ) t
    ),
    'networks', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select network, asn, count(*) as visits, max(created_at) as last_seen
        from public.site_visits
        where created_at >= v_since and network is not null
        group by 1, 2
        order by count(*) desc
        limit 40
      ) t
    ),
    'countries', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select
          coalesce(country, '不明') as country,
          country_code,
          count(*) as visits
        from public.site_visits
        where created_at >= v_since
        group by 1, 2
        order by count(*) desc
        limit 30
      ) t
    ),
    'regions', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select
          country_code,
          region,
          region_code,
          count(*) as visits,
          max(created_at) as last_seen
        from public.site_visits
        where created_at >= v_since
          and region is not null
        group by 1, 2, 3
        order by count(*) desc
        limit 60
      ) t
    ),
    'cities', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select
          country_code,
          region,
          region_code,
          city,
          count(*) as visits,
          max(created_at) as last_seen
        from public.site_visits
        where created_at >= v_since
          and city is not null
        group by 1, 2, 3, 4
        order by count(*) desc
        limit 60
      ) t
    ),
    'pages', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.visits desc), '[]'::jsonb) from (
        select page_path, count(*) as visits
        from public.site_visits
        where created_at >= v_since
        group by 1
        order by count(*) desc
        limit 30
      ) t
    ),
    -- GOOD の数(ページごと)。期間に関係なく全期間の合計と、期間内に付いた数。
    -- 押した人を特定する voter_key は返さない。
    'likes', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.total desc, t.page_id), '[]'::jsonb) from (
        select
          left(page_id, 200) as page_id,
          count(*) as total,
          count(*) filter (where created_at >= v_since) as recent,
          max(created_at) as last_liked
        from public.site_likes
        group by 1
        order by count(*) desc, 1
        limit 100
      ) t
    ),
    'recent', (
      select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at desc), '[]'::jsonb) from (
        select
          page_path, country, country_code, region, region_code, city, created_at,
          referrer_host, device, browser, os, network, is_landing, is_returning, duration_seconds
        from public.site_visits
        where created_at >= v_since
        order by created_at desc
        limit 50
      ) t
    )
  ) into v_result;

  return v_result;
end;
$$;

revoke execute on function public.record_site_visit(
  text, text, text, text, text, text, uuid, text, text, text, text, text, text, bigint, boolean, boolean
) from public;
revoke execute on function public.update_site_visit_duration(uuid, integer) from public;
revoke execute on function public.get_site_visit_report(text, integer) from public;

grant execute on function public.record_site_visit(
  text, text, text, text, text, text, uuid, text, text, text, text, text, text, bigint, boolean, boolean
) to anon, authenticated;
grant execute on function public.update_site_visit_duration(uuid, integer)
  to anon, authenticated;
grant execute on function public.get_site_visit_report(text, integer)
  to anon, authenticated;

commit;
