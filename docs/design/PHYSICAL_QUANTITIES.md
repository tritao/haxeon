# Physical quantities and unit literals

Status: Phase 1 implemented (`std.units` + `std.expression.Units` alignment); Phases 2–3 proposed (2026-12-26). First-class physical quantity types (`Length`, `Angle`, `Area`, `Volume`, `Time`, `Frequency`, `Mass`, `Force`, `Torque`, `Power`, `Pressure`, `Speed`, `AngularVelocity`, `Voltage`, `Current`, `Stiffness`, ...) and suffixed numeric literals (`14mm`, `400W`, `30deg`, `1.27Nm`) backed in Phase 2 by a lean compile-time 8-int dimension vector `(L, M, T, I, Θ, N, J, Angle)` and shared across Haxeon source code, `typeInfo<T>()` descriptors, and HXON documents (`std.expression` / `std.schema`).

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

abstract Length(Float) {
	public static inline final DIMENSION:String = "length";

	inline function new(metres:Float)
		this = metres;

	public static inline function m(value:Float):Length return new Length(value);
	public static inline function mm(value:Float):Length return new Length(value * 1e-3);
	public static inline function cm(value:Float):Length return new Length(value * 1e-2);
	public static inline function um(value:Float):Length return new Length(value * 1e-6);
	public static inline function km(value:Float):Length return new Length(value * 1e3);
	public static inline function inches(value:Float):Length return new Length(value * 0.0254);
	public static inline function feet(value:Float):Length return new Length(value * 0.3048);

	public inline function toM():Float return this;
	public inline function toMm():Float return this * 1e3;
	public inline function toCm():Float return this * 1e2;
	public inline function toUm():Float return this * 1e6;
	public inline function toKm():Float return this * 1e-3;
	public inline function toInches():Float return this / 0.0254;
	public inline function toFeet():Float return this / 0.3048;

	public inline function abs():Length return new Length(this.abs());
	public inline function min(other:Length):Length return new Length(this.min(other.toM()));
	public inline function max(other:Length):Length return new Length(this.max(other.toM()));
	public inline function clamp(lo:Length, hi:Length):Length return new Length(this.clamp(lo.toM(), hi.toM()));
	public inline function approxEqual(other:Length, tolerance:Length):Bool
		return (this - other.toM()).abs() <= tolerance.toM();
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
  literal (`14mm`), a named unit factory (`Length.mm(x)`), or a named accessor (`bore.toMm()`).
- **One canonical SI base per dimension.** Storing every `Length` in metres (`m`) and every `Angle` in radians (`rad`)
  means CAD (`mm`), kinematics (`m`, `rad`), and motor sizing (`W`, `Nm`, `rad/s`) share one type with zero conversion
  glue at package boundaries and compile-time folding of all unit literals (`14mm` lowers to the constant `0.014` in IR).
- **Exact `Equatable`/`Hashable`/`Comparable` + explicit tolerance.** Plain `abstract(Float)` types without custom
  `@:op(A == B)` automatically inherit `Equatable`, `Hashable`, and `Comparable` from `Float` (so `==`, `!=`,
  `Map<Length, V>`, `Comparison.sort`, and `struct Foo implements Hashable` all work out of the box), while rejecting
  cross-dimension `==` at compile time. Engineering comparisons that account for unit conversion rounding use
  `a.approxEqual(b, Length.um(1))`.
- **Formatting.** `toString()` formats using the canonical unit suffix (e.g., `0.014m`, `1.27Nm`) in interpolation
  and string concatenation (migrating to `Display`/`Formatter` when [TEXT_FORMATTING.md](TEXT_FORMATTING.md) lands);
  domain UIs format in user-selected display units explicitly (e.g., `Numbers.fixed(bore.toMm(), 2) + "mm"`).

### Core quantity catalogue and alignment with `std.expression.Units`

The core `std.units` catalogue matches `std.expression.Units` (`packages/expression/src/Units.hx`) 1:1 in dimension
names, suffixes, and scale factors, extending `Units.hx` with `POWER` (`W`, `mW`, `kW`, `MW`), `VOLTAGE` (`V`, `mV`,
`kV`), `CURRENT` (`A`, `mA`, `uA`), `rpm`, `rev`, `mNm`/`Nmm`, `N_mm`, `GPa`, `mN`, `mg`, `ns`/`min`, and `km` so
both systems share one authoritative table:

| Haxeon type (`std.units`) | HXON dimension (`Units.*`) | Canonical SI unit | Dimension vector `(L,M,T,I,Θ,N,J,Angle)` | Standard unit suffixes |
|---|---|---|---|---|
| `Length` | `"length"` | `m` | `(1, 0, 0, 0, 0, 0, 0, 0)` | `m`, `cm`, `mm`, `um`, `km`, `in`, `ft` |
| `Area` | `"area"` | `m2` | `(2, 0, 0, 0, 0, 0, 0, 0)` | `m2`, `cm2`, `mm2`, `in2`, `ft2` |
| `Volume` | `"volume"` | `m3` | `(3, 0, 0, 0, 0, 0, 0, 0)` | `m3`, `cm3`, `mm3`, `in3`, `ft3` |
| `Angle` | `"angle"` | `rad` | `(0, 0, 0, 0, 0, 0, 0, 1)` | `rad`, `mrad`, `deg`, `rev` |
| `Time` | `"time"` | `s` | `(0, 0, 1, 0, 0, 0, 0, 0)` | `s`, `ms`, `us`, `ns`, `min` |
| `Frequency` | `"frequency"` | `Hz` | `(0, 0, -1, 0, 0, 0, 0, 0)` | `Hz`, `kHz`, `MHz` |
| `Mass` | `"mass"` | `kg` | `(0, 1, 0, 0, 0, 0, 0, 0)` | `kg`, `g`, `mg` |
| `Force` | `"force"` | `N` | `(1, 1, -2, 0, 0, 0, 0, 0)` | `N`, `mN`, `kN` |
| `Torque` | `"torque"` | `Nm` | `(2, 1, -2, 0, 0, 0, 0, 0)` | `Nm`, `mNm`, `Nmm` |
| `Power` | `"power"` | `W` | `(2, 1, -3, 0, 0, 0, 0, 0)` | `W`, `mW`, `kW`, `MW` |
| `Pressure` | `"pressure"` | `Pa` | `(-1, 1, -2, 0, 0, 0, 0, 0)` | `Pa`, `kPa`, `MPa`, `GPa`, `bar` |
| `Speed` | `"linear_velocity"` | `m_s` | `(1, 0, -1, 0, 0, 0, 0, 0)` | `m_s`, `mm_s` |
| `AngularVelocity` | `"angular_velocity"` | `rad_s` | `(0, 0, -1, 0, 0, 0, 0, 1)` | `rad_s`, `deg_s`, `rpm` |
| `Voltage` | `"voltage"` | `V` | `(2, 1, -3, -1, 0, 0, 0, 0)` | `V`, `mV`, `kV` |
| `Current` | `"current"` | `A` | `(0, 0, 0, 1, 0, 0, 0, 0)` | `A`, `mA`, `uA` |
| `Stiffness` | `"stiffness"` | `N_m` | `(0, 1, -2, 0, 0, 0, 0, 0)` | `N_m`, `N_mm`, `Nm_rad` |

**Note on `in`:** `in` is a keyword in Haxeon (`for (x in xs)`), so `Length.inches(x)` is used for the factory method
in Phase 1, while `1.5in` is unambiguous as a suffixed numeric literal in Phase 2 because a numeric literal is never
followed immediately by the keyword `in` with zero whitespace.

**Note on `Units.metricMm()`:** CAD/BIM HXON documents often evaluate in `Units.metricMm()`, where canonical `length` is
`1mm` (`factor = 1.0`), `area` is `1mm2`, and `volume` is `1mm3` so authored dimensions avoid `0.014` decimal noise.
Because every `std.units` type stores canonical SI (`m`, `m2`, `m3`), `Hxon.bind` and `Hxon.encode` multiply/divide by
the explicit ratio between the context's unit for `Length`'s canonical suffix (`context.units.get("m").factor`: `1000.0`
in `metricMm()`, `1.0` in `si()`) and `1.0`. A document evaluated with `Units.metricMm()` therefore binds `14mm` to
`Length.m(0.014)` (`14mm`), never `Length.m(14.0)`.

### Compile-time dimensional safety

#### Phase 1: Library-only typed `@:op` algebra (implemented)

In Phase 1, dimensional safety is enforced purely in the standard library via typed `@:op` overloads on zero-overhead
`abstract(Float)` types — zero compiler changes, zero runtime dimension strings, and zero solver overhead:

1. **Same-dimension operations** (every quantity `Q`):
   - `Q + Q -> Q`, `Q - Q -> Q`, `-Q -> Q`
   - `Q * Float -> Q`, `Float * Q -> Q`, `Q / Float -> Q` (accepting `Int` via widening)
   - `Q / Q -> Float` (dimensionless ratio, e.g. `Length.mm(14) / Length.mm(7) == 2.0`)
   - `Q == Q`, `Q != Q`, `Q < Q`, `Q <= Q`, `Q > Q`, `Q >= Q` -> `Bool`
   - Adding or comparing mismatched dimensions (`Length + Angle`, `Power == Torque`, `Length + 5.0`) is a compile error.
2. **Closed cross-dimension engineering algebra:**
   - Geometry:
     - `Length * Length -> Area`, `Area / Length -> Length`, `Area.sqrt():Length`
     - `Area * Length -> Volume`, `Length * Area -> Volume`, `Volume / Area -> Length`, `Volume / Length -> Area`
   - Mechanics, actuation, and structures:
     - `Force * Length -> Torque`, `Length * Force -> Torque`, `Torque / Length -> Force`, `Torque / Force -> Length`
     - `Torque * AngularVelocity -> Power`, `AngularVelocity * Torque -> Power`, `Power / AngularVelocity -> Torque`, `Power / Torque -> AngularVelocity`
     - `Force * Speed -> Power`, `Speed * Force -> Power`, `Power / Speed -> Force`, `Power / Force -> Speed`
     - `Force / Area -> Pressure`, `Pressure * Area -> Force`, `Area * Pressure -> Force`, `Force / Pressure -> Area`
     - `Force / Length -> Stiffness`, `Stiffness * Length -> Force`, `Length * Stiffness -> Force`, `Force / Stiffness -> Length`
   - Kinematics and timing:
     - `Length / Time -> Speed`, `Speed * Time -> Length`, `Time * Speed -> Length`, `Length / Speed -> Time`
     - `Angle / Time -> AngularVelocity`, `AngularVelocity * Time -> Angle`, `Time * AngularVelocity -> Angle`, `Angle / AngularVelocity -> Time`
     - `Time * Frequency -> Float`, `Frequency * Time -> Float`, `Time.frequency():Frequency`, `Frequency.period():Time`
   - Electrical:
     - `Voltage * Current -> Power`, `Current * Voltage -> Power`, `Power / Voltage -> Current`, `Power / Current -> Voltage`
   - Trigonometry on `Angle`: `angle.sin()`, `angle.cos()`, `angle.tan()`, `Angle.asin(x)`, `Angle.acos(x)`, `Angle.atan(x)`, `Angle.atan2(y, x)` — making degree/radian confusion impossible at trig call sites.

#### Phase 2: Lean built-in 8-int compile-time dimension vector (F#-lite)

Closed pairwise `@:op` tables cover everyday engineering formulas, but FEM, beam mechanics, robotics dynamics, and
motion planning routinely pass through intermediate dimensions such as second moment of area (`mm^4`, `L^4`), mass
moment of inertia (`kg*m^2`, `M*L^2`), linear spring rate (`N/mm`, `M*T^-2`), jerk (`mm/s^3`, `L*T^-3`), or dynamic
viscosity (`Pa*s`, `L^-1*M*T^-1`).

Rather than adding general const generics or type-level arithmetic to Haxeon, Phase 2 backs `std.units` in the compiler
with a **lean built-in 8-int compile-time dimension vector** (`Int8` × 8 = 64 bits, erased completely to `Float64`
before IR generation):

```
Dim = (L, M, T, I, Θ, N, J, Angle)
```

where the eight signed integer exponents represent the 7 SI base dimensions plus plane angle:

- `L`: length (`m`)
- `M`: mass (`kg`)
- `T`: time (`s`)
- `I`: electric current (`A`)
- `Θ`: thermodynamic temperature interval (`K`)
- `N`: amount of substance (`mol`)
- `J`: luminous intensity (`cd`)
- `Angle`: plane angle (`rad`) — tracked independently from dimensionless scalars so `Angle` never silently unifies
  with `Float`, and `AngularVelocity = (0, 0, -1, 0, 0, 0, 0, 1)` stays distinct from `Frequency = (0, 0, -1, 0, 0, 0, 0, 0)`.

**F#-lite dimensional algebra rules (compile-time only, zero runtime cost):**

- **Addition / subtraction (`+`, `-`) and comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`):** require identical dimension
  vectors (`d1 == d2`); result has vector `d1` (or `Bool` for comparisons).
- **Negation (`-q`):** preserves vector `d`.
- **Multiplication (`*`):** adds vectors componentwise (`d1 + d2`). Bare `Float` has the zero vector
  `0 = (0, 0, 0, 0, 0, 0, 0, 0)`, so scalar multiplication falls out automatically with no special cases.
- **Division (`/`):** subtracts vectors componentwise (`d1 - d2`).
- **Square root (`sqrt`):** requires every exponent in `d` to be even; result has vector `d / 2` (so `Area.sqrt()`
  yields `Length`, and `(L^4).sqrt()` yields `Area`).
- **Zero-vector collapse:** any expression whose resulting dimension vector is `(0, 0, 0, 0, 0, 0, 0, 0)` collapses
  immediately to `Float` (so `Length / Length -> Float`, `Time * Frequency -> Float`, `Voltage / Voltage -> Float`).
- **Seamless Phase 1 -> Phase 2 upgrade (zero breaking changes):** Every Phase 1 `std.units` type (`Length`, `Angle`,
  `Area`, `Volume`, `Time`, `Frequency`, `Mass`, `Force`, `Torque`, `Power`, `Pressure`, `Speed`, `AngularVelocity`,
  `Voltage`, `Current`, `Stiffness`) keeps the exact same public name, unit factories (`Length.mm(14)`), accessors
  (`.toMm()`), methods, and `typeInfo<T>()` metadata, while becoming a named alias over its 8-int dimension vector!
  Existing Phase 1 code continues to compile unchanged, and arbitrary FEM/robotics intermediates now type-check
  automatically:

```haxe
import std.units.*;

function requiredTorque(power:Power, speed:AngularVelocity, safetyFactor:Float):Torque {
	return (power / speed) * safetyFactor;
}

// Cantilever beam tip deflection: delta = F * L^3 / (3 * E * I)
// Intermediates have vectors L^4 (I = b * h^3 / 12) and L^3 * F, collapsing cleanly to Length (L^1):
function cantileverDeflection(load:Force, span:Length, modulus:Pressure, width:Length, height:Length):Length {
	final inertia = width * height * height * height / 12.0;          // L^4 (e.g. mm^4)
	return (load * span * span * span) / (3.0 * modulus * inertia);   // L^1 == Length!
}

final t:Torque = requiredTorque(400W, 3000rpm, 1.5);   // 400 / (3000 * pi / 30) * 1.5 ≈ 1.9099 Nm
final a:Area = 14mm * 20mm;                            // 2.8e-4 m2 == 280mm2
final bad = 14mm + 30deg;                              // compile error: Cannot add Angle to Length
```

In diagnostics, any vector matching a named `std.units` alias prints its friendly name (`Length`, `Torque`, `Power`,
`Stiffness`); anonymous intermediate vectors print in canonical SI product notation (e.g., `m^4`, `kg*m^2`, `N/mm`,
`m/s^3`).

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

### Phase 1: `std.units` zero-overhead abstracts + `Units.hx` alignment (implemented)

**Scope:** Zero compiler changes; works immediately on HashLink, Wasm32, and Wasm GC.

1. Extend `packages/expression/src/Units.hx` with `POWER` (`W`, `mW`, `kW`, `MW`), `VOLTAGE` (`V`, `mV`, `kV`),
   `CURRENT` (`A`, `mA`, `uA`), `rpm` (`Math.PI / 30.0` on `ANGULAR_VELOCITY`), `rev` (`2 * Math.PI` on `ANGLE`),
   `ns`/`min` on `TIME`, `mg` on `MASS`, `mN` on `FORCE`, `mNm`/`Nmm` on `TORQUE`, `GPa` on `PRESSURE`, `N_mm` on
   `STIFFNESS`, and `km` on `LENGTH`, plus matching constructors (`Units.power`, `Units.voltage`, `Units.current`).
2. Add `stdlib/std/units/` with the 16 core `abstract(Float)` types (`Length`, `Area`, `Volume`, `Angle`, `Time`,
   `Frequency`, `Mass`, `Force`, `Torque`, `Power`, `Pressure`, `Speed`, `AngularVelocity`, `Voltage`, `Current`,
   `Stiffness`), factory methods (`Length.mm(14)`, `Length.inches(1)`, `Power.watts(400)`, `Power.kw(1.5)`,
   `Angle.deg(90)`, `Torque.nm(1.27)`, `AngularVelocity.rpm(3000)`, `Pressure.mpa(250)`), explicit accessors
   (`.toMm()`, `.toM()`, `.toDeg()`, `.toRad()`, ...), typed `@:op` dimensional algebra, `approxEqual`, automatic
   `Equatable`/`Hashable`/`Comparable`/`Flat`/`Portable` conformance, and explicit `Time.toDuration()` /
   `Time.fromDuration()` bridge to `std.time.Duration`.
3. Add cross-target tests (`UnitsMain` on HL, Wasm32, and Wasm GC, plus `packages/expression/tests/src/UnitsTests.hx`),
   including negative compile-error tests confirming `Length + Angle`, `Length == Angle`, and `Float <-> Length` are
   rejected.

### Phase 2: 8-int dimension vector, suffixed numeric literals (`14mm`, `400W`), and `unit` declarations (compiler + formatter + LSP)

**Scope:** Lexer, parser, typer, 8-int compile-time dimension algebra, constant evaluator, formatter, and LSP semantic
tokens. No backend IR changes required because every dimensional quantity erases to `Float64` and every unit literal
folds to a `Float` constant before IR generation.

1. **8-int compile-time dimension vector (`CompilerType.TQuantity(dims)`):**
   - Represent dimensional types inside the typer as a compact 8-int vector `(L, M, T, I, Θ, N, J, Angle)` (`Int8` × 8)
     erased to `Float` during IR lowering (`sizeof == 8`, `alignof == 8`, unboxed `Null<Q>`, `Flat`/`Portable`).
   - Implement F#-lite algebra in `ExpressionTyper`: `+`/`-`/comparisons require equal vectors, `*` adds vectors, `/`
     subtracts vectors, `sqrt` halves even exponents (rejecting odd exponents at compile time), and the zero vector
     `(0,0,0,0,0,0,0,0)` collapses directly to `Float`.
   - Map all Phase 1 `std.units` types (`Length`, `Angle`, `Area`, `Volume`, `Time`, `Frequency`, `Mass`, `Force`,
     `Torque`, `Power`, `Pressure`, `Speed`, `AngularVelocity`, `Voltage`, `Current`, `Stiffness`) to named aliases
     over their canonical 8-int vectors so Phase 1 callers upgrade with zero breaking changes while immediately gaining
     arbitrary FEM/robotics intermediates (`mm^4`, `kg*m^2`, `N/mm`, `mm/s^3`).
2. **Syntax (`Lexer.hx`, `Token.hx`, `Parser.hx`, `Ast.hx`):**
   - Add `TokenKind.QuantityLiteral` (or decimal literal with attached suffix slice) using the exact exponent rule from
     `packages/document/src/Parser.hx:418`.
   - Parse `unit <suffix> = <expr>;` members inside quantity/abstract declarations (reject on classes/structs/enums/non-`Float`
     abstracts).
   - Update `compiler.formatter.Formatter` to emit quantity literals verbatim without inserted whitespace.
3. **Typing & constant folding (`DeclarationIndex`, `BodyTyper`, `ConstantEvaluator`, `AnnotationTyping`):**
   - Validate `unit` factors as positive finite compile-time `Float` constants and record them in the declaration table.
   - Resolve `QuantityLiteral(spelling, suffix)` against in-scope unit declarations, folding `parsed * factor` to
     a compile-time constant of that dimensional type; report unknown or ambiguous suffixes with fix-it diagnostics.
   - Allow quantity fields and quantity-literal arguments in `@:annotation` structs (`@:Range(min: 6mm, max: 60mm)`)
     and validate field-type compatibility where `@:Range<T>` is parameterized.
4. **Tooling & tests:**
   - Update LSP hover/completion/semantic-tokens so hovering `14mm` shows `Length (0.014 m)` and hovering anonymous
     intermediates shows canonical SI exponents (e.g. `Quantity<m^4>`).
   - Preserve stock-Haxe compatibility in `src/` (compiler sources do not use suffixed literals, so `test-type-check-all.sh`
     stays green).
   - Add parser, typer, 8-int dimension algebra, formatter, annotation, and negative ambiguity/mismatch tests across all
     three backends.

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

- **Lean 8-int built-in dimension vector vs. general const generics (`Quantity<L, M, T, ...>`).** Adding full const
  generics and type-level integer arithmetic to Haxeon would carry high type-system complexity for a single use case.
  Conversely, a permanently closed set of pairwise `@:op` abstracts cannot express intermediate FEM/robotics dimensions
  such as `mm^4` (second moment of area), `kg*m^2` (moment of inertia), or `mm/s^3` (jerk). Phase 1 ships the clean
  public `std.units` named types immediately with zero compiler changes; Phase 2 backs those exact same named aliases
  with a lean, compiler-internal 8-int vector `(L, M, T, I, Θ, N, J, Angle)` (64 bits, F#-lite vector add/subtract/halve
  and zero-vector collapse to `Float`). That gives full arbitrary dimensional algebra, concise named diagnostics
  (`Expected Torque, found Force`), zero breaking changes for Phase 1 code, and zero runtime overhead across HashLink,
  Wasm32, and Wasm GC.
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
