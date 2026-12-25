import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, readFile, writeFile, readdir } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';
import { ExifTool } from 'exiftool-vendored';
import { inspectMedia } from '../scripts/media-privacy.mjs';
import { stripLocationMetadata } from '../src/lib/media-strip.js';

const gps = { GPSLatitude: 1, GPSLongitude: 2, GPSLatitudeRef: 'N', GPSLongitudeRef: 'E' };

// 公開画面のブラウザ内除去を、ビルド検査と同じ exiftool の判定で確かめる。
async function withTool(fn) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'mypage-strip-test-'));
  const tool = new ExifTool({ maxProcs: 1 });
  try { await fn(dir, tool); } finally { await tool.end(); await rm(dir, { recursive: true, force: true }); }
}

for (const format of ['jpeg', 'png', 'webp']) test(`${format}: browser strip removes EXIF/XMP location and keeps pixels and orientation`, () => withTool(async (dir, tool) => {
  const file = path.join(dir, `fixture.${format}`);
  await sharp({ create: { width: 16, height: 12, channels: 3, background: '#4682b4' } })[format]().toFile(file);
  await tool.write(file, { ...gps, Orientation: 6, 'XMP-exif:GPSLatitude': 1, 'XMP-exif:GPSLongitude': 2, ...(format === 'jpeg' ? { 'IPTC:City': 'X' } : {}) }, { writeArgs: ['-overwrite_original'] });
  assert.ok((await inspectMedia(tool, file)).keys.length);
  const pixels = await sharp(file).raw().toBuffer();
  const out = path.join(dir, `clean.${format}`);
  await writeFile(out, stripLocationMetadata(new Uint8Array(await readFile(file))));
  assert.deepEqual((await inspectMedia(tool, out)).keys, []);
  assert.deepEqual(await sharp(out).raw().toBuffer(), pixels);
  assert.equal((await tool.read(out)).Orientation, (await tool.read(file)).Orientation);
}));

test('jpeg: trailing embedded images after EOI are dropped', () => withTool(async (dir, tool) => {
  const file = path.join(dir, 'a.jpg');
  await sharp({ create: { width: 8, height: 8, channels: 3, background: '#000' } }).jpeg().toFile(file);
  const inner = path.join(dir, 'inner.jpg');
  await sharp({ create: { width: 4, height: 4, channels: 3, background: '#fff' } }).jpeg().toFile(inner);
  await tool.write(inner, gps, { writeArgs: ['-overwrite_original'] });
  const joined = Buffer.concat([await readFile(file), await readFile(inner)]);
  const out = Buffer.from(stripLocationMetadata(new Uint8Array(joined)));
  assert.equal(out.indexOf(Buffer.from('GPS')), -1);
  assert.deepEqual(out.subarray(-2), Buffer.from([0xff, 0xd9]));
}));

test('gif: XMP location is removed and frames are kept', () => withTool(async (dir, tool) => {
  const file = path.join(dir, 'a.gif');
  await sharp({ create: { width: 8, height: 8, channels: 3, background: '#f00' } }).gif().toFile(file);
  await tool.write(file, { 'XMP-exif:GPSLatitude': 1, 'XMP-exif:GPSLongitude': 2 }, { writeArgs: ['-overwrite_original'] });
  assert.ok((await inspectMedia(tool, file)).keys.length);
  const out = path.join(dir, 'clean.gif');
  await writeFile(out, stripLocationMetadata(new Uint8Array(await readFile(file))));
  assert.deepEqual((await inspectMedia(tool, out)).keys, []);
  assert.deepEqual(await sharp(out).raw().toBuffer(), await sharp(file).raw().toBuffer());
}));

const mdat = (bytes) => {
  const start = bytes.indexOf(Buffer.from('mdat')) - 4;
  return bytes.subarray(start);
};

test('mp4/mov: QuickTime and UserData location is removed without touching media data', () => withTool(async (dir, tool) => {
  const sources = [new URL('./fixtures/blank.mp4', import.meta.url)];
  const videos = path.join(path.dirname(new URL(import.meta.url).pathname), '../src/assets/videos');
  for (const name of (await readdir(videos).catch(() => [])).filter((n) => /\.mov$/i.test(n)).slice(0, 2)) sources.push(path.join(videos, name));
  for (const [index, source] of sources.entries()) {
    const file = path.join(dir, `v${index}.mov`);
    await writeFile(file, await readFile(source));
    await tool.write(file, { GPSCoordinates: '1 2', 'UserData:GPSCoordinates': '1 2', 'XMP-exif:GPSLatitude': 1 }, { writeArgs: ['-overwrite_original'] });
    assert.ok((await inspectMedia(tool, file)).keys.length);
    const before = await readFile(file);
    const out = path.join(dir, `clean${index}.mov`);
    const cleaned = Buffer.from(stripLocationMetadata(new Uint8Array(before)));
    await writeFile(out, cleaned);
    assert.deepEqual((await inspectMedia(tool, out)).keys, [], String(source));
    assert.equal(cleaned.length, before.length);
    assert.ok(mdat(cleaned).equals(mdat(before)));
  }
}));

