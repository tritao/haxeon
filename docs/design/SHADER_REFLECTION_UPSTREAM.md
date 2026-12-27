# Upstream `sokol-shdc` Reflection Patches (`nkgpu-shaders` Cleanup)

Status: specification ready for upstream submission to `floooh/sokol-tools`.

Related documents:
- [NativeKit ADR 0021](../../vendor/nativekit/docs/decisions/0021-shader-toolchain.md) — shared shader toolchain ownership and unforked `sokol-shdc` policy.
- [APP_PLATFORM_CLEANUP.md](APP_PLATFORM_CLEANUP.md) §7 — remaining upstream `sokol-shdc` reflection work.
- [WRITING_SHADERS.md](../reference/WRITING_SHADERS.md) — Haxeon shader authoring and generated module / `.schema.hxon` workflow.

## 1. Architectural Boundary

Per ADR 0021, the shader pipeline maintains strict separation of concerns:

1. **`sokol-shdc` (`floooh/sokol-tools`) stays unforked.** NativeKit and the Haxeon SDK execute a SHA-256-verified pinned upstream binary from `floooh/sokol-tools-bin` (currently pinned at commit `4f5b2796806875dcf0a5a5dfa9f9dab462726a5e`).
2. **NativeKit (`nkgpu-shaders`) stays 100% HXON-free and Haxeon-free.** It invokes `sokol-shdc`, normalizes compiler output into the versioned `nkgpu-shader-reflection/1` JSON document and C shader tables, and walks `@include` dependencies.
3. **Haxeon (`src/build/shader/`) consumes `nkgpu-shader-reflection/1` JSON** to emit typed `.hx` shader modules (`ShaderModule.hx`) and `.schema.hxon` material/preset contracts (`ShaderHxonSchema.hx`).

To keep `sokol-shdc` unforked today, `nkgpu-shaders` carries two local workarounds in `vendor/nativekit/modules/gpu/tools/shader_reflection.cpp` and `shader_driver.cpp`. Two small, generic upstream PRs to `floooh/sokol-tools` eliminate both workarounds cleanly without introducing any NativeKit- or Haxeon-specific format into `sokol-shdc`.

---

## 2. Audit of Current Workarounds in `nkgpu-shaders`

Currently `shader_driver.cpp` invokes `sokol-shdc` with:

```text
sokol-shdc -i <input> -o <output> -l <slangs> -f bare_yaml \
    --no-log-cmdline --save-intermediate-spirv --dependency-file=<depfile>
```

and `shader_reflection.cpp` post-processes the output using two fragile parsers:

### Workaround 1: Hand-rolled YAML subset parser (`read_yaml`)

- **Location:** `vendor/nativekit/modules/gpu/tools/shader_reflection.cpp` (`read_yaml`, lines 17–57).
- **Why it exists:** `sokol-shdc` supports `-f bare_yaml` (emitting `<prefix>_reflection.yaml`) but has no JSON equivalent (`-f bare_json`). NativeKit's `nkgpu-shaders` is a zero-dependency C++ host tool that already includes a complete RFC 8259 JSON parser (`shader::JsonReader` in `shader_json.h`) for manifests and `nkgpu-shader-reflection/1` output, so it avoids pulling in `libyaml`/`yaml-cpp` by parsing `bare_yaml` with a 41-line indentation scanner.
- **Concrete fragilities:**
  - Assumes `sokol-shdc` only ever emits block-style mappings and `-`-only sequence headers with no inline flow collections (`[]`, `{}`), comments, or YAML anchors.
  - Parses scalars with naive string rules: `"true"`/`"false"` become booleans, all-ASCII-digit strings become positive `int` via `std::stoi`, and everything else becomes an unquoted string with no YAML escape or quote handling.
  - Unquoted `path:` values (e.g. Windows paths with spaces, quotes, or `: `) and any upstream YAML formatting tweak can break parsing silently or fail at runtime.

