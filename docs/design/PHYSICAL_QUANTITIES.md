# Physical quantities and unit literals

Status: proposal (2026-12-26), not scheduled. First-class physical quantity types (`Length`, `Angle`, `Power`, `Torque`,
`Force`, `Mass`, `Area`, `Volume`, `Time`, ...) and suffixed numeric literals (`14mm`, `400W`, `30deg`, `1.27Nm`) shared
across Haxeon source code, `typeInfo<T>()` descriptors, and HXON documents (`std.expression` / `std.schema`).

Follows the four rules in [LANGUAGE_ROADMAP.md](LANGUAGE_ROADMAP.md):

- **Capabilities are declared through types.** Quantities are nominal `abstract(Float)` value types with declared
  `unit` factors and typed operator overloads; the compiler knows general mechanisms, never a hardcoded library.
- **Narrow, typed, declarative.** Every unit literal resolves and folds at compile time across HashLink, Wasm32, and
  Wasm GC, with no macros and no dynamic reflection.
- **No compatibility layers.** Once `std.units` and `typeInfo<T>()` quantity metadata land, domain packages port to them
  and remove hand-rolled `Millimetres`/`Radians` abstracts and manual `@:Quantity("length", "mm")` field annotations.
- **No mechanism whose failure is silent.** No implicit conversion between `Float` and any quantity, no implicit
  cross-dimension arithmetic, and no silent scale reinterpretation at HXON or FFI boundaries.

## Today

Engineering, CAD, robotics, and simulation code in Haxeon faces three recurring gaps:

1. **Raw `Float` loses dimension and scale.** Passing `width:Float` or `angle:Float` silently mixes millimetres with
   metres, degrees with radians, and newtons with newton-metres. Codebases work around this by defining local
   `abstract Millimetres(Float)` or `abstract Radians(Float)` types that do not compose across packages and repeat
   boilerplate arithmetic operators.
2. **HXON already has suffixed unit literals, but Haxeon source does not.** `std.document.Parser`
   (`packages/document/src/Parser.hx`) parses `14mm`, `30deg`, `1.27Nm`, and `50Hz` as `Expression.Decimal(spelling, suffix)`,
   and `std.expression.Units` (`packages/expression/src/Units.hx`) evaluates them with dimension checking. Meanwhile,
   Haxeon code right next to an HXON document must write `14.0 * 0.001` or `Length.mm(14)` and cannot write
   `@:Range(min: 6mm, max: 60mm)` on a `struct` field.
3. **`typeInfo<T>()` and `Schema.derive<T>()` erase quantity dimensions.** `stdlib/runtime/TypeInfo.hx` exposes a
   scalar abstract as `abstract:pkg.Type` with `representation: Float`, and `Schema.derive<T>()`
   (`packages/schema/src/Schema.hx`) unwraps every `abstract:` to bare `Float`. `Hxon.bind<T>()`
   (`packages/schema/src/Hxon.hx`) consequently unwraps `{"amount": n, "dimension": d}` into *any* `Float`-backed
   abstract without verifying that `d` matches the field's dimension or that the context's canonical scale matches the
   type's storage scale. Authors are forced to duplicate dimension metadata with custom annotations such as
   `@:Quantity("length", "mm")` or separate `.schema.hxon` files.

`std.time.Duration` (`stdlib/std/time/Duration.hx`) already demonstrates that a `Float`-backed `abstract` compiles with
zero heap overhead and clean operator ergonomics, while serving a different role (non-negative OS wait timeouts with a
`forever` sentinel rather than signed physical time).

## Design

### Zero-overhead representation and canonical storage

Every physical quantity type in `std.units` is a `Flat`, `Portable`, zero-overhead `abstract(Float)` (IEEE-754
`Float64`) storing its value in a single deterministic **SI canonical base unit**:

