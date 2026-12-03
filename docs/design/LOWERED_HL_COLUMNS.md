# Lowered HashLink functions in columns

Status: proposed. Follows `COMPILER_DATA_LAYOUT.md` (steps 3 and 7 for the IR) and is what `ARENAS.md` step 3 needs.

## Problem

`HlLower` turns each function into an `HlFunction`, which the compile server keeps for every function it has lowered
(`HlLoweredFunction.fn`, through `SessionState.hlFunctions`). That is how an unchanged function is reused from build to
build. An `HlFunction` is a graph of small objects:

- `opcodes:Array<HlInstruction>`, one enum value per instruction (header, tag and fields), with an extra `Array<Int>`
  for calls, closures, enum constructions and switches;
- `debugLocations:Array<HlDebugLocation>`, one pointer per instruction to a 9-field object, shared by the instructions of
  one source position;
- `debugAssignments`, one anonymous record per binding.

The heap census (`HAXEON_PEAK_CENSUS`, owner table) counts what `HlFunction` holds:

| Run | `HlFunction` owns | Blocks | Share of live data |
|---|---:|---:|---:|
| One-shot build, 3k units, at the end of writing | 70.2 MB | 1.77 M | 7.8% of 903 MB |
| UI compile server, after a request | 16.0 MB | 409 k | 4.3% of 370 MB |

Per instruction that is about 40 bytes: an 8-byte slot and a 16- to 32-byte enum value in `opcodes`, plus an 8-byte slot in
`debugLocations`. The code those instructions encode to is about 4 bytes per operand.

The object form also costs code. Six hand-written switches over `HlInstruction` repeat what each instruction's operands
are:

- `HlRegisters.each` and `map`: which operands are registers, and which of those are written;
- `HlLink.rewrite`: which operands are table indices to relocate;
- `HlSectionWriter.usesOf`: the same question, to list what a function names;
- `HlFunctionEquality.same`: comparing instructions, with labels matched one to one;
- `HlWriter.lowerInstruction`: the VM opcode and the operand order for each instruction;
- `HlValidator`.

Each new instruction needs all six edited, and they agree only because the tests catch it when they don't.

## Design

A lowered function is three `Int` columns and its registers. Arrays of `Int` are 4 bytes per element on HashLink, and are
built at their final length, as `HlLowerScratch` already copies results out.

1. **Code.** One `Array<Int>` per function holding instructions in the VM's own form: the `HlOpcode` number, then the
   operands in the order the VM reads them (`HlOpcodeSchema`). A call's argument count and arguments, and a switch's
   count and targets, are inline, as in the encoding. Two things differ from the encoding:
   - jump, trap and switch targets are label ids, not offsets;
   - `Label` (`HlOpcode.Label`, arity 0) stays in the code as an instruction carrying its id.

   An instruction is its offset in the column. `HlWriter.layout` drops the labels and turns label ids into relative
   offsets, as it does today.
2. **Debug locations.** The distinct locations of a function are rows of one `Array<Int>`, 8 ints each: anchor, line,
   column, end line, end column, start, end, and flags, with `generatedText` stored as a flag bit. Runs map instructions
   to them: pairs of (first instruction, location row) in a second `Array<Int>`. The writer and the patch writer walk the
   instructions in order, so a run is never searched. `anchors()` reads the rows.
3. **Debug assignments.** Triples (name, position, scope end) in one `Array<Int>`.

`HlFunction` stays the class that owns these columns, with `type`, `functionIndex` and `registers` unchanged. Callers
read it through methods: the instruction count, the opcode at an offset, the next offset, operand `k`, and the location
of an instruction. They never read the arrays directly, so the layout can change behind them (the same rule as `IrBody`).

**One operand schema.** `HlOpcodeSchema` gains each opcode's operand kinds:

- register read;
- register written;
- label;
- table index, with its table (`HlRequestKeys`: types, ints, floats, strings, globals, functions, fields);
- count;
- immediate.