### Workaround 2: Binary SPIR-V decoder (`uniform_members`) + `--save-intermediate-spirv`

- **Location:** `vendor/nativekit/modules/gpu/tools/shader_reflection.cpp` (`uniform_members`, lines 59–125; `.spv` directory scan in `read_compiler_reflection`, lines 151–160) and `shader_driver.cpp` (lines 285–292, 323).
- **Why it exists:** `sokol-shdc -f bare_yaml` emits only `glsl_uniforms` inside each `uniform_blocks` entry — the *lowered/flattened* GLSL upload descriptors (for example, a 48-byte block declaring `float shift; vec4 weights[2];` is flattened into a single `vec4 params[3]` in `glsl_uniforms`, and HLSL/Metal targets omit `glsl_uniforms` completely). `bare_yaml` does **not** emit the declared std140 struct members (`name`, `type`, `offset`, `array_count`, `array_stride`) even though `sokol-shdc` already extracts them into `UniformBlock::struct_info` for its C/Zig/Rust/Odin/D code generators.
- **Concrete fragilities:**
  - Forces `--save-intermediate-spirv` on every `sokol-shdc` invocation and scans the temp directory for `<stem>_<canonical>_*.spv` files.
  - Decodes raw SPIR-V words manually for 9 opcodes (`OpName`=5, `OpMemberName`=6, `OpTypeInt`=21, `OpTypeFloat`=22, `OpTypeVector`=23, `OpTypeMatrix`=24, `OpTypeArray`=28, `OpTypeStruct`=30, `OpConstant`=43, `OpDecorate`=71 (`Block`=2, `ArrayStride`=6), `OpMemberDecorate`=72 (`Offset`=35)).
  - Reconstructs a global `block_name -> members` map across all `.spv` files and throws `ambiguous std140 block` if two programs/stages reuse a struct name with different layouts.
  - Hard-codes a narrow type recognizer (`int`, `float`, `vec2..4`, `ivec2..4`, `mat4`), rejecting or mis-handling any other std140 type or `OpSpecConstant` array length that `sokol-shdc` already resolves.

### Secondary Coupling: Supplemental GLSL Target (`glsl430`)

- **Location:** `vendor/nativekit/modules/gpu/tools/shader_driver.cpp` (lines 285–292 and 365–382).
- When a caller builds only non-GL targets (e.g. `hlsl5` or `metal_macos`), `nkgpu-shaders` currently appends a supplemental `glsl430` target for two reasons:
  1. To obtain `.spv` files under a deterministic `<canonical>` stem for `uniform_members()`.
  2. To obtain declared vertex attribute names (`glsl_name`), because `bare_yaml` currently emits `glsl_name` only under GLSL slangs, `hlsl_sem_name`/`hlsl_sem_index` only under HLSL slangs, and *neither* under Metal slangs.
- Fixing Workaround 2 removes reason (1). Including the declared attribute `name` (already stored on `StageAttr` in `sokol-shdc`) across all slangs in PR 2 also removes reason (2).

---

## 3. Upstream PR 1: Add `-f bare_json` to `floooh/sokol-tools`

### Goal

Add a generic `-f bare_json` output format to `sokol-shdc` that emits the exact same bare shader source/bytecode files as `-f bare_yaml`, paired with a strict RFC 8259 JSON reflection file `<output>_reflection.json`.

### CLI & File Contract

- **Flag:** `-f bare_json` (alongside existing `bare` and `bare_yaml`).
- **Outputs:**
  - Identical per-program, per-slang, per-stage bare files as `-f bare` / `-f bare_yaml`.
  - One reflection document at `<output>_reflection.json` (UTF-8, LF line endings, 2-space indent, trailing newline).
- **Schema parity:** Every object key, array name, and value type matches `bare_yaml` 1:1, with proper JSON string escaping and native JSON booleans/integers.

### Exact JSON Schema (`bare_json`)

