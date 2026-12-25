-- 訪問集計(/visits/)にページごとの GOOD 数('likes')を追加する更新(2026-12-12)。
-- Supabase の SQL Editor にこのファイル全体を貼って実行する。
-- 関数の引数・権限・合言葉の照合は変えず、返す JSON に 'likes' を足すだけ。
-- 正本は security-upgrade.sql / visits.sql の同じ関数(内容は同一)。
begin;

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

revoke execute on function public.get_site_visit_report(text, integer) from public;
grant execute on function public.get_site_visit_report(text, integer)
  to anon, authenticated;

commit;
