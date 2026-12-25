import { ExifTool } from 'exiftool-vendored';
import { readdir, lstat, open, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const mediaExtensions = new Set(['.jpg', '.jpeg', '.png', '.webp', '.gif', '.mp4', '.mov', '.webm', '.tif', '.tiff', '.heic', '.avif']);
const mediaTypes = new Set(['JPEG', 'PNG', 'WEBP', 'Extended WEBP', 'GIF', 'MP4', 'MOV', 'WEBM', 'MKV', 'TIFF', 'HEIC', 'AVIF']);
const imageTypes = new Set(['JPEG', 'PNG', 'WEBP', 'Extended WEBP', 'GIF', 'TIFF', 'HEIC', 'AVIF']);
const fileType = (tags) => String(Object.entries(tags).find(([key]) => /(^|:)FileType$/.test(key))?.[1]);
const locationTag = /GPS|Latitude|Longitude|Location|Geotag|^(City|City2|Country|CountryCode|Country-PrimaryLocationName|Country-PrimaryLocationCode|Province|Province-State|State|Sub-location|Landmark|CellID|CellTower|MCC|MNC|LAC)$/i;
const identityTag = /SerialNumber|OwnerName|CameraOwnerName|Artist|Creator|Author|LensSerialNumber|InternalSerialNumber|BodySerialNumber|ImageUniqueID|DocumentID|InstanceID|OriginalDocumentID/i;
const trailerTag = /^(EmbeddedVideo|EmbeddedVideoFile|MotionPhotoVideo|Trailer|MPImage\d*|ThumbnailImage|PreviewImage|JpgFromRaw)$/i;
const safeMetaGroups = new Set([
  'SourceFile', 'ExifTool', 'File', 'System', 'Composite',
  'ICC-header', 'ICC_Profile',
  'JFIF', 'PNG', 'PNG-cICP', 'PNG-pHYs', 'GIF', 'VP8', 'RIFF', 'BMP',
  'errors', 'warnings', 'MacOS',
]);
const safeMakerGroups = new Set([
  'MakerNotes', 'Canon', 'Nikon', 'Sony', 'Olympus', 'Pentax', 'Fujifilm',
  'Panasonic', 'Apple', 'Samsung', 'Google', 'Sigma', 'Casio', 'Minolta',
  'Kodak', 'Ricoh', 'Leica', 'DJI', 'GoPro',
]);

export function locationKeys(tags) {
  return Object.keys(tags).filter((key) => {
    const parts = key.split(':');
    // Finder/Spotlight attributes are local caches, not published file metadata.
    if (parts[0] === 'MacOS') return false;
    if (parts.length >= 3 && parts[1] === 'Location') return true;
    return locationTag.test(parts.at(-1));
  });
}

export function privacyKeys(tags) {
  return Object.keys(tags).filter((key) => {
    const parts = key.split(':');
    const g1 = parts[0];
    const name = parts.at(-1);
    if (g1 === 'MacOS' || g1 === 'File' || g1 === 'System' || g1 === 'ICC-header' || g1 === 'ICC_Profile' || g1 === 'ExifTool') return false;
    if (safeMakerGroups.has(g1)) return true;
    if (trailerTag.test(name)) return true;
    if (identityTag.test(name)) return true;
    return false;
  });
}

function hasRemovableImageMetadata(tags, type) {
  if (!imageTypes.has(type)) return false;
  return Object.keys(tags).some((key) => {
    const parts = key.split(':');
    const g1 = parts[0];
    const name = parts.at(-1);
    if (safeMetaGroups.has(g1)) return false;
    if (g1 === 'IFD0' && name === 'Orientation') return false;
    // JPEG resolution / structural tags kept by ExifTool after -all=.
    if (g1 === 'IFD0' && /^(YCbCrPositioning|ResolutionUnit|XResolution|YResolution|ColorSpace|PhotometricInterpretation|SamplesPerPixel|BitsPerSample|Compression|ImageWidth|ImageHeight)$/i.test(name)) return false;
    if (g1 === 'XMP-x' || g1 === 'XMP-xmp' || g1 === 'XMP-aux' || g1 === 'XMP-exif' || g1 === 'XMP-photoshop' || g1 === 'IPTC' || g1 === 'ExifIFD' || g1 === 'IFD1' || g1 === 'Photoshop' || g1 === 'InteropIFD' || g1 === 'AROT' || g1 === 'IFD0') return true;
    return true;
  });
}

function findJpegEoiEnd(bytes) {
  if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8 || bytes[2] !== 0xff) return null;
  let pos = 2;
  for (;;) {
    if (pos + 2 > bytes.length || bytes[pos] !== 0xff) return null;
    while (pos + 1 < bytes.length && bytes[pos + 1] === 0xff) pos++;
    if (pos + 1 >= bytes.length) return null;
    const marker = bytes[pos + 1];
    if (marker === 0xd9) return pos + 2;
    if ((marker >= 0xd0 && marker <= 0xd7) || marker === 0x01) { pos += 2; continue; }
    if (pos + 4 > bytes.length) return null;
    const end = pos + 2 + ((bytes[pos + 2] << 8) | bytes[pos + 3]);
    if (end > bytes.length) return null;
    pos = end;
    if (marker === 0xda) {
      let i = pos;
      while (i + 1 < bytes.length && !(bytes[i] === 0xff && bytes[i + 1] !== 0 && !(bytes[i + 1] >= 0xd0 && bytes[i + 1] <= 0xd7))) i++;
      if (i + 1 >= bytes.length) return null;
      pos = i;
    }
  }
}

async function hasTrailingJpegData(file, type) {
  if (type !== 'JPEG') return false;
  const bytes = await readFile(file);
  const eoiEnd = findJpegEoiEnd(bytes);
  return eoiEnd !== null && eoiEnd < bytes.length;
}

