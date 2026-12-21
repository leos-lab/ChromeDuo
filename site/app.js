import { patchIpa, PatchError } from './patcher.js';

const $ = (id) => document.getElementById(id);
let file = null, meta = null, dylib = null, outUrl = null, outFile = null;

const metaReady = fetch('version.json').then((r) => r.json()).then((m) => {
  meta = m;
  $('version').textContent = m.version;
  $('deb-link').href = m.deb;
}).catch(() => {});

function pick(f) {
  if (!f) return;
  file = f;
  $('drop-title').textContent = f.name;
  $('drop-sub').textContent = `${(f.size / 1048576).toFixed(0)} MB · tap Patch IPA`;
  $('drop').classList.add('chosen');
  $('go').disabled = false;
  $('result').hidden = true;
  $('error').hidden = true;
}

$('file').addEventListener('change', (e) => pick(e.target.files[0]));
const drop = $('drop');
drop.addEventListener('dragover', (e) => { e.preventDefault(); drop.classList.add('over'); });
drop.addEventListener('dragleave', () => drop.classList.remove('over'));
drop.addEventListener('drop', (e) => { e.preventDefault(); drop.classList.remove('over'); pick(e.dataTransfer.files[0]); });

async function getDylib() {
  if (dylib) return dylib;
  const r = await fetch('ChromeDuo.dylib');
  if (!r.ok) throw new PatchError("Couldn't load the tweak from this site. Check your connection and try again.");
  dylib = new Uint8Array(await r.arrayBuffer());
  return dylib;
}

$('go').addEventListener('click', async () => {
  if (!file) return;
  $('go').disabled = true;
  $('error').hidden = true;
  $('result').hidden = true;
  $('progress').hidden = false;
  const setStage = (s, f) => { $('stage').textContent = s; $('bar').style.width = `${Math.round(f * 100)}%`; };
  try {
    await metaReady;
    const inject = $('inject').checked;
    setStage('Loading the tweak', 0.01);
    const { blob, report } = await patchIpa(file, { dylib: inject ? await getDylib() : null, onProgress: setStage });

    const name = file.name.replace(/\.ipa$/i, '') + (inject ? '-ChromeDuo.ipa' : '-DuoSDK.ipa');
    if (outUrl) URL.revokeObjectURL(outUrl);
    outFile = new File([blob], name, { type: 'application/octet-stream' });
    outUrl = URL.createObjectURL(outFile);
    $('download').href = outUrl;
    $('download').download = name;
    $('download').textContent = `Download ${name}`;
    $('share').hidden = !(navigator.canShare && navigator.canShare({ files: [outFile] }));

    const rows = [
      `Chrome ${report.version}`,
      `SDK ${report.sdkBefore} → ${report.sdkAfter}`,
      report.injected ? `ChromeDuo ${meta?.version ?? ''} built in` : 'Tweak not included: inject the .deb with your signing app',
    ];
    if (report.removedFullScreen) rows.push('Removed UIRequiresFullScreen');
    $('summary').replaceChildren(...rows.map((t) => Object.assign(document.createElement('li'), { textContent: t })));
    $('warnings').replaceChildren(...report.warnings.map((t) => Object.assign(document.createElement('li'), { textContent: t })));
    $('result').hidden = false;
    window.__chromeduoResult = { report, size: blob.size, name };   // for automated checks
  } catch (e) {
    console.error(e);
    $('error').textContent = e instanceof PatchError ? e.message : `Something went wrong: ${e.message || e}`;
    $('error').hidden = false;
  } finally {
    $('progress').hidden = true;
    $('go').disabled = !file;
  }
});

$('share').addEventListener('click', async () => {
  try { await navigator.share({ files: [outFile] }); } catch { /* cancelled */ }
});
