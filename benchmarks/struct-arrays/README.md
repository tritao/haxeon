# Struct arrays

What an `Array` of a `struct` costs, against the same data as class instances and, for the points, as one flat `Array<Float>`:

| Workload | Elements | One round |
|---|---|---|
| `vec3` | 1M `Vec3` | rotate and translate each point in place, then reduce their dot products |
| `bbox` | 200k `BBox` of two `Vec3` | move each box, then sweep along x and count overlapping pairs |
| `ui` | 100k `UiNode`: a `Rect` of `Float32`, numbers, a Bool, a `String` and a class | place each visible node in its parent |

```sh
benchmarks/struct-arrays/run.py                                  # build with this checkout, run on the JIT and ahead of time
benchmarks/struct-arrays/run.py --before DIR --samples 5         # beside a `main.hl` and `struct-arrays` an earlier compiler built
```

To compare with an earlier compiler, build this project with it (`haxeon build --build-mode release`, once with `--compiler-only` and
once without) and copy `build/host/main.hl` and `build/linux/bin/struct-arrays` to `DIR`; both must use a runtime of the same ABI. The
runner is for Linux. Each sample is a process pinned to one CPU, the builds take turns, and every layout, target and build must print
the same checksum. `ms` is the median time of a round, `RSS` the process's peak, `data` what filling the array allocated, growth
included, and `allocs` what all the rounds allocated: the four are the benchmark's own.

Results and what they come from: [docs/design/UNBOXED_STRUCT_ARRAYS.md](../../docs/design/UNBOXED_STRUCT_ARRAYS.md).
