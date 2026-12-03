# Circuit Run

A Haxeon maze-chase sample inspired by the small Sokol-based game
[pacman.zig](https://github.com/floooh/pacman.zig). Circuit Run uses its own
maze and draws every tile and actor from colored rectangles in one GPU draw
call. The build compiles the shader in `src/shaders/` for each backend.
NativeKit supplies the window, keyboard events, and GPU backend.

From the repository root on Linux with an X11 display and OpenGL 4.1:

```sh
scripts/haxeon run --project packages/gpu/examples/circuit-run/haxeon.json
```

If the launcher reports a stale HashLink runtime, run `scripts/build-native.sh`
from the repository root and retry.

Use the arrow keys to steer the teal runner. Collect every node while avoiding
the pink drone, which follows the shortest open route to you. The board turns
green when you clear it and burgundy when the drone catches you. Press **R** to
restart, **M** to toggle sound, or **Esc** to quit. The Haxeon UI strip above
the maze shows the node count and round result, with buttons for sound and
restart.

NativeKit Audio plays short synthesized cues when you collect a node, get
caught, or clear the maze. The sample generates the clips at startup and can
continue silently if the playback device is unavailable.

The project manifest builds NativeKit with GPU and audio support and Haxeon UI
through CMake. It uses
the checkout's Haxeon compiler and HashLink runtime. See the
[GPU package setup](../../README.md) for NativeKit checkout instructions.

The game advances in fixed 120 Hz steps and accepts buffered turns at tile
centers. NativeKit schedules rendering through the window's frame clock. Each
frame submits a sealed maze batch and the retained HUD on the same surface.
Launch it with `--timing` (on the web, open the page with `?timing`) to print
frame submission timestamps and any presentation feedback the backend supplies.

For WebGL2, build the browser host with the NativeKit Emscripten SDK and serve
the output over HTTP.

```sh
scripts/haxeon build --target wasm32 --project packages/gpu/examples/circuit-run/haxeon.json
python3 -m http.server --directory packages/gpu/examples/circuit-run/build/web/wasm32 8080
```

Open `http://localhost:8080`. A source SDK builds its web host via
`scripts/build-web-sdk.sh`.