async function stripTrailingJpegData(file) {
  const bytes = await readFile(file);
  const eoiEnd = findJpegEoiEnd(bytes);
  if (eoiEnd !== null && eoiEnd < bytes.length) {
    await writeFile(file, bytes.subarray(0, eoiEnd));
    return true;
  }
  return false;
}

export async function inspectMedia(tool, file) {
  // readRaw avoids GPS normalization dropping malformed coordinates.
  // -G1:2 exposes ExifTool family 1 and family 2 (e.g. Location) groups.
  // -ee3 extracts embedded metadata including H.264 SEI GPS records.
  // Values are never logged or included in errors.
  const tags = await tool.readRaw(file, { readArgs: ['-G1:2', '-a', '-s', '-ee3'], ignoreMinorErrors: false });
  if (Object.keys(tags).some((key) => /(^|:)Error$/.test(key))) throw new Error('Media metadata could not be read safely');
  if (Object.keys(tags).some((key) => /(^|:)Warning$/.test(key))) {
    throw new Error('Media metadata triggered an ExifTool warning; publication refused');
  }
  if (Array.isArray(tags.warnings) && tags.warnings.length > 0) {
    throw new Error('Media metadata triggered an ExifTool warning; publication refused');
  }
  const type = fileType(tags);
  if (!mediaTypes.has(type)) {
    throw new Error('Unsupported media container; publication refused');
  }
  const keys = locationKeys(tags);
  const pKeys = privacyKeys(tags);
  const trailingData = await hasTrailingJpegData(file, type);
  return {
    keys,
    privacyKeys: pKeys,
    trailingData,
    needsStrip: keys.length > 0 || pKeys.length > 0 || trailingData || hasRemovableImageMetadata(tags, type),
    type,
    tags,
  };
}

export async function sanitizeMedia(file) {
  const tool = new ExifTool({ maxProcs: 1, useMWG: false });
  try {
    const before = await inspectMedia(tool, file);
    if (!before.needsStrip) return false;
    if (before.trailingData) {
      await stripTrailingJpegData(file);
    }
    // Metadata-only rewriting preserves encoded image/audio/video payloads.
    // Keep image display direction and color profiles; QuickTime structural
    // track data (including rotation) is protected by ExifTool.
    await tool.write(file, {}, { writeArgs: ['-overwrite_original', '-all=', '-tagsFromFile', '@', '-Orientation', '-ICC_Profile', '-JFIF:All'], ignoreMinorErrors: false });
    const after = await inspectMedia(tool, file);
    if (after.keys.length || after.privacyKeys.length || after.trailingData) {
      throw new Error('Unsafe metadata remains; publication refused');
    }
    return true;
  } finally { await tool.end(); }
}

async function hasMediaSignature(file) {
  const handle = await open(file, 'r');
  try {
    const head = Buffer.alloc(16);
    await handle.read(head, 0, head.length, 0);
    return head.subarray(0, 3).equals(Buffer.from([0xff, 0xd8, 0xff])) ||
      head.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10])) ||
      head.subarray(0, 3).toString() === 'GIF' ||
      (head.subarray(0, 4).toString() === 'RIFF' && head.subarray(8, 12).toString() === 'WEBP') ||
      head.subarray(4, 8).toString() === 'ftyp' ||
      head.subarray(0, 4).equals(Buffer.from([0x1a, 0x45, 0xdf, 0xa3])) ||
      ['49492a00', '4d4d002a'].includes(head.subarray(0, 4).toString('hex'));
  } finally { await handle.close(); }
}

export async function mediaFiles(root) {
  const files = [];
  const identifier = new ExifTool({ maxProcs: 1, useMWG: false });
  async function walk(dir) {
    for (const entry of await readdir(dir, { withFileTypes: true }).catch((error) => {
      if (error.code === 'ENOENT') return [];
      throw error;
    })) {
      const file = path.join(dir, entry.name);
      if ((await lstat(file)).isSymbolicLink()) throw new Error(`Symlink is not allowed in publication media: ${file}`);
      if (entry.isDirectory()) await walk(file);
      else if (mediaExtensions.has(path.extname(file).toLowerCase()) || await hasMediaSignature(file)) files.push(file);
      else {
        // A valid container may have leading padding/other atoms, regardless
        // of its extension. Use the full parser for all remaining files.
        const tags = await identifier.readRaw(file, { readArgs: ['-G1', '-s', '-FileType'] });
        if (mediaTypes.has(fileType(tags))) files.push(file);
      }
    }
  }
  try { await walk(root); return files; }
  finally { await identifier.end(); }
}

export async function checkMedia(roots) {
  const tool = new ExifTool({ maxProcs: 2, useMWG: false });
  const unsafe = [];
  let checked = 0;
  try {
    for (const root of roots) for (const file of await mediaFiles(root)) {
      const info = await inspectMedia(tool, file);
      if (info.keys.length || info.privacyKeys.length || info.trailingData) unsafe.push(file);
      checked++;
    }
  } finally { await tool.end(); }
  if (unsafe.length) throw new Error(`Unsafe metadata found in ${unsafe.length} media files. Run npm run privacy:sanitize before publishing.\n${unsafe.join('\n')}`);
  return checked;
}

export function publicationPrivacy() {
  return {
    name: 'publication-privacy',
    hooks: {
      'astro:config:setup': ({ command, injectRoute }) => {
        if (command === 'dev') injectRoute({ pattern: '/admin/', entrypoint: './src/admin/index.astro' });
      },
      'astro:build:start': async () => { await checkMedia(['src/assets', 'public']); },
      'astro:build:done': async ({ dir }) => { await checkMedia([fileURLToPath(dir)]); },
    },
  };
}
