import { patchIpa, PatchError, ICON_SOURCES } from './patcher.js';

const $ = (id) => document.getElementById(id);
const EXTENSION_NAMES = {
  'credential_provider_extension.appex': 'password AutoFill',
  'widget_kit_extension.appex': 'widgets',
  'open_extension.appex': 'Open in Chrome',
  'push_notification_service_extension.appex': 'notifications',
  'share_extension.appex': 'share',
  'intents_extension.appex': 'Siri shortcuts',
};
let file = null, meta = null, dylib = null, icon = null, outUrl = null, outFile = null;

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

async function getIcon() {
  if (icon) return icon;
  const entries = await Promise.all(Object.entries(ICON_SOURCES).map(async ([name, f]) => {
    const r = await fetch(`icon/${f}`);
    if (!r.ok) throw new PatchError("Couldn't load the icon from this site. Check your connection and try again.");
    return [name, new Uint8Array(await r.arrayBuffer())];
  }));
  icon = Object.fromEntries(entries);
  return icon;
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
    const useIcon = $('icon').checked;
    const { blob, report } = await patchIpa(file, {
      dylib: inject ? await getDylib() : null,
      icon: useIcon ? await getIcon() : null,
      stripExtensions: $('strip').checked,
      onProgress: setStage,
    });

    const name = `chromeduo-${meta?.version ?? 'patched'}${inject ? '' : '-sdk'}.ipa`;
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
    if (report.iconSwapped) rows.push('ChromeDuo icon');
    if (report.removedExtensions.length) {
      const names = report.removedExtensions.map((x) => EXTENSION_NAMES[x] ?? x.replace(/(_extension)?\.appex$/, '').replace(/_/g, ' '));
      rows.push(`Removed ${names.length} extensions: ${names.join(', ')}`);
    }
    if (useIcon && !report.iconSwapped) rows.push("Kept Chrome's icon (its Info.plist has no icon entry to change)");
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
