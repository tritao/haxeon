# Physical quantities and unit literals

Status: Phase 1 (`std.units` + `std.expression.Units` alignment), Track H5a (suffixed unit literals, `unit`
declarations, `typeInfo<T>()` quantity metadata, `Schema.derive<T>()`, and `Hxon.bind<T>()`/`Hxon.encode<T>()` scale
conversion), Track H5b (sparse user-declared `dimension`s, concrete F#-lite compile-time dimensional algebra, `Energy`,
`RotationalStiffness`, and `Torque` `Angle^-1`), and Track H5c (`JsonSchema.of<T>()` / `ServiceDispatch` quantity
metadata + `@:Range` bounds, and LSP hover, semantic tokens, and diagnostics for physical quantities) implemented
(2026-12-26); downstream domain package ports tracked separately. First-class physical quantity types (`Length`, `Angle`, `Area`, `Volume`, `Time`,
`Frequency`, `Mass`, `Force`, `Torque`, `Energy`, `Power`, `Pressure`, `Speed`, `AngularVelocity`, `Voltage`, `Current`,
`Stiffness`, `RotationalStiffness`, ...) and suffixed numeric literals (`14mm`, `400W`, `30deg`, `1.27Nm`) backed in
H5b by **sparse user-declared base dimensions** (`dimension Length;`, `dimension Mass;`, ..., `dimension Angle;`, plus
domain bases such as `dimension Pixel;`, `dimension Step;`, `dimension Byte;`, `dimension Currency;`) shared across
Haxeon source code, `typeInfo<T>()` descriptors, and HXON documents (`std.expression` / `std.schema`).

Follows the four rules in [LANGUAGE_ROADMAP.md](LANGUAGE_ROADMAP.md):

- **Capabilities are declared through types.** Quantities are nominal `abstract(Float)` value types with declared
  `unit` factors and user-declared `dimension` bases; the compiler knows general mechanisms, never a hardcoded SI unit
  table or standard library.
- **Narrow, typed, declarative.** Every unit literal resolves and folds at compile time across HashLink, Wasm32, and
  Wasm GC, with no macros, no polymorphic unit-variable solver, and no dynamic reflection.
- **No compatibility layers.** Once `std.units`, unit literals, and `typeInfo<T>()` quantity metadata land, domain
  packages port to them and remove hand-rolled `Millimetres`/`Radians` abstracts and manual `@:Quantity("length", "mm")`
  field annotations.
- **No mechanism whose failure is silent.** No implicit conversion between `Float` and any quantity, no implicit
  cross-dimension arithmetic, no conflation of `Torque` (`N·m/rad`) with `Energy` (`J = N·m`), and no silent scale
  reinterpretation at HXON or FFI boundaries.

## Today

Engineering, CAD, robotics, and simulation code in Haxeon faces three recurring gaps:

1. **Raw `Float` loses dimension and scale.** Passing `width:Float` or `angle:Float` silently mixes millimetres with
   metres, degrees with radians, and newtons with newton-metres. Codebases work around this by defining local
   `abstract Millimetres(Float)` or `abstract Radians(Float)` types that do not compose across packages and repeat
   boilerplate arithmetic operators.
2. **HXON already has suffixed unit literals, but Haxeon source did not.** `std.document.Parser`
   (`packages/document/src/Parser.hx`) parses `14mm`, `30deg`, `1.27Nm`, and `50Hz` as
   `Expression.Decimal(spelling, suffix)`, and `std.expression.Units` (`packages/expression/src/Units.hx`) evaluates
   them with dimension checking. Track H5a brings the exact same suffixed literal grammar and declarative `unit`
   members to Haxeon source, including `@:Range(min: 6mm, max: 60mm)` on `struct` fields.
