// ChromeDuo IPA patcher. Runs entirely on the user's device (browser or Node):
// nothing is uploaded. It does what patch-ipa.sh does, plus the injection a
// sideload tool would do, and returns an unsigned IPA for any signing app:
//
//   1. Raises the main binary's SDK version (LC_BUILD_VERSION) to 27.2, so iOS
//      doesn't run Chrome letterboxed in compatibility mode on iPhone Duo.
//   2. Removes UIRequiresFullScreen from Info.plist if present.
//   3. Copies ChromeDuo.dylib into the app's Frameworks folder and adds a
//      weak load command for it to the main binary.
//
// Untouched files are copied as they are (still compressed) by slicing the
// original file, so even a 200 MB IPA needs little memory: only the main
// binary is unpacked.

export const SDK_TARGET = [27, 2, 0];
export const DYLIB_PATH = '@executable_path/Frameworks/ChromeDuo.dylib';
export const CHROME_ID = 'com.google.chrome.ios';
export const TESTED_VERSION = '160.8195.43';

export class PatchError extends Error {}

// ---------- small helpers ----------

const enc = new TextEncoder();
const dec = new TextDecoder();

async function read(file, start, end) {
  return new Uint8Array(await file.slice(start, end).arrayBuffer());
}

async function collect(stream) {
  const chunks = [];
  let size = 0;
  const reader = stream.getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    size += value.length;
  }
  const out = new Uint8Array(size);
  let pos = 0;
  for (const c of chunks) { out.set(c, pos); pos += c.length; }
  return out;
}

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

export function crc32(bytes) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

const canDeflate = typeof CompressionStream !== 'undefined' && (() => {
  try { new CompressionStream('deflate-raw'); return true; } catch { return false; }
})();

async function deflate(bytes) {
  if (!canDeflate) return { method: 0, data: bytes };
  const data = await collect(new Blob([bytes]).stream().pipeThrough(new CompressionStream('deflate-raw')));
  return { method: 8, data };
}

// ---------- zip reading ----------