```haxe
package std.units;

abstract Length(Float) implements Hashable implements Comparable implements Display {
	inline function new(metres:Float)
		this = metres;

	public static inline function m(value:Float):Length return new Length(value);
	public static inline function mm(value:Float):Length return new Length(value * 1e-3);
	public static inline function cm(value:Float):Length return new Length(value * 1e-2);
	public static inline function um(value:Float):Length return new Length(value * 1e-6);
	public static inline function km(value:Float):Length return new Length(value * 1e3);
	public static inline function inch(value:Float):Length return new Length(value * 0.0254);
	public static inline function ft(value:Float):Length return new Length(value * 0.3048);

	public inline function inM():Float return this;
	public inline function inMm():Float return this * 1e3;
	public inline function inCm():Float return this * 1e2;
	public inline function inUm():Float return this * 1e6;
	public inline function inInches():Float return this / 0.0254;
	public inline function inFeet():Float return this / 0.3048;

	public inline function abs():Length return new Length(this.abs());
	public inline function min(other:Length):Length return new Length(this.min(other.inM()));
	public inline function max(other:Length):Length return new Length(this.max(other.inM()));
	public inline function clamp(lo:Length, hi:Length):Length return new Length(this.clamp(lo.inM(), hi.inM()));
	public inline function approxEqual(other:Length, tolerance:Length):Bool
		return (this - other.inM()).abs() <= tolerance.inM();
	public inline function isFinite():Bool return this.isFinite();
}
```

Key layout properties across HashLink, Wasm32, and Wasm GC:

- **Identical memory layout to `Float64`.** `sizeof<Length>() == 8`, `alignof<Length>() == 8`. `Array<Length>`,
  `Span<Length>`, `NativeSpan<Length>`, and fields inside `@:flat`/`@:portable` structs pack identically to `Float` with
  zero boxing and zero tag bytes.
- **`Null<Length>` stays unboxed** through direct calls, locals, and struct fields via nullable-scalar lowering
  ([ADR 0023](../adr/0023-nullable-scalars-unboxed.md)).
- **No implicit `from Float` or `to Float`.** Entering or leaving a quantity type is always explicit — via a unit
  literal (`14mm`), a named unit factory (`Length.mm(x)`), or a named accessor (`bore.inMm()`).
- **One canonical SI base per dimension.** Storing every `Length` in metres (`m`) and every `Angle` in radians (`rad`)
  means CAD (`mm`), kinematics (`m`, `rad`), and motor sizing (`W`, `Nm`, `rad/s`) share one type with zero conversion
  glue at package boundaries and compile-time folding of all unit literals (`14mm` lowers to the constant `0.014` in IR).
- **Exact `Equatable`/`Hashable`/`Comparable` + explicit tolerance.** `==`, `!=`, `<`, `<=`, `>`, `>=` compare the
  underlying canonical `Float` (matching `Float` and `std.Comparison.sort`); engineering comparisons that account for
  unit conversion rounding use `a.approxEqual(b, 1um)`.
- **`Display` and `Debug` follow [TEXT_FORMATTING.md](TEXT_FORMATTING.md).** `Display` formats using the canonical unit
  suffix (e.g., `0.014m`, `1.27Nm`) via `Formatter`; domain UIs format in user-selected display units explicitly
  (e.g., `Numbers.fixed(bore.inMm(), 2) + "mm"`).

### Core quantity catalogue and alignment with `std.expression.Units`

The core `std.units` catalogue matches `std.expression.Units` (`packages/expression/src/Units.hx`) 1:1 in dimension
names, suffixes, and scale factors, extending `Units.hx` with `POWER` (`W`, `mW`, `kW`, `MW`) and `rpm` so both systems
share one authoritative table:

