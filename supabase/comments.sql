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
