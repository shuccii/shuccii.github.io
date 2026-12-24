# 再訪した人向け「前回から増えたもの」 Implementation Plan

**Goal:** 再訪した人にだけ、トップのタイトル下で前回から増えたものを見せる。
**Architecture:** 判定は `src/lib/site-updates.ts` の純粋な関数に置く。`index.astro` がビルド時に一覧を作り、`UpdateNotice.astro` がブラウザで比べて表示する。
**Tech Stack:** Astro 7、TypeScript、node:test
**Spec:** `docs/superpowers/specs/2026-12-24-returning-visitor-updates-design.md`

実行方法: 本人の指示により、同じセッションで続けて実装した。

## Global Constraints

- CSP を変えない。インラインの実行スクリプトを使わない。依存パッケージを足さない。
- 再訪とみなす間隔は、前にトップを開いてから30分以上。行は最大5つ。
- 保存は `src/lib/storage.ts` を通し、キーは `site-updates-v1`。どこにも送らない。
- 題名は `textContent` で入れる(HTML として解釈しない)。

## Review Focus

1. 保存内容が壊れている → 初回として扱い、ページは普段どおり
2. 端末の時計が戻った → いつまでも同じ訪問にならず、新しい訪問として扱う
3. 初回の訪問中に新しい記事が公開された → 「おかえりなさい」は出さず、次の訪問で新着にする
4. 新しいものが6行以上 → 5行+「ほか n件」
5. 前に見た記事が削除された → 新着に数えない

いずれも Task 1 のテストで固定する。

### Task 1: 判定の関数

**Files:** Create `src/lib/site-updates.ts` / Test `tests/site-updates.test.mjs` / Modify `package.json`(`test:security` に追加し、公開前の検査でも走らせる)

**Produces:**
- `UpdateItem { id; kind: "blog"|"works"|"photo"|"video"; title?; url?; date?; media?: string[] }`
- `VisitState { known: string[]; shown: string[]; openedAt: number; previousAt: number | null }`
- `parseState(raw: string | null): VisitState | null`
- `openTop(state: VisitState | null, ids: string[], now: number): { state: VisitState; newIds: string[] }`
- `dismiss(state: VisitState, ids: string[]): VisitState`
- `buildNotice(items: UpdateItem[], newIds: string[]): { total: number; hidden: number; rows: NoticeRow[] }`

- [x] 設計書の「動き」の表と Review Focus をテストにし、失敗を確かめる
- [x] 実装し、`node --test tests/site-updates.test.mjs` が通る

### Task 2: お知らせと「最近の更新」

**Files:** Create `src/components/UpdateNotice.astro` / Modify `src/pages/index.astro`、`README.md`

**Consumes:** Task 1 の関数と型。カードは `data-update-id`、印は `.update-new`。

- [x] 一覧を作り、署名の下にお知らせを置く
- [x] 「最近の更新」をブログ+作ったもの8件、写真4枚にし、NEW を付ける
- [x] `npm run test:security`、`npm run check`、`npm run build` が通る
- [x] 初回、増加あり、増加なし、閉じたあと、30分後を画面で確かめる(PC とスマホの幅)