test('unsupported or malformed media is refused', () => {
  assert.throws(() => stripLocationMetadata(new Uint8Array([0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0])), /位置情報を除去できません/);
  assert.throws(() => stripLocationMetadata(new Uint8Array([0xff, 0xd8, 0xff, 0xe1, 0xff, 0xff])), /JPEG/);
});

const box = (type, payload) => {
  const out = Buffer.alloc(8 + payload.length);
  out.writeUInt32BE(out.length, 0);
  out.write(type, 4, 'latin1');
  Buffer.from(payload).copy(out, 8);
  return out;
};

test('mp4: telemetry meta tracks (gpmd/rtmd/camm/djmd), cmov, dashcam boxes, and mdat signatures are refused', () => {
  const ftyp = box('ftyp', Buffer.from('isom\0\0\x02\0isom'));
  for (const fmt of ['gpmd', 'rtmd', 'camm', 'djmd', 'CTMD']) {
    const hdlr = box('hdlr', Buffer.concat([Buffer.alloc(8), Buffer.from('meta'), Buffer.alloc(12)]));
    const entry = box(fmt, Buffer.alloc(16));
    const stsd = box('stsd', Buffer.concat([Buffer.from([0, 0, 0, 0, 0, 0, 0, 1]), entry]));
    const moov = box('moov', box('trak', box('mdia', Buffer.concat([hdlr, box('minf', box('stbl', stsd))]))));
    assert.throws(() => stripLocationMetadata(new Uint8Array(Buffer.concat([ftyp, moov]))), /トラック/, fmt);
  }
  const cmovMoov = box('moov', box('cmov', Buffer.alloc(8)));
  assert.throws(() => stripLocationMetadata(new Uint8Array(Buffer.concat([ftyp, cmovMoov]))), /圧縮ヘッダ/);

  for (const badBox of ['gps ', 'GPS ', 'gdat']) {
    const moov = box('moov', box(badBox, Buffer.from('lat=35')));
    assert.throws(() => stripLocationMetadata(new Uint8Array(Buffer.concat([ftyp, moov]))), /ボックス/, badBox);
  }

  const cleanMoov = box('moov', box('mvhd', Buffer.alloc(16)));
  for (const sig of [Buffer.from('freeGPS payload'), Buffer.from('DEVC\0\0\0\0GPS5'), Buffer.from('\0\0MDPM\0\0')]) {
    const mdatBox = box('mdat', sig);
    assert.throws(() => stripLocationMetadata(new Uint8Array(Buffer.concat([ftyp, cleanMoov, mdatBox]))), /位置情報シグネチャ/);
  }
});

test('webp: allowlist drops XMP\\0, C2PA, and non-allowed nested ANMF chunks', () => {
  const chunk = (type, payload) => {
    const data = Buffer.from(payload);
    const pad = data.length & 1 ? Buffer.from([0]) : Buffer.alloc(0);
    const hdr = Buffer.alloc(8);
    hdr.write(type, 0, 'latin1');
    hdr.writeUInt32LE(data.length, 4);
    return Buffer.concat([hdr, data, pad]);
  };
  const vp8x = chunk('VP8X', Buffer.from([0x0e, 0, 0, 0, 0, 0, 0, 0, 0, 0]));
  const nestedBad = chunk('C2PA', Buffer.from('GPSLatitude'));
  const nestedVp8 = chunk('VP8 ', Buffer.from([1, 2, 3, 4]));
  const anmf = chunk('ANMF', Buffer.concat([Buffer.alloc(16), nestedVp8, nestedBad]));
  const badXmp = chunk('XMP\0', Buffer.from('exif:GPSLatitude'));
  const badC2pa = chunk('C2PA', Buffer.from('manifest'));
  const body = Buffer.concat([vp8x, anmf, badXmp, badC2pa]);
  const riff = Buffer.alloc(12);
  riff.write('RIFF', 0, 'latin1');
  riff.writeUInt32LE(body.length + 4, 4);
  riff.write('WEBP', 8, 'latin1');
  const out = Buffer.from(stripLocationMetadata(new Uint8Array(Buffer.concat([riff, body]))));
  assert.equal(out.indexOf(Buffer.from('XMP\0')), -1);
  assert.equal(out.indexOf(Buffer.from('C2PA')), -1);
  assert.equal(out.indexOf(Buffer.from('GPSLatitude')), -1);
  assert.notEqual(out.indexOf(Buffer.from('VP8 ')), -1);
});
