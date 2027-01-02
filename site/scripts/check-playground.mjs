// Verifies the built /playground/ page, standalone /playground/app/ bundle, and /language/#try embed:
// - every asset stays under the static host file-size ceiling, plus hard budgets for LSP wasm and stdlib pack
// - the WebGL2 editor boots with zero errors, <= 2 unique 1024x1024 atlas textures, and Wasm LSP ready within 30s
// - Find References (Shift+F12), Visual Code Folding (Ctrl+Shift+[ / ]), Outline (Ctrl+Shift+O / Esc)
// - Ctrl+Enter compiles and runs the default sample in WebAssembly with IR
// - @:test CodeLens detection and auto-import completion (additionalTextEdits) via #code=
// - the prebuilt counter responds to clicks in the canvas, survives Symbols, restarts and closes
// - lazy IntersectionObserver embed mode on /language/#try
import assert from 'node:assert/strict';
import { existsSync, globSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';
import { gunzipSync } from 'node:zlib';
import { launchChrome, origin, screenshot, serveDirectory } from './browser.mjs';

const dist = fileURLToPath(new URL('../dist/', import.meta.url));
const appDir = join(dist, 'playground', 'app');
const maxAssetBytes = 25 * 1024 * 1024;
const maxLspWasmGzBytes = 6 * 1024 * 1024;
const maxStdlibPackGzBytes = 1 * 1024 * 1024;
const maxAtlasTextures = 2;
const maxWebAtlasPages = 8;
const maxColdReadyMs = 30_000;

assert.ok(
  existsSync(join(dist, 'playground', 'index.html')),
  'dist/playground/index.html is missing: run npm run build first',
);
assert.ok(
  existsSync(join(appDir, 'index.html')),
  'dist/playground/app/index.html is missing: run npm run build:playground before npm run build',
);
assert.ok(
  existsSync(join(dist, 'language', 'index.html')),
  'dist/language/index.html is missing: run npm run build first',
);

for (const rel of globSync('**/*', { cwd: appDir }).sort()) {
  const full = join(appDir, rel);
  const info = statSync(full);
  if (!info.isFile()) continue;
  assert.ok(
    info.size < maxAssetBytes,
    `playground/app/${rel} is ${(info.size / (1024 * 1024)).toFixed(1)} MiB (must stay under 25 MiB)`,
  );
}

const lspWasmGzPath = join(appDir, 'haxeon-lsp.wasm.gz');
assert.ok(existsSync(lspWasmGzPath), 'playground/app/haxeon-lsp.wasm.gz is missing');
const lspWasmGzBytes = statSync(lspWasmGzPath).size;
const lspWasmGzMiB = lspWasmGzBytes / (1024 * 1024);
assert.ok(
  lspWasmGzBytes <= maxLspWasmGzBytes,
  `playground/app/haxeon-lsp.wasm.gz is ${lspWasmGzMiB.toFixed(2)} MiB (must be <= 6.00 MiB)`,
);

const stdlibPackGzPath = join(appDir, 'stdlib.hxpack.gz');
assert.ok(existsSync(stdlibPackGzPath), 'playground/app/stdlib.hxpack.gz is missing');
const stdlibPackGzBytes = statSync(stdlibPackGzPath).size;
const stdlibPackGzKiB = stdlibPackGzBytes / 1024;
assert.ok(
  stdlibPackGzBytes <= maxStdlibPackGzBytes,
  `playground/app/stdlib.hxpack.gz is ${stdlibPackGzKiB.toFixed(1)} KiB (must be <= 1024.0 KiB)`,
);

// Verify playground/app/haxeon-host.js is the full universal host (not tree-shaken to main.wasm alone):
// it must satisfy every import of haxeon-lsp.wasm and expose the std/haxeon_host/scalarRuntime services
// needed by arbitrary user-compiled console and UI programs.
{
  const hostJsPath = join(appDir, 'haxeon-host.js');
  assert.ok(existsSync(hostJsPath), 'playground/app/haxeon-host.js is missing');
  const hostSource = readFileSync(hostJsPath, 'utf8');
  const sandbox = {
    WebAssembly,
    TextEncoder,
    TextDecoder,
    console,
    performance,
    URL,
    Uint8Array,
    Int32Array,
    DataView,
    ArrayBuffer,
    Math,
    Date,
    Map,
    Set,
    Promise,
    Error,
    RangeError,
    TypeError,
    setTimeout,
    clearTimeout,
  };
  sandbox.globalThis = sandbox;
  vm.runInNewContext(hostSource, sandbox, { filename: hostJsPath });
  const Host = sandbox.HaxeonWasmHost;
  assert.ok(Host && typeof Host.instantiate === 'function', 'playground/app/haxeon-host.js did not define HaxeonWasmHost');
  assert.equal(typeof Host.scalarRuntime?.().__math_sqrt, 'function', 'playground haxeon-host.js is missing full scalarRuntime');
  for (const requiredSymbol of ['write_bytes:', 'sys_time:', 'sys_exit:', 'haxeon_host_random_bytes:', 'haxeon_host_set_timeout:', 'native_alloc:']) {
    assert.ok(
      hostSource.includes(requiredSymbol),
      `playground/app/haxeon-host.js is missing universal host service ${requiredSymbol} (must not be tree-shaken to main.wasm alone)`,
    );
  }
  const lspModule = await WebAssembly.compile(gunzipSync(readFileSync(lspWasmGzPath)));
  const lspInstance = await Host.instantiate(lspModule, { print: () => {}, printError: () => {} });
  assert.deepEqual(
    Array.from(lspInstance.unavailable),
    [],
    `playground/app/haxeon-host.js has unavailable imports for haxeon-lsp.wasm: ${JSON.stringify(lspInstance.unavailable)}`,
  );
}

function encodeCodeHash(files, sampleId = 'e2e-features') {
  const payload = JSON.stringify({
    v: 1,
    s: sampleId,
    f: files.map((f) => ({ p: f.path, c: f.code })),
  });
  return '#code=u:' + Buffer.from(payload, 'utf8').toString('base64url');
}

async function readSnapshot(frame) {
  return await frame.evaluate(() => window.haxeonPlayground?.snapshot?.() ?? null).catch(() => null);
}

const runtimeErrors = [];

async function waitForSnapshot(frame, predicate, label, timeoutMs = 90_000) {
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    if (runtimeErrors.length > 0) {
      throw new Error(`Runtime error while waiting for ${label}: ${runtimeErrors.join('; ')}`);
    }
    last = await readSnapshot(frame);
    // Require a submitted frame (`presentedFrame > 0`) with no pending build/layout
    // (`framePending === false`) so subsequent clicks and bounds queries observe the
    // rendered scene graph for this exact state snapshot rather than guessing with RAFs.
    if (last && predicate(last) && last.presentedFrame > 0 && last.framePending === false) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Timed out waiting for ${label}; last snapshot: ${JSON.stringify(last)}`);
}

async function waitForControlBounds(frame, id, { requireEnabled = true, timeoutMs = 10_000 } = {}) {
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    if (runtimeErrors.length > 0) {
      throw new Error(`Runtime error while locating control "${id}": ${runtimeErrors.join('; ')}`);
    }
    last = await frame
      .evaluate((controlId) => {
        const pg = window.haxeonPlayground;
        const snap = pg?.snapshot?.();
        if (!snap || snap.presentedFrame <= 0 || snap.framePending) {
          return { pending: true, rect: null };
        }
        return { pending: false, rect: pg?.bounds?.(controlId) ?? null };
      }, id)
      .catch(() => null);
    const rect = last?.rect;
    if (
      last &&
      !last.pending &&
      rect &&
      rect.width > 0 &&
      rect.height > 0 &&
      (!requireEnabled || rect.enabled !== false)
    ) {
      return rect;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Timed out waiting for control "${id}" bounds; last: ${JSON.stringify(last)}`);
}