async function readCentralDirectory(file) {
  const tailLen = Math.min(file.size, 65557);
  const tail = await read(file, file.size - tailLen, file.size);
  const tv = new DataView(tail.buffer);
  let eocd = -1;
  for (let i = tail.length - 22; i >= 0; i--) {
    if (tv.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new PatchError("This file isn't an IPA (no zip directory found).");
  let count = tv.getUint16(eocd + 10, true);
  let cdSize = tv.getUint32(eocd + 12, true);
  let cdOffset = tv.getUint32(eocd + 16, true);
  if (count === 0xFFFF || cdSize === 0xFFFFFFFF || cdOffset === 0xFFFFFFFF) {
    const loc = eocd - 20;
    if (loc < 0 || tv.getUint32(loc, true) !== 0x07064b50) throw new PatchError('Unsupported zip layout.');
    const z64at = Number(tv.getBigUint64(loc + 8, true));
    const z = new DataView((await read(file, z64at, z64at + 56)).buffer);
    if (z.getUint32(0, true) !== 0x06064b50) throw new PatchError('Unsupported zip layout.');
    count = Number(z.getBigUint64(32, true));
    cdSize = Number(z.getBigUint64(40, true));
    cdOffset = Number(z.getBigUint64(48, true));
  }
  const cd = await read(file, cdOffset, cdOffset + cdSize);
  const v = new DataView(cd.buffer);
  const entries = [];
  let p = 0;
  for (let i = 0; i < count; i++) {
    if (v.getUint32(p, true) !== 0x02014b50) throw new PatchError('The IPA looks damaged (bad zip directory).');
    const e = {
      madeBy: v.getUint16(p + 4, true),
      flags: v.getUint16(p + 8, true),
      method: v.getUint16(p + 10, true),
      time: v.getUint16(p + 12, true),
      date: v.getUint16(p + 14, true),
      crc: v.getUint32(p + 16, true),
      csize: v.getUint32(p + 20, true),
      usize: v.getUint32(p + 24, true),
      intAttr: v.getUint16(p + 36, true),
      extAttr: v.getUint32(p + 38, true),
      offset: v.getUint32(p + 42, true),
    };
    const nameLen = v.getUint16(p + 28, true), extraLen = v.getUint16(p + 30, true), commentLen = v.getUint16(p + 32, true);
    e.nameBytes = cd.slice(p + 46, p + 46 + nameLen);
    e.name = dec.decode(e.nameBytes);
    // ZIP64 extra field: the 0xFFFFFFFF fields follow in this order.
    let x = p + 46 + nameLen;
    const xEnd = x + extraLen;
    while (x + 4 <= xEnd) {
      const id = v.getUint16(x, true), len = v.getUint16(x + 2, true);
      if (id === 0x0001) {
        let q = x + 4;
        if (e.usize === 0xFFFFFFFF) { e.usize = Number(v.getBigUint64(q, true)); q += 8; }
        if (e.csize === 0xFFFFFFFF) { e.csize = Number(v.getBigUint64(q, true)); q += 8; }
        if (e.offset === 0xFFFFFFFF) { e.offset = Number(v.getBigUint64(q, true)); q += 8; }
      }
      x += 4 + len;
    }
    entries.push(e);
    p += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

// Finds where each entry's data starts (local header length varies), reading
// the file in windows so thousands of small files don't mean thousands of reads.
async function locateData(file, entries) {
  const sorted = [...entries].sort((a, b) => a.offset - b.offset);
  let win = null, winStart = 0;
  for (const e of sorted) {
    if (!win || e.offset < winStart || e.offset + 30 > winStart + win.length) {
      winStart = e.offset;
      win = await read(file, winStart, Math.min(file.size, winStart + (1 << 20)));
    }
    const v = new DataView(win.buffer, e.offset - winStart, 30);
    if (v.getUint32(0, true) !== 0x04034b50) throw new PatchError(`The IPA looks damaged (${e.name}).`);
    e.dataStart = e.offset + 30 + v.getUint16(26, true) + v.getUint16(28, true);
  }
}

async function entryBytes(file, e) {
  const raw = file.slice(e.dataStart, e.dataStart + e.csize);
  if (e.method === 0) return new Uint8Array(await raw.arrayBuffer());
  if (e.method !== 8) throw new PatchError(`Unsupported compression in ${e.name}.`);
  const out = await collect(raw.stream().pipeThrough(new DecompressionStream('deflate-raw')));
  if (out.length !== e.usize) throw new PatchError(`Couldn't unpack ${e.name}.`);
  return out;
}

// ---------- Info.plist ----------

// Minimal binary plist reader, so a binary Info.plist can be rewritten as XML.
function parseBplist(b) {
  const v = new DataView(b.buffer, b.byteOffset, b.byteLength);
  const t = b.length - 32;
  const offSize = b[t + 6], refSize = b[t + 7];
  const numObjects = Number(v.getBigUint64(t + 8));
  const top = Number(v.getBigUint64(t + 16));
  const tableAt = Number(v.getBigUint64(t + 24));
  const uint = (at, n) => { let r = 0; for (let i = 0; i < n; i++) r = r * 256 + b[at + i]; return r; };
  const offsets = [];
  for (let i = 0; i < numObjects; i++) offsets.push(uint(tableAt + i * offSize, offSize));
  const obj = (ref) => {
    let at = offsets[ref];
    const m = b[at], hi = m >> 4, lo = m & 15;
    const len = () => {
      if (lo !== 15) { at += 1; return lo; }
      const n = 1 << (b[at + 1] & 15);
      const l = uint(at + 2, n); at += 2 + n; return l;
    };
    switch (hi) {
      case 0: return lo === 9 ? true : lo === 8 ? false : null;
      case 1: { const n = 1 << lo; return n === 8 ? Number(v.getBigInt64(at + 1)) : uint(at + 1, n); }
      case 2: return { real: lo === 2 ? v.getFloat32(at + 1) : v.getFloat64(at + 1) };
      case 3: return { date: new Date((v.getFloat64(at + 1) + 978307200) * 1000) };
      case 4: { const l = len(); return { data: b.slice(at, at + l) }; }
      case 5: { const l = len(); return dec.decode(b.slice(at, at + l)); }
      case 6: { const l = len(); let s = ''; for (let i = 0; i < l; i++) s += String.fromCharCode(v.getUint16(at + i * 2)); return s; }
      case 8: return { uid: uint(at + 1, lo + 1) };
      case 10: { const l = len(); const a = []; for (let i = 0; i < l; i++) a.push(obj(uint(at + i * refSize, refSize))); return a; }
      case 13: {
        const l = len(); const d = new Map();
        for (let i = 0; i < l; i++) d.set(obj(uint(at + i * refSize, refSize)), obj(uint(at + (l + i) * refSize, refSize)));
        return d;
      }
      default: throw new PatchError('Info.plist has an unsupported value.');
    }
  };
  return obj(top);
}

function plistXml(root) {
  const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const b64 = (u8) => { let s = ''; for (const c of u8) s += String.fromCharCode(c); return btoa(s); };
  const out = (x, ind) => {
    const pad = '\t'.repeat(ind);
    if (x === true) return `${pad}<true/>`;
    if (x === false) return `${pad}<false/>`;
    if (typeof x === 'number') return `${pad}<integer>${x}</integer>`;
    if (typeof x === 'string') return `${pad}<string>${esc(x)}</string>`;
    if (Array.isArray(x)) return x.length ? `${pad}<array>\n${x.map((y) => out(y, ind + 1)).join('\n')}\n${pad}</array>` : `${pad}<array/>`;
    if (x instanceof Map) {
      if (!x.size) return `${pad}<dict/>`;
      const rows = [];
      for (const [k, val] of x) rows.push(`${pad}\t<key>${esc(String(k))}</key>`, out(val, ind + 1));
      return `${pad}<dict>\n${rows.join('\n')}\n${pad}</dict>`;
    }
    if (x && 'real' in x) return `${pad}<real>${x.real}</real>`;
    if (x && 'date' in x) return `${pad}<date>${x.date.toISOString().replace(/\.\d+Z$/, 'Z')}</date>`;
    if (x && 'data' in x) return `${pad}<data>${b64(x.data)}</data>`;
    if (x && 'uid' in x) return `${pad}<dict>\n${pad}\t<key>CF$UID</key>\n${pad}\t<integer>${x.uid}</integer>\n${pad}</dict>`;
    return `${pad}<string></string>`;
  };
  return '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    + `<plist version="1.0">\n${out(root, 0)}\n</plist>\n`;
}

const xmlUnescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, '&');

// Loose icon files the optional ChromeDuo icon uses, by Info.plist key.
export const ICON_FILES = {
  'CFBundleIcons': ['ChromeDuoIcon60x60'],
  'CFBundleIcons~ipad': ['ChromeDuoIcon60x60', 'ChromeDuoIcon76x76', 'ChromeDuoIcon83.5x83.5'],
};
// The PNGs to add to the app (name in the app: file in site/icon/).
export const ICON_SOURCES = {
  'ChromeDuoIcon60x60@2x.png': 'icon-120.png',
  'ChromeDuoIcon60x60@3x.png': 'icon-180.png',
  'ChromeDuoIcon76x76@2x~ipad.png': 'icon-152.png',
  'ChromeDuoIcon83.5x83.5@2x~ipad.png': 'icon-167.png',
};

// Returns { info: {key: string}, bytes: new Info.plist or null if unchanged, removedFullScreen, iconSwapped }
// With icon, points the primary icon at loose PNGs (CFBundleIconFiles) and
// drops CFBundleIconName, so iOS stops using the icon in Assets.car.
export function patchInfoPlist(bytes, { icon = false } = {}) {
  const isBinary = dec.decode(bytes.slice(0, 8)) === 'bplist00';
  if (isBinary) {
    const root = parseBplist(bytes);
    if (!(root instanceof Map)) throw new PatchError("Info.plist isn't a dictionary.");
    const info = Object.fromEntries([...root].filter(([, x]) => typeof x === 'string'));
    const removedFullScreen = root.delete('UIRequiresFullScreen');
    let iconSwapped = false;
    if (icon) {
      for (const [key, files] of Object.entries(ICON_FILES)) {
        const primary = root.get(key)?.get?.('CFBundlePrimaryIcon');
        if (!(primary instanceof Map)) continue;
        primary.set('CFBundleIconFiles', files);
        primary.delete('CFBundleIconName');
        iconSwapped = true;
      }
    }
    const changed = removedFullScreen || iconSwapped;
    return { info, removedFullScreen, iconSwapped, bytes: changed ? enc.encode(plistXml(root)) : null };
  }
  const text = dec.decode(bytes);
  const info = {};
  for (const k of ['CFBundleExecutable', 'CFBundleIdentifier', 'CFBundleShortVersionString', 'CFBundleDisplayName', 'CFBundleName']) {
    const m = text.match(new RegExp(`<key>${k}</key>\\s*<string>([^<]*)</string>`));
    if (m) info[k] = xmlUnescape(m[1]);
  }
  const re = /\s*<key>UIRequiresFullScreen<\/key>\s*<(?:true|false)\s*\/>/;
  const removedFullScreen = re.test(text);
  let out = text.replace(re, '');
  let iconSwapped = false;
  if (icon) {
    for (const [key, files] of Object.entries(ICON_FILES)) {
      // The primary icon's dict holds only an array, so its first </dict> ends it.
      const block = new RegExp(`(<key>${key.replace('~', '\\~')}</key>\\s*<dict>\\s*<key>CFBundlePrimaryIcon</key>\\s*<dict>)([\\s\\S]*?)(</dict>)`);
      out = out.replace(block, (m, open, body, close) => {
        iconSwapped = true;
        body = body.replace(/\s*<key>CFBundleIconName<\/key>\s*<string>[^<]*<\/string>/, '');
        const arr = `<array>${files.map((f) => `<string>${f}</string>`).join('')}</array>`;
        body = /<key>CFBundleIconFiles<\/key>/.test(body)
          ? body.replace(/(<key>CFBundleIconFiles<\/key>\s*)(<array>[\s\S]*?<\/array>|<array\/>)/, `$1${arr}`)
          : `\n<key>CFBundleIconFiles</key>${arr}` + body;
        return open + body + close;
      });
    }
  }
  const changed = removedFullScreen || iconSwapped;
  return { info, removedFullScreen, iconSwapped, bytes: changed ? enc.encode(out) : null };
}

// ---------- Mach-O ----------

const LC_SEGMENT_64 = 0x19, LC_ENCRYPTION_INFO = 0x21, LC_ENCRYPTION_INFO_64 = 0x2C;
const LC_VERSION_MIN_IPHONEOS = 0x25, LC_BUILD_VERSION = 0x32;
const LC_LOAD_DYLIB = 0xC, LC_LOAD_WEAK_DYLIB = 0x80000018;

const packVersion = ([a, b, c]) => ((a << 16) | (b << 8) | c) >>> 0;
const versionString = (x) => `${x >>> 16}.${(x >> 8) & 255}${x & 255 ? '.' + (x & 255) : ''}`;

function sliceOffsets(bin) {
  const v = new DataView(bin.buffer, bin.byteOffset, bin.byteLength);
  const magicBE = v.getUint32(0, false);
  if (magicBE === 0xCAFEBABE || magicBE === 0xCAFEBABF) {
    const is64 = magicBE === 0xCAFEBABF;
    const n = v.getUint32(4, false);
    const out = [];
    for (let i = 0; i < n; i++) {
      const at = 8 + i * (is64 ? 32 : 20);
      out.push(is64 ? Number(v.getBigUint64(at + 8, false)) : v.getUint32(at + 8, false));
    }
    return out;
  }
  return [0];
}

// Patches the binary in place. Returns a report for the slices it touched.
export function patchMachO(bin, { inject = true, dylib = DYLIB_PATH, sdk = SDK_TARGET } = {}) {
  const v = new DataView(bin.buffer, bin.byteOffset, bin.byteLength);
  const report = { slices: 0, sdkBefore: null, sdkAfter: null, injected: false, alreadyInjected: false };
  const target = packVersion(sdk);
  for (const base of sliceOffsets(bin)) {
    if (v.getUint32(base, true) !== 0xFEEDFACF) throw new PatchError("Chrome's binary isn't a 64-bit iOS app.");
    report.slices++;
    const ncmds = v.getUint32(base + 16, true);
    const sizeofcmds = v.getUint32(base + 20, true);
    let p = base + 32, firstData = Infinity, hasDylib = false;
    for (let i = 0; i < ncmds; i++) {
      const cmd = v.getUint32(p, true), size = v.getUint32(p + 4, true);
      if ((cmd === LC_ENCRYPTION_INFO || cmd === LC_ENCRYPTION_INFO_64) && v.getUint32(p + 16, true) !== 0) {
        throw new PatchError('This IPA is still encrypted (as it comes from the App Store). Use a decrypted IPA.');
      }
      if (cmd === LC_BUILD_VERSION) {
        const old = v.getUint32(p + 16, true);
        report.sdkBefore ??= versionString(old);
        if (old < target) v.setUint32(p + 16, target, true);
        report.sdkAfter = versionString(Math.max(old, target));
      }
      if (cmd === LC_VERSION_MIN_IPHONEOS) {
        const old = v.getUint32(p + 12, true);
        report.sdkBefore ??= versionString(old);
        if (old < target) v.setUint32(p + 12, target, true);
        report.sdkAfter = versionString(Math.max(old, target));
      }
      if (cmd === LC_LOAD_DYLIB || cmd === LC_LOAD_WEAK_DYLIB) {
        const nameOff = v.getUint32(p + 8, true);
        let end = p + nameOff;
        while (end < p + size && bin[end]) end++;
        if (dec.decode(bin.subarray(p + nameOff, end)) === dylib) hasDylib = true;
      }
      if (cmd === LC_SEGMENT_64) {
        const nsects = v.getUint32(p + 64, true);
        for (let s = 0; s < nsects; s++) {
          const off = v.getUint32(p + 72 + s * 80 + 48, true);
          if (off) firstData = Math.min(firstData, off);
        }
      }
      p += size;
    }
    if (!report.sdkAfter) throw new PatchError("Couldn't find the SDK version in Chrome's binary.");
    if (!inject) continue;
    if (hasDylib) { report.alreadyInjected = true; continue; }
    const name = enc.encode(dylib + '\0');
    const cmdsize = (24 + name.length + 7) & ~7;
    const end = base + 32 + sizeofcmds;
    if (32 + sizeofcmds + cmdsize > firstData) throw new PatchError("Chrome's binary has no room for the tweak's load command.");
    if (bin.subarray(end, end + cmdsize).some((x) => x)) throw new PatchError("Chrome's binary has no free space after its load commands.");
    v.setUint32(end, LC_LOAD_WEAK_DYLIB, true);
    v.setUint32(end + 4, cmdsize, true);
    v.setUint32(end + 8, 24, true);
    v.setUint32(end + 12, 2, true);
    v.setUint32(end + 16, 0x10000, true);
    v.setUint32(end + 20, 0x10000, true);
    bin.set(name, end + 24);
    v.setUint32(base + 16, ncmds + 1, true);
    v.setUint32(base + 20, sizeofcmds + cmdsize, true);
    report.injected = true;
  }
  return report;
}

// ---------- the whole IPA ----------

function dosDateTime(d = new Date()) {
  return {
    time: (d.getHours() << 11) | (d.getMinutes() << 5) | (d.getSeconds() >> 1),
    date: ((d.getFullYear() - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate(),
  };
}

/**
 * patchIpa(file, { dylib: Uint8Array | null, onProgress(stage, fraction) })
 * file: a Blob/File of the decrypted Chrome IPA.
 * dylib: ChromeDuo.dylib bytes, or null to only raise the SDK (for people
 *        who inject the .deb with their signing app instead).
 * icon: { filename: Uint8Array } loose icon PNGs to add to the app (see
 *       ICON_FILES), or null to keep Chrome's icon.
 * stripExtensions: leave out the app extensions (PlugIns/ and Extensions/).
 *       Free Apple IDs can't register enough app IDs for all of them, and
 *       without app groups they can't share data with Chrome anyway.
 * Returns { blob, report }.
 */
export async function patchIpa(file, { dylib = null, icon = null, stripExtensions = false, onProgress = () => {} } = {}) {
  const warnings = [];
  onProgress('Reading the IPA', 0.02);
  const entries = await readCentralDirectory(file);
  const plistEntry = entries.find((e) => /^Payload\/[^/]+\.app\/Info\.plist$/.test(e.name));
  if (!plistEntry) throw new PatchError("No app found in this IPA (Payload/<name>.app/Info.plist is missing).");
  const appDir = plistEntry.name.slice(0, -'Info.plist'.length);
  await locateData(file, entries);

  onProgress('Checking Info.plist', 0.06);
  const plist = patchInfoPlist(await entryBytes(file, plistEntry), { icon: !!icon });
  const { info } = plist;
  if (info.CFBundleIdentifier !== CHROME_ID) {
    throw new PatchError(`This isn't Google Chrome (its bundle ID is ${info.CFBundleIdentifier || 'missing'}).`);
  }
  if (info.CFBundleShortVersionString !== TESTED_VERSION) {
    warnings.push(`This is Chrome ${info.CFBundleShortVersionString}. ChromeDuo was tested with ${TESTED_VERSION}; other versions usually work, but a Chrome update can change the parts it adjusts.`);
  }
  const exeName = appDir + (info.CFBundleExecutable || 'Chrome');
  const exeEntry = entries.find((e) => e.name === exeName);
  if (!exeEntry) throw new PatchError(`Chrome's binary (${exeName}) is missing from the IPA.`);

  onProgress("Unpacking Chrome's binary", 0.1);
  const bin = await entryBytes(file, exeEntry);
  onProgress("Patching Chrome's binary", 0.45);
  const macho = patchMachO(bin, { inject: !!dylib });

  const replaced = new Map();   // name -> { method, data, crc, usize, extAttr }
  const pack = async (bytes, label, frac) => {
    onProgress(label, frac);
    const crc = crc32(bytes);
    const { method, data } = await deflate(bytes);
    return { method, data, crc, usize: bytes.length };
  };
  replaced.set(exeName, { ...(await pack(bin, "Packing Chrome's binary", 0.5)), extAttr: exeEntry.extAttr });
  if (plist.bytes) replaced.set(plistEntry.name, { ...(await pack(plist.bytes, 'Packing Info.plist', 0.85)), extAttr: plistEntry.extAttr });
  const dylibName = appDir + 'Frameworks/ChromeDuo.dylib';
  if (dylib) replaced.set(dylibName, { ...(await pack(dylib, 'Adding ChromeDuo', 0.88)), extAttr: (0o100755 << 16) >>> 0 });
  const added = dylib ? [dylibName] : [];
  if (icon && plist.iconSwapped) {
    for (const [f, bytes] of Object.entries(icon)) {
      replaced.set(appDir + f, { ...(await pack(bytes, 'Adding the icon', 0.9)), extAttr: (0o100644 << 16) >>> 0 });
      added.push(appDir + f);
    }
  }

  onProgress('Writing the new IPA', 0.92);
  const now = dosDateTime();
  const parts = [], central = [];
  let offset = 0;
  const add = (name, nameBytes, rec, data) => {
    if (offset > 0xFFFFFFF0 || rec.csize >= 0xFFFFFFFF || rec.usize >= 0xFFFFFFFF) throw new PatchError('The IPA is too large to rewrite.');
    const flags = (rec.flags & ~0x0008) | 0x0800;   // sizes in the header; UTF-8 names
    const lh = new DataView(new ArrayBuffer(30));
    lh.setUint32(0, 0x04034b50, true);
    lh.setUint16(4, 20, true);
    lh.setUint16(6, flags, true);
    lh.setUint16(8, rec.method, true);
    lh.setUint16(10, rec.time, true);
    lh.setUint16(12, rec.date, true);
    lh.setUint32(14, rec.crc, true);
    lh.setUint32(18, rec.csize, true);
    lh.setUint32(22, rec.usize, true);
    lh.setUint16(26, nameBytes.length, true);
    lh.setUint16(28, 0, true);
    parts.push(new Uint8Array(lh.buffer), nameBytes, data);
    central.push({ ...rec, flags, nameBytes, offset });
    offset += 30 + nameBytes.length + rec.csize;
  };
  const extDirs = [appDir + 'PlugIns/', appDir + 'Extensions/'];
  const isExtension = (n) => stripExtensions && extDirs.some((d) => n.startsWith(d));
  const removedExtensions = [...new Set(entries.map((e) => e.name).filter(isExtension)
    .map((n) => n.slice(n.indexOf('/', appDir.length) + 1).split('/')[0]).filter((x) => /\.appex$/.test(x)))];
  const written = new Set();
  for (const e of entries) {
    if (isExtension(e.name)) continue;
    const r = replaced.get(e.name);
    if (r) {
      written.add(e.name);
      add(e.name, e.nameBytes, { ...e, ...r, csize: r.data.length, time: now.time, date: now.date }, r.data);
    } else {
      add(e.name, e.nameBytes, e, file.slice(e.dataStart, e.dataStart + e.csize));
    }
  }
  for (const name of added) {
    if (written.has(name)) continue;
    const r = replaced.get(name);
    add(name, enc.encode(name), { madeBy: 0x0314, flags: 0, intAttr: 0, ...r, csize: r.data.length, time: now.time, date: now.date }, r.data);
  }

  const cdStart = offset;
  for (const c of central) {
    const h = new DataView(new ArrayBuffer(46));
    h.setUint32(0, 0x02014b50, true);
    h.setUint16(4, c.madeBy, true);
    h.setUint16(6, 20, true);
    h.setUint16(8, c.flags, true);
    h.setUint16(10, c.method, true);
    h.setUint16(12, c.time, true);
    h.setUint16(14, c.date, true);
    h.setUint32(16, c.crc, true);
    h.setUint32(20, c.csize, true);
    h.setUint32(24, c.usize, true);
    h.setUint16(28, c.nameBytes.length, true);
    h.setUint32(38, c.extAttr, true);
    h.setUint16(36, c.intAttr, true);
    h.setUint32(42, c.offset, true);
    parts.push(new Uint8Array(h.buffer), c.nameBytes);
    offset += 46 + c.nameBytes.length;
  }
  if (central.length > 0xFFFF) throw new PatchError('The IPA has too many files to rewrite.');
  const eocd = new DataView(new ArrayBuffer(22));
  eocd.setUint32(0, 0x06054b50, true);
  eocd.setUint16(8, central.length, true);
  eocd.setUint16(10, central.length, true);
  eocd.setUint32(12, offset - cdStart, true);
  eocd.setUint32(16, cdStart, true);
  parts.push(new Uint8Array(eocd.buffer));

  const blob = new Blob(parts, { type: 'application/octet-stream' });
  onProgress('Done', 1);
  return {
    blob,
    report: {
      bundleId: info.CFBundleIdentifier,
      version: info.CFBundleShortVersionString,
      appDir,
      sdkBefore: macho.sdkBefore,
      sdkAfter: macho.sdkAfter,
      injected: macho.injected || macho.alreadyInjected,
      removedFullScreen: plist.removedFullScreen,
      iconSwapped: !!icon && plist.iconSwapped,
      removedExtensions,
      warnings,
      files: central.length,
    },
  };
}
