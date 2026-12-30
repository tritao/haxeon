// Checks every internal link of the built site, and every link into the repository on GitHub against this checkout.
// `--check-remote` also requires each repository link to exist on origin, so a deploy ahead of a push fails.
import { execFileSync } from 'node:child_process';
import { glob, readFile, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { load } from 'cheerio';

const output = fileURLToPath(new URL('../dist/', import.meta.url));
const repository = fileURLToPath(new URL('../../', import.meta.url));
const checkRemote = process.argv.includes('--check-remote');
const origin = 'https://haxeon.invalid';
const pages = new Map();

for await (const file of glob('**/*.html', { cwd: output })) {
  const html = load(await readFile(join(output, file), 'utf8'));
  const ids = new Set(
    html('[id], a[name]')
      .map((_, el) => html(el).attr('id') ?? html(el).attr('name'))
      .get(),
  );
  const links = html('[href], script[src], img[src], source[src], iframe[src], live-embed[data-src]')
    .map((_, el) => html(el).attr('href') ?? html(el).attr('src') ?? html(el).attr('data-src'))
    .get();
  pages.set(file.split('\\').join('/'), { ids, links });
}

if (!pages.has('index.html')) {
  throw new Error('Build the site before checking links.');
}

const targets = new Map();
function resolveTarget(pathname) {
  if (!targets.has(pathname)) {
    targets.set(
      pathname,
      (async () => {
        const path = pathname.slice(1);
        const index = join(path, 'index.html').split('\\').join('/');
        if (pages.has(index)) return index;
        if ((await stat(join(output, path)).catch(() => null))?.isFile()) return path;
      })(),
    );
  }
  return targets.get(pathname);
}

const repositoryLink = /^\/tritao\/haxeon\/(blob|tree)\/([^/]+)\/?(.*)$/;
const repositoryTargets = new Map();
/** What is wrong with a GitHub link to `path` of the repository at `ref`, or undefined. */
async function checkRepositoryLink(kind, ref, path, hash) {
  const info = await stat(join(repository, path)).catch(() => null);
  if (!info) return `${path} does not exist in the repository`;
  const expected = info.isDirectory() ? 'tree' : 'blob';
  if (kind !== expected) return `${path} needs /${expected}/, not /${kind}/`;
  const lines = /^#L(\d+)(?:C\d+)?(?:-L(\d+)(?:C\d+)?)?$/.exec(hash);
  if (lines) {
    if (kind !== 'blob') return `${path} is a directory, which has no lines`;
    const text = await readFile(join(repository, path), 'utf8');
    const count = text.split('\n').length - (text.endsWith('\n') ? 1 : 0);
    const first = Number(lines[1]);
    const last = Number(lines[2] ?? lines[1]);
    if (first < 1 || last < first || last > count) return `${path} has ${count} lines, not ${hash}`;
  }
  if (checkRemote && path) return checkRemoteLink(kind, ref, path.replace(/\/$/, ''));
}

function checkRemoteLink(kind, ref, path) {
  const revision = ref === 'main' ? 'origin/main' : ref;
  const key = `${revision}:${path}`;
  if (!repositoryTargets.has(key)) {
    const entry = execFileSync('git', ['ls-tree', revision, '--', path], { cwd: repository, encoding: 'utf8' });
    repositoryTargets.set(key, entry.split(/\s+/)[1]);
  }
  const type = repositoryTargets.get(key);
  if (!type) return `${path} is not on ${revision}; push before deploying`;
  if (type !== (kind === 'tree' ? 'tree' : 'blob')) return `${path} is a ${type} on ${revision}, not a ${kind}`;
}

const broken = [];
let checkedRepository = 0;
let checked = 0;
for (const [file, { links }] of pages) {
  const url = new URL(file.replace(/(^|\/)index\.html$/, '$1'), `${origin}/`);
  for (const href of new Set(links)) {
    try {
      const target = new URL(href, url);
      if (target.origin === 'https://github.com') {
        const match = repositoryLink.exec(target.pathname);
        if (match) {
          const [, kind, ref, path] = match;
          const problem = await checkRepositoryLink(kind, decodeURIComponent(ref), decodeURIComponent(path), target.hash);
          if (problem) broken.push(`${file} → ${href} (${problem})`);
          checkedRepository++;
        }
        continue;
      }
      if (target.origin !== origin) continue;
      const path = decodeURIComponent(target.pathname);
      const fragment = decodeURIComponent(target.hash.slice(1).split(':~:text=')[0]);
      // Same-document links on the standalone 404 page resolve to its HTML file.
      const resolved = await resolveTarget(path);
      if (!resolved || (fragment && pages.has(resolved) && !pages.get(resolved).ids.has(fragment))) {
        broken.push(`${file} → ${href}`);
      }
      checked++;
    } catch (error) {
      broken.push(`${file} → ${href} (${error.message})`);
    }
  }
}

if (broken.length) {
  console.error(broken.sort().join('\n'));
  process.exitCode = 1;
} else {
  console.log(`Checked ${checked} internal and ${checkedRepository} repository links across ${pages.size} pages.`);
}
