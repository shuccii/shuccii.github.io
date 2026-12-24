import test from "node:test";
import assert from "node:assert/strict";
import { buildNotice, dismiss, openTop, parseState } from "../src/lib/site-updates.ts";

const MIN = 60_000;
const T0 = Date.UTC(2026, 11, 10);

test("first visit shows nothing and remembers the current items", () => {
  const { state, newIds } = openTop(null, ["a", "b"], T0);
  assert.deepEqual(newIds, []);
  assert.deepEqual(state, { known: ["a", "b"], shown: ["a", "b"], openedAt: T0, previousAt: null });
});

test("a return visit shows only added items, and nothing when nothing was added", () => {
  const first = openTop(null, ["a", "b"], T0).state;
  assert.deepEqual(openTop(first, ["a", "b"], T0 + 30 * MIN).newIds, []);
  const back = openTop(first, ["c", "a", "b"], T0 + 30 * MIN);
  assert.deepEqual(back.newIds, ["c"]);
  assert.equal(back.state.previousAt, T0);
});

test("the notice stays within a visit and retires after 30 minutes away", () => {
  const first = openTop(null, ["a"], T0).state;
  const back = openTop(first, ["b", "a"], T0 + 60 * MIN);
  const again = openTop(back.state, ["b", "a"], T0 + 89 * MIN);
  assert.deepEqual(again.newIds, ["b"]);
  assert.equal(again.state.previousAt, T0);
  const next = openTop(again.state, ["c", "b", "a"], T0 + 119 * MIN);
  assert.deepEqual(next.newIds, ["c"]);
  assert.equal(next.state.previousAt, T0 + 89 * MIN);
});

test("dismissing hides everything until something else is added", () => {
  const first = openTop(null, ["a"], T0).state;
  const back = openTop(first, ["b", "a"], T0 + 60 * MIN);
  const closed = dismiss(back.state, ["b", "a"]);
  assert.deepEqual(openTop(closed, ["b", "a"], T0 + 61 * MIN).newIds, []);
  assert.deepEqual(openTop(closed, ["c", "b", "a"], T0 + 62 * MIN).newIds, ["c"]);
});

test("items published during the very first visit wait for the next visit", () => {
  const first = openTop(null, ["a"], T0).state;
  const during = openTop(first, ["b", "a"], T0 + 10 * MIN);
  assert.deepEqual(during.newIds, []);
  assert.deepEqual(openTop(during.state, ["b", "a"], T0 + 60 * MIN).newIds, ["b"]);
});

test("removed items are not news and a clock set back starts a new visit", () => {
  const first = openTop(null, ["a", "b"], T0).state;
  assert.deepEqual(openTop(first, ["a"], T0 + 60 * MIN).newIds, []);
  const back = openTop(first, ["c", "a"], T0 - 60 * MIN);
  assert.deepEqual(back.newIds, ["c"]);
  assert.equal(back.state.openedAt, T0 - 60 * MIN);
});

test("broken saved data is treated as a first visit", () => {
  for (const raw of [null, "", "{", "null", "[]", "1", '{"known":["a"]}', '{"known":[1],"shown":[],"openedAt":1,"previousAt":null}', '{"known":[],"shown":[],"openedAt":"1","previousAt":null}', '{"known":[],"shown":[],"openedAt":1,"previousAt":"x"}']) {
    assert.equal(parseState(raw), null, String(raw));
  }
  const { state } = openTop(null, ["a"], T0);
  assert.deepEqual(parseState(JSON.stringify(state)), state);
});

test("rows are newest first, media is grouped last and photos of a new post are not counted twice", () => {
  const items = [
    { id: "blog:1", kind: "blog", title: "記事", url: "/blog/1/", date: "2026-12-12", media: ["photo:1", "video:1"] },
    { id: "works:1", kind: "works", title: "作品", url: "/works/1/", date: "2026-12-16" },
    { id: "photo:1", kind: "photo" }, { id: "photo:2", kind: "photo" }, { id: "photo:3", kind: "photo" },
    { id: "video:1", kind: "video" },
  ];
  const notice = buildNotice(items, items.map((i) => i.id));
  assert.equal(notice.total, 3);
  assert.equal(notice.hidden, 0);
  assert.deepEqual(notice.rows, [
    { kind: "works", title: "作品", url: "/works/1/", date: "2026-12-16" },
    { kind: "blog", title: "記事", url: "/blog/1/", date: "2026-12-12" },
    { kind: "photo", title: "写真が2枚増えました", url: "/photos/", date: "" },
  ]);
  // 前からある記事に足した写真は、写真として数える
  assert.equal(buildNotice(items, ["photo:1"]).rows[0].title, "写真が1枚増えました");
  assert.equal(buildNotice(items, ["video:1"]).rows[0].title, "動画が1本増えました");
  assert.deepEqual(buildNotice(items, []), { total: 0, hidden: 0, rows: [] });
});

test("at most five rows are listed and the rest is counted", () => {
  const items = Array.from({ length: 7 }, (_, i) => ({ id: `blog:${i}`, kind: "blog", title: `${i}`, url: `/${i}`, date: `2026-12-0${i + 1}` }));
  const notice = buildNotice([...items, { id: "photo:1", kind: "photo" }], [...items.map((i) => i.id), "photo:1"]);
  assert.equal(notice.total, 8);
  assert.equal(notice.hidden, 3);
  assert.deepEqual(notice.rows.map((r) => r.title), ["6", "5", "4", "3", "2"]);
});
