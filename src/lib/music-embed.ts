// Spotify / Apple Music の通常のURLを埋め込みプレイヤーのURLに変換する。
// /music/ ページとブログ記事(frontmatter の music)で共通に使う。
// 例: https://open.spotify.com/playlist/xxxx
//   → https://open.spotify.com/embed/playlist/xxxx
// 例: https://music.apple.com/jp/playlist/名前/pl.xxxx
//   → https://embed.music.apple.com/jp/playlist/名前/pl.xxxx
export type MusicEmbed = { src: string; height: number; service: string };

export function toEmbed(raw: string): MusicEmbed | null {
  const url = raw.trim();
  if (!url) return null;
  try {
    const u = new URL(url);
    if (u.protocol !== "https:") return null;
    if (u.hostname === "open.spotify.com") {
      const m = u.pathname.match(
        /^(?:\/intl-[a-z]+)?\/(playlist|album|track|artist|episode|show)\/([A-Za-z0-9]+)/,
      );
      if (m) {
        return {
          src: `https://open.spotify.com/embed/${m[1]}/${m[2]}`,
          height: m[1] === "track" || m[1] === "episode" ? 152 : 352,
          service: "Spotify",
        };
      }
    }
    if (u.hostname === "music.apple.com") {
      const isSong = u.searchParams.has("i") || u.pathname.includes("/song/");
      return {
        src: `https://embed.music.apple.com${u.pathname}${u.search}`,
        height: isSong ? 175 : 450,
        service: "Apple Music",
      };
    }
  } catch {
    /* 不正なURLは無視 */
  }
  return null;
}
