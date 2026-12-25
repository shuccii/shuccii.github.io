import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, readFile, writeFile, rename } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';
import { ExifTool } from 'exiftool-vendored';
import { sanitizeMedia, inspectMedia, checkMedia, locationKeys } from '../scripts/media-privacy.mjs';

test('location aliases, family 2 Location group, and invalid GPS representations are not hidden', () => {
  assert.deepEqual(locationKeys({
    'GPS:GPSLatitude': 'invalid',
    'XMP-exif:GPSLongitude': 2,
    'Keys:GPSCoordinates': 'test',
    'XMP-iptcExt:LocationCreated': {},
    'IPTC:Location:Province-State': 'Nara',
    'XMP-photoshop:State': 'Nara',
    'Panasonic:Landmark': 'Test',
    'XMP-iptcCore:CountryCode': 'JP',
    'MacOS:MDItemLatitude': 1,
    'IFD0:Orientation': 6,
  }).sort(), [
    'GPS:GPSLatitude',
    'IPTC:Location:Province-State',
    'Keys:GPSCoordinates',
    'Panasonic:Landmark',
    'XMP-exif:GPSLongitude',
    'XMP-iptcCore:CountryCode',
    'XMP-iptcExt:LocationCreated',
    'XMP-photoshop:State',
  ].sort());
});

test('non-GPS identifying metadata and JPEG trailing data are rejected and stripped idempotently', async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'mypage-privacy-id-test-'));
  const file = path.join(dir, 'serial.jpg');
  const inner = path.join(dir, 'inner.jpg');
  const tool = new ExifTool({ maxProcs: 1, useMWG: false });
  try {
    await sharp({ create: { width: 16, height: 12, channels: 3, background: '#336699' } }).jpeg().toFile(file);
    await tool.write(file, { 'XMP-aux:SerialNumber': 'ABC123456', Orientation: 6 }, { writeArgs: ['-overwrite_original'] });
    await assert.rejects(checkMedia([dir]), /Unsafe metadata found/);
    assert.equal(await sanitizeMedia(file), true);
    assert.equal(await checkMedia([dir]), 1);
    assert.equal(await sanitizeMedia(file), false);

    // Append trailing embedded JPEG containing GPS after EOI.
    await sharp({ create: { width: 4, height: 4, channels: 3, background: '#fff' } }).jpeg().toFile(inner);
    await tool.write(inner, { GPSLatitude: 1, GPSLongitude: 2, GPSLatitudeRef: 'N', GPSLongitudeRef: 'E' }, { writeArgs: ['-overwrite_original'] });
    const joined = Buffer.concat([await readFile(file), await readFile(inner)]);
    await writeFile(file, joined);
    await rm(inner);
    await assert.rejects(checkMedia([dir]), /Unsafe metadata found/);
    assert.equal(await sanitizeMedia(file), true);
    assert.equal(await checkMedia([dir]), 1);
    assert.equal(await sanitizeMedia(file), false);
  } finally { await tool.end(); await rm(dir, { recursive: true, force: true }); }
});

test('inspectMedia refuses ExifTool warnings about ignored non-standard metadata', async () => {
  const fakeTool = {
    readRaw: async () => ({
      'File:Other:FileType': 'JPEG',
      'ExifTool:Warning': 'Ignored non-standard XMP at offset 123',
    }),
  };
  await assert.rejects(inspectMedia(fakeTool, 'fake.jpg'), /warning/i);
});

for (const format of ['jpeg', 'png', 'webp']) test(`${format}: publication rejects GPS and removes it without changing pixels or orientation`, async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'mypage-privacy-test-'));
  const file = path.join(dir, `fixture.${format}`);
  const tool = new ExifTool({ maxProcs: 1 });
  try {
    await sharp({ create: { width: 16, height: 12, channels: 3, background: '#4682b4' } })[format]().toFile(file);
    await tool.write(file, { GPSLatitude: 1, GPSLongitude: 2, GPSLatitudeRef: 'N', GPSLongitudeRef: 'E', Orientation: 6 }, { writeArgs: ['-overwrite_original'] });
    const pixelsBefore = await sharp(file).raw().toBuffer();
    const orientationBefore = (await tool.read(file)).Orientation;
    await assert.rejects(checkMedia([dir]), /Unsafe metadata found/);
    const disguised = path.join(dir, 'disguised.bin');
    await rename(file, disguised);
    await assert.rejects(checkMedia([dir]), /Unsafe metadata found|Unsupported media container/);
    await rename(disguised, file);
    assert.equal(await sanitizeMedia(file), true);
    assert.deepEqual((await inspectMedia(tool, file)).keys, []);
    assert.deepEqual(await sharp(file).raw().toBuffer(), pixelsBefore);
    assert.equal((await tool.read(file)).Orientation, orientationBefore);
    const cleanBytes = await readFile(file);
    assert.equal(await sanitizeMedia(file), false);
    assert.deepEqual(await readFile(file), cleanBytes);
    assert.equal(await checkMedia([dir]), 1);
  } finally { await tool.end(); await rm(dir, { recursive: true, force: true }); }
});

// Fixture: one synthetic black frame, generated locally with FFmpeg; no personal data.
test('a renamed MP4 with a valid leading free atom cannot bypass publication checks', async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'mypage-container-test-'));
  const file = path.join(dir, 'fixture.mp4');
  const tool = new ExifTool({ maxProcs: 1 });
  try {
    await writeFile(file, await readFile(new URL('./fixtures/blank.mp4', import.meta.url)));
    assert.equal(await checkMedia([dir]), 1);
    await tool.write(file, { GPSCoordinates: '1 2' }, { writeArgs: ['-overwrite_original'] });
    assert.ok((await inspectMedia(tool, file)).keys.length);
    const bytes = await readFile(file);
    await rm(file);
    const disguised = path.join(dir, 'download.bin');
    await writeFile(disguised, Buffer.concat([Buffer.from([0, 0, 0, 8, 102, 114, 101, 101]), bytes]));
    assert.ok((await inspectMedia(tool, disguised)).keys.length);
    await assert.rejects(checkMedia([dir]), /Unsafe metadata found/);
  } finally { await tool.end(); await rm(dir, { recursive: true, force: true }); }
});