The six switches become one walk over the code that reads this table:

- `HlRegisters` is "each register operand" and "rename register operands";
- `HlLink.rewrite` and `usesOf` are "each table-index operand";
- equality compares the columns word for word, matching labels one to one;
- the writer copies operands and only rewrites labels into offsets.

Adding an opcode means adding one schema row. `HlOpcodeTableMain` already checks the schema against the vendored
`opcodes.h`; it also checks the operand kinds against the arities.

**Building.** `HlLower` emits through a builder held by `HlLowerScratch`, with one method per instruction it emits
(`move(destination, source)`, `call(destination, function, arguments)`, `jumpFalse(condition, label)`). The builder
writes into the scratch's reused column and records the current location as a run. `finish` copies the columns out at
their final length. Lowering then allocates nothing per instruction. `HlRegisterAllocation`'s renaming rewrites register
operands in the scratch column in place, through the schema.

**`HlInstruction` goes.** No enum view is kept for tests or tools, because it would be a second source of truth:

- tests that build functions use the builder;
- tests and `CompilerDriver`'s dump print the code through one printer, `HlFunction.instructionText`, which uses the
  opcode names `HlOpcodeSchema.name` already gives;
- `HlcImage`'s one-instruction stub uses the builder.

**Not in scope.**
- `HlModuleReader` keeps its own decoded form, which exists to check the writer independently.
- The type and constant tables (`HlTypeDef`, 2.5 MB in the UI server) are left as they are.
- `HlLoweredFunction`'s request columns (`keys`, `answers`, `facts`) are already `Int` arrays.

## What it saves

These are estimates from the census, to be measured.

- **Memory:**
  - code at 3 to 4 operand words per instruction is about 14 bytes, against about 32 today;
  - a location run of 8 bytes covers several instructions, and a location row is 32 bytes against a 48-byte object;
  - taken together: one-shot 70 MB to about 25 to 28 MB, UI server 16 MB to about 6 to 7 MB, and fewer blocks for
    the collector to mark (1.77 M to a few thousand per build).
- **Allocation:** `HlLower` is about 7% of what the compiler allocates (census of 2026-11-20). The enum values, argument
  arrays and location slots are most of what lowering keeps.
- **Speed:** the writer copies words instead of matching on enums. Relocation (`HlLink`) and `usesOf` walk an `Int`
  array.
- **Arenas:** `ARENAS.md` step 3 failed because lowering's output was a web of objects that kept the arena alive. Flat
  columns copied out at `finish` give that step a chance again.

## Migration

Each step leaves the compiler byte-identical on the frozen self-compile:

1. **Schema operand kinds.** Write the operand kinds and the walks over them. `HlRegisters`, `HlLink.rewrite`, `usesOf`
   and equality move onto those walks while instructions are still enums, through a temporary adapter from an enum to its
   opcode and operands. This step checks the schema against today's behaviour.
2. **Columns.**
   - The builder in `HlLowerScratch`; `HlFunction` holds the columns.
   - The writer, patch writer, section writer, validator, `HlcImage`, the census and the tests move over.
   - The enum and the step 1 adapter are deleted.

   One commit, because two forms of a lowered function would be a second source of truth.
3. **Measure, and decide on arena step 3.** Measure with the census, allocated bytes, main-thread instructions, and
   perf-guard (all parts). Then decide whether to try arena step 3 again.

Checks for step 2:
- self-compile byte-identical;
- the full test driver;
- programs with `--check-reuse`;
- the ci debug-metadata and hot-reload suites, since debug positions and the patch writer change;
- perf-guard, all parts.

No baseline may rise.

## Open questions

- **Locations shared across functions.** Should a location row be shared by several functions, as an interned table per
  session? Inlined code repeats its callee's positions. This is left until the per-function rows are measured.
- **Narrow columns.** `UInt16Array` columns were shelved for the IR (`narrow-columns decision`). The same reasons are
  likely to hold here, so `Array<Int>` stays.
