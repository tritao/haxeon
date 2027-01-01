// Verifies the built /benchmarks/ scatter plot at desktop (1280x900) and narrow (768x900) widths across both
// X-axis modes ("body" and "cold"): zero label-vs-label overlaps (with >= 2px separation), zero label-vs-dot
// overlaps, zero out-of-SVG-bounds labels, and zero uncaught console/page errors.
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { launchChrome, origin, screenshot, serveDirectory } from './browser.mjs';

const dist = fileURLToPath(new URL('../dist/', import.meta.url));
assert.ok(
  existsSync(join(dist, 'benchmarks', 'index.html')),
  'dist/benchmarks/index.html is missing: run npm run build first',
);

const viewports = [
  { width: 1280, height: 900 },
  { width: 768, height: 900 },
];
const axes = ['body', 'cold'];
const minLabelGapPx = 2;
const boundsTolerancePx = 0.5;

const browser = await launchChrome();
try {
  const context = await browser.newContext({ viewport: viewports[0] });
  await serveDirectory(context, dist);
  const page = await context.newPage();

  const errors = [];
  page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`));
  page.on('console', (msg) => {
    if (msg.type() === 'error') errors.push(`console.error: ${msg.text()}`);
  });

  const summary = [];
  for (const viewport of viewports) {
    await page.setViewportSize(viewport);
    assert.equal((await page.goto(`${origin}/benchmarks/`)).status(), 200);
    await page.evaluate(() => document.fonts.ready);

    const svg = page.locator('#scatter-svg');
    await svg.waitFor({ state: 'visible' });

    for (const axis of axes) {
      const btn = page.locator(`[data-scatter-axis="${axis}"]`);
      await btn.waitFor({ state: 'visible' });
      await btn.click();
      await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));

      const report = await page.evaluate(
        ({ minGap, boundsTol }) => {
          const svgEl = document.getElementById('scatter-svg');
          if (!svgEl) return { error: '#scatter-svg not found' };
          const svgRect = svgEl.getBoundingClientRect();

          const labelEls = [...svgEl.querySelectorAll('.pt-label')];
          const dotEls = [...svgEl.querySelectorAll('.pt-dot')];

          const labels = labelEls.map((el) => {
            const r = el.getBoundingClientRect();
            return {
              text: (el.textContent ?? '').trim(),
              left: r.left,
              right: r.right,
              top: r.top,
              bottom: r.bottom,
            };
          });

          const dots = dotEls.map((el) => {
            const r = el.getBoundingClientRect();
            const entry = el.closest('.scatter-pt')?.getAttribute('data-entry') ?? '';
            return {
              entry,
              cx: (r.left + r.right) / 2,
              cy: (r.top + r.bottom) / 2,
              radius: Math.max(r.width, r.height) / 2,
            };
          });

          const labelOverlaps = [];
          for (let i = 0; i < labels.length; i++) {
            for (let j = i + 1; j < labels.length; j++) {
              const a = labels[i];
              const b = labels[j];
              const gapX = Math.max(b.left - a.right, a.left - b.right);
              const gapY = Math.max(b.top - a.bottom, a.top - b.bottom);
              if (gapX < minGap && gapY < minGap) {
                labelOverlaps.push({ a: a.text, b: b.text, gapX: +gapX.toFixed(2), gapY: +gapY.toFixed(2) });
              }
            }
          }

          const dotOverlaps = [];
          for (const label of labels) {
            for (const dot of dots) {
              const closestX = Math.max(label.left, Math.min(dot.cx, label.right));
              const closestY = Math.max(label.top, Math.min(dot.cy, label.bottom));
              const dist = Math.hypot(dot.cx - closestX, dot.cy - closestY);
              if (dist < dot.radius) {
                dotOverlaps.push({
                  label: label.text,
                  dot: dot.entry,
                  dist: +dist.toFixed(2),
                  radius: +dot.radius.toFixed(2),
                });
              }
            }
          }

          const outOfBounds = [];
          for (const label of labels) {
            if (
              label.left < svgRect.left - boundsTol ||
              label.right > svgRect.right + boundsTol ||
              label.top < svgRect.top - boundsTol ||
              label.bottom > svgRect.bottom + boundsTol
            ) {
              outOfBounds.push({
                label: label.text,
                box: {
                  left: +label.left.toFixed(1),
                  right: +label.right.toFixed(1),
                  top: +label.top.toFixed(1),
                  bottom: +label.bottom.toFixed(1),
                },
                svg: {
                  left: +svgRect.left.toFixed(1),
                  right: +svgRect.right.toFixed(1),
                  top: +svgRect.top.toFixed(1),
                  bottom: +svgRect.bottom.toFixed(1),
                },
              });
            }
          }

          return {
            labelCount: labels.length,
            dotCount: dots.length,
            labelOverlaps,
            dotOverlaps,
            outOfBounds,
          };
        },
        { minGap: minLabelGapPx, boundsTol: boundsTolerancePx },
      );

      const tag = `${viewport.width}x${viewport.height} axis=${axis}`;
      assert.equal(report.error, undefined, `${tag}: ${report.error}`);
      assert.ok(report.labelCount >= 3, `${tag}: expected >= 3 .pt-label elements, got ${report.labelCount}`);
      assert.deepEqual(
        report.labelOverlaps,
        [],
        `${tag}: label-vs-label overlaps (< ${minLabelGapPx}px gap): ${JSON.stringify(report.labelOverlaps)}`,
      );
      assert.deepEqual(
        report.dotOverlaps,
        [],
        `${tag}: label-vs-dot overlaps: ${JSON.stringify(report.dotOverlaps)}`,
      );
      assert.deepEqual(
        report.outOfBounds,
        [],
        `${tag}: out-of-SVG-bounds labels: ${JSON.stringify(report.outOfBounds)}`,
      );

      await screenshot(page, `benchmarks-${viewport.width}-${axis}`);
      summary.push(`${tag} (${report.labelCount} labels)`);
    }
  }

  // Verify the Web UI (Market) interactive bar chart & tables.
  await page.setViewportSize(viewports[0]);
  const uiBars = page.locator('#ui-market-bars .bar-row');
  assert.equal(await uiBars.count(), 8, 'Expected 8 Canvas/GPU bars initially in #ui-market-bars');
  await page.locator('[data-ui-group="all"]').click();
  assert.equal(await uiBars.count(), 13, 'Expected 13 bars when All group is selected');
  await page.locator('[data-ui-metric="transferBytes"]').click();
  await page.locator('[data-ui-scale="log"]').click();
  const transferTitle = await page.locator('#ui-market-chart-title').textContent();
  assert.ok(transferTitle?.includes('wire transfer') && transferTitle?.includes('log scale'), `Unexpected title: ${transferTitle}`);
  await page.locator('[data-ui-group="DOM"]').click();
  assert.equal(await uiBars.count(), 5, 'Expected 5 DOM bars when DOM group is selected');

  assert.deepEqual(errors, [], `Benchmarks page emitted console/page errors:\n${errors.join('\n')}`);
  console.log(`Benchmarks scatter & Web UI Market verified: ${summary.join(', ')} — 0 overlaps, 0 out-of-bounds.`);
  await context.close();
} finally {
  await browser.close();
}
