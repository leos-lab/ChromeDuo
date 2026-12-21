// node tools/test-patcher.mjs <decrypted.ipa> <out.ipa> [--no-inject]
// Runs the site's patcher in Node, for testing without a browser.
import { openAsBlob, readFileSync, writeFileSync } from 'node:fs';
import { patchIpa } from '../site/patcher.js';
const [ipa, out] = process.argv.slice(2);
const dylib = process.argv.includes('--no-inject') ? null : new Uint8Array(readFileSync(new URL('../site/ChromeDuo.dylib', import.meta.url)));
const t = Date.now();
const { blob, report } = await patchIpa(await openAsBlob(ipa), { dylib, onProgress: (s) => process.stderr.write(`  ${s}\n`) });
writeFileSync(out, new Uint8Array(await blob.arrayBuffer()));
console.log(JSON.stringify({ ...report, seconds: (Date.now() - t) / 1000, bytes: blob.size }, null, 1));
