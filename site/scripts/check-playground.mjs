// Verifies the built /playground/ page, standalone /playground/app/ bundle, and /language/#try embed:
// - every asset stays under the static host file-size ceiling, plus hard budgets for LSP wasm and stdlib pack
// - the WebGL2 editor boots with zero errors, <= 2 unique 1024x1024 atlas textures, and Wasm LSP ready within 30s
// - Find References (Shift+F12), Visual Code Folding (Ctrl+Shift+[ / ]), Outline (Ctrl+Shift+O / Esc)
// - Ctrl+Enter compiles and runs the default sample in WebAssembly with IR
// - @:test CodeLens detection and auto-import completion (additionalTextEdits) via #code=
// - the prebuilt counter responds to clicks in the canvas, survives Symbols, restarts and closes
// - lazy IntersectionObserver embed mode on /language/#try
import assert from 'node:assert/strict';
import { existsSync, globSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { launchChrome, origin, screenshot, serveDirectory } from './browser.mjs';

const dist = fileURLToPath(new URL('../dist/', import.meta.url));
const appDir = join(dist, 'playground', 'app');
const maxAssetBytes = 25 * 1024 * 1024;
const maxLspWasmGzBytes = 6 * 1024 * 1024;
const maxStdlibPackGzBytes = 1 * 1024 * 1024;
const maxAtlasTextures = 2;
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
    if (last && predicate(last)) return last;
    await new Promise((resolve) => setTimeout(resolve, 200));
  }
  throw new Error(`Timed out waiting for ${label}; last snapshot: ${JSON.stringify(last)}`);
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

  await waitForSnapshot(page, (s) => s.lspReady, 'counter LSP');
  await page.mouse.click(418, 27); // Symbols
  await waitForSnapshot(page, (s) => s.outlineOpen, 'Symbols over preview', 10_000);
  await assertLive();
  await page.keyboard.press('Escape');
  await waitForSnapshot(page, (s) => !s.outlineOpen, 'dismiss Symbols', 10_000);

  const before = await stats();
  await page.mouse.click(1320, 127); // Restart
  await waitForSnapshot(page, (s) => s.previewFrames > before.delivered, 'restarted preview', 30_000);
  await counterPixels(page, same, 'after Restart');
  await assertLive();
  await page.mouse.click(1396, 127); // Close
  await waitForSnapshot(page, (s) => s.activeTab === 'output', 'close preview', 10_000);
  assert.equal((await stats()).running, false);
  assert.deepEqual(runtimeErrors, []);
}

const browser = await launchChrome();
try {
  const context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  await serveDirectory(context, dist);
  const page = await context.newPage();

  const errors = runtimeErrors;
  page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`));
  page.on('console', (msg) => {
    if (msg.type() === 'error') errors.push(`console.error: ${msg.text()}`);
  });

  await page.addInitScript(() => {
    const stats = {
      full1024Uploads: 0,
      unique1024Textures: new Set(),
      formats: [],
    };
    window.__nkAtlasStats = stats;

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
          if (tex) stats.unique1024Textures.add(tex);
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
            if (tex) stats.unique1024Textures.add(tex);
            if (!stats.formats.includes(internalformat)) stats.formats.push(internalformat);
          }
        }
        return origTexStorage2D.apply(this, args);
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

  // Verify 1-click Output Copy, Download .wasm, IR Copy, and Output Clear buttons.
  await page.mouse.click(box.x + box.width - 107, box.y + 125); // Output Copy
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

  await page.mouse.click(box.x + box.width - 90, box.y + 173); // Output Download .wasm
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

  await page.mouse.click(box.x + box.width - 97, box.y + 76); // IR tab
  await waitForSnapshot(frame, (s) => s.activeTab === 'ir', 'switch to IR tab', 10_000);
  await page.mouse.click(box.x + box.width - 40, box.y + 125); // IR Copy
  await waitForSnapshot(frame, (s) => s.toast === 'Copied IR to clipboard', 'IR Copy button toast', 10_000);
  const copiedIr = await frame.evaluate(() => window.haxeonPlayground.lastCopied());
  assert.equal(copiedIr?.label, 'IR');
  assert.ok((copiedIr?.text?.length ?? 0) > 50, 'Copied IR text is non-empty');

  await page.mouse.click(box.x + box.width - 314, box.y + 76); // Output tab
  await waitForSnapshot(frame, (s) => s.activeTab === 'output', 'switch back to Output tab', 10_000);
  await page.mouse.click(box.x + box.width - 40, box.y + 125); // Output Clear
  await waitForSnapshot(frame, (s) => s.outputCount === 1, 'Output Clear resets log', 10_000);

  // Verify Auto-run toggle button (ON -> OFF -> ON).
  await page.mouse.click(box.x + box.width - 119, box.y + 25); // Auto toggle -> OFF
  await waitForSnapshot(
    frame,
    (s) => s.autoRunEnabled === false && s.toast === 'Auto-run: OFF',
    'Auto-run toggle OFF',
    10_000,
  );
  await page.mouse.click(box.x + box.width - 119, box.y + 25); // Auto toggle -> ON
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
  await page.keyboard.press('Enter');
  await waitForSnapshot(frame, (s) => s.cursorLine === 16, 'new line inside main()', 10_000);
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
  await page.keyboard.type('println("autorun-ok");');
  const autoRunSnap = await waitForSnapshot(
    frame,
    (s) => s.diagnostics === 0 && s.autoRunCount >= 1 && s.outputCount >= 4 && s.runStatus.startsWith('Ran in '),
    'debounced Auto-run after errors clear',
    30_000,
  );
  await page.mouse.click(box.x + box.width - 107, box.y + 125); // Output Copy after auto-run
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
      'counter=in-canvas, 0 iframes, Add one/Symbols/Restart/Close passed',
      `wasmConsole=${runSnap.wasmSizeLabel}`,
      `wasmUiPrebuilt=${uiSnap.wasmSizeLabel}`,
      `download=${dlSnap.toast}`,
      `copyOut=${copyOutSnap.toast}`,
      `autoRun=${autoRunSnap.autoRunCount}`,
      `prebuiltUiSample=${sampleReadyMs}ms`,
      `${runSnap.runStatus} (${runSnap.outputCount} output lines, IR ready).`,
    ].join(', '),
  );
  await context.close();
} finally {
  await browser.close();
}
