// 再訪した人に「前回から増えたもの」を見せるための判定。
// 日付ではなく「前に見たものの目印(id)を覚えておき、覚えていないものを新着とする」方式。
// 記事や作品の日付は、実際にサイトへ載せた日より前のことがあるため。

export type UpdateKind = "blog" | "works" | "photo" | "video";

export interface UpdateItem {
  id: string;
  kind: UpdateKind;
  // 以下はブログと作ったものだけが持つ(写真と動画は枚数・本数でまとめる)
  title?: string;
  url?: string;
  date?: string; // YYYY-MM-DD
  media?: string[]; // この記事に付いている写真・動画の id
}

export interface VisitState {
  known: string[]; // 前の訪問までに見たもの
  shown: string[]; // 今回の訪問で見せたもの(次の訪問で known になる)
  openedAt: number; // 最後にトップを開いた時刻
  previousAt: number | null; // 前の訪問でトップを開いた時刻。初回の訪問中は null
}

export interface NoticeRow {
  kind: UpdateKind;
  title: string;
  url: string;
  date: string;
}

const NEW_VISIT_MS = 30 * 60 * 1000;
const MAX_ROWS = 5;

const isStrings = (value: unknown): value is string[] =>
  Array.isArray(value) && value.every((v) => typeof v === "string");

export function parseState(raw: string | null): VisitState | null {
  if (!raw) return null;
  try {
    const { known, shown, openedAt, previousAt } = JSON.parse(raw);
    if (!isStrings(known) || !isStrings(shown)) return null;
    if (!Number.isFinite(openedAt)) return null;
    if (previousAt !== null && !Number.isFinite(previousAt)) return null;
    return { known, shown, openedAt, previousAt };
  } catch {
    return null;
  }
}

/** トップを開いたときの判定。返した state を保存する。 */
export function openTop(
  state: VisitState | null,
  ids: string[],
  now: number,
): { state: VisitState; newIds: string[] } {
  if (!state) {
    return { state: { known: ids, shown: ids, openedAt: now, previousAt: null }, newIds: [] };
  }

  const elapsed = now - state.openedAt;
  // 端末の時計が戻っていたら(負の値)、同じ訪問が続かないよう新しい訪問とみなす
  const isNewVisit = elapsed < 0 || elapsed >= NEW_VISIT_MS;
  const known = isNewVisit ? state.shown : state.known;
  const previousAt = isNewVisit ? state.openedAt : state.previousAt;

  // 初回の訪問中に増えたものは見せない。見せていないので shown にも入れず、次の訪問に回す
  if (previousAt === null) {
    return { state: { ...state, openedAt: now }, newIds: [] };
  }

  const seen = new Set(known);
  return {
    state: { known, shown: ids, openedAt: now, previousAt },
    newIds: ids.filter((id) => !seen.has(id)),
  };
}

/** 閉じたとき。いま載っているものをすべて見たことにする。 */
export function dismiss(state: VisitState, ids: string[]): VisitState {
  return { ...state, known: ids, shown: ids };
}

export function buildNotice(
  items: UpdateItem[],
  newIds: string[],
): { total: number; hidden: number; rows: NoticeRow[] } {
  const isNew = new Set(newIds);
  const added = items.filter((item) => isNew.has(item.id));

  const rows: NoticeRow[] = added
    .filter((item) => item.kind === "blog" || item.kind === "works")
    .map(({ kind, title = "", url = "", date = "" }) => ({ kind, title, url, date }))
    .sort((a, b) => b.date.localeCompare(a.date));

  // 新しい記事に付いている写真・動画は、記事と二重になるので数えない
  const attached = new Set(added.flatMap((item) => item.media ?? []));
  const count = (kind: UpdateKind) =>
    added.filter((item) => item.kind === kind && !attached.has(item.id)).length;

  const photos = count("photo");
  const videos = count("video");
  if (photos) rows.push({ kind: "photo", title: `写真が${photos}枚増えました`, url: "/photos/", date: "" });
  if (videos) rows.push({ kind: "video", title: `動画が${videos}本増えました`, url: "/videos/", date: "" });

  return {
    total: rows.length,
    hidden: Math.max(0, rows.length - MAX_ROWS),
    rows: rows.slice(0, MAX_ROWS),
  };
}