| Haxeon type (`std.units`) | HXON dimension (`Units.*`) | Canonical SI unit | Standard unit suffixes |
|---|---|---|---|
| `Length` | `"length"` | `m` | `m`, `cm`, `mm`, `um`, `km`, `in`, `ft` |
| `Area` | `"area"` | `m2` | `m2`, `cm2`, `mm2`, `in2`, `ft2` |
| `Volume` | `"volume"` | `m3` | `m3`, `cm3`, `mm3`, `in3`, `ft3` |
| `Angle` | `"angle"` | `rad` | `rad`, `mrad`, `deg`, `rev` |
| `Time` | `"time"` | `s` | `s`, `ms`, `us`, `ns`, `min` |
| `Frequency` | `"frequency"` | `Hz` | `Hz`, `kHz`, `MHz` |
| `Mass` | `"mass"` | `kg` | `kg`, `g`, `mg` |
| `Force` | `"force"` | `N` | `N`, `mN`, `kN` |
| `Torque` | `"torque"` | `Nm` | `Nm`, `mNm`, `Nmm` |
| `Power` | `"power"` *(new in `Units.hx`)* | `W` | `W`, `mW`, `kW`, `MW` |
| `Pressure` | `"pressure"` | `Pa` | `Pa`, `kPa`, `MPa`, `GPa`, `bar` |
| `LinearVelocity` | `"linear_velocity"` | `m_s` | `m_s`, `mm_s` |
| `AngularVelocity` | `"angular_velocity"` | `rad_s` | `rad_s`, `deg_s`, `rpm` *(new in `Units.hx`)* |
| `LinearAcceleration` | `"linear_acceleration"` | `m_s2` | `m_s2`, `mm_s2` |
| `AngularAcceleration` | `"angular_acceleration"` | `rad_s2` | `rad_s2`, `deg_s2` |
| `RotationalStiffness` | `"stiffness"` | `Nm_rad` | `Nm_rad` |
| `LinearStiffness` | `"linear_stiffness"` | `N_m` | `N_m`, `N_mm` |
| `RotationalDamping` | `"damping"` | `Nms_rad` | `Nms_rad` |
| `LinearDamping` | `"linear_damping"` | `Ns_m` | `Ns_m` |

**Note on `in`:** `in` is a keyword in Haxeon (`for (x in xs)`), so `Length.inch(x)` is used for the factory method in
Phase 1, while `1.5in` is unambiguous as a suffixed numeric literal in Phase 2 because a numeric literal is never
followed immediately by the keyword `in` with zero whitespace.

**Note on `Units.metricMm()`:** CAD/BIM HXON documents often evaluate in `Units.metricMm()`, where canonical `length` is
`1mm` (`factor = 1.0`), `area` is `1mm2`, and `volume` is `1mm3` so authored dimensions avoid `0.014` decimal noise.
Because every `std.units` type stores canonical SI (`m`, `m2`, `m3`), `Hxon.bind` and `Hxon.encode` multiply/divide by
the explicit ratio between the context's unit for `Length`'s canonical suffix (`context.units.get("m").factor`: `1000.0`
in `metricMm()`, `1.0` in `si()`) and `1.0`. A document evaluated with `Units.metricMm()` therefore binds `14mm` to
`Length.m(0.014)` (`14mm`), never `Length.m(14.0)`.

### Compile-time dimensional safety

All dimensional rules are enforced statically via typed `@:op` overloads on the quantity abstracts — no runtime dimension
strings and no solver overhead:

1. **Same-dimension operations** (every quantity `Q`):
   - `Q + Q -> Q`, `Q - Q -> Q`, `-Q -> Q`
   - `Q * Float -> Q`, `Float * Q -> Q`, `Q / Float -> Q`
   - `Q / Q -> Float` (dimensionless ratio, e.g. `14mm / 7mm == 2.0`)
   - `Q == Q`, `Q != Q`, `Q < Q`, `Q <= Q`, `Q > Q`, `Q >= Q` -> `Bool`
   - Adding or comparing mismatched dimensions (`14mm + 30deg`, `400W == 1.27Nm`, `14mm + 5.0`) is a compile error.
