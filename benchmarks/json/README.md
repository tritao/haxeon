# JSON encoding benchmark

How long the standard library's encoders take: `std.json.Json.encode` of structs, `Json.print` of a `JsonValue`, and
`haxe.Json.stringify`. No network and no file access; the program prints nanoseconds a call, the fastest of several batches, and
the size of each text.

```sh
cd benchmarks/json
../../scripts/haxeon build --build-mode=release && build/linux/bin/json-bench      # ahead of time
../../scripts/haxeon build --build-mode=release --compiler-only                    # build/host/main.hl, for the JIT
LD_LIBRARY_PATH=../../out/sdk/bin:../../out ../../out/sdk/bin/hl build/host/main.hl
```

## Before and after the native text scan

2026-12-28, Intel Core i5-13600K, Linux 6.8, other work running on the machine. Nanoseconds a call; the texts are the same length
before and after.

| case | AOT before | after | | JIT before | after | |
|---|---:|---:|---:|---:|---:|---:|
| greeting (three texts) | 322 | 145 | 2.2x | 508 | 149 | 3.4x |
| order of 2 | 2,157 | 1,167 | 1.8x | 2,899 | 1,259 | 2.3x |
| order of 200 | 150,414 | 71,790 | 2.1x | 203,637 | 75,812 | 2.7x |
| 1000 integers | 46,700 | 16,469 | 2.8x | 49,253 | 18,224 | 2.7x |
| 1000 floats | 85,112 | 53,019 | 1.6x | 90,834 | 52,415 | 1.7x |
| 20 plain texts | 5,282 | 1,044 | 5.1x | 9,465 | 673 | 14x |
| 20 escaped texts | 11,862 | 2,690 | 4.4x | 16,753 | 2,498 | 6.7x |
| 20 Unicode texts | 5,222 | 1,105 | 4.7x | 9,092 | 1,146 | 7.9x |
| print order of 200 | 174,517 | 70,276 | 2.5x | 212,726 | 78,374 | 2.7x |
| print it indented | 277,626 | 128,641 | 2.2x | 269,428 | 130,253 | 2.1x |
| `haxe.Json` order of 200 | 469,793 | 430,105 | 1.1x | 503,629 | 440,363 | 1.1x |
| `haxe.Json` indented | 543,769 | 564,429 | 0.96x | 589,546 | 499,695 | 1.2x |

What changed:

1. **A text is escaped in the buffer it goes to.** `StringBuilder.appendJson` looks at eight bytes at a time for one that needs an
   escape and copies what lies between them whole. It was a Haxe loop over the bytes, and `std.json` made a quoted copy first.
2. **Numbers are formatted in the buffer**, not as a text that is then copied.
3. **The struct encoder keeps its place in fields**, with an array only for the values around the current one. It made an object for
   each object and array it wrote.

On Wasm the same functions are plain Haxe; these numbers are not about it. `haxe.Json` gains little because reflection and its check
for cycles take most of its time.

`tests/programs/json-encode-text.hx` has what the texts must be: every control character, every place an escape can have within eight
bytes, Unicode, and the limits of the number types. It passed with the encoder before this change too.
