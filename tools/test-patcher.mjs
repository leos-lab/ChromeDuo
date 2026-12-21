// node tools/test-patcher.mjs <decrypted.ipa> <out.ipa> [--no-inject] [--icon] [--strip-extensions] [--dylib path]
// Runs the site's patcher in Node, for testing without a browser.
import { openAsBlob, readFileSync, writeFileSync } from 'node:fs';
import { patchIpa, ICON_SOURCES } from '../site/patcher.js';
const [ipa, out] = process.argv.slice(2);
const at = process.argv.indexOf('--dylib');
const dylibPath = at > 0 ? process.argv[at + 1] : new URL('../site/ChromeDuo.dylib', import.meta.url);
const dylib = process.argv.includes('--no-inject') ? null : new Uint8Array(readFileSync(dylibPath));
const icon = process.argv.includes('--icon')
  ? Object.fromEntries(Object.entries(ICON_SOURCES).map(([n, f]) => [n, new Uint8Array(readFileSync(new URL(`../site/icon/${f}`, import.meta.url)))]))
  : null;
const t = Date.now();
const { blob, report } = await patchIpa(await openAsBlob(ipa), { dylib, icon, stripExtensions: process.argv.includes('--strip-extensions'), onProgress: (s) => process.stderr.write(`  ${s}\n`) });
writeFileSync(out, new Uint8Array(await blob.arrayBuffer()));
console.log(JSON.stringify({ ...report, seconds: (Date.now() - t) / 1000, bytes: blob.size }, null, 1));