2. **Closed cross-dimension engineering algebra:**
   - Geometry:
     - `Length * Length -> Area`, `Area / Length -> Length`, `Area.sqrt():Length`
     - `Area * Length -> Volume`, `Length * Area -> Volume`, `Volume / Area -> Length`, `Volume / Length -> Area`
   - Mechanics and actuation:
     - `Force * Length -> Torque`, `Length * Force -> Torque`, `Torque / Length -> Force`, `Torque / Force -> Length`
     - `Torque * AngularVelocity -> Power`, `AngularVelocity * Torque -> Power`, `Power / AngularVelocity -> Torque`, `Power / Torque -> AngularVelocity`
     - `Force * LinearVelocity -> Power`, `LinearVelocity * Force -> Power`, `Power / LinearVelocity -> Force`, `Power / Force -> LinearVelocity`
     - `Force / Area -> Pressure`, `Pressure * Area -> Force`, `Area * Pressure -> Force`, `Force / Pressure -> Area`
     - `Mass * LinearAcceleration -> Force`, `LinearAcceleration * Mass -> Force`, `Force / Mass -> LinearAcceleration`, `Force / LinearAcceleration -> Mass`
   - Kinematics and timing:
     - `Length / Time -> LinearVelocity`, `LinearVelocity * Time -> Length`, `Time * LinearVelocity -> Length`, `Length / LinearVelocity -> Time`
     - `Angle / Time -> AngularVelocity`, `AngularVelocity * Time -> Angle`, `Time * AngularVelocity -> Angle`, `Angle / AngularVelocity -> Time`
     - `LinearVelocity / Time -> LinearAcceleration`, `LinearAcceleration * Time -> LinearVelocity`
     - `AngularVelocity / Time -> AngularAcceleration`, `AngularAcceleration * Time -> AngularVelocity`
     - `Time.frequency():Frequency` and `Frequency.period():Time` (matching `std.expression.Units`'s `period()` / `frequency()`).
     - `RotationalStiffness * Angle -> Torque`, `LinearStiffness * Length -> Force`
     - `RotationalDamping * AngularVelocity -> Torque`, `LinearDamping * LinearVelocity -> Force`
   - Trigonometry on `Angle`: `angle.sin()`, `angle.cos()`, `angle.tan()`, `Angle.asin(x)`, `Angle.acos(x)`, `Angle.atan(x)`, `Angle.atan2(y, x)` — making degree/radian confusion impossible at trig call sites.

Example of full compile-time checking with zero allocations:

```haxe
import std.units.*;

function requiredTorque(power:Power, speed:AngularVelocity, safetyFactor:Float):Torque {
	return (power / speed) * safetyFactor;
}

final t:Torque = requiredTorque(400W, 3000rpm, 1.5);   // 400 / (3000 * pi / 30) * 1.5 ≈ 1.9099 Nm
final a:Area = 14mm * 20mm;                            // 2.8e-4 m2 == 280mm2
final bad = 14mm + 30deg;                              // compile error: Cannot add Angle to Length
```

### Unit literals and declarative `unit` members

#### Lexical grammar (shared with HXON)

Haxeon's lexer (`src/compiler/syntax/Lexer.hx`) extends decimal integer and floating-point literals with an optional
immediately-adjacent ASCII unit suffix (`[A-Za-z][A-Za-z0-9_]*`), with **no intervening whitespace**:

```ebnf
quantity_literal = decimal_number unit_suffix ;
decimal_number   = digits ("." digits)? (("e" | "E") ("+" | "-")? digits)? ;
unit_suffix      = ascii_letter (ascii_letter | ascii_digit | "_")* ;
```

Two lexical rules keep Haxeon and HXON (`packages/document/src/Parser.hx`) byte-for-byte identical:

1. **Exponent vs suffix disambiguation.** Matching `packages/document/src/Parser.hx:418`, `e` or `E` begins a scientific
   exponent **only** when immediately followed by a digit or by `+`/`-` and a digit. Thus `1.5e3mm` is `1500` with
   suffix `mm`, whereas `5eV` is `5` with suffix `eV`.
2. **Hex/binary literals take no unit suffix.** `0xff` and `0b1010` remain plain integer literals; unit suffixes apply
   only to base-10 literals (`14mm`, `1.27Nm`, `400W`, `30deg`, `1_500mm`).
3. **Zero backwards-compatibility break.** In existing Haxe and Haxeon, a decimal number immediately followed by an
   identifier with no whitespace is always a syntax error, so every existing program parses identically.
4. **Unary minus folds at compile time.** `-30deg` parses as unary negation of `30deg`, and constant evaluation folds it
   to the canonical `Angle` constant `-0.5235987755982988`.

#### Resolving suffixes without macros or hardcoded library types

To obey `LANGUAGE_ROADMAP.md`'s rule that the compiler knows general mechanisms and never library concepts, any
`abstract(Float)` may declare named unit suffixes directly inside its body using a `unit` member declaration (analogous
to per-case constants in [ENUM_MEMBERS.md](ENUM_MEMBERS.md)):

```haxe
abstract Length(Float) implements Hashable implements Comparable implements Display {
	public static inline final DIMENSION = "length";

	unit m = 1.0;          // canonical unit (factor == 1.0)
	unit cm = 1e-2;
	unit mm = 1e-3;
	unit um = 1e-6;
	unit km = 1e3;
	unit in = 0.0254;
	unit ft = 0.3048;
	...
}
```

Typing rules:

- **Constant factor check.** Each `unit <suffix> = <const_expr>;` requires a positive finite compile-time `Float`
  constant expression (allowing expressions such as `Math.PI / 180.0` for `deg` and `Math.PI / 30.0` for `rpm`). Exactly
  one unit per quantity type is marked canonical (factor `1.0`, or explicitly `canonical unit` when a non-1.0 display
  unit would otherwise be ambiguous; for SI types, factor `1.0` is unique).
- **Lexical scope resolution.** When typing a `QuantityLiteral(spelling, suffix)` expression, the typer resolves
  `suffix` against the `unit` declarations of all `abstract(Float)` types in scope (imported types, wildcard imports
  such as `import std.units.*;`, module-local declarations, and the expected type if contextually known):
  - **One match:** folds immediately to `FloatConstant(parsed * factor)` typed as that abstract (zero runtime
    multiplication!).
  - **Zero matches:** compile error naming the unknown suffix and suggesting `import std.units.*;` if applicable.
  - **Multiple matches (collision):** if the expression has a contextual expected type that matches one of the
    candidates, that candidate wins; otherwise it is a compile error listing the conflicting types (never a silent
    precedence pick).
- **Formatting.** `compiler.formatter.Formatter` preserves `14mm` / `1.27Nm` as a single token with no space inserted
  between digits and suffix.

#### Compile-time quantity constants in `@:annotation` arguments

Today `@:annotation` struct fields accept compile-time `Int`, `Float`, `String`, and `Bool` constants
(`docs/design/STRUCTS.md`). Because every unit literal folds to a compile-time `Float` constant with a nominal
`abstract(Float)` type, extending `@:annotation` fields to accept `abstract(Float)` (and generic `@:annotation` or
quantity-typed `@:Range`) allows:

```haxe
@:annotation struct Range<T> {
	public final min:T;
	public final max:T;
}

struct ServoMotor {
	@:Range(min: 6mm, max: 60mm)
	public final shaftDiameter:Length = 14mm;

	@:Range(min: 50W, max: 2kW)
	public final ratedPower:Power = 400W;

	@:Range(min: 0.1Nm, max: 10Nm)
	public final ratedTorque:Torque = 1.27Nm;

	@:Range(min: -180deg, max: 180deg)
	public final travelLimit:Angle = 90deg;
}
```

Checking rules:

- `@:Range(min: 6mm, max: 60mm)` on `shaftDiameter:Length` verifies `min` and `max` have type `Length` (and `min <= max`
  can be checked by `std.schema` / lint). Writing `@:Range(min: 6deg, max: 60deg)` on `shaftDiameter:Length` is a
  compile error (`Angle` does not unify with `Length`).
- Default field initializers (`= 14mm`, `= 400W`) fold to exact 64-bit IEEE-754 constants in `TypeInfoDefault` just like
  `Float` defaults today, tagged with the abstract's type.

### `typeInfo<T>()` and HXON schema integration

Today `TypeInfoNode` (`stdlib/runtime/TypeInfo.hx`) records:

```haxe
type: "abstract:std.units.Length",
arguments: [{ name: "representation", type: "Float", ... }]
```

Without additional metadata, `Schema.derive<T>()` cannot distinguish `Length` from an ordinary `abstract UserId(Float)`.
Extending `TypeInfoNode` with an optional `quantity` record emitted automatically by `TypeInfoGenerator` for any
`abstract(Float)` that declares a `unit` (or `DIMENSION` + canonical `unit`):

```haxe
typedef TypeInfoQuantity = {
	final dimension:String;      // e.g. "length"
	final canonicalUnit:String;  // e.g. "m"
}
```

This single addition removes all `@:Quantity("length", "mm")` duplication end-to-end:

1. **`Schema.derive<T>()` (`packages/schema/src/Schema.hx`):**
   - Inspects `node.quantity`. When non-null, emits `"quantity:" + node.quantity.dimension` (e.g. `"quantity:length"`,
     `"quantity:power"`, `"quantity:torque"`, `"quantity:angle"`), preserving `Null<...>` and `List<...>` wrappers,
     field defaults (`14mm`), and `@:Range` bounds.
   - An ordinary `abstract` without `unit` declarations continues to unwrap to its representation type (`Float`, `Int`,
     `String`, `Bool`).
2. **`Hxon.bind<T>()` (`packages/schema/src/Hxon.hx`):**
   - Replaces the unchecked `BindShape.FloatAbstract` unwrapping with `BindShape.QuantityAbstract(dimension, canonicalUnit)`.
   - Validates that the evaluated HXON `Value.Number(amount, dim)` has `dim == dimension` (rejecting `span = 30deg` for
     a `Length` field with a clear diagnostic).
   - Converts `amount` from the HXON `Context`'s canonical scale to the type's canonical SI unit using
     `context.units.get(canonicalUnit).factor`:
     - Under `Units.si()`: `context.units.get("m").factor == 1.0` -> `amount / 1.0`.
     - Under `Units.metricMm()`: `context.units.get("m").factor == 1000.0` -> `amount / 1000.0` (so `14mm` in HXON
       evaluates to `14.0` in `metricMm()` and binds to `Length.m(0.014)`!).
     - If `canonicalUnit` is missing from `context`, binding fails explicitly rather than guessing a scale factor.
3. **`Hxon.encode<T>()`:**
   - Formats `QuantityAbstract` fields with the context's canonical suffix (or preferred display suffix from the schema /
     context), multiplying back by `context.units.get(canonicalUnit).factor` so `Length.mm(14)` encodes as `14mm` under
     `Units.metricMm()` and `0.014m` under `Units.si()`.
