# ChromeDuo

**Patch your IPA in the browser: https://chromeduo.pinstripehq.com**

iPhone Duo layout for Google Chrome on iOS (`com.google.chrome.ios`, built against 160.8195.43).

## What it does

Sizes and the rail style follow Safari on the folded Duo.

- **Folded (any orientation) and unfolded landscape:** a Liquid Glass rail on the right edge.
  - Top: a Back/Forward capsule, then a Reload circle (it turns into Stop while a page loads). Share stays on the address pill.
  - Bottom: a Gemini circle (only while Chrome offers Gemini), then a capsule with New tab, Tabs (with the tab count) and Menu.
- **Unfolded portrait:** the same controls sit in a row in the status-bar band at the top, and Chrome's tab strip is gone.
- **Back and Forward** only appear when they can be used.
- **Everywhere:** the address bar is a floating glass pill, 48pt tall with 24pt side margins. When you scroll down it shrinks to a small pill showing only the registrable domain (`en.wikipedia.org` → `wikipedia.org`, `news.bbc.co.uk` → `bbc.co.uk`).
- Pages and the new tab page are kept inside the safe area: pages aren't told about the right-hand column a second time, and the new tab page's cards are sized to the safe width.
- **Menu:** the ⋯ menu is Liquid Glass. Unfolded it opens as a full-height panel beside the rail (or below the top bar in portrait); folded it's Chrome's sheet, in glass.
- **Settings:** Chrome's Settings (⋯ > Settings) has a **ChromeDuo settings** row. Each part can be switched off there, and changes apply at once: the whole layout, each of the three layouts, Back/Forward auto-hide, the Reload, New Tab and Gemini buttons, the short domain and the loading bar in the pill, the glass and full-height menu, and the page safe-area fix. Reset to Defaults turns everything back on.
- The controls drive Chrome's own toolbar buttons, so long-press history, the share sheet and enabled states all come from Chrome.
- On the inner display Chrome is given a compact width, so it uses its phone layout instead of the iPad one.

ChromeDuo turns Chrome's Next IA layout off (it sets `chrome://flags#chrome-next-ia` to Disabled when Chrome starts), because its layouts are made for Chrome's classic toolbars and Next IA varies by device. You can turn that off in ChromeDuo settings, which puts the flag back to Default at the next launch. Otherwise Chrome's default settings work: the `chrome-next-ia` flag on Default (Next IA on) or Disabled, and the address bar on Top or Bottom. In the Duo layouts the tweak always puts the address bar in the bottom pill. With Next IA it also hides Chrome's app bar (it comes back in the tab grid), and it keeps the toolbar showing on the new tab page.

## Install (sideload)

The easiest way is the website, **chromeduo.pinstripehq.com** (`site/`): pick your decrypted Chrome IPA and it's patched in the browser, with the SDK raised and the tweak built in. It returns an unsigned IPA (`chromeduo-<version>.ipa`) to sign in any signing app. Nothing is uploaded. An option swaps Chrome's icon for a folded one in a Duo frame (`art/`), as loose PNGs in place of the icon in `Assets.car`. Another removes Chrome's six app extensions, for free Apple IDs (too few app IDs) and signers without app groups (the extensions can't reach Chrome's data then). AutoFill from 1Password or iCloud Keychain inside Chrome doesn't depend on them. The steps below do the same by hand.

You need a decrypted Chrome IPA (160.8195.43) and the .deb from `out/`.

1. Run `./patch-ipa.sh "Google Chrome-decrypted.ipa"`. It writes `Google Chrome-decrypted-duo.ipa` with the app's SDK version raised to 27.2. iOS runs apps linked against an SDK older than 27.1 letterboxed on Duo, and Chrome 160 is linked against 27.0. A tweak can't change that from inside the app, so it has to be done before signing. (If your signer reads `X-Requires-SDK` from the .deb's control file, you can skip this and give it the untouched IPA.)
2. In your sideload tool, inject `uk.co.leoleung.chromeduo_<ver>_iphoneos-arm64.deb` (or `out/ChromeDuo.dylib`) and sign.
3. Install, open Chrome, and fold or unfold.

Keep Chrome's own bundle ID (`com.google.chrome.ios`). iOS only offers apps with Apple's managed web-browser entitlement as the default browser, so a changed ID can't be set as default.

The tweak deals with what a re-signed Chrome lacks, so any signing certificate works:

- **No extended-virtual-addressing entitlement:** Chrome's allocator would stop it at launch. Until launch finishes the tweak makes Chrome see its executable path as ending in "Runner", which gets Chromium's smaller address-space reservation. (`patch-ipa.sh` also renames the executable to `ChromeRunner`, which does the same without the tweak.)
- **No app groups:** Chrome would stop at launch when its shared container is missing. The tweak gives it a private folder in its own container. Chrome works as normal; only its extensions (widgets, share) can't share data with it.

On a rootless jailbreak, install the .deb. Chrome still needs the SDK raised (step 1) for the Duo layouts.

## Website

`site/` is a static page. `site/patcher.js` does the patching (zip, Mach-O and Info.plist) with the browser's own compression streams, copying untouched files straight from the original so large IPAs need little memory. `./build.sh` copies the dylib, the .deb and `version.json` into `site/`. Run it locally with `python3 -m http.server -d site`, and test the patcher in Node with `node tools/test-patcher.mjs <in.ipa> <out.ipa>`. It's deployed to Cloudflare Workers static assets with `npx wrangler deploy` (`wrangler.jsonc`).

## Build

`./build.sh` builds the device dylib (arm64 + arm64e), a simulator dylib and the rootless .deb in `out/`.

Requires iOS 27.1+ on the phone (Duo bar APIs) and Xcode 27.2.

## Licence

MIT, see [LICENSE](LICENSE). Google Chrome itself is not included and stays under Google's terms; bring your own decrypted IPA.
