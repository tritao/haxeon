# Market

Haxeon UI port of the 10,000-row virtualized Market register demo (from [basic-ui-framework-diff](https://github.com/josetr/basic-ui-framework-diff)). The same Haxeon source runs on WebAssembly and Linux.

From the Haxeon repository root, build and serve the web app with:

```sh
scripts/haxeon build --project packages/ui/examples/market --target wasm32 --build-mode release
python3 -m http.server 8792 --bind 127.0.0.1 --directory packages/ui/examples/market/build/web/wasm32
```

Open http://127.0.0.1:8792/. To launch the desktop app, run:

```sh
scripts/haxeon run --project packages/ui/examples/market
```

## Browser keyboard regression

With the web app served, run from the repository root with Node 22+ and Chrome:

```sh
node packages/ui/examples/market/tests/keyboard.mjs http://127.0.0.1:8792/
```

The original example includes the Apache 2.0 license in `LICENSE-APACHE`.
IBM Plex Sans is bundled under the SIL Open Font License in `web/fonts/OFL.txt`.
