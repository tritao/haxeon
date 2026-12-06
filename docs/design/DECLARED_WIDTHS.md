# Declared widths

Status: proposed, not started.

How the IR records the width of a sized scalar where one is declared, so every declaration says it one way. Follows
[ADR 0024](../adr/0024-sized-scalars-complete-types.md) decision 5: a value is held in its compute type, a declaration
keeps its width, and a box takes the declaration's width.

## Today

A declaration's width is recorded two ways.

- **As an IR type.** A function's result, an array's element and an enum payload are declared with a width type
  (`I8`, `U8`, `I16`, `U16`, `U32`, `U64`, `F32`); the instructions that read or write them use
  `IrTypeTools.valueType`.
- **As a record beside a compute type.** A field is declared with its compute type (`I32`, `I64`) and up to three
  records: `scalarStorage` (size and signedness), `nullableScalarStorage` (the same, for a `Null<T>` field's payload) and
  `nativeLayout` (a C record's offset, size, alignment, signedness and inline-record flag). `IrFieldStorage.scalar`
  merges the first and the last. C scalar types (`c_short`, `c_long`, …) lower to a compute type and get their width
  only from these records (`IrProgramAssembler.narrowScalarStorage`).

Each consumer handles both forms. HashLink has three functions mapping a declaration to a type
(`internNativeFieldStorageType` for fields, `internResultType` for results, `internRegisterType` for enum payloads);
nullable fields have `IrFieldStorage.packsNullable` and `IrProgramAssembler.nullableScalarStorage`; HL lowering and HL/C
read fields by the record and everything else by the type. 38 compiler files read the records.

## Proposal

**A declaration's IR type is its declared type.** A field's `type` is the width type, as a result's is: an `Int8` field
is `I8`, a `Null<UInt16>` field `Nullable(U16)`. `FieldGet` and `FieldSet` carry the field's `valueType`, as `Call`
and `EnumField` do. One verifier rule covers every declaration: a value never has a width type; a declaration may.

**C scalar types lower to width types**, per target ABI, at the one place `narrowScalarStorage` decides today:
`c_schar` → `I8`, `c_uchar`/`c_char` → `U8`, `c_short` → `I16`, `c_ushort` → `U16`, `c_long` → `I32` or `I64`,
`c_wchar` → `U16` or `I32`, `c_size` → `I32` or `I64`. A C type as wide as its register keeps the compute type, so
`c_ulong` on an LP64 target stays `I64` and reads as it does today (making it `U64` would change what reflection and
text print; a separate decision).

**`scalarStorage` and `nullableScalarStorage` go.** A field's size and signedness come from its type
(`IrTypeTools.integerStorage`, which arrays use already). `nativeLayout` keeps only what a type cannot say: offset,
alignment and the inline-record flag, and an inline record's size.

**Each backend maps a declared type and the kind of slot to its storage once.** On HashLink one function replaces the
three: a field and a result store a narrow type at its width (flavored signed for `I8`/`I16`, unsigned for `U32`/`U64`),
an enum payload at its register's width (the runtime stores payloads register-wide). Wasm's `WasmLayout.sizeOf` gets the
same split: a field's slot by its width, a payload's by its compute type. A static variable keeps its compute type, as a
payload does: it is one slot per program, so a narrow one saves nothing.

## What it removes

- `IrScalarStorage`, `IrObjectField.scalarStorage`, `IrObjectField.nullableScalarStorage`, `IrFieldStorage`.
- `IrProgramAssembler.narrowScalarStorage` and `nullableScalarStorage` (folded into lowering a field's type).
- The size and signedness in `IrObjectFieldNativeLayout`.
- HashLink's three interning functions as three (one remains, by slot kind); `HlLower.narrowerThanRegister` and the field
  paths that read a record.
- The reflection, nullable and scalar-replacement code paths that merge a record with a type.

## Order

1. Field types carry the width; `FieldGet`/`FieldSet` take `valueType`; the verifier rule. The records are still
   written, and a check asserts they agree with the type, so every consumer can move one at a time.
2. Move consumers to the type: HashLink and HL/C, the Wasm layouts, reflection, the nullable passes, scalar replacement,
   the interpreter, the IR codec and text.
3. C scalar types lower to width types.
4. Delete the records and the agreement check.

Self-compile stays byte-identical through every step, but that says little here: neither the compiler nor the standard
library it builds with declares a sized or C-typed field. The checks are targeted programs on all four targets (the
`sized-scalar-*` programs, the native-record and C-layout programs, the nullable-field programs), plus the agreement
check of step 1 while it exists.