```json
{
  "shaders": [
    {
      "slang": "glsl410",
      "programs": [
        {
          "name": "fixture",
          "vertex_func": {
            "path": "/path/to/bare_fixture_glsl410_vertex.glsl",
            "is_binary": false,
            "entry_point": "main"
          },
          "fragment_func": {
            "path": "/path/to/bare_fixture_glsl410_fragment.glsl",
            "is_binary": false,
            "entry_point": "main"
          },
          "attrs": [
            {
              "slot": 0,
              "name": "position",
              "type": "vec2",
              "base_type": "Float",
              "glsl_name": "position"
            }
          ],
          "uniform_blocks": [
            {
              "slot": 0,
              "stage": "vertex",
              "size": 48,
              "struct_name": "params",
              "inst_name": "_32",
              "flattened": true,
              "glsl_uniforms": [
                {
                  "type": "vec4",
                  "array_count": 3,
                  "offset": 0,
                  "glsl_name": "params"
                }
              ]
            }
          ],
          "views": [
            {
              "texture": {
                "slot": 0,
                "stage": "fragment",
                "name": "tex",
                "multisampled": false,
                "type": "2d",
                "sample_type": "float"
              }
            }
          ],
          "samplers": [
            {
              "slot": 0,
              "stage": "fragment",
              "name": "smp",
              "sampler_type": "filtering"
            }
          ],
          "texture_sampler_pairs": [
            {
              "slot": 0,
              "stage": "fragment",
              "name": "tex_smp",
              "view_name": "tex",
              "sampler_name": "smp",
              "view_slot": 0,
              "sampler_slot": 0,
              "glsl_name": "tex_smp"
            }
          ]
        }
      ]
    }
  ]
}
```

Backend-specific fields stay identical to `bare_yaml` per slang:
- **Stage descriptors** (`vertex_func`, `fragment_func`, `compute_func`): `path` (string), `is_binary` (bool), `entry_point` (string), optional `d3d11_target` (string for `hlsl*`).
- **Compute threadgroup size** (`mtl_threads_per_threadgroup`, when present): `{"x": int, "y": int, "z": int}`.
- **Attributes** (`attrs[]`): `slot` (int), `type` (string), `base_type` (string), optional `glsl_name` (string), optional `hlsl_sem_name` (string) & `hlsl_sem_index` (int).
- **Uniform blocks** (`uniform_blocks[]`): `slot` (int), `stage` (string), `size` (int), `struct_name` (string), `inst_name` (string), optional `flattened` (bool), backend register/binding (`hlsl_register_b_n`, `msl_buffer_n`, `wgsl_group0_binding_n`, `glsl_binding_n`), optional `glsl_uniforms[]`, plus `members[]` from PR 2.
- **Views** (`views[]`): tagged object with one of:
  - `"texture"`: `slot`, `stage`, `name`, `multisampled`, `type`, `sample_type`, optional backend binding (`hlsl_register_t_n`, `msl_texture_n`, `wgsl_group1_binding_n`, `glsl_binding_n`).
  - `"storage_buffer"`: `slot`, `stage`, `name`, `struct_name`, `readonly`, optional backend binding (`glsl_binding_n`, `hlsl_register_t_n`, `hlsl_register_u_n`, `msl_buffer_n`, `wgsl_group1_binding_n`).
  - `"storage_image"`: `slot`, `stage`, `name`, `type`, `access_format`, `writeonly`, optional backend binding.
- **Samplers** (`samplers[]`): `slot`, `stage`, `name`, `sampler_type`, optional backend binding (`hlsl_register_s_n`, `msl_sampler_n`, `wgsl_group1_binding_n`).
- **Texture-sampler pairs** (`texture_sampler_pairs[]`): `slot`, `stage`, `name`, `view_name`, `sampler_name`, `view_slot`, `sampler_slot`, optional `glsl_name`.