4. **`JsonSchema.of<T>()` and `ServiceDispatch` (`std.wire` / `std.rpc`):**
   - Automatically includes `x-dimension`, `x-unit`, and `minimum`/`maximum` (from `@:Range`) in generated JSON Schemas
     for RPC and MCP tool interfaces.

## Phased implementation plan

### Phase 1: `std.units` zero-overhead abstracts + `Units.hx` alignment (library only)

**Scope:** Zero compiler changes; works immediately on HashLink, Wasm32, and Wasm GC.

1. Extend `packages/expression/src/Units.hx` with `POWER` (`W`, `mW`, `kW`, `MW`), `rpm` (`Math.PI / 30.0` on
   `ANGULAR_VELOCITY`), `rev` (`2 * Math.PI` on `ANGLE`), `ns`/`min` on `TIME`, `mg` on `MASS`, `mN` on `FORCE`,
   `mNm`/`Nmm` on `TORQUE`, `GPa` on `PRESSURE`, and `km` on `LENGTH`, plus matching constructors (`Units.power(...)`).
2. Add `stdlib/std/units/` with the core `abstract(Float)` types (`Length`, `Area`, `Volume`, `Angle`, `Time`,
   `Frequency`, `Mass`, `Force`, `Torque`, `Power`, `Pressure`, `LinearVelocity`, `AngularVelocity`,
   `LinearAcceleration`, `AngularAcceleration`, `RotationalStiffness`, `LinearStiffness`, `RotationalDamping`,
   `LinearDamping`), factory methods (`Length.mm(14)`, `Power.w(400)`, `Angle.deg(30)`, `Torque.nm(1.27)`), explicit
   accessors (`.inMm()`, `.inDeg()`, ...), typed `@:op` dimensional algebra, `Equatable`/`Hashable`/`Comparable`/`Display`,
   and explicit `Time.toDuration()` bridge to `std.time.Duration`.
