-- 先に write-limits.sql を適用してください。
-- 既に comments.sql を適用済みのSupabaseプロジェクト向け更新。
-- Dashboard > SQL Editor で一度だけ実行してください。

alter table public.site_comments
  alter column status set default 'approved';

-- 旧設定で承認待ちになっているコメントも公開する。
update public.site_comments
set status = 'approved'
where status = 'pending';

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

revoke execute on function public.submit_site_comment(text, text, text, uuid) from public;
grant execute on function public.submit_site_comment(text, text, text, uuid)
  to anon, authenticated;