3. **`typeInfo<T>()` and `Schema.derive<T>()` previously erased quantity dimensions.** `stdlib/runtime/TypeInfo.hx`
   exposed a scalar abstract solely as `abstract:pkg.Type` with `representation: Float`, forcing `Schema.derive<T>()`
   to unwrap to bare `Float` and `Hxon.bind<T>()` to unwrap `{"amount": n, "dimension": d}` without checking `d` or
   reconciling context scale (`Units.metricMm()` vs SI `m`). Track H5a emits `quantity: { dimension, canonicalUnit }`
   on `TypeInfoNode` so `Schema.derive<T>()`, `Hxon.bind<T>()`, and `Hxon.encode<T>()` validate dimensions and apply
   explicit scale conversion automatically.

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
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "length";

	/** Canonical SI metre (`1 m`). */
	unit m = 1.0;
	/** Centimetre (`1e-2 m`). */
	unit cm = 1e-2;
	/** Millimetre (`1e-3 m`). */
	unit mm = 1e-3;
	/** Micrometre (`1e-6 m`). */
	unit um = 1e-6;
	/** Kilometre (`1e3 m`). */
	unit km = 1e3;
	/** International inch (`0.0254 m`). */
	unit in = 0.0254;
	/** International foot (`0.3048 m`). */
	unit ft = 0.3048;

	inline function new(metres:Float)
		this = metres;

	public static inline function m(value:Float):Length return new Length(value);
	public static inline function mm(value:Float):Length return new Length(value * 1e-3);
	...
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
names, suffixes, and scale factors. In the sparse dimensional system (H5b), **plane angle (`Angle`) is an independent
base dimension**, which resolves the classic SI conflation of torque (`N·m/rad = J/rad`) with energy (`J = N·m`), and
linear stiffness (`N/m`) with rotational stiffness (`N·m/rad`):

| Haxeon type (`std.units`) | HXON dimension (`Units.*`) | Canonical SI unit | Sparse base-dimension exponents | Standard unit suffixes |
|---|---|---|---|---|
| `Length` | `"length"` | `m` | `Length^1` | `m`, `cm`, `mm`, `um`, `km`, `in`, `ft` |
| `Area` | `"area"` | `m2` | `Length^2` | `m2`, `cm2`, `mm2`, `in2`, `ft2` |
| `Volume` | `"volume"` | `m3` | `Length^3` | `m3`, `cm3`, `mm3`, `in3`, `ft3` |
| `Angle` | `"angle"` | `rad` | `Angle^1` | `rad`, `mrad`, `deg`, `rev` |
| `Time` | `"time"` | `s` | `Time^1` | `s`, `ms`, `us`, `ns`, `min` |
| `Frequency` | `"frequency"` | `Hz` | `Time^-1` | `Hz`, `kHz`, `MHz` |
| `Mass` | `"mass"` | `kg` | `Mass^1` | `kg`, `g`, `mg` |
| `Force` | `"force"` | `N` | `Length^1 * Mass^1 * Time^-2` | `N`, `mN`, `kN` |
| `Energy` | `"energy"` | `J` | `Length^2 * Mass^1 * Time^-2` | `J`, `mJ`, `kJ`, `MJ`, `Wh`, `kWh` |
| `Torque` | `"torque"` | `Nm` (`N·m/rad`) | `Length^2 * Mass^1 * Time^-2 * Angle^-1` | `Nm`, `mNm`, `Nmm` |
| `Power` | `"power"` | `W` | `Length^2 * Mass^1 * Time^-3` | `W`, `mW`, `kW`, `MW` |
| `Pressure` | `"pressure"` | `Pa` | `Length^-1 * Mass^1 * Time^-2` | `Pa`, `kPa`, `MPa`, `GPa`, `bar` |
| `Speed` | `"linear_velocity"` | `m_s` | `Length^1 * Time^-1` | `m_s`, `mm_s` |
| `AngularVelocity` | `"angular_velocity"` | `rad_s` | `Time^-1 * Angle^1` | `rad_s`, `deg_s`, `rpm` |
| `Voltage` | `"voltage"` | `V` | `Length^2 * Mass^1 * Time^-3 * Current^-1` | `V`, `mV`, `kV` |
| `Current` | `"current"` | `A` | `Current^1` | `A`, `mA`, `uA` |
| `Stiffness` | `"stiffness"` | `N_m` | `Mass^1 * Time^-2` | `N_m`, `N_mm` |
| `RotationalStiffness` | `"rotational_stiffness"` | `Nm_rad` | `Length^2 * Mass^1 * Time^-2 * Angle^-2` | `Nm_rad` |

#### Why `Torque` carries `Angle^-1` (SI `Torque` vs `Energy` physics invariant)