3. Add cross-target tests (HL, Wasm32, Wasm GC) including zero-allocation censuses on `Array<Length>` and arithmetic
   loops, plus negative compile-error tests confirming `Length + Angle` and `Float -> Length` are rejected.

### Phase 2: Suffixed numeric literals (`14mm`, `400W`) and `unit` declarations (compiler + formatter + LSP)

**Scope:** Lexer, parser, typer, constant evaluator, formatter, and LSP semantic tokens. No backend IR changes required
because every unit literal folds to a `Float` constant typed as its quantity abstract before IR generation.

1. **Syntax (`Lexer.hx`, `Token.hx`, `Parser.hx`, `Ast.hx`):**
   - Add `TokenKind.QuantityLiteral` (or decimal literal with attached suffix slice) using the exact exponent rule from
     `packages/document/src/Parser.hx:418`.
   - Parse `unit <suffix> = <expr>;` members inside `abstract` declarations (reject on classes/structs/enums/non-`Float`
     abstracts).
   - Update `compiler.formatter.Formatter` to emit quantity literals verbatim without inserted whitespace.
2. **Typing & constant folding (`DeclarationIndex`, `BodyTyper`, `ConstantEvaluator`, `AnnotationTyping`):**
   - Validate `unit` factors as positive finite compile-time `Float` constants and record them in the abstract's
     declaration table.
   - Resolve `QuantityLiteral(spelling, suffix)` against in-scope `abstract(Float)` types, folding `parsed * factor` to
     a compile-time constant of that abstract type; report unknown or ambiguous suffixes with fix-it diagnostics.
   - Allow `abstract(Float)` fields and quantity-literal arguments in `@:annotation` structs (`@:Range(min: 6mm, max: 60mm)`)
     and validate field-type compatibility where `@:Range<T>` is parameterized.