### Minimal Patch Plan (`floooh/sokol-tools`)

Estimated size: ~200–250 LOC, zero external dependencies.

1. `src/shdc/types/format.h`: add `BARE_JSON` to `Format::Enum` and `"bare_json"` to `from_str()` / `to_str()` / `is_valid()`.
2. `src/shdc/args.cc`: accept `bare_json` in `-f` help text and format validation.
3. `src/shdc/generators/barejson.h` & `src/shdc/generators/barejson.cc`: subclass `BareGenerator` (mirroring `BareYamlGenerator`), using a small inline JSON emitter helper (~30 LOC for RFC 8259 string escaping and indentation) to write `<output>_reflection.json`.
4. `src/shdc/main.cc`: dispatch `Format::BARE_JSON` to `BareJsonGenerator`.
5. `CMakeLists.txt`: register `barejson.h` and `barejson.cc` in the `sokol-shdc` target.
6. Tests: add a golden test verifying `-f bare_json` parses as valid JSON and matches `-f bare_yaml` fields on graphics + compute fixtures.

---

## 4. Upstream PR 2: Emit Declared Uniform Block Member Layout in `bare_yaml` and `bare_json`

### Goal

Expose the declared std140 uniform block members that `sokol-shdc` already reflects into `UniformBlock::struct_info` in both `bare_yaml` and `bare_json`, so external language binding generators (C++, Haxeon, Swift, Go, Python, etc.) do not need to re-parse intermediate SPIR-V binaries.

### Why This Belongs Upstream

- `sokol-shdc` already builds `ub.struct_info` (a `Type` with `struct_items`, where each member carries `name`, `type`, `offset`, `size`, `array_count`, and `array_stride`) during reflection in `src/shdc/reflection.cc`, and uses it in every built-in language generator (`sokolc`, `sokolzig`, `sokolrust`, `sokolodin`, `sokold`, `sokolnim`, `sokoljai`).
- `bare_yaml` (and `bare_json`) are specifically documented for external tooling and custom language backends; omitting `struct_info` forces every external consumer to either abandon std140 struct generation or implement a SPIR-V decoder.
- `glsl_uniforms` remains untouched for OpenGL/GLES flattened upload compatibility.

### Exact Fields Added to `uniform_blocks[]`

Add a `members` sequence/array to every entry in `uniform_blocks` (for all slangs, independent of whether the target flattens uniform blocks):

| Field | Type | Description |
| --- | --- | --- |
| `name` | string | Declared GLSL member name (from `item.name`). |
| `type` | string | Declared type string using `sokol-shdc`'s existing type spelling (`float`, `vec2`, `vec3`, `vec4`, `int`, `ivec2`, `ivec3`, `ivec4`, `mat4`, etc.). |
| `offset` | int | Byte offset of the member within the uniform block (from `item.offset`). |
| `size` | int | Total byte size of the member (from `item.size`). |
| `array_count` | int | Array element count: `1` for scalars/vectors/matrices, `>= 1` for arrays (normalized from `item.array_count == 0 ? 1 : item.array_count`). |
| `array_stride` | int | Byte stride between consecutive array elements (from `item.array_stride`; omitted or `0` when `array_count == 1`). |

Optional companion field in the same PR (3 lines):
- On each `attrs[]` entry, emit `name` (the declared GLSL attribute identifier from `attr.name`, e.g. `"position"`) for **all** slangs, not only `glsl_name` on GLSL slangs. This allows HLSL-only and Metal-only compiles to know vertex attribute names without running a supplemental GLSL target.

### Worked Example (`fixture.glsl`)

Given:

```glsl
layout(std140, binding=0) uniform params {
    float shift;
    vec4 weights[2];
};
```

**In `bare_json` (`<output>_reflection.json`):**