In textbook SI, radians are treated as dimensionless, causing `Torque` (`N·m/rad`) and `Energy` (`J = N·m`) to share
the same dimension vector `L^2 M T^-2` — a classic source of silent physics bugs. Because Haxeon tracks `Angle` as an
explicit base dimension (`dimension Angle;`), `Torque` has dimension `Length^2 * Mass * Time^-2 * Angle^-1` (`J/rad`,
i.e., `N·m/rad`), giving exact physical consistency across every mechanical equation:

- **`Torque * AngularVelocity == Power`**:
  `(L^2 * M * T^-2 * Angle^-1) * (Angle * T^-1) = L^2 * M * T^-3 = Power` (`W`).
- **`Torque * Angle == Energy`**:
  `(L^2 * M * T^-2 * Angle^-1) * Angle = L^2 * M * T^-2 = Energy` (`J`).
- **`Torque != Energy`**:
  Adding or comparing a torque (`1.27Nm`) and an energy (`1.27J`) is a compile-time dimensional error.
- **`Torque / Angle == RotationalStiffness`**:
  `(L^2 * M * T^-2 * Angle^-1) / Angle = L^2 * M * T^-2 * Angle^-2` (`Nm/rad`), cleanly distinct from linear
  `Stiffness = Force / Length = M * T^-2` (`N/m`).
- **`Force * Length == Energy`**, while **lever-arm torque uses explicit `Torque.fromLever(force, arm)`**:
  Work along a displacement (`F · dx`) produces `Energy` (`L^2 * M * T^-2`). A moment arm (`r × F`, i.e., `dE / dθ`
  where `arm` is the perpendicular radius in `m/rad`) converts explicitly via `Torque.fromLever(force, arm)` so the
  compiler never silently conflates linear work with rotational torque. *(Note: Phase 1 / H5a keeps the existing
  `@:op` overloads intact for backwards compatibility until H5b introduces `Energy`, `RotationalStiffness`, and
  `Torque.fromLever(force, arm)` together with sparse dimension algebra.)*

**Note on `in`:** `in` is a keyword in Haxeon (`for (x in xs)`), so `Length.inches(x)` is used for the factory method,
while `unit in = 0.0254;` is accepted inside `abstract(Float)` declarations and `1.5in` is unambiguous as a suffixed
numeric literal because a numeric literal is never followed immediately by the keyword `in` with zero whitespace.

**Note on `Units.metricMm()`:** CAD/BIM HXON documents often evaluate in `Units.metricMm()`, where canonical `length` is
`1mm` (`factor = 1.0`), `area` is `1mm2`, and `volume` is `1mm3` so authored dimensions avoid `0.014` decimal noise.
Because every `std.units` type stores canonical SI (`m`, `m2`, `m3`), `Hxon.bind` and `Hxon.encode` divide/multiply by
the explicit ratio `context.units.get(canonicalUnit).factor` (`1000.0` for `"m"` in `metricMm()`, `1.0` in `si()`). A
document evaluated with `Units.metricMm()` therefore binds `14mm` to `Length.m(0.014)` (`14mm`), never `Length.m(14.0)`.

### Compile-time dimensional safety

#### Phase 1 & H5a: Nominal `abstract(Float)` with typed `@:op` algebra + declarative `unit` literals

In Phase 1 and H5a, dimensional safety is enforced through nominal zero-overhead `abstract(Float)` types with typed
`@:op` overloads, declarative `unit <suffix> = <const_expr>;` members, and compile-time folded suffixed literals:

1. **Same-dimension operations** (every quantity `Q`):
   - `Q + Q -> Q`, `Q - Q -> Q`, `-Q -> Q`
   - `Q * Float -> Q`, `Float * Q -> Q`, `Q / Float -> Q` (accepting `Int` via widening)
   - `Q / Q -> Float` (dimensionless ratio, e.g. `14mm / 7mm == 2.0`)
   - `Q == Q`, `Q != Q`, `Q < Q`, `Q <= Q`, `Q > Q`, `Q >= Q` -> `Bool`
   - Adding or comparing mismatched dimensions (`14mm + 30deg`, `400W == 1.27Nm`, `14mm + 5.0`) is a compile error.
2. **Closed cross-dimension engineering algebra** (Geometry, Mechanics, Kinematics, Electrical, and `Angle` trig).

#### Track H5b: Sparse user-declared base dimensions (F#-lite, zero SI hardcoding)