async function clickControl(page, frame, box, id, options) {
  const rect = await waitForControlBounds(frame, id, options);
  const x = box.x + rect.x + rect.width / 2;
  const y = box.y + rect.y + rect.height / 2;
  await page.mouse.click(x, y);
  return rect;
}

async function waitForFold(page, frame, timeoutMs = 30_000) {
  // foldingRange is fetched asynchronously right after LSP initialize; retry Ctrl+Shift+[ until it lands.
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    last = await readSnapshot(frame);
    if (last && last.collapsedFoldCount >= 1) return last;
    if (last && last.collapsedFoldCount === 0) {
      await page.keyboard.press('Control+Shift+BracketLeft');
    }
    await new Promise((resolve) => setTimeout(resolve, 350));
  }
  throw new Error(`Timed out waiting for visual code fold; last snapshot: ${JSON.stringify(last)}`);
}

// At 1440 × 900 this strip contains only "You clicked N times". Hover and focus on the
// buttons below must not count as a change. Read the composited page, including the guest texture.
async function counterPixels(page, predicate, label) {
  const deadline = Date.now() + 15_000;
  do {
    const png = await page.screenshot({ clip: { x: 1100, y: 218, width: 160, height: 30 } });
    const pixels = await page.evaluate(async (url) => {
      const image = new Image();
      image.src = url;
      await image.decode();
      const ctx = new OffscreenCanvas(image.width, image.height).getContext('2d');
      ctx.drawImage(image, 0, 0);
      const { data } = ctx.getImageData(0, 0, image.width, image.height);
      return Array.from(data.filter((_, i) => i % 4 === 0));
    }, 'data:image/png;base64,' + png.toString('base64'));
    // Dark type on the sample's light background.
    if (pixels.filter((v) => v < 100).length > 100 && pixels.filter((v) => v > 220).length > 3000 &&
        predicate(pixels)) return pixels;
    await page.waitForTimeout(100);
  } while (Date.now() < deadline);
  throw new Error(`Timed out waiting for nonblank counter text ${label}`);
}