3. **Tooling & tests:**
   - Update LSP hover/completion/semantic-tokens so hovering `14mm` shows `Length (0.014 m)`.
   - Preserve stock-Haxe compatibility in `src/` (compiler sources do not use suffixed literals, so `test-type-check-all.sh`
     stays green).
   - Add parser, typer, formatter, annotation, and negative ambiguity/mismatch tests across all three backends.

### Phase 3: `typeInfo<T>()` metadata + HXON schema & JSON Schema integration

**Scope:** `TypeInfoGenerator`, `stdlib/runtime/TypeInfo.hx`, `packages/schema/`, and `JsonSchemaGenerator`.

1. **Compiler descriptor emission (`TypeInfoGenerator` + `stdlib/runtime/TypeInfo.hx`):**
   - Emit `quantity: { dimension, canonicalUnit }` in the `TypeInfo` table for every `abstract(Float)` declaring
     `unit` members (with canonical unit inferred from factor `1.0` and dimension from `DIMENSION` or declared
     `dimension` clause).
   - Encode quantity-typed `@:annotation` arguments and field defaults using existing exact 64-bit `FloatBits` cells
     with the abstract type name.
2. **HXON (`packages/schema/src/Schema.hx`, `Hxon.hx`, `Binding.hx`):**
   - Update `Schema.derive<T>()` to emit `"quantity:" + quantity.dimension` automatically for `std.units` fields.
   - Update `Hxon.bind<T>()` to validate dimensions and apply the explicit `Context` <-> SI scale conversion, making
     `Units.metricMm()` and `Units.si()` both bind safely into `Length`/`Area`/`Volume` fields.
   - Update `Hxon.encode<T>()` to format quantities in the target context's unit suffix.