Closed pairwise `@:op` tables cover everyday engineering formulas, but FEM, beam mechanics, robotics dynamics, motion
planning, graphics, and domain packages routinely pass through intermediate dimensions such as second moment of area
(`mm^4`, `Length^4`), mass moment of inertia (`kg*m^2`, `Mass * Length^2`), jerk (`mm/s^3`, `Length * Time^-3`), dynamic
viscosity (`Pa*s`, `Length^-1 * Mass * Time^-1`), or non-SI domain dimensions (`Pixel / Length` = DPI, `Step / Angle`
= stepper resolution, `Byte / Time` = bandwidth, `Currency / Mass` = unit material cost).

Rather than hardcoding an SI 8-int vector in the compiler or adding general const generics / a polymorphic unit-variable
constraint solver, Track H5b introduces **sparse user-declared base dimensions**:

```haxe
// In std.units.Dimensions (standard physical base dimensions — declared in library code, NOT hardcoded in the compiler!):
dimension Length;
dimension Mass;
dimension Time;
dimension Current;
dimension Temperature;
dimension Substance;
dimension Luminosity;
dimension Angle;

// In user/domain packages (first-class, identical compiler mechanism):
dimension Pixel;
dimension Step;
dimension Byte;
dimension Currency;
```

An `abstract(Float)` binds itself to a base or derived dimension expression (supporting base dimensions, other
dimensional `abstract(Float)` names, `*`, `/`, integer powers `^n`, grouping parentheses `(...)`, and dimensionless
identity `1`):

```haxe
abstract Length(Float) dimension Length { ... }
abstract Angle(Float) dimension Angle { ... }
abstract Energy(Float) dimension Length^2 * Mass * Time^-2 { ... }
abstract Torque(Float) dimension Length^2 * Mass * Time^-2 * Angle^-1 { ... }
abstract Power(Float) dimension Length^2 * Mass * Time^-3 { ... }
abstract Stiffness(Float) dimension Mass * Time^-2 { ... }
abstract RotationalStiffness(Float) dimension Torque / Angle { ... }
abstract Pixels(Float) dimension Pixel { ... }
```