async function checkCounter(page) {
  const stats = () => page.evaluate(() => window.haxeonPlayground.previewStats());
  async function assertLive() {
    const preview = await stats();
    assert.equal(preview.inCanvas, true);
    assert.equal(preview.visible, true);
    assert.equal(preview.running, true);
    assert.ok(preview.frames > 0 && preview.delivered > 0);
    assert.equal(await page.locator('iframe').count(), 0);
    return preview;
  }

  const initial = await assertLive();
  const zero = await counterPixels(page, () => true, 'at startup');
  const same = (pixels) => pixels.every((v, i) => v === zero[i]);
  await page.mouse.click(1147, 279); // Add one
  await waitForSnapshot(page, (s) => s.previewFrames > initial.delivered, 'Add one frame', 15_000);
  await counterPixels(page, (pixels) => !same(pixels), 'after Add one');

  // Verify the hidden <input> IME/mobile focus bridge activates when the preview is focused,
  // forwards composed/direct text without duplication, and preserves Playground global shortcuts.
  const imeLocator = page.locator('input[aria-label="Live UI preview keyboard input"]');
  assert.equal(await imeLocator.count(), 1, 'Hidden preview IME input bridge exists');
  const focusedStats = await stats();
  assert.equal(focusedStats.focused, true, 'Preview has focus after clicking Add one');
  assert.equal(focusedStats.imeActive, true, 'Hidden preview IME input receives DOM focus');

  const imeBefore = focusedStats.textInputs;
  const imeResult = await page.evaluate(() => {
    const el = document.querySelector('input[aria-label="Live UI preview keyboard input"]');
    if (!el) throw new Error('Missing preview IME input');
    const attrs = {
      autocomplete: el.getAttribute('autocomplete'),
      autocorrect: el.getAttribute('autocorrect'),
      autocapitalize: el.getAttribute('autocapitalize'),
      spellcheck: el.getAttribute('spellcheck'),
    };
    el.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
    el.dispatchEvent(new CompositionEvent('compositionupdate', { data: 'にほん', bubbles: true }));
    // Keydown while composing must be suppressed (no duplicate text emitted).
    el.dispatchEvent(new KeyboardEvent('keydown', { key: 'n', keyCode: 229, isComposing: true, bubbles: true }));
    el.value = '日本語';
    el.dispatchEvent(new CompositionEvent('compositionend', { data: '日本語', bubbles: true }));
    // Safari fires a trailing insertFromComposition input event right after compositionend.
    el.dispatchEvent(
      new InputEvent('input', {
        inputType: 'insertFromComposition',
        data: '日本語',
        bubbles: true,
      }),
    );
    const afterComposition = {
      value: el.value,
      stats: window.haxeonPlayground.previewStats(),
    };
    // Direct mobile/accented input event after composition clears.
    el.value = 'é';
    el.dispatchEvent(
      new InputEvent('input', {
        inputType: 'insertText',
        data: 'é',
        bubbles: true,
      }),
    );
    return {
      attrs,
      afterComposition,
      afterInput: {
        value: el.value,
        stats: window.haxeonPlayground.previewStats(),
      },
    };
  });
  assert.equal(imeResult.attrs.autocomplete, 'off');
  assert.equal(imeResult.attrs.autocorrect, 'off');
  assert.equal(imeResult.attrs.autocapitalize, 'off');
  assert.equal(imeResult.attrs.spellcheck, 'false');
  assert.equal(imeResult.afterComposition.value, '', 'IME input cleared immediately after compositionend');
  assert.equal(
    imeResult.afterComposition.stats.textInputs,
    imeBefore + 1,
    'compositionend emits exactly one text event (suppressing composing keydown and trailing input)',
  );
  assert.equal(imeResult.afterComposition.stats.lastText, '日本語');
  assert.equal(imeResult.afterInput.value, '', 'IME input cleared immediately after input event');
  assert.equal(imeResult.afterInput.stats.textInputs, imeBefore + 2, 'direct input event forwards text');
  assert.equal(imeResult.afterInput.stats.lastText, 'é');

  await waitForSnapshot(page, (s) => s.lspReady, 'counter LSP');

  // Playground global shortcut (Ctrl+Shift+O) must still reach #canvas while the hidden IME input has focus.
  assert.equal((await stats()).imeActive, true, 'IME input still focused before Ctrl+Shift+O');
  await page.keyboard.press('Control+Shift+O');
  await waitForSnapshot(page, (s) => s.outlineOpen, 'Ctrl+Shift+O from focused preview IME input', 10_000);
  assert.equal((await stats()).imeActive, false, 'IME input blurs when Outline opens');
  await page.keyboard.press('Escape');
  await waitForSnapshot(page, (s) => !s.outlineOpen, 'dismiss Ctrl+Shift+O Outline', 10_000);

  const canvasBox = await page.locator('#canvas').boundingBox();
  assert.ok(canvasBox && canvasBox.width > 400 && canvasBox.height > 400, 'Counter canvas has desktop dimensions');

  await clickControl(page, page, canvasBox, 'outline-btn');
  await waitForSnapshot(page, (s) => s.outlineOpen, 'Symbols over preview', 10_000);
  await assertLive();
  await page.keyboard.press('Escape');
  await waitForSnapshot(page, (s) => !s.outlineOpen, 'dismiss Symbols', 10_000);

  const before = await stats();
  await clickControl(page, page, canvasBox, 'pv-restart');
  await waitForSnapshot(page, (s) => s.previewFrames > before.delivered, 'restarted preview', 30_000);
  await counterPixels(page, same, 'after Restart');
  await assertLive();

  // Focus preview again, then Close and verify IME input blurs and returns focus to #canvas.
  await page.mouse.click(1147, 279);
  await waitForSnapshot(page, (s) => s.previewFrames > before.delivered + 1, 'refocus before close', 15_000);
  assert.equal((await stats()).imeActive, true, 'IME input re-focused after Restart');
  await clickControl(page, page, canvasBox, 'pv-close');
  await waitForSnapshot(page, (s) => s.activeTab === 'output', 'close preview', 10_000);
  const closedStats = await stats();
  assert.equal(closedStats.running, false);
  assert.equal(closedStats.imeActive, false, 'IME input blurs when preview closes');
  assert.deepEqual(runtimeErrors, []);
}

const workerAtlasHook = `
(function () {
  if (typeof WebGL2RenderingContext === 'undefined') return;
  const proto = WebGL2RenderingContext.prototype;
  const bc = typeof BroadcastChannel === 'function' ? new BroadcastChannel('nk-worker-atlas') : null;
  const live = new Set();
  const seen = new Set();
  let created = 0;
  let deleted = 0;
  let full1024Uploads = 0;
  let peakLive = 0;
  function isSingleChannel(gl, internalformat, format) {
    return (
      internalformat === gl.R8 ||
      internalformat === gl.RED ||
      internalformat === gl.LUMINANCE ||
      internalformat === gl.ALPHA ||
      format === gl.RED ||
      format === gl.LUMINANCE ||
      format === gl.ALPHA
    );
  }
  function publish() {
    if (!bc) return;
    bc.postMessage({ created, deleted, live: live.size, peakLive, full1024Uploads });
  }
  function trackUpload(gl, internalformat, width, height, format) {
    if (width === 1024 && height === 1024 && isSingleChannel(gl, internalformat, format)) {
      full1024Uploads++;
      const tex = gl.getParameter(gl.TEXTURE_BINDING_2D);
      if (tex && !seen.has(tex)) {
        seen.add(tex);
        live.add(tex);
        created++;
        if (live.size > peakLive) peakLive = live.size;
        publish();
      }
    }
  }
  const origTexImage2D = proto.texImage2D;
  proto.texImage2D = function (...args) {
    if (args.length >= 7 && args[0] === this.TEXTURE_2D) {
      trackUpload(this, args[2], args[3], args[4], args[6]);
    }
    return origTexImage2D.apply(this, args);
  };
  const origTexStorage2D = proto.texStorage2D;
  if (typeof origTexStorage2D === 'function') {
    proto.texStorage2D = function (...args) {
      if (args.length >= 5 && args[0] === this.TEXTURE_2D) {
        trackUpload(this, args[2], args[3], args[4], args[2]);
      }
      return origTexStorage2D.apply(this, args);
    };
  }
  const origDeleteTexture = proto.deleteTexture;
  proto.deleteTexture = function (tex) {
    if (tex && live.delete(tex)) {
      deleted++;
      publish();
    }
    return origDeleteTexture.call(this, tex);
  };
})();
`;

