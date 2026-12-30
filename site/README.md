# Haxeon website

Use Node.js 24 (see `.nvmrc`) in a checkout whose native build is done (`scripts/bootstrap-tools.sh`): its `scripts/haxeon`
runs the CLI help generator.

Run these commands from `site/`.

```sh
npm ci
npm run dev
npm run build
npm run check:commands
npm run check:embeds
npm run check:playground
npm run check:download
npm run check:links
npm run check:template-web
npm run check:grammars
npm run check:examples
```

The Website workflow (`.github/workflows/site.yml`) runs these after `npm run build:gpu-modules`, `npm run build:api`,
`npm run build:showcase`, `npm run build:circuit-run`, `npm run build:playground` and `npm run build`; run the same list before pushing a site change.

`npm run build:gpu-modules`, before `npm run build`, generates the shader module the GPU page
quotes from the Triangle example into the git-ignored `generated/`. It needs the native Haxeon
CLI from `scripts/build-native.sh`; without it the page build stops and names this step.

`npm run build:api`, before `npm run build`, describes each package under `packages/` with `haxeon doc` into
`generated/api/`, and prints each package's doc-comment coverage. The reference renders a page per Haxe package of each
package's API from it (`api.mjs`, `src/pages/reference/api/`), with signatures as the source writes them, linked types and
links to the source. It needs the native CLI too; without it each package's reference page says how to generate it.

`npm run build:showcase`, before `npm run build`, builds the live WebGL2 UI Showcase on /ui/ from
source with CMake, Ninja, the pinned Emscripten toolchain and Python FontTools, into the git-ignored
`public/ui/showcase/`. It installs Emscripten on its first run and reuses the build directory under
`out/site-showcase` afterwards. `npm run build:circuit-run`, also before `npm run build`, builds the playable
WebGL2 Circuit Run example on /gpu/ into `public/gpu/circuit-run/` with the same Emscripten SDK and the native
Haxeon CLI from `scripts/build-native.sh`. The site build copies both into `dist/` and shows a start button for
each embed it finds; without one, its page shows the preview image only. `npm run dev` serves them too.
After a change to the Showcase's look, `npm run capture:posters` retakes its light and dark preview images from
that build. `npm run build:playground`, also before `npm run build`, builds the WebGL2 Haxeon Playground UI app,
the WebAssembly language server and compiler worker (`editor.lsp.WebLspMain`), and the packed standard library
into `public/playground/app/` (with `haxeon-lsp.wasm.gz` and `stdlib.hxpack.gz` pre-compressed). `npm run check:playground`
verifies `/playground/` in Chrome: every staged asset fits under 25 MiB, the LSP initializes with semantic tokens,
and `Ctrl+Enter` compiles and runs the default sample in WebAssembly.

Open the URL printed by Astro. The production build is static HTML in `dist/`. Use
`npm run preview` to serve it locally. Set `ASTRO_TELEMETRY_DISABLED=1` in environments with a
read-only home directory.

Starlight reads Markdown directly from `../docs/guides/`, `../docs/reference/`, `../docs/learn/` and
`../docs/coming-from/`. Open pages with a Markdown heading or use Starlight frontmatter for metadata. Links can stay
relative to the source files. The site rewrites links between published pages and links to guide examples in the
repository. The build appends the overview help to the CLI overview and inserts each command's help under its heading
on the corresponding group page. The help and group order come from `../src/tools/CliHelp.hx`.

The home, Language, UI, GPU, Build, Examples and About pages use `src/layouts/SplashPage.astro`, Starlight's `splash`
template with the product-page wrapper. Starlight owns page metadata, search and the theme switch. Its component
overrides provide the shared site header and footer, including page navigation and last-updated metadata where
available. Splash pages provide their own visible heading and full-width section layout; the sections more than one
page uses live in `src/components/sections/`.

`src/styles/tokens.json` defines the palette, typography and spacing scale. `src/styles/theme.css` maps them to Starlight's
custom properties and defines the site's own properties for details such as the display font and card radii. Keep
component styles in their Astro components and use the shared landing styles (`src/styles/landing.css`) for section,
grid and button primitives. Those rules have no specificity, so a component's own rule always overrides them.
Gaps, margins and section padding use the spacing scale (`--hx-space-1` to `--hx-space-8`); only the inner padding
of small controls such as buttons, chips and table cells is set by eye.
Text sizes below the display headings use Starlight's type scale (`--sl-text-2xs` to `--sl-text-lg`).

`Command.astro`, `CodeCard.astro`, `Card.astro` and `PlatformTable.astro` live in `src/components/` for the Astro
pages; the docs are plain Markdown. Expressive Code renders the component and Markdown code examples
with the same grammar and theme. Use `sh`, `bash`, `shell`, or `console` for shell commands and
`powershell`, `ps1`, or `pwsh` for PowerShell commands. Use `text` for output. The command strip adds a
display prompt to each command line and a copy button for the fence contents. Shell script examples and
transcripts can use the Expressive Code `frame="code"` option. With Google Chrome installed, run
`npm run check:commands` after building to verify the Get started guide's command text, prompts, wrapping,
and clipboard contents.

After building the Showcase and Circuit Run, run `npm run check:embeds` to start every live embed in Chrome at desktop
and mobile widths and check that a failed load can be retried. `npm run check:download` visits the download page as
several kinds of visitor and checks which archive it offers each one first. The page offers the newest published
release that has every archive the release workflow builds, read from GitHub's releases list when the site is built
(`GITHUB_TOKEN` or `GH_TOKEN` raises the API's rate limit); without one, or offline, it offers building from source, so
rebuild and redeploy the site after publishing a release. `npm run check:template-web` builds the app template for
the web and clicks its counter. The browser checks use `CHROME_BIN` when it is set, and save what they saw under
`SCREENSHOT_DIR` when that is set.

After bootstrapping and building the native toolchain, run `npm run check:examples` to run every code sample a built page
marks with `example`, compare its output, check the generated geometry binding, and run the UI page's counter. The
counter runs the first-app guide project and exercises its button. On headless Linux the check uses Xvfb.
Run `npm run check:grammars` to check the shared TextMate grammars against
the lexer and an imported C fixture. The repository's `docs-guides` suite verifies the guide projects.

`public/ui/` holds the counter window and the light and dark Controls captures from the desktop UI Showcase.

`/benchmarks/` renders `src/data/compile-speed.json` and `src/data/runtime-speed.json`. Refresh each from a run of its
benchmark with `../benchmarks/compile-speed/to-site.py` and `../benchmarks/cross-lang/to-site.py`; do not edit them by hand.

## Deploy

`wrangler.jsonc` targets the Cloudflare Pages project `haxeon-language` (`https://haxeon-language.pages.dev`). After
building the site with the workflow's `build:*` steps above, so that the live embeds and the API reference are in it,
run:

```sh
npm run deploy   # runs `wrangler pages deploy dist --project-name haxeon-language --branch main`
```

## Versions

The default build displays `main`. When building from a release checkout, set `HAXEON_SITE_VERSION` to its Git tag.
Set `HAXEON_SITE_MAIN_URL` to the published main docs URL to offer a link back to main from a release build.
