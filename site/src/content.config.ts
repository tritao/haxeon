import { execFile } from 'node:child_process';
import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { defineCollection } from 'astro:content';
import { glob } from 'astro/loaders';
import { i18nLoader } from '@astrojs/starlight/loaders';
import { docsSchema, i18nSchema } from '@astrojs/starlight/schema';
import {
  apiEntries,
  cliDirectory,
  cliGroupPages,
  cliOverview,
  docsPatterns,
  docsRoot,
  docsSlug,
  sourceRef,
} from '../docs.mjs';

const cliSource = new URL('../src/cli/CliHelp.hx', docsRoot);
// The checkout's own CLI builds and runs the printer. Node starts no .cmd or .ps1 file itself, so PowerShell runs it on Windows.
const haxeon =
  process.platform === 'win32'
    ? ['pwsh', '-NoProfile', '-File', fileURLToPath(new URL('../scripts/haxeon.ps1', docsRoot))]
    : [fileURLToPath(new URL('../scripts/haxeon', docsRoot))];
const cliPrinter = fileURLToPath(new URL('../scripts/PrintCliHelp.hx', import.meta.url));
const exec = promisify(execFile);
// Rendered pages depend on more than their Markdown: docs.mjs decides slugs and rewrites links, and the code block
// configuration and the design tokens it reads name and fill the code blocks' stylesheet.
const renderInputs = ['../docs.mjs', '../ec.config.mjs', './styles/tokens.json']
  .map((path) => readFileSync(new URL(path, import.meta.url), 'utf8'))
  .join('\n');

/**
 * A page's description for search results and link previews: its first paragraph of prose, without Markdown, cut at a
 * sentence or word boundary to fit.
 */