async function checkWebAtlasEviction(page) {
  const workerSource = readFileSync(join(appDir, 'preview-worker.js'), 'utf8');
  const routeHandler = async (route) => {
    await route.fulfill({
      status: 200,
      contentType: 'application/javascript; charset=utf-8',
      body: workerAtlasHook + '\n' + workerSource,
    });
  };
  await page.route('**/preview-worker.js*', routeHandler);
  try {
    const atlasSnippet = [
      'import haxeon.ui.*;',
      'import haxeon.ui.TextStyle.TextWrap;',
      'import haxeon.ui.core.TextStyleOverride;',
      'import haxeon.ui.host.*;',
      'import haxeon.ui.theme.*;',
      'import haxeon.ui.widgets.*;',
      'import haxeon.ui.widgets.controls.*;',
      'import haxeon.ui.widgets.layout.*;',
      'import haxeon.ui.widgets.text.*;',
      'import std.reactive.Signal;',
      '',
      'function main():Void {',
      '\tfinal step = Signal(0);',
      '\tfinal style = LayoutStyle {',
      '\t\twidth = LayoutAxis.grow(),',
      '\t\theight = LayoutAxis.grow(),',
      '\t\tpadding = Insets(8, 8, 8, 8),',
      '\t\tchildGap = 2',
      '\t};',
      '\tUiHost.runView("Atlas", ui -> {',
      '\t\tfinal base = step.value * 4;',
      '\t\tfinal rows:Array<Keyed> = [',
      '\t\t\tKeyed("next", Button(\'Next ${step.value}\', null, () -> step.value = step.value + 1))',
      '\t\t];',
      '\t\tfor (i in 0...4) {',
      '\t\t\tfinal sz = 110.0 + ((base + i) % 32) * 1.5;',
      '\t\t\trows.push(Keyed(\'r$i\', Text(\'MMMMMM${base + i}\',',
      '\t\t\t\ttextStyle: TextStyleOverride(fontSize: Length.px(sz), wrap: TextWrap.None))));',
      '\t\t}',
      '\t\treturn Column(rows, style);',
      '\t}, null, Theme.light());',
      '}',
      '',
    ].join('\n');

    const atlasUrl = `${origin}/playground/app/index.html?autorun=1${encodeCodeHash(
      [{ path: 'Main.hx', code: atlasSnippet }],
      'web-atlas-eviction',
    )}`;
    assert.equal((await page.goto(atlasUrl)).status(), 200);
    await page.locator('#canvas').waitFor({ state: 'visible', timeout: 30_000 });

    await waitForSnapshot(
      page,
      // A received frame is not yet clickable: a click before the rebuild that shows it hits the placeholder.
      (s) => s.previewInCanvas && s.previewSurfaceBuilt,
      'web-atlas-eviction initial preview surface',
      90_000,
    );

    const preview = await page.evaluate(() => window.haxeonPlayground.previewStats());
    assert.ok(preview.rect && preview.rect.width > 100 && preview.rect.height > 100, 'Preview rect reported');
    const clickX = preview.rect.x + 48;
    const clickY = preview.rect.y + 24;

    let stepsRun = 0;
    let workerAtlas = await page.evaluate(() => window.__nkWorkerAtlasStats);
    const maxSteps = 24;
    while (stepsRun < maxSteps && workerAtlas.created <= maxWebAtlasPages + 2) {
      const beforeFrames = (await readSnapshot(page))?.previewFrames ?? 0;
      await page.mouse.click(clickX, clickY);
      await waitForSnapshot(
        page,
        (s) => s.previewFrames > beforeFrames,
        `web-atlas-eviction step ${stepsRun + 1}`,
        15_000,
      );
      stepsRun++;
      workerAtlas = await page.evaluate(() => window.__nkWorkerAtlasStats);
    }

    assert.ok(
      workerAtlas.created > maxWebAtlasPages,
      `Expected > ${maxWebAtlasPages} cumulative 1024x1024 atlas textures to trigger 8-page eviction, got ${JSON.stringify(workerAtlas)} after ${stepsRun} steps`,
    );
    assert.ok(
      workerAtlas.live <= maxWebAtlasPages,
      `Expected live WebGL2 1024x1024 atlas textures <= ${maxWebAtlasPages}, got ${JSON.stringify(workerAtlas)}`,
    );
    assert.ok(
      workerAtlas.peakLive <= maxWebAtlasPages + 1,
      `Expected peak transient live WebGL2 atlas textures <= ${maxWebAtlasPages + 1}, got ${JSON.stringify(workerAtlas)}`,
    );
    assert.ok(
      workerAtlas.deleted >= workerAtlas.created - maxWebAtlasPages,
      `Expected evicted WebGL2 atlas textures to be reclaimed via deleteTexture, got ${JSON.stringify(workerAtlas)}`,
    );
    assert.deepEqual(runtimeErrors, []);
    return { ...workerAtlas, stepsRun };
  } finally {
    await page.unroute('**/preview-worker.js*', routeHandler);
  }
}