3. **JSON Schema & cleanup:**
   - Emit dimension, canonical unit, and `@:Range` bounds in `std.wire.JsonSchema.of<T>()`.
   - Port existing domain structs (e.g., `spatialkit`, `machinekit`, `robotkit`) to `std.units`, deleting redundant
     local unit abstracts and `@:Quantity` annotations in the same migration.

## Trade-offs and non-goals

- **Closed engineering algebra vs. general dimensional type parameters (`Quantity<L, M, T, ...>`).** Haxeon does not
  have const generics or type-level integer arithmetic. A curated set of ~19 concrete `abstract(Float)` types gives
  concise type names in diagnostics (`Expected Torque, found Force`), fast compilation, clean `typeInfo<T>()` names,
  and full support for `Flat`/`Portable` structs and FFI. Rare derived dimensions (e.g., thermal conductivity) can be
  defined in domain packages using the exact same `abstract(Float)` + `unit` mechanism.
- **Single SI canonical storage vs. unit-indexed types (`Millimetres` vs `Metres`).** Encoding the display unit in the
  static type splits ecosystems (`cadkit` returning `Millimetres` while `simkit` takes `Metres`) and forces casts across
  every package boundary. Canonical SI storage keeps one `Length` type everywhere while still allowing `14mm` literals
  and exact `mm` conversion at HXON/UI boundaries. The small trade-off is binary floating-point rounding on decimal
  sub-units (`14mm` stores `0.014`, where `0.014 * 1000.0 == 14.0` holds in IEEE-754 `Float64`, and `approxEqual` handles
  multi-step sums).
- **No runtime unit tags on `std.units` types.** Storing `{amount: Float, unit: Unit}` doubles memory footprint, breaks
  packed `Float64` array and native span layouts, and turns compile errors into runtime exceptions. `std.schema.Quantity`
  remains strictly for untyped/dynamic HXON document inspection.
- **No affine temperature scales (`°C`, `°F`) in linear `unit` factors.** Linear scale factors (`value * factor`) cannot
  represent zero-offset scales (`°C + 273.15`) without conflating absolute temperature (`20°C`) and temperature
  difference (`20K`). If temperature is added later, `Temperature` (absolute Kelvin) and `TemperatureDelta` should be
  distinct types with explicit `Temperature.celsius(20)` constructors rather than linear `unit` suffixes.
- **No replacement of `std.time.Duration`.** `Duration` enforces non-negativity and a `forever` (`-1.0`) sentinel for OS
  timeouts (`TcpStream`, `Command`, `FileLock`). Physical `Time` is signed (negative time offsets are normal in
  trajectories and control laws). The two stay distinct with an explicit checked conversion.
- **No implicit `Float` <-> quantity coercion and no macros.** Explicit construction and lexical `unit` resolution keep
  all conversions visible, predictable, and uniform across HashLink, Wasm32, and Wasm GC.
