# Declared widths

Status: implemented.

How the IR records the width of a sized scalar where one is declared, so every declaration says it one way. Follows
[ADR 0024](../adr/0024-sized-scalars-complete-types.md) decision 5: a value is held in its compute type, a declaration
keeps its width, and a box takes the declaration's width.

## The rule

**A declaration's IR type is its declared type.** A function's result, an array's element, an enum payload and a field
are declared with a width type (`I8`, `U8`, `I16`, `U16`, `U32`, `U64`, `F32`) where the source declares a sized scalar:
an `Int8` field is `I8`, a `Null<UInt16>` field `Nullable(U16)`. The instructions that read or write a declaration
(`Call`, `EnumField`, `FieldGet`, `FieldSet`, …) carry its compute type, `IrTypeTools.valueType`. The verifier rejects any
value with a width type (`IrTypeTools.declaresWidth`).

**C scalar types lower to a width type where one is held in the C type's compute type** (`IrProgramAssembler.declaredType`,
per target ABI): `c_schar` → `I8`, `c_uchar`/`c_char` → `U8`, `c_short` → `I16`, `c_ushort` → `U16`, and `c_wchar` →
`U16` where it is 16 bits. A `c_long`, `c_ulong` or `c_size` computes in I64, and no width type holds 4 bytes in an I64,
so outside a C record it is held register-wide whatever its C width. Where the ABI makes it 32 bits, a cast or an
operation into it wraps the value to them (`IrGenerator.wrapNarrow`), as one into `Int8` wraps to 8: its value is the same
in a local, a field, a C record and a C call.

**A C record's field also has a layout** (`IrObjectFieldNativeLayout`): offset, size, alignment, signedness and the
inline-record flag. The layout says the width of every field of the record, including a 4-byte `c_long`; of a field with a
width type it says the same width, which the verifier checks. There is no other record of a width:
`IrFieldStorage.scalar` derives a field's stored width from its layout or its type, and `IrFieldStorage.nullable` a `Null`
field's payload width from its type.

**Statics are held in their compute type**, as payloads are: a static is one slot per program, so a narrow one saves
nothing.

## Slots

A declaration's width decides its slot by the kind of slot:

- A field stores its width. A `Null` scalar field of a class is a flag and a payload (ADR 0023); the payload declares the
  width.
- A result is declared at its width, so a dynamic call or a closure called through `Dynamic` boxes it at its width; the
  function returns its compute register.
- An enum payload is held at its register's width (the runtimes store payloads register-wide); a `UInt32` or `UInt64` one
  still names its value kind, so reflection boxes its bits as the value they hold.

HashLink maps every kind through one function, `HlSymbolTable.internNarrowStorage`: a field by its stored width, a result
and a payload through `internDeclaredType`. A narrow width becomes `ui8`/`ui16`, flavored signed for `I8`/`I16`; a
same-width unsigned one is flavored unsigned. On the Wasm targets a field takes the bytes its width stores, in a managed
object as in an inline value, and a payload its compute type's.

Self-compile is byte-identical through this change, but that says little here: neither the compiler nor the standard
library it builds with declares a sized or C-typed field. The checks are the targeted programs on all four targets (the
`sized-scalar-*`, native-record, C-layout and nullable-field programs).