**Internal typer representation (concrete F#-lite algebra, zero runtime cost):**

- Inside the typer, a dimensional quantity type is represented as a **canonical sorted sparse list of `(dimId, exp)`**
  pairs where `dimId` is the canonical nominal identity (`SymbolId`) of a `dimension` declaration and `exp:Int` is a
  non-zero signed integer exponent (entries with `exp == 0` are never stored).
- **Zero SI hardcoding in the compiler.** The compiler has no knowledge of metres, kilograms, or radians — `std.units`
  declares the SI base dimensions using the exact same `dimension` keyword available to every user package.
- **Zero polymorphic unit-variable solver.** Every expression has a concrete sparse dimension vector; there are no
  higher-kinded dimension parameters or unification solvers over unknown exponents.
- **Completely erased to `Float64` before IR generation.** `sizeof == 8`, `alignof == 8`, unboxed `Null<Q>`,
  `Flat`/`Portable`, identical across HashLink, Wasm32, and Wasm GC.

**F#-lite dimensional algebra rules (compile-time only):**

- **Addition / subtraction (`+`, `-`) and comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`):** require identical sorted
  `(dimId, exp)` lists (`d1 == d2`); result has `d1` (or `Bool` for comparisons).
- **Negation (`-q`):** preserves `d`.
- **Multiplication (`*`):** merges two sorted sparse lists by adding exponents of matching `dimId` and dropping any
  entry whose sum is `0`. Bare `Float` has the empty list `[]`, so scalar multiplication falls out automatically.
- **Division (`/`):** merges by subtracting exponents of matching `dimId` and dropping any entry whose difference is `0`.
- **Square root (`sqrt`):** requires every exponent `exp` in `d` to be even; result has `[(dimId, exp / 2), ...]`
  (so `Area.sqrt()` yields `Length`, and `(Length^4).sqrt()` yields `Area`).
- **Empty-list collapse:** any expression whose resulting sparse list is `[]` collapses immediately to `Float` (so
  `Length / Length -> Float`, `Time * Frequency -> Float`, `Voltage / Voltage -> Float`).
- **Seamless H5a -> H5b upgrade:** Every `std.units` type keeps its exact public name, `unit` declarations, factory
  methods (`Length.mm(14)`), accessors (`.toMm()`), methods, and `typeInfo<T>()` metadata while gaining arbitrary
  intermediate dimensions:

```haxe
import std.units.*;

function requiredTorque(power:Power, speed:AngularVelocity, safetyFactor:Float):Torque {
	return (power / speed) * safetyFactor; // (L^2 M T^-3) / (Angle T^-1) = L^2 M T^-2 Angle^-1 == Torque!
}

function workDone(torque:Torque, sweep:Angle):Energy {
	return torque * sweep; // (L^2 M T^-2 Angle^-1) * Angle = L^2 M T^-2 == Energy!
}

// Cantilever beam tip deflection: delta = F * L^3 / (3 * E * I)
// Intermediates have sparse vectors Length^4 (I = b * h^3 / 12) and Length^4 * Mass * Time^-2,
// collapsing cleanly to Length^1 == Length:
function cantileverDeflection(load:Force, span:Length, modulus:Pressure, width:Length, height:Length):Length {
	final inertia = width * height * height * height / 12.0;          // Length^4
	return (load * span * span * span) / (3.0 * modulus * inertia);   // Length^1 == Length!
}

final t:Torque = requiredTorque(400W, 3000rpm, 1.5);   // ≈ 1.9099 Nm
final a:Area = 14mm * 20mm;                            // 2.8e-4 m2 == 280mm2
final bad = 14mm + 30deg;                              // compile error: Cannot add Angle to Length
final alsoBad = 1.27Nm + 1.27J;                        // compile error: Cannot add Energy to Torque
```

In diagnostics, any sparse vector matching an in-scope named `abstract` prints its friendly name (`Length`, `Torque`,
`Energy`, `Power`, `Stiffness`, `RotationalStiffness`); anonymous intermediate vectors print in canonical product
notation (e.g., `Length^4`, `Mass * Length^2`, `Length * Time^-3`, `Pixel * Length^-1`).

### Unit literals and declarative `unit` members (Track H5a)

#### Lexical grammar (shared with HXON)

Haxeon's lexer (`src/compiler/syntax/Lexer.hx`) extends decimal integer and floating-point literals with an optional
immediately-adjacent ASCII unit suffix (`[A-Za-z][A-Za-z0-9_]*`), with **no intervening whitespace**:

```ebnf
quantity_literal = decimal_number unit_suffix ;
decimal_number   = digits ("." digits)? (("e" | "E") ("+" | "-")? digits)? ;
unit_suffix      = ascii_letter (ascii_letter | ascii_digit | "_")* ;
```

Four lexical rules keep Haxeon and HXON (`packages/document/src/Parser.hx:418`) byte-for-byte identical:

1. **Exponent vs suffix disambiguation.** Matching `packages/document/src/Parser.hx:418`, `e` or `E` begins a scientific
   exponent **only** when immediately followed by a digit or by `+`/`-` and a digit. Thus `1.5e3mm` is `1500` with
   suffix `mm`, whereas `5eV` is `5` with suffix `eV`.
2. **Hex/binary literals take no unit suffix.** `0xff` and `0b1010` remain plain integer literals; unit suffixes apply
   only to base-10 literals (`14mm`, `1.27Nm`, `400W`, `30deg`, `1_500mm`, `100N_mm`, `1.5in`).
3. **Zero backwards-compatibility break.** In existing Haxe and Haxeon, a decimal number immediately followed by an
   identifier with no whitespace is always a syntax error, so every existing program parses identically.
4. **Unary minus folds at compile time.** `-30deg` parses as unary negation of `30deg`, and constant evaluation folds it
   to the canonical `Angle` constant `-0.5235987755982988`.

#### Resolving suffixes without macros or hardcoded library types

To obey `LANGUAGE_ROADMAP.md`'s rule that the compiler knows general mechanisms and never library concepts, any
`abstract(Float)` may declare named unit suffixes directly inside its body using a `unit` member declaration:

```haxe
abstract Length(Float) {
	public static inline final DIMENSION:String = "length";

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

- **Placement check.** `unit` members are accepted only inside plain `abstract(Float)` bodies (rejected on classes,
  structs, interfaces, enums, enum abstracts, and non-`Float` abstracts). `in` is permitted as a suffix name in
  `unit in = 0.0254;`.
- **Constant factor check.** Each `unit <suffix> = <const_expr>;` requires a positive finite compile-time `Float`
  constant expression (supporting expressions such as `Math.PI / 180.0` for `deg`, `Math.PI / 30.0` for `rpm`,
  `2.0 * Math.PI` for `rev`, `0.0254 * 0.0254` for `in2`, `1e-3`, `0.0254`).
- **Lexical scope resolution.** When typing a `QuantityLiteral(spelling, suffix)` expression, `ExpressionTyper` resolves
  `suffix` against the `unit` declarations of all `abstract(Float)` types in scope (explicit imports, wildcard imports
  such as `import std.units.*;`, same-package and module-local declarations, and the expected contextual type):
  - **One match:** folds immediately to a `Float` constant (`parsed * factor`) typed as that abstract (zero runtime
    multiplication).
  - **Multiple matches (collision):** if the expression has a contextual expected type (including inside `Null<T>`) that
    matches one of the candidates, that candidate wins; otherwise it is a compile error listing the conflicting types
    (never a silent precedence pick).
  - **Zero matches:** clear compile error naming the unknown suffix.
- **Formatting.** `compiler.formatter.Formatter` (`FormatScanner`, `TokenRoles`, `BreakAnalyzer`) keeps `14mm`,
  `1.27Nm`, `-30deg`, `1.5e3mm`, `5eV`, and `unit in = 0.0254;` verbatim without inserting stray whitespace.

#### Compile-time quantity constants in `@:annotation` arguments

`@:annotation` struct fields accept compile-time `Int`, `Float`, `String`, `Bool`, and `abstract(Float)` constants, and
single-parameter generic annotations (`@:annotation struct Range<T>`) substitute `T` from the annotated field's type:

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

- `@:Range(min: 6mm, max: 60mm)` on `shaftDiameter:Length` verifies `min` and `max` have type `Length`. Writing
  `@:Range(min: 6deg, max: 60deg)` on `shaftDiameter:Length` is a compile error (`Angle` does not unify with `Length`).
- Default field initializers (`= 14mm`, `= -90deg`, `= 400W`) fold to exact 64-bit IEEE-754 constants in
  `TypeInfoDefault` just like `Float` defaults.

### `typeInfo<T>()` and HXON schema integration (Track H5a)

`TypeInfoNode` (`stdlib/runtime/TypeInfo.hx`) carries an optional `quantity` record emitted automatically by
`TypeInfoGenerator` for any `abstract(Float)` declaring `unit` members with a `DIMENSION` string constant and a
canonical `1.0` unit:

```haxe
typedef TypeInfoQuantity = {
	final dimension:String;      // e.g. "length"
	final canonicalUnit:String;  // e.g. "m"
}
```

End-to-end integration:

1. **`Schema.derive<T>()` (`packages/schema/src/Schema.hx`):**
   - Inspects `node.quantity`. When non-null, emits `"quantity:" + node.quantity.dimension` (e.g. `"quantity:length"`,
     `"quantity:power"`, `"quantity:torque"`, `"quantity:angle"`), preserving `Null<...>` and `List<...>` wrappers,
     field defaults (`14mm`), and `@:Range` bounds.
   - An ordinary `abstract` without `unit` declarations continues to unwrap to its representation type (`Float`, `Int`,
     `String`, `Bool`).
2. **`Hxon.bind<T>()` (`packages/schema/src/Hxon.hx`):**
   - Uses `BindShape.QuantityAbstract(dimension, canonicalUnit)` for fields whose `TypeInfoNode.quantity` is non-null.
   - Validates that the evaluated HXON `Value.Number(amount, dim)` has `dim == dimension` (rejecting dimension
     mismatches explicitly).
   - Converts `amount` from the HXON `Context`'s canonical scale to the type's canonical SI unit using
     `context.units.get(canonicalUnit).factor`:
     - Under `Units.si()`: `context.units.get("m").factor == 1.0` -> `amount / 1.0`.
     - Under `Units.metricMm()`: `context.units.get("m").factor == 1000.0` -> `amount / 1000.0` (so `14mm` in HXON
       evaluates to `14.0` in `metricMm()` and binds to `Length.m(0.014)`).
     - If `canonicalUnit` is missing from `context`, binding fails explicitly rather than guessing a scale factor.
3. **`Hxon.encode<T>(value, ?schema, ?context)`:**
   - Formats `QuantityAbstract` fields in the target context's canonical unit scale and suffix, multiplying by
     `context.units.get(canonicalUnit).factor` so `Length.mm(14)` encodes as `14mm` under `Units.metricMm()` and
     `0.014m` under `Units.si()`.

## Vertical slice roadmap (H5a -> H5b -> H5c)

### Phase 1 (completed): `std.units` zero-overhead abstracts + `Units.hx` alignment

- 16 core `abstract(Float)` types in `stdlib/std/units/` with canonical SI storage, named factories/accessors, typed
  `@:op` algebra, `approxEqual`, `Time <-> Duration` bridge, and 1:1 `packages/expression/src/Units.hx` alignment.

### Track H5a (implemented): Spec update + suffixed unit literals + `unit` declarations + `TypeInfo`/`Schema`/`Hxon`

1. **Spec update:** Sparse user-declared base dimensions replacing the fixed 8-int SI vector, `Torque` (`Angle = -1`)
   vs `Energy` (`Angle = 0`) physics fix, and H5a -> H5b -> H5c vertical slice split.
2. **Lexer, Parser, AST, Formatter, Typer:**
   - `TokenKind.QuantityLiteral`, `AstExpression.QuantityLiteral`, `AstUnit` on `AstAbstract`, `unit <suffix> = <expr>;`
     (allowing `unit in = 0.0254;`, rejecting `unit` on non-`abstract(Float)` types).
   - Positive finite compile-time constant factor evaluation (`Math.PI / 180.0`, `Math.PI / 30.0`, `2.0 * Math.PI`, etc.).
   - Lexical scope resolution (imports, wildcard imports `import std.units.*;`, local types, expected contextual type),
     contextual tie-breaking, compile-time folding (`14mm`, `-30deg`, `1.5e3mm`, `5eV`, `1.5in`), and `@:annotation`
     support including generic `@:Range<T>`.
   - `unit` declarations added to all 16 `stdlib/std/units/*.hx` types with full `/** ... */` doc comments.
3. **`typeInfo<T>()` + `Schema.derive<T>()` + `Hxon.bind<T>()` / `Hxon.encode<T>()`:**
   - `TypeInfoQuantity { dimension, canonicalUnit }` emitted on `TypeInfoNode` and decoded in `runtime.TypeInfo`.
   - `Schema.derive<T>()` emitting `"quantity:" + dimension` (preserving `Null<...>`, `List<...>`, defaults, `@:Range`).
   - `Hxon.bind<T>()` validating dimension and applying `Context` <-> SI scale conversion; `Hxon.encode<T>()` formatting
     in target context scale/suffix.

### Track H5b (implemented): Sparse user-declared base dimensions & F#-lite dimensional algebra

1. **Syntax & declarations:** Top-level `dimension <Name>;` declarations (with optional visibility and doc comments) and
   `abstract <Q>(Float) dimension <DimExpr>` bindings (supporting base dimensions, derived dimensional abstracts, `*`,
   `/`, integer powers `^n`, parentheses, and `1`).
2. **Typer algebra (`CompilerType.TQuantity(dims)`):**
   - Canonical sorted sparse list of `(dimId, exp)` pairs with zero SI hardcoding and no polymorphic unit-variable
     solver, erased completely to `Float64` before IR lowering.
   - Componentwise `+`/`-`/unary `-`/comparisons, `*` exponent addition, `/` exponent subtraction, `sqrt` (`.sqrt()` and
     `Math.sqrt(q)`) halving of even exponents (compile error on odd exponents), empty-list collapse to `Float`, and
     canonical alias snap-back to unique in-scope named dimensional `abstract(Float)` types.
   - Friendly named diagnostics matching in-scope abstracts, falling back to canonical product notation (`Length^4`,
     `Length^2 * Mass`, `Pixel * Length^-1`).
3. **`std.units` physics completion:**
   - Declare the 8 SI+Angle base dimensions (`Length`, `Mass`, `Time`, `Current`, `Temperature`, `Substance`,
     `Luminosity`, `Angle`) in `std.units.Dimensions`, bind all 18 `std.units` types, add `Energy` (`J`, `mJ`, `kJ`,
     `MJ`, `Wh`, `kWh`) and `RotationalStiffness` (`Nm_rad`, `Torque / Angle`), move `Torque` to
     `Length^2 * Mass * Time^-2 * Angle^-1`, set `Force * Length -> Energy`, add explicit `Torque.fromLever(force, arm)`
     / `forceAtArm` / `armForForce`, remove redundant `@:op` boilerplate, and align `std.expression.Units`.

### Track H5c (implemented): JSON Schema & LSP tooling for physical quantities

1. **JSON Schema (`std.wire.JsonSchema.of<T>()`) & `ServiceDispatch`:** Emits `"x-dimension"`, `"x-unit"`, canonical
   unit-literal defaults (`= 14mm`), and `"minimum"`/`"maximum"` from `@:Range(min: ..., max: ...)` while preserving
   `"type": "number"` and `Null<...>` `anyOf` wrappers (enforced automatically by `ServiceDispatch.invokeJson`).
2. **LSP tooling:**
   - Hover on quantity literals (`14mm` -> `Length (0.014 m)`, `30deg` -> `Angle (0.523599 rad)`, `400W` ->
     `Power (400 W)`, `1.27Nm` -> `Torque (1.27 Nm)`) with unit doc comments.
   - Hover on anonymous sparse `TQuantity(dims)` locals and expressions (`inertia:Length^4 (m^4)`,
     `Pixel / Length (px / m)`).
   - Hover and doc comments on `dimension` declarations, `unit` members, and `dimension` clause references.
   - Semantic token classification for quantity literals (`number`), contextual `dimension`/`unit` keywords, dimension
     names, and unit names, plus readable dimensional mismatch diagnostics (`Length`, `Torque`, `Energy`, `Length^4`).
3. **Downstream domain package migration (follow-on):** Port downstream domain structs (`spatialkit`, `machinekit`,
   `robotkit`, etc.) to `std.units`, deleting redundant local unit abstracts and `@:Quantity` annotations.

## Trade-offs and non-goals

- **Sparse user-declared base dimensions vs. fixed 8-int SI vector vs. general const generics.** A hardcoded 8-int SI
  vector violates `LANGUAGE_ROADMAP.md` (embedding library concepts in the compiler) and cannot express non-SI domain
  dimensions (`Pixel`, `Step`, `Byte`, `Currency`). Conversely, full const generics and polymorphic unit-variable
  unification carry high type-system complexity. A canonical sorted sparse list of `(dimId, exp)` over user-declared
  `dimension` bases gives full arbitrary dimensional algebra (FEM `mm^4`, robotics `kg*m^2`, UI `Pixel/Length`,
  firmware `Step/Angle`), zero SI hardcoding in the compiler, concise named diagnostics, and complete erasure to
  `Float64` across HashLink, Wasm32, and Wasm GC.
- **Single SI canonical storage vs. unit-indexed types (`Millimetres` vs `Metres`).** Encoding the display unit in the
  static type splits ecosystems (`cadkit` returning `Millimetres` while `simkit` takes `Metres`) and forces casts across
  every package boundary. Canonical SI storage keeps one `Length` type everywhere while still allowing `14mm` literals
  and exact `mm` conversion at HXON/UI boundaries.
- **No runtime unit tags on `std.units` types.** Storing `{amount: Float, unit: Unit}` doubles memory footprint, breaks
  packed `Float64` array and native span layouts, and turns compile errors into runtime exceptions. `std.schema.Quantity`
  remains strictly for untyped/dynamic HXON document inspection.
- **No affine temperature scales (`°C`, `°F`) in linear `unit` factors.** Linear scale factors (`value * factor`) cannot
  represent zero-offset scales (`°C + 273.15`) without conflating absolute temperature (`20°C`) and temperature
  difference (`20K`). When temperature is added, `Temperature` (absolute Kelvin) and `TemperatureDelta` stay distinct
  types with explicit `Temperature.celsius(20)` constructors rather than linear `unit` suffixes.
- **No replacement of `std.time.Duration`.** `Duration` enforces non-negativity and a `forever` (`-1.0`) sentinel for OS
  timeouts (`TcpStream`, `Command`, `FileLock`). Physical `Time` is signed (negative time offsets are normal in
  trajectories and control laws). The two stay distinct with an explicit checked conversion.
- **No implicit `Float` <-> quantity coercion and no macros.** Explicit construction and lexical `unit` resolution keep
  all conversions visible, predictable, and uniform across HashLink, Wasm32, and Wasm GC.