```json
{
  "slot": 0,
  "stage": "vertex",
  "size": 48,
  "struct_name": "params",
  "inst_name": "_32",
  "members": [
    {
      "name": "shift",
      "type": "float",
      "offset": 0,
      "size": 4,
      "array_count": 1
    },
    {
      "name": "weights",
      "type": "vec4",
      "offset": 16,
      "size": 32,
      "array_count": 2,
      "array_stride": 16
    }
  ],
  "glsl_uniforms": [
    {
      "type": "vec4",
      "array_count": 3,
      "offset": 0,
      "glsl_name": "params"
    }
  ]
}
```

**In `bare_yaml` (`<output>_reflection.yaml`):**

```yaml
        uniform_blocks:
          -
            slot: 0
            stage: vertex
            size: 48
            struct_name: params
            inst_name: _32
            members:
              -
                name: shift
                type: float
                offset: 0
                size: 4
                array_count: 1
              -
                name: weights
                type: vec4
                offset: 16
                size: 32
                array_count: 2
                array_stride: 16
            glsl_uniforms:
              -
                type: vec4
                array_count: 3
                offset: 0
                glsl_name: params
```

### Minimal Patch Plan (`floooh/sokol-tools`)

Estimated size: ~45 LOC across `bareyaml.cc` and `barejson.cc`.

1. Verify `UniformBlock::struct_info.struct_items` is populated with `name`, `type`, `offset`, `size`, `array_count`, and `array_stride` for all slangs in `src/shdc/reflection.cc` (already populated for C/Zig/Rust generators; add a unit assertion for `array_stride` on `vec4[N]` and `float[N]`).
2. In `src/shdc/generators/bareyaml.cc`: inside the `uniform_blocks` loop, iterate `ub.struct_info.struct_items` and emit `members:` with `name`, `type`, `offset`, `size`, `array_count`, and (when `array_count > 1`) `array_stride`. Optionally emit `name:` on `attrs`.
3. In `src/shdc/generators/barejson.cc`: emit the identical `members` array on each `uniform_blocks` object (and optional `name` on `attrs`).
4. Add a test shader covering scalars (`float`, `int`), vectors (`vec2`, `vec3`, `vec4`, `ivec4`), `mat4`, std140 padding offsets, and arrays with explicit `array_stride`.

---

## 5. Downstream Cleanup in `nkgpu-shaders` After Pin Update

Once an upstream `floooh/sokol-tools-bin` release containing PR 1 and PR 2 is available and its per-host SHA-256 hashes are pinned in `vendor/nativekit/modules/gpu/tools/shader_driver.cpp`:

1. **In `shader_driver.cpp`:**
   - Replace `"-f", "bare_yaml"` with `"-f", "bare_json"`.
   - Remove `"--save-intermediate-spirv"`.
   - If `attrs[].name` is emitted across all slangs, remove the supplemental `glsl430` target workaround for non-GL builds.
2. **In `shader_reflection.cpp`:**
   - Delete `read_yaml()` (~41 LOC) and parse `<prefix>_reflection.json` via the existing `JsonReader(read_file(...)).read()`.
   - Delete `uniform_members()` (~67 LOC) and the `.spv` directory scan (~15 LOC).
   - Read each uniform block's `members` directly from `items(row, "members")`, mapping `{name, type, array_count, offset, array_stride}` into `Block::members`.
3. **Zero consumer breakage:**
   - `nkgpu-shader-reflection/1` JSON output remains byte-identical.
   - NativeKit C tables (`nkgpu_shader_create_from_table`) remain byte-identical.
   - Haxeon's `ShaderSchema.hx`, `ShaderModule.hx`, and `ShaderHxonSchema.hx` require zero changes.

### Fallback Policy (ADR 0021)

If upstream declines either PR, `nkgpu-shaders` continues to work with its current pinned binary and normalization layer unchanged. Carrying a minimal patch on the pinned commit in CI is only considered if an upstream refusal blocks a concrete requirement; `sokol-shdc` is never forked with NativeKit- or Haxeon-specific formats.