const browser = await launchChrome();
try {
  const context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin });
  await serveDirectory(context, dist);
  const page = await context.newPage();

  const errors = runtimeErrors;
  page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`));
  page.on('console', (msg) => {
    if (msg.type() === 'error') errors.push(`console.error: ${msg.text()}`);
  });

  await page.addInitScript(() => {
    window.__clipboardWrites = [];
    if (typeof Clipboard !== 'undefined' && typeof Clipboard.prototype.writeText === 'function') {
      const origProtoWriteText = Clipboard.prototype.writeText;
      Clipboard.prototype.writeText = function (text) {
        window.__clipboardWrites.push(String(text));
        return origProtoWriteText.call(this, text).catch(() => {});
      };
    } else if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      const origWriteText = navigator.clipboard.writeText.bind(navigator.clipboard);
      navigator.clipboard.writeText = (text) => {
        window.__clipboardWrites.push(String(text));
        return origWriteText(text).catch(() => {});
      };
    }

    const stats = {
      full1024Uploads: 0,
      unique1024Textures: new Set(),
      live1024Textures: new Set(),
      deleted1024Textures: 0,
      formats: [],
    };
    window.__nkAtlasStats = stats;
    window.__nkWorkerAtlasStats = { created: 0, deleted: 0, live: 0, peakLive: 0, full1024Uploads: 0 };
    if (typeof BroadcastChannel === 'function') {
      const workerAtlasChannel = new BroadcastChannel('nk-worker-atlas');
      workerAtlasChannel.onmessage = (event) => {
        window.__nkWorkerAtlasStats = event.data;
      };
    }

    if (typeof WebGL2RenderingContext === 'undefined') return;
    const proto = WebGL2RenderingContext.prototype;

    function isSingleChannel(gl, internalformat, format) {
      return (
        internalformat === gl.R8 ||
        internalformat === gl.RED ||
        internalformat === gl.LUMINANCE ||
        internalformat === gl.ALPHA ||
        format === gl.RED ||
        format === gl.LUMINANCE ||
        format === gl.ALPHA
      );
    }

    const origTexImage2D = proto.texImage2D;
    proto.texImage2D = function (...args) {
      if (args.length >= 7 && args[0] === this.TEXTURE_2D) {
        const internalformat = args[2];
        const width = args[3];
        const height = args[4];
        const format = args[6];
        if (width === 1024 && height === 1024 && isSingleChannel(this, internalformat, format)) {
          stats.full1024Uploads += 1;
          const tex = this.getParameter(this.TEXTURE_BINDING_2D);
          if (tex) {
            stats.unique1024Textures.add(tex);
            stats.live1024Textures.add(tex);
          }
          if (!stats.formats.includes(internalformat)) stats.formats.push(internalformat);
        }
      }
      return origTexImage2D.apply(this, args);
    };

    const origTexStorage2D = proto.texStorage2D;
    if (typeof origTexStorage2D === 'function') {
      proto.texStorage2D = function (...args) {
        if (args.length >= 5 && args[0] === this.TEXTURE_2D) {
          const internalformat = args[2];
          const width = args[3];
          const height = args[4];
          if (width === 1024 && height === 1024 && isSingleChannel(this, internalformat, internalformat)) {
            const tex = this.getParameter(this.TEXTURE_BINDING_2D);
            if (tex) {
              stats.unique1024Textures.add(tex);
              stats.live1024Textures.add(tex);
            }
            if (!stats.formats.includes(internalformat)) stats.formats.push(internalformat);
          }
        }
        return origTexStorage2D.apply(this, args);
      };
    }

    const origDeleteTexture = proto.deleteTexture;
    if (typeof origDeleteTexture === 'function') {
      proto.deleteTexture = function (tex) {
        if (tex && stats.live1024Textures.delete(tex)) {
          stats.deleted1024Textures += 1;
        }
        return origDeleteTexture.call(this, tex);
      };
    }
  });

  // --- 1. Core /playground/ boot, Find References, Folding, Outline, and Run ---
  const bootStartMs = performance.now();
  assert.equal((await page.goto(`${origin}/playground/`)).status(), 200);

  const fullScreen = page.locator('[data-playground-fullscreen]');
  await fullScreen.waitFor();
  assert.ok(
    (await fullScreen.getAttribute('href'))?.includes('/playground/app/'),
    'Full-screen link points to /playground/app/',
  );

  const iframeEl = page.locator('#haxeon-playground-frame');
  await iframeEl.waitFor();
  const status = page.locator('[data-playground-status]');
  await status.waitFor({ state: 'hidden', timeout: 60_000 });

  const frame = await iframeEl.elementHandle().then((h) => h?.contentFrame());
  assert.ok(frame, 'Playground iframe contentFrame is available');
  assert.equal(
    await frame.locator('#status').isVisible(),
    false,
    'Inner iframe #status stays hidden when outer shell overlay is active',
  );
  await frame.locator('#canvas').waitFor({ state: 'visible', timeout: 30_000 });

  const readySnap = await waitForSnapshot(
    frame,
    (s) => s.lspReady === true && s.semanticTokens > 0 && s.diagnostics === 0,
    'LSP ready with semantic tokens',
  );
  const coldReadyMs = Math.round(performance.now() - bootStartMs);
  assert.ok(
    coldReadyMs < maxColdReadyMs,
    `Cold LSP ready took ${coldReadyMs}ms (must be < ${maxColdReadyMs}ms)`,
  );

  // Focus the canvas and place caret inside `Cell` on line 1 (`struct Cell implements Hashable {`).
  const box = await iframeEl.boundingBox();
  assert.ok(box && box.width > 400 && box.height > 400, 'Playground iframe has desktop dimensions');
  await page.mouse.click(box.x + box.width * 0.35, box.y + box.height * 0.45);

  await page.keyboard.press('Control+Home');
  await waitForSnapshot(frame, (s) => s.cursorLine === 1 && s.cursorCol === 1, 'caret at line 1 col 1', 10_000);
  for (let i = 0; i < 8; i++) await page.keyboard.press('ArrowRight');
  await waitForSnapshot(frame, (s) => s.cursorLine === 1 && s.cursorCol === 9, 'caret inside Cell identifier', 10_000);

  // Find References (Shift+F12): `Cell` appears 4 times in the default structs sample.
  await page.keyboard.press('Shift+F12');
  const refsSnap = await waitForSnapshot(
    frame,
    (s) => s.activeTab === 'refs' && s.referencesCount >= 2,
    'Shift+F12 Find References for Cell',
    30_000,
  );

  // Visual Code Folding (Ctrl+Shift+[ / Ctrl+Shift+]): caret is on `struct Cell ... {` header line.
  const foldedSnap = await waitForFold(page, frame, 30_000);
  await page.keyboard.press('Control+Shift+BracketRight');
  const unfoldedSnap = await waitForSnapshot(
    frame,
    (s) => s.collapsedFoldCount === 0,
    'Ctrl+Shift+] unfold',
    15_000,
  );

  // Go to Symbol / Outline (Ctrl+Shift+O / Escape).
  await page.keyboard.press('Control+Shift+O');
  const outlineSnap = await waitForSnapshot(
    frame,
    (s) => s.outlineOpen === true && s.outlineCount >= 2,
    'Ctrl+Shift+O Outline open with symbols',
    30_000,
  );
  await page.keyboard.press('Escape');
  await waitForSnapshot(frame, (s) => s.outlineOpen === false, 'Escape closes Outline', 10_000);

  // Compile and Run with Ctrl+Enter.
  assert.equal(readySnap.autoRunEnabled, true, 'Auto-run defaults to enabled for interactive edits');
  assert.equal(readySnap.autoRunCount, 0, 'Initial boot does not trigger edit auto-run');

  await page.keyboard.press('Control+Enter');
  const runSnap = await waitForSnapshot(
    frame,
    (s) =>
      typeof s.runStatus === 'string' &&
      s.runStatus.startsWith('Ran in ') &&
      s.outputCount > 0 &&
      s.hasIr === true &&
      s.wasmBytes > 0 &&
      s.wasmGzipBytes > 0,
    'Ctrl+Enter WebAssembly run + IR + Wasm size',
  );
  assert.ok(
    runSnap.wasmGzipBytes <= runSnap.wasmBytes,
    `Expected gzipped wasm (${runSnap.wasmGzipBytes}) <= raw wasm (${runSnap.wasmBytes})`,
  );
  assert.ok(
    runSnap.wasmSizeLabel.includes('gz'),
    `Expected wasmSizeLabel to include gz readout, got: ${runSnap.wasmSizeLabel}`,
  );
  const consoleWasmInfo = await frame.evaluate(() => window.haxeonPlayground.wasmInfo());
  assert.equal(consoleWasmInfo.bytes, runSnap.wasmBytes, 'Host wasmInfo.bytes matches guest snapshot');
  assert.equal(consoleWasmInfo.gzipBytes, runSnap.wasmGzipBytes, 'Host wasmInfo.gzipBytes matches guest snapshot');

  await screenshot(page, 'playground-desktop');

  // Verify real mouse drag-select across multiple Console Output lines + Ctrl+C copies multi-line text.
  await frame.evaluate(() => {
    window.__clipboardWrites.length = 0;
  });
  const dragStartX = box.x + box.width - 348;
  const dragStartY = box.y + 225;
  const dragEndX = box.x + box.width - 60;
  const dragEndY = box.y + 268;
  await page.mouse.move(dragStartX, dragStartY);
  await page.mouse.down();
  await page.mouse.move(dragEndX, dragEndY, { steps: 14 });
  await page.mouse.up();
  await page.keyboard.press('Control+c');
  const dragCopyDeadline = Date.now() + 5_000;
  let dragSelectedText = '';
  while (Date.now() < dragCopyDeadline) {
    dragSelectedText = await frame.evaluate(async () => {
      const writes = window.__clipboardWrites || [];
      if (writes.length > 0) return writes[writes.length - 1];
      if (navigator.clipboard && typeof navigator.clipboard.readText === 'function') {
        try {
          return await navigator.clipboard.readText();
        } catch (_) {}
      }
      return '';
    });
    if (dragSelectedText.length > 0) break;
    await page.waitForTimeout(50);
  }
  assert.ok(
    dragSelectedText.includes('\n') &&
      dragSelectedText.includes('start == moved: false') &&
      dragSelectedText.includes('lookup(3, 2): target'),
    `Expected multi-line mouse drag-select + Ctrl+C in Console Output to capture lines 1..2+, got: ${JSON.stringify(dragSelectedText)}`,
  );

  // Verify 1-click Output Copy, Download .wasm, IR Copy, and Output Clear buttons via semantic bounds.
  await clickControl(page, frame, box, 'out-copy');
  const copyOutSnap = await waitForSnapshot(
    frame,
    (s) => s.toast === 'Copied output to clipboard',
    'Output Copy button toast',
    10_000,
  );
  const copiedOutput = await frame.evaluate(() => window.haxeonPlayground.lastCopied());
  assert.equal(copiedOutput?.label, 'output');
  assert.ok(
    copiedOutput?.text?.includes('start == moved: false') && copiedOutput?.text?.includes('lookup(3, 2): target'),
    `Expected copied output to include program stdout, got: ${JSON.stringify(copiedOutput)}`,
  );

  await clickControl(page, frame, box, 'out-wasm-dl');
  const dlSnap = await waitForSnapshot(
    frame,
    (s) => s.toast === 'Downloaded structs.wasm',
    'Download .wasm button toast',
    10_000,
  );
  const lastDl = await frame.evaluate(() => window.haxeonPlayground.lastDownload());
  assert.equal(lastDl?.filename, 'structs.wasm');
  assert.equal(lastDl?.bytes, runSnap.wasmBytes);
  assert.equal(lastDl?.gzipBytes, runSnap.wasmGzipBytes);

  await clickControl(page, frame, box, 'tab-ir');
  await waitForSnapshot(frame, (s) => s.activeTab === 'ir', 'switch to IR tab', 10_000);
  await clickControl(page, frame, box, 'ir-copy');
  await waitForSnapshot(frame, (s) => s.toast === 'Copied IR to clipboard', 'IR Copy button toast', 10_000);
  const copiedIr = await frame.evaluate(() => window.haxeonPlayground.lastCopied());
  assert.equal(copiedIr?.label, 'IR');
  assert.ok((copiedIr?.text?.length ?? 0) > 50, 'Copied IR text is non-empty');

  await clickControl(page, frame, box, 'tab-output');
  await waitForSnapshot(frame, (s) => s.activeTab === 'output', 'switch back to Output tab', 10_000);
  await clickControl(page, frame, box, 'out-clear');
  await waitForSnapshot(frame, (s) => s.outputCount === 1, 'Output Clear resets log', 10_000);

  // Verify Auto-run toggle button (ON -> OFF -> ON).
  await clickControl(page, frame, box, 'auto-run-toggle');
  await waitForSnapshot(
    frame,
    (s) => s.autoRunEnabled === false && s.toast === 'Auto-run: OFF',
    'Auto-run toggle OFF',
    10_000,
  );
  await clickControl(page, frame, box, 'auto-run-toggle');
  await waitForSnapshot(
    frame,
    (s) => s.autoRunEnabled === true && s.toast === 'Auto-run: ON',
    'Auto-run toggle ON',
    10_000,
  );

  // Verify debounced Auto-run skips broken code and runs automatically once errors clear.
  await page.mouse.click(box.x + box.width * 0.35, box.y + box.height * 0.45);
  await page.keyboard.press('Control+End');
  const endLineSnap = await waitForSnapshot(frame, (s) => s.cursorLine >= 16, 'caret at end of Main.hx', 10_000);
  for (let line = endLineSnap.cursorLine; line > 15; line--) {
    await page.keyboard.press('ArrowUp');
  }
  await waitForSnapshot(frame, (s) => s.cursorLine === 15, 'caret on last println line inside main()', 10_000);
  await page.keyboard.press('End');
  await waitForSnapshot(
    frame,
    (s) => s.cursorLine === 15 && s.cursorCol > 10,
    'caret at end of last println line inside main()',
    10_000,
  );
  await page.keyboard.press('Enter');
  await waitForSnapshot(
    frame,
    (s) => s.cursorLine === 16 && s.cursorCol === 2,
    'new indented line inside main()',
    10_000,
  );
  const brokenStmt = 'unknownIdent;';
  await page.keyboard.type(brokenStmt);
  await waitForSnapshot(frame, (s) => s.diagnostics > 0, 'broken edit triggers diagnostics', 15_000);
  await page.waitForTimeout(750);
  const brokenSnap = await readSnapshot(frame);
  assert.equal(brokenSnap?.autoRunCount, 0, 'Auto-run does not fire while code has errors');

  // Clear the broken identifier and type a valid println; Auto-run should fire automatically after ~500ms.
  for (let i = 0; i < brokenStmt.length; i++) {
    await page.keyboard.press('Backspace');
  }
  await waitForSnapshot(
    frame,
    (s) => s.cursorLine === 16 && s.cursorCol === 2,
    'cleared broken statement on line 16',
    10_000,
  );
  await page.keyboard.type('println("autorun-ok");');
  const autoRunSnap = await waitForSnapshot(
    frame,
    (s) => s.diagnostics === 0 && s.autoRunCount >= 1 && s.outputCount >= 4 && s.runStatus.startsWith('Ran in '),
    'debounced Auto-run after errors clear',
    30_000,
  );
  await clickControl(page, frame, box, 'out-copy');
  await waitForSnapshot(frame, (s) => s.toast === 'Copied output to clipboard', 'Output Copy after auto-run', 10_000);
  const autoCopiedOutput = await frame.evaluate(() => window.haxeonPlayground.lastCopied());
  assert.ok(
    autoCopiedOutput?.text?.includes('autorun-ok'),
    `Expected auto-run output to contain autorun-ok, got: ${JSON.stringify(autoCopiedOutput)}`,
  );

  const atlasStats = await frame.evaluate(() => {
    const s = window.__nkAtlasStats;
    if (!s) return null;
    return {
      full1024Uploads: s.full1024Uploads,
      unique1024TextureCount: s.unique1024Textures.size,
      formats: s.formats,
    };
  });
  assert.ok(atlasStats, 'window.__nkAtlasStats was initialized inside playground iframe');
  assert.ok(
    atlasStats.unique1024TextureCount >= 1 && atlasStats.unique1024TextureCount <= maxAtlasTextures,
    `Expected 1..${maxAtlasTextures} unique 1024x1024 single-channel WebGL2 atlas textures, got ${atlasStats.unique1024TextureCount} (full1024Uploads=${atlasStats.full1024Uploads}, formats=${JSON.stringify(atlasStats.formats)})`,
  );

  // --- 2. @:test CodeLens + Auto-Import Completion (+imp / additionalTextEdits) ---
  const featureFiles = [
    {
      path: 'Main.hx',
      code: [
        'import std.test.Expect;',
        '',
        '@:test',
        'function adds():Void {',
        '\tExpect.equal(1 + 1, 2);',
        '}',
        '',
        'function main():Void {',
        '\tfinal t = ZqT;',
        '}',
        '',
      ].join('\n'),
    },
    {
      path: 'Helper.hx',
      code: [
        'struct ZqToken implements Equatable {',
        '\tpublic final id:Int;',
        '}',
        '',
      ].join('\n'),
    },
  ];
  const featureUrl = `${origin}/playground/app/index.html?shell=1&autorun=0${encodeCodeHash(featureFiles, 'e2e-features')}`;
  assert.equal((await page.goto(featureUrl)).status(), 200);
  await page.locator('#canvas').waitFor({ state: 'visible', timeout: 30_000 });

  const featureReadySnap = await waitForSnapshot(
    page,
    (s) => s.lspReady === true && s.sampleId === 'e2e-features' && s.fileCount === 2 && s.semanticTokens > 0,
    'feature snippet LSP ready',
  );
  assert.equal(featureReadySnap.autoRunEnabled, false, '?autorun=0 disables Auto-run');

  const lensSnap = await waitForSnapshot(
    page,
    (s) => s.codeLensCount >= 1,
    '@:test Run Test CodeLens',
    30_000,
  );

  // Move caret to right after `ZqT` on line 9 (`\tfinal t = ZqT;`).
  const canvasBox = await page.locator('#canvas').boundingBox();
  assert.ok(canvasBox && canvasBox.width > 400 && canvasBox.height > 400, 'Standalone canvas has desktop dimensions');
  await page.mouse.click(canvasBox.x + canvasBox.width * 0.35, canvasBox.y + canvasBox.height * 0.45);
  await page.keyboard.press('Control+End');
  const endSnap = await waitForSnapshot(page, (s) => s.cursorLine >= 10, 'caret at end of feature snippet', 10_000);
  for (let line = endSnap.cursorLine; line > 9; line--) {
    await page.keyboard.press('ArrowUp');
  }
  await waitForSnapshot(page, (s) => s.cursorLine === 9, 'caret on ZqT line', 10_000);
  await page.keyboard.press('End');
  await waitForSnapshot(page, (s) => s.cursorLine === 9 && s.cursorCol === 16, 'caret at end of ZqT line', 10_000);
  await page.keyboard.press('ArrowLeft');
  await waitForSnapshot(page, (s) => s.cursorLine === 9 && s.cursorCol === 15, 'caret after ZqT prefix', 10_000);

  await page.keyboard.press('Control+Space');
  const cmpSnap = await waitForSnapshot(
    page,
    (s) => s.completionOpen === true && s.completionLoading === false && s.completions >= 1,
    'auto-import completion popup for ZqT',
    30_000,
  );
  await page.keyboard.press('Enter');
  const importSnap = await waitForSnapshot(
    page,
    (s) => s.completionOpen === false && typeof s.toast === 'string' && s.toast.startsWith('Auto-imported '),
    'auto-import toast after accepting ZqToken',
    15_000,
  );
  assert.ok(
    importSnap.toast.includes('Helper.ZqToken'),
    `Expected auto-import toast to reference Helper.ZqToken, got: ${importSnap.toast}`,
  );

  // --- 3. A built-in UI sample runs from its prebuilt module, with no compile ---
  const fetched = [];
  page.on('request', (request) => fetched.push(new URL(request.url()).pathname));
  const sampleStartMs = performance.now();
  assert.equal((await page.goto(`${origin}/playground/app/index.html?sample=ui-counter&autorun=1`)).status(), 200);
  // The preview is drawn inside the playground's canvas, from a worker.
  const uiSnap = await waitForSnapshot(
    page,
    (s) => s.previewInCanvas && s.previewFrames > 0 && s.wasmBytes > 0 && s.wasmGzipBytes > 0,
    'in-canvas preview frame with prebuilt wasm size',
    60_000,
  );
  const sampleReadyMs = Math.round(performance.now() - sampleStartMs);
  assert.ok(
    fetched.includes('/playground/app/samples/ui-counter.wasm.gz'),
    'ui-counter was not served prebuilt: samples/manifest.json does not match what the page runs',
  );
  assert.ok(
    uiSnap.wasmSizeLabel.includes('gz'),
    `Expected prebuilt UI sample wasmSizeLabel to include gz, got: ${uiSnap.wasmSizeLabel}`,
  );
  const uiWasmInfo = await page.evaluate(() => window.haxeonPlayground.wasmInfo());
  assert.equal(uiWasmInfo.bytes, uiSnap.wasmBytes, 'Prebuilt UI wasmInfo.bytes matches guest snapshot');
  assert.equal(uiWasmInfo.gzipBytes, uiSnap.wasmGzipBytes, 'Prebuilt UI wasmInfo.gzipBytes matches guest snapshot');

  await checkCounter(page);

  // --- 3b. Web Glyph-Atlas 8-Page Eviction Browser Gate ---
  const webAtlasEviction = await checkWebAtlasEviction(page);

  // --- 4. Embed Mode on /language/#try ---
  assert.equal((await page.goto(`${origin}/language/`)).status(), 200);
  const embedHost = page.locator('#try haxeon-playground');
  await embedHost.waitFor();
  await embedHost.scrollIntoViewIfNeeded();

  const embedIframeEl = embedHost.locator('iframe[data-pg-frame]');
  await embedIframeEl.waitFor();
  const deadline = Date.now() + 15_000;
  let embedSrc = '';
  while (Date.now() < deadline) {
    embedSrc = (await embedIframeEl.getAttribute('src')) ?? '';
    if (embedSrc) break;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  assert.ok(embedSrc.includes('/playground/app/index.html'), `Embed iframe src missing app path: ${embedSrc}`);
  assert.ok(embedSrc.includes('embed=1'), `Embed iframe src missing embed=1: ${embedSrc}`);

  await embedHost.locator('iframe[data-pg-frame][data-ready="1"]').waitFor({ timeout: 60_000 });
  await embedHost.locator('[data-pg-status]').waitFor({ state: 'hidden', timeout: 30_000 });

  const embedFrame = await embedIframeEl.elementHandle().then((h) => h?.contentFrame());
  assert.ok(embedFrame, 'Embed iframe contentFrame is available');
  const embedSnap = await waitForSnapshot(
    embedFrame,
    (s) => s.embedMode === true && s.lspReady === true && s.semanticTokens > 0 && s.diagnostics === 0,
    'embedMode LSP ready on /language/#try',
  );
  await screenshot(page, 'playground-embed');

  assert.deepEqual(errors, [], `Playground emitted console/page errors:\n${errors.join('\n')}`);
  console.log(
    [
      `Playground verified:`,
      `LSP ready (${readySnap.semanticTokens} semantic tokens, 0 diagnostics)`,
      `coldReady=${coldReadyMs}ms`,
      `atlasTextures=${atlasStats.unique1024TextureCount}`,
      `lspWasmGz=${lspWasmGzMiB.toFixed(2)}MiB`,
      `stdlibPackGz=${stdlibPackGzKiB.toFixed(1)}KiB`,
      `refs=${refsSnap.referencesCount}`,
      `fold=${foldedSnap.collapsedFoldCount}->${unfoldedSnap.collapsedFoldCount}`,
      `outline=${outlineSnap.outlineCount}`,
      `codeLens=${lensSnap.codeLensCount}`,
      `autoImport="${importSnap.toast}" (${cmpSnap.completions} item${cmpSnap.completions === 1 ? '' : 's'})`,
      `embed=${embedSnap.embedMode}`,
      'counter=in-canvas, 0 iframes, IME/mobile bridge + Add one/Symbols/Restart/Close passed',
      `webAtlasEviction=created=${webAtlasEviction.created}/deleted=${webAtlasEviction.deleted}/live=${webAtlasEviction.live}/peak=${webAtlasEviction.peakLive} (${webAtlasEviction.stepsRun} steps)`,
      `wasmConsole=${runSnap.wasmSizeLabel}`,
      `wasmUiPrebuilt=${uiSnap.wasmSizeLabel}`,
      `download=${dlSnap.toast}`,
      `copyOut=${copyOutSnap.toast}`,
      `dragSelect=${dragSelectedText.split('\n').length} lines`,
      `autoRun=${autoRunSnap.autoRunCount}`,
      `prebuiltUiSample=${sampleReadyMs}ms`,
      `${runSnap.runStatus} (${runSnap.outputCount} output lines, IR ready).`,
    ].join(', '),
  );
  await context.close();
} finally {
  await browser.close();
}
