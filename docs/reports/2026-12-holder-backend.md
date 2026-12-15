# A live field rename changes the slot written by inlined constructors

2026-12-15 · Follow-up to [Why 1,004 functions regenerate after a field edit](2026-12-insertion-regeneration.md)

All three callers in a small live build changed executable instructions on **both** edits.
Insertion added an initializer to each inlined constructor. Rename moved the initializer's
destination from slot 1 to slot 2. Ignoring source hashes would still leave different code.

## Experiment

At `fa6d08167`, build the compile server using `bootstrap/compiler.hl` and run it with
`out/sdk/bin/hl`. Generate three units with `gen_haxe(3)` as in the earlier probe. In one
server session, use `--live --check-reuse --verify-ir` for the base build and two edits to
`Holder.hx` alone. Insert `public var revision2:Int = 0;` after `value`, then rename
`revision2` to `revision3`. Save `test.hl.hlp` after each edit so the second patch
doesn't overwrite the first.

Both patches reported seven functions (two Holder.map specializations, Holder.new,
Holder.__liveinit and three run methods) and shipped four sections without requesting a reload.

| Edit | Patch bytes | Holder | g0.U0 | g0.U1 | g0.U2 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Insert | 21,590 | 868 | 6,800 | 6,958 | 6,857 |
| Rename | 21,597 | 875 | 6,800 | 6,958 | 6,857 |

## Comparing the live sections

Each caller section changed in five bytes. Four carry the Holder source hash
(`c4 ad f3 7a` to `59 bd 87 d3`). The fifth is at zero-based section offset 2645,
2667 and 2619 respectively. The same instruction sequence surrounds it in all three callers.

```text
insert   01 45 01   27 3f 01 45   27 3f 00 44
rename   01 45 01   27 3f 02 45   27 3f 00 44
```

Opcode `0x27` is SetField in [HlOpcode](../../src/compiler/backend/hl/HlOpcode.hx).
The first store changes from `SetField [63,1,69]` to `SetField [63,2,69]`.
The following store to `value` stays at slot 0. Comparing the base and final full modules
with `hl-stat --dump` also shows the added Int and SetField pair in g0.U0.run
(179 to 181 instructions).

Separate one-shot builds of the two edited sources produced identical caller instruction
dumps. Those builds lack the live session's layout history. Use successive live patches
when evaluating whether a caller can safely reuse its code.

This probe did not apply patches at runtime, time recompilation, or establish what happens
to the old field in existing instances. The byte comparison covers three units only.