function summary(markdown: string): string | undefined {
  const paragraph = markdown
    .split(/\r?\n\s*\r?\n/)
    .map((block) => block.trim())
    .find((block) => block && !/^(#|```|\||<|>|-\s|\*\s|\d+\.\s|!\[)/.test(block));
  if (!paragraph) return undefined;
  const text = paragraph
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/[`*_]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (text.length <= 160) return text;
  const sentence = text.slice(0, 160).match(/^.*[.!?](?=\s)/);
  if (sentence && sentence[0].length >= 60) return sentence[0];
  return text.slice(0, 157).replace(/\s+\S*$/, '') + '…';
}

type CliHelp = {
  overview: string;
  groups: { title: string; commands: { name: string; help: string }[] }[];
};

const textBlock = (help: string) => '```text\n' + help + '\n```';

function cliPages(help: CliHelp) {
  const groupPaths = help.groups.map(({ title }) =>
    cliDirectory + title.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') + '.md',
  );
  const actualPaths = new Set(globSync(cliDirectory + '**/*.md', { cwd: fileURLToPath(docsRoot) })
    .map((path) => path.split('\\').join('/')));
  for (const path of groupPaths) {
    if (!actualPaths.delete(path)) throw new Error(`Missing or duplicate CLI group page: ${path}`);
  }
  if (actualPaths.size) throw new Error(`CLI pages without a help group: ${[...actualPaths].join(', ')}`);
  if (groupPaths.length !== cliGroupPages.length || groupPaths.some((path, i) => path !== cliGroupPages[i])) {
    throw new Error(`List the CLI group pages in ${cliOverview} in CliHelp order: ${groupPaths.join(', ')}`);
  }

  const pages = new Map<string, (content: string) => string>();
  pages.set(new URL(cliOverview, docsRoot).href, (content) =>
    `${content.trimEnd()}\n\n## Command help\n\n${textBlock(help.overview)}\n`,
  );
  for (const [index, group] of help.groups.entries()) {
    const path = groupPaths[index];
    pages.set(new URL(path, docsRoot).href, (content) => {
      const commands = new Map(group.commands.map(({ name, help }) => [name, help]));
      const body = content.replace(/^## (.+)\r?$/gm, (heading, name: string) => {
        const help = commands.get(name);
        if (help === undefined) throw new Error(`Unexpected CLI command heading in ${path}: ${name}`);
        commands.delete(name);
        return `${heading}\n\n${textBlock(help)}`;
      });
      if (commands.size) throw new Error(`Missing CLI command headings in ${path}: ${[...commands.keys()].join(', ')}`);
      return body;
    });
  }
  return pages;
}

const files = glob({
  base: docsRoot,
  pattern: docsPatterns,
  generateId: ({ entry }) => docsSlug(entry),
});

const docs = defineCollection({
  schema: docsSchema(),
  loader: {
    name: 'repository-docs',
    async load(context) {
      const entryTypes = new Map(context.entryTypes);
      const markdown = entryTypes.get('.md');
      if (!markdown) throw new Error('The Astro Markdown content entry type is missing.');

      const printHelp = async () => {
        const { stdout } = await exec(
          haxeon[0],
          [...haxeon.slice(1), 'dev', 'run', '--cp', dirname(cliPrinter), 'PrintCliHelp'],
          { cwd: fileURLToPath(new URL('../', docsRoot)), encoding: 'utf8' },
        );
        return stdout;
      };
      let cliHelp = await printHelp();
      let generatedPages = cliPages(JSON.parse(cliHelp));
      const cliInputs = [fileURLToPath(cliSource), cliPrinter];
      let latestRefresh = 0;

      context.watcher?.add(cliInputs);
      context.watcher?.on('change', async (path) => {
        if (!cliInputs.includes(path)) return;
        const refresh = ++latestRefresh;
        try {
          const nextHelp = await printHelp();
          if (refresh !== latestRefresh) return;
          generatedPages = cliPages(JSON.parse(nextHelp));
          cliHelp = nextHelp;
          for (const page of generatedPages.keys()) {
            context.watcher?.emit('change', fileURLToPath(page));
          }
        } catch (error) {
          context.logger.error(String(error));
        }
      });

      entryTypes.set('.md', {
        ...markdown,
        async getEntryInfo(input) {
          const { body, data, ...entry } = await markdown.getEntryInfo(input);
          // GitHub renders these documents without frontmatter. Use the opening heading as the page title.
          const heading = /^# ([^\r\n]+)(?:[\r\n]+|$)/.exec(body);
          const content = heading ? body.slice(heading[0].length) : body;
          return {
            ...entry,
            data: { title: heading?.[1], description: summary(content), ...data },
            body: generatedPages.get(input.fileUrl.href)?.(content) ?? content,
          };
        },
      });

      await files.load({
        ...context,
        entryTypes,
        // Repository links depend on the source revision. Generated help and the render inputs change without Markdown edits.
        generateDigest: (source) => context.generateDigest(`${sourceRef}\n${renderInputs}\n${cliHelp}\n${source}`),
      });
    },
  },
});

/**
 * The API descriptions of the standard library and the first-party packages (scripts/build-api.sh, api.mjs): an entry per
 * reference, whose `model` is null
 * when this build did not describe it, so its reference says how to generate it.
 */
const generatedApi = new URL('../generated/api/', import.meta.url);
const api = defineCollection({
  loader: {
    name: 'haxeon-api',
    async load({ store, watcher, generateDigest }) {
      const read = () => {
        store.clear();
        for (const directory of apiEntries) {
          const file = new URL(`${directory}.json`, generatedApi);
          const text = existsSync(file) ? readFileSync(file, 'utf8') : null;
          store.set({
            id: directory,
            data: { directory, model: text == null ? null : JSON.parse(text) },
            digest: generateDigest(text ?? directory),
          });
        }
      };
      read();
      watcher?.add(fileURLToPath(generatedApi));
      watcher?.on('change', (path) => {
        if (path.startsWith(fileURLToPath(generatedApi))) read();
      });
    },
  },
});

// Starlight's own UI strings, where the site changes one: the docs sidebar is labelled Documentation, apart from the
// header's Main navigation it appears beside.
const i18n = defineCollection({ loader: i18nLoader(), schema: i18nSchema() });

export const collections = { docs, api, i18n };
