# Struct arrays

What an `Array` of a `struct` costs, against the same data as class instances and, for the points, as one flat `Array<Float>`:

| Workload | Elements | One round |
|---|---|---|
| `vec3` | 1M `Vec3` | rotate and translate each point in place, then reduce their dot products |
| `bbox` | 200k `BBox` of two `Vec3` | move each box, then sweep along x and count overlapping pairs |
| `ui` | 100k `UiNode`: a `Rect` of `Float32`, numbers, a Bool, a `String` and a class | place each visible node in its parent |
| `forin` | 1M `Vec3` | a weighted sum of the coordinates in a `for (p in points)` |
| `pairs` | 1M `Vec3` | the same in a `for (i => p in points)`, over two coordinates and the index |
| `guarded` | 1M `Vec3` | the same as `forin`, in a function with a `try` |
| `refs` | 100k `UiNode` | give each node another label and style, two references written in place |

```sh
benchmarks/struct-arrays/run.py                                  # build with this checkout, run on the JIT and ahead of time
benchmarks/struct-arrays/run.py --before DIR --samples 5         # beside a `main.hl` and `struct-arrays` an earlier compiler built
```

To compare with an earlier compiler, build this project with it (`haxeon build --build-mode release`, once with `--compiler-only` and
once without) and copy `build/host/main.hl` and `build/linux/bin/struct-arrays` to `DIR`; both must use a runtime of the same ABI. The
runner is for Linux. Each sample is a process pinned to one CPU, the builds take turns, and every layout, target and build must print
the same checksum. `ms` is the median time of a round, `RSS` the process's peak, `data` what filling the array allocated, growth
included, and `allocs` what all the rounds allocated: the four are the benchmark's own.

Median ms of a round (fastest sample in parentheses) before and after phase 2 of the design, 2026-12-28, on a loaded x86-64 Linux machine:

| Workload | Target | Before | After | Class instances | Flat `Array<Float>` |
|---|---|---|---|---|---|
| `vec3` | AOT | 5.37 (4.47) | 5.47 (3.98) | 8.20 (7.58) | 5.75 (4.60) |
| `vec3` | JIT | 8.36 (8.06) | 7.36 (6.81) | 8.62 (7.36) | 6.17 (4.98) |
| `bbox` | AOT | 22.50 (21.65) | 20.49 (19.86) | 20.44 (20.10) | – |
| `bbox` | JIT | 37.03 (34.79) | 32.27 (30.80) | 32.31 (31.00) | – |
| `ui` | AOT | 0.66 (0.61) | 0.58 (0.53) | 0.72 (0.54) | – |
| `ui` | JIT | 1.30 (1.23) | 1.03 (1.01) | 0.85 (0.65) | – |
| `forin` | AOT | 2.64 (1.92) | 2.50 (1.69) | 4.17 (3.81) | – |
| `forin` | JIT | 3.89 (3.51) | 3.31 (2.80) | 4.21 (3.53) | – |
| `pairs` | AOT | 2.90 (1.91) | 2.45 (1.97) | 3.83 (3.30) | – |
| `pairs` | JIT | 3.65 (3.31) | 3.03 (2.68) | 3.93 (3.42) | – |
| `guarded` | AOT | 3.50 (3.25) | 3.49 (3.21) | 3.94 (3.78) | – |
| `guarded` | JIT | 7.40 (6.80) | 5.26 (5.00) | 4.22 (3.93) | – |
| `refs` | AOT | 0.88 (0.88) | 0.30 (0.29) | 0.32 (0.30) | – |
| `refs` | JIT | 0.97 (0.96) | 0.34 (0.34) | 0.29 (0.25) | – |

Results and what they come from: [docs/design/UNBOXED_STRUCT_ARRAYS.md](../../docs/design/UNBOXED_STRUCT_ARRAYS.md).
