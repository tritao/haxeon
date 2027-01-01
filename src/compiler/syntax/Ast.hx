package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.syntax.AsyncPlan;
import compiler.syntax.AsyncPlan.AsyncSlot;
import compiler.syntax.TokenTable;

/**
 * A local the parser or the typer introduces, in syntax it builds (docs/design/BODY_RESOLUTION.md): never named in the
 * source, so no source name can refer to it: the typer finds its binding by the object (`Scope.bindingOfTemporary`).
 * `name` is how diagnostics and generated code name it. Made by a `TemporaryNumbers`.
 */
class TemporaryLocal {
	public final name:String;

	/**
	 * Its declaration's identity (`BindingWalker`): negative, so apart from every source declaration's, which is where its name
	 * is written.
	 */
	public final declaration:Int;

	/** What it holds when it is a lifted local of an `async` body; null for any other temporary. */
	public var asyncSlot:Null<AsyncSlot> = null;

	/** The body whose state number it is, or null. */
	public var asyncPlan:Null<AsyncPlan> = null;

	@:allow(compiler.syntax.TemporaryNumbers)
	function new(name:String, declaration:Int) {
		this.name = name;
		this.declaration = declaration;
	}
}

/**
 * Numbers the temporaries of one walk of bindings in the order they are made, so a temporary's identity is the same however
 * often its syntax is resolved, and in a warm build as in a cold one. The parser numbers a file's and the typer a body's, its
 * lambdas' included, in ranges kept apart, as a body holds both.
 */
class TemporaryNumbers {
	/** The parser's range, and that of a function the semantic stage builds, which holds no other temporaries. */
	public static inline final SYNTAX = -1;

	/** The typer's range, below every parsed file's. */
	public static inline final TYPER = -0x40000000;

	var next:Int;

	/** The ordinal the next `name` gives. */
	var names:Int;

	public function new(first:Int, names = 0) {
		next = first;
		this.names = names;
	}

	public function make(name:String):TemporaryLocal
		return new TemporaryLocal(name, next--);

	/**
	 * `prefix` and the next ordinal of the names made here. The typer's numbers are a function's, so its temporaries are
	 * numbered within the function, as the generator's locals are (`IrBuilder.internalLocal`), not by source offset: text
	 * moving above the function leaves their names, and so its IR, as they were. The parser names its own by body
	 * (`Parser.temporaryName`).
	 */
	public function name(prefix:String):String
		return prefix + names++;

	/** Numbers that go on from where these stand, apart from them. */
	public function copy():TemporaryNumbers
		return new TemporaryNumbers(next, names);
}

/**
 * What was written at a reference, which the name a node holds may no longer show: whether the parser saw it bare (no dot),
 * and the name as written when module or import expansion replaced it. A node without one is syntax the typer built, which
 * no source name reached, or a qualified reference left as written.
 */
class AstReference {
	/** A bare reference whose name is as written. */
	public static final BARE = new AstReference(true, null);

	/** A qualified reference whose name is as written. */
	public static final QUALIFIED = new AstReference(false, null);

	public final isBare:Bool;

	/** The name as written, before module or import expansion; null when the node's name is it. */
	public final written:Null<String>;

	public function new(isBare:Bool, written:Null<String>) {
		this.isBare = isBare;
		this.written = written;
	}

	/** A reference written bare or not, with its written name when expansion replaced it; null for a plain qualified one. */
	public static function of(isBare:Bool, ?written:String):Null<AstReference>
		return written != null ? new AstReference(isBare, written) : isBare ? BARE : null;

	/** `reference` with `written` recorded as its written name, unless it has one. */
	public static function renamed(reference:Null<AstReference>, written:String):AstReference
		return reference != null && reference.written != null ? reference : new AstReference(reference != null
			&& reference.isBare, written);

	/** The written name of a bare reference, else null. */
	public static function bareName(reference:Null<AstReference>):Null<String>
		return reference != null && reference.isBare ? reference.written : null;
}

/** Source-level type syntax before name resolution and semantic checking. */
enum AstType {
	IntType;
	BoolType;
	FloatType;
	StringType;
	VoidType;
	InferredType;

	/** Recovery-only placeholder for an incomplete or malformed type. */
	ErrorType(span:SourceSpan);

	NativeAbstractType(declaration:String, tag:String);
	NamedType(name:String);
	AppliedType(name:String, arguments:Array<AstType>);
	ArrayType(element:AstType);
	MapType(key:AstType, value:AstType);
	NullableType(element:AstType);
	/** `flags` marks the arguments written `?x:T`, whose type is then `Null<T>`, and `@:escaping`; see `CompilerType.TFunction`. */
	FunctionType(arguments:Array<AstType>, result:AstType, flags:Array<Int>);
	AnonymousType(fields:Array<AstAnonymousField>);
}

/** One field declared by an anonymous structural type. */
typedef AstAnonymousField = {
	final name:String;
	final type:AstType;
	final optional:Bool;
	final isFinal:Bool;

	/** Read-only without being `final`: `(default, null)`, `(default, never)` or a `function` field (`AnonymousField.readOnly`). */
	final ?readOnly:Bool;

	/** Property read access when written with `(read, write)` and not `DefaultAccess` (`AnonymousField.readAccess`). */
	final ?readAccess:AstFieldAccess;

	/** Property write access when written with `(read, write)` and not `DefaultAccess` (`AnonymousField.writeAccess`). */
	final ?writeAccess:AstFieldAccess;

	final metadata:Array<AstMetadata>;
	final span:SourceSpan;
}

/** Function parameter syntax, including its optional default expression. */
typedef AstArgument = {
	final name:String;
	final type:AstType;
	final span:SourceSpan;

	/** Where the source writes the argument's name; none for an argument the compiler makes. */
	final ?nameSpan:Null<SourceSpan>;

	/** Written `?x`. A default value makes the argument optional too: see `AstPredicates.isOptionalArgument`. */
	final optional:Bool;
	var ?defaultValue:AstExpression;

	/** Full source range of a declaration default, including grouping parentheses. */
	final ?defaultValueSpan:Null<SourceSpan>;

	/** The temporary this argument is, when the typer built the function (`TemporaryLocal`). */
	final ?local:TemporaryLocal;

	/** Written before the argument's name, as `@:escaping`; null when there is none. */
	final ?metadata:Array<AstMetadata>;

	/**
	 * Declared in a module whose package lets function-typed parameters escape unless it says otherwise
	 * (`CompileOptions.escapingClosures`, ADR 0015): the argument may be kept without `@:escaping`. Null elsewhere.
	 */
	final ?escapesByDefault:Bool;
}

/** Source spelling of a field's read or write accessor policy. */
enum AstFieldAccess {
	DefaultAccess;
	NullAccess;
	NeverAccess;
	GetAccess;
	SetAccess;
	DynamicAccess;
}

/**
 * A declaration's access level as its source writes it. `Unwritten` leaves it to Haxe's rules for its kind: a module's types
 * and its variables and functions are public, a class's or an abstract's members private (public with `@:publicFields` or
 * `extern`), an interface's members public, and an override has the visibility of what it overrides. An interface's member
 * is public whatever it is written; one written `private` is left out of the API.
 */
enum abstract AstVisibility(Int) {
	var Unwritten;
	var Public;
	var Private;

	/** `internal`: public to the code of the package that declares it, and to no other package's. */
	var Internal;

	/** Whether code outside the declaration's own scope may reach it (public or internal), `byDefault` when unwritten. */
	public inline function reachable(byDefault:Bool):Bool
		return abstract == Unwritten ? byDefault : abstract != Private;

	/** Whether it is written `internal`. */
	public inline function isInternal():Bool
		return abstract == Internal;

	/** Its modifier as source writes it, "" when unwritten: what a declaration's printed signature shows. */
	public function modifier():String
		return switch abstract {
			case Public: "public";
			case Private: "private";
			case Internal: "internal";
			case _: "";
		};
}

/** Parsed class field before annotation inference and accessor validation. */
typedef AstField = {
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;
	final metadata:Array<AstMetadata>;
	/**
	 * The field's annotation, or null when the source gives it none: its type is then its initializer's, which the typer gives
	 * (`DeclarationTypes`), and a reader of it reads the initializer's unit (`FactAspect.Unit`).
	 */
	final type:Null<AstType>;

	var initializer:Null<AstExpression>;
	final readAccess:Null<AstFieldAccess>;
	final writeAccess:Null<AstFieldAccess>;
	final isStatic:Bool;
	final isInline:Bool;
	final isFinal:Bool;

	/** From `var` (or the name), to the end: where a reference to the field points. */
	final span:SourceSpan;

	/**
	 * From the field's first modifier, after its metadata, to the end: Haxe's position of the field, where it reports a field's
	 * declaration errors ("Method get_x required by property x is missing"). Null where it is `span`.
	 */
	final ?declarationSpan:Null<SourceSpan>;
}

/** Parsed class declaration and its unresolved inheritance relationships. */
typedef AstClass = {
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;

	/** Set when this declaration used the `struct` keyword. */
	final ?isStruct:Bool;

	final ?isExtern:Bool;

	/** Declared `abstract class`: never constructed itself, and its abstract methods are its subclasses' to write. */
	final ?isAbstract:Bool;

	/** Declared `final class`: no class may extend it. */
	final ?isFinal:Bool;
	final typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;
	final metadata:Array<AstMetadata>;
	final base:Null<AstType>;
	final interfaces:Array<AstType>;
	final fields:Array<AstField>;
	final methods:Array<AstFunction>;
	final span:SourceSpan;
}

/** Metadata annotation attached to a source declaration. */
typedef AstMetadata = {
	final name:String;
	var arguments:Array<AstExpression>;
	final span:SourceSpan;
}

/** Parsed interface declaration before inherited methods are resolved. */
typedef AstInterface = {
	final ?documentationMetadata:Array<AstMetadata>;
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;

	final typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;
	final bases:Array<AstType>;

	/**
	 * Its variables and properties, `var x:Int`, `var area(get, never):Int`: an implementing class has each with a matching access
	 * (`InterfaceProperties`). An access through the interface calls a method of the interface, the accessor or, for a `default`
	 * side, the hidden accessor every implementing class is given (`InterfaceFieldAccessors`).
	 */
	final fields:Array<AstField>;

	final methods:Array<AstFunction>;
	final span:SourceSpan;
}

/** Source typedef that the declaration index expands during type resolution. */
typedef AstTypeAlias = {
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;

	final metadata:Array<AstMetadata>;
	final typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;
	final type:AstType;
	final span:SourceSpan;
}

/** One parameter in an enum constructor declaration. */
typedef AstEnumParameter = {
	final name:Null<String>;
	final type:AstType;
	final optional:Bool;
	final span:SourceSpan;
}

/** Parsed enum constructor and its ordered payload parameters. */
typedef AstEnumCase = {
	final name:String;
	final metadata:Array<AstMetadata>;
	final params:Array<AstEnumParameter>;

	/** The values it gives its enum's per-case constants (`Float {componentCount: 1}`), in the order written. */
	var ?constants:Array<AstEnumCaseConstant>;

	final span:SourceSpan;
}

/** A per-case constant an enum declares (`final componentCount:Int;`), which each case sets (docs/design/ENUM_MEMBERS.md). */
typedef AstEnumConstant = {
	final name:String;
	final visibility:AstVisibility;
	final metadata:Array<AstMetadata>;
	final type:AstType;

	/** The value of a case that does not set it; null when every case must. */
	var defaultValue:Null<AstExpression>;

	final span:SourceSpan;
}

/** One case's value for a per-case constant: `componentCount = 1`. */
typedef AstEnumCaseConstant = {
	final name:String;
	final value:AstExpression;
	final span:SourceSpan;
}

/** Parsed algebraic enum declaration. */
typedef AstEnum = {
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;

	final typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;
	final ?conformances:Array<AstType>;
	final ?methods:Array<AstFunction>;

	/** Its static variables; the module keeps them in a hidden class (`TypeStatics`). */
	final ?fields:Array<AstField>;

	/** Its per-case constants; each becomes a getter among its methods (`EnumConstants`). */
	final ?constants:Array<AstEnumConstant>;

	final metadata:Array<AstMetadata>;
	final cases:Array<AstEnumCase>;
	final span:SourceSpan;
}

/** One named constant declared by an enum abstract. */
typedef AstEnumAbstractValue = {
	final visibility:AstVisibility;
	final name:String;
	final metadata:Array<AstMetadata>;
	final value:AstExpression;
	final span:SourceSpan;
}

/** One unit suffix declared inside a plain `abstract(Float)` body: `unit mm = 1e-3;`. */
typedef AstUnit = {
	final name:String;
	final nameSpan:SourceSpan;
	final metadata:Array<AstMetadata>;
	final factor:AstExpression;
	final span:SourceSpan;
}

/** Top-level base dimension declaration: `dimension Length;`. */
typedef AstDimension = {
	final name:String;
	final nameSpan:Null<SourceSpan>;
	final visibility:AstVisibility;
	final metadata:Array<AstMetadata>;
	final span:SourceSpan;
}

/** Dimension expression on `abstract(Float) dimension <expr>`: products, quotients, and integer powers. */
enum AstDimensionExpr {
	/** Dimensionless identity `1` (e.g. `1 / Time`). */
	DimOne(span:SourceSpan);
	/** Reference to a base `dimension` or another dimensional `abstract(Float)`. */
	DimRef(name:String, span:SourceSpan);
	/** Product `left * right`. */
	DimMul(left:AstDimensionExpr, right:AstDimensionExpr, span:SourceSpan);
	/** Quotient `left / right`. */
	DimDiv(left:AstDimensionExpr, right:AstDimensionExpr, span:SourceSpan);
	/** Integer power `base^exponent`. */
	DimPow(base:AstDimensionExpr, exponent:Int, span:SourceSpan);
}

/**
 * Parsed abstract. An enum abstract (`enum abstract`) is an abstract that also declares values; like any abstract it may have
 * methods, properties and statics.
 */
typedef AstAbstract = {
	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	/** Its access level as written. */
	final visibility:AstVisibility;

	final ?isExtern:Bool;
	final ?metadata:Array<AstMetadata>;
	final typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;

	/** The interfaces an enum abstract declares with `implements`. */
	final ?conformances:Array<AstType>;

	final underlying:AstType;
	final fromTypes:Array<AstType>;
	final toTypes:Array<AstType>;

	/** The abstract's properties, `var name(get, never):Type`: an abstract stores nothing but its underlying value. */
	final fields:Array<AstField>;

	final methods:Array<AstFunction>;

	/**
	 * An enum abstract's values in declaration order; null for a plain abstract. Null rather than empty, because an enum
	 * abstract may declare no values and is still one (its switches are closed over none).
	 */
	final ?values:Array<AstEnumAbstractValue>;

	/**
	 * A raw-value enum, `enum Name:Int { Case = 1; }`: an enum abstract whose `this` is the enum value, with synthesized
	 * `rawValue` and `fromRaw()` and no implicit conversions.
	 */
	final ?isRawEnum:Bool;

	/** Unit suffix declarations (`unit mm = 1e-3;`) on a plain `abstract(Float)`. */
	final ?units:Array<AstUnit>;

	/** Optional compile-time dimension expression (`abstract Area(Float) dimension Length^2`). */
	final ?dimension:AstDimensionExpr;

	final span:SourceSpan;
}

/** One typed catch arm in a parsed try statement. */
typedef AstCatch = {
	final name:String;
	final nameSpan:SourceSpan;
	final type:AstType;
	final statements:Array<AstStatement>;
	final span:SourceSpan;
}

/** Metadata on a statement or expression that changes how the typer checks what it wraps. */
enum ScopeMetadata {
	/** `@:privateAccess`: private members are reachable. */
	PrivateAccess;

	/** `@:nullSafety(Off)`: the null-safety checker does not check it. */
	NullSafetyOff;

	/** `@:borrowed` on a local, or a local function: another owner disposes of what it holds or gives (`UnclosedDisposables`). */
	Borrowed;

	/**
	 * Generated, never parsed: the `if (value == null)` statement or conditional it marks keeps its null branch only when
	 * `value`'s type can hold null, and is otherwise its other branch alone (`StructurePatterns.keepsNullBranch`).
	 */
	NullableOnly;

	/**
	 * Generated, never parsed: code the compiler writes for a program (an enum's creator, `Type.createInstance`'s argument
	 * check), which throws what HashLink's runtime throws. The error policy does not cover it (docs/design/ERROR_MODEL.md), so
	 * a `throw` in it is neither `W1010` nor a `throw-non-exception` finding.
	 */
	Generated;

	/**
	 * Generated, never parsed: the `value as? Type` it marks is read where a type test has held (`case name is Type:`), so it is
	 * the value as a `Type`, tested no more and never null (`ExtractorPatterns`).
	 */
	Tested;
}

/** Parsed expression tree; each constructor retains its complete source span. */
@:lifetime(syntax)
enum AstExpression {
	/** An expression with metadata that changes how it is checked (`@:privateAccess`, `@:nullSafety(Off)`). */
	AnnotatedExpression(metadata:ScopeMetadata, expression:AstExpression, span:SourceSpan);

	IntegerLiteral(value:Int, span:SourceSpan);

	/**
	 * A hexadecimal literal of `0x80000000` to `0xFFFFFFFF`, as the `Int` whose 32 bits it writes: negative where an `Int`
	 * takes it, as Haxe reads it, and the value its digits write where an `Int64`, `UInt32` or `UInt64` does, expected there
	 * or beside one as an operand (ADR 0019, ADR 0024). Everywhere else it is `IntegerLiteral(bits)`.
	 */
	HexBitsLiteral(bits:Int, span:SourceSpan);

	/** An integer literal beyond the 32-bit range: an `Int64` (ADR 0019). */
	Int64Literal(value:Int64, span:SourceSpan);
	FloatLiteral(value:Float, span:SourceSpan);

	/** A decimal numeric literal with an attached unit suffix (`14mm`, `30deg`, `1.27Nm`, `5eV`). */
	QuantityLiteral(spelling:String, suffix:String, span:SourceSpan);
	StringLiteral(value:String, span:SourceSpan);
	BoolLiteral(value:Bool, span:SourceSpan);
	NullLiteral(span:SourceSpan);
	Unreachable(span:SourceSpan);
	EmptyExpression(span:SourceSpan);

	/** Recovery-only placeholder for an incomplete or malformed expression. */
	ErrorExpression(span:SourceSpan);

	Variable(name:String, span:SourceSpan, ?reference:AstReference, ?nameSpan:SourceSpan,
		?qualifierSpan:SourceSpan);

	/** A read of a temporary the typer introduced. */
	TemporaryVariable(local:TemporaryLocal, span:SourceSpan);

	/**
	 * A read of the source local `name` whose declaration's identity (`BindingWalker`) is `declaration`, in syntax the typer
	 * built: generated code reaches a source local by its declaration, not by its name.
	 */
	DeclaredVariable(name:String, declaration:Int, span:SourceSpan);

	Member(object:AstExpression, name:String, span:SourceSpan, ?nameSpan:SourceSpan);
	Add(left:AstExpression, right:AstExpression, span:SourceSpan);
	Sub(left:AstExpression, right:AstExpression, span:SourceSpan);
	Mul(left:AstExpression, right:AstExpression, span:SourceSpan);
	Div(left:AstExpression, right:AstExpression, span:SourceSpan);
	Mod(left:AstExpression, right:AstExpression, span:SourceSpan);
	BitAnd(left:AstExpression, right:AstExpression, span:SourceSpan);
	BitXor(left:AstExpression, right:AstExpression, span:SourceSpan);
	BitOr(left:AstExpression, right:AstExpression, span:SourceSpan);
	ShiftLeft(left:AstExpression, right:AstExpression, span:SourceSpan);
	ShiftRight(left:AstExpression, right:AstExpression, span:SourceSpan);
	UnsignedShiftRight(left:AstExpression, right:AstExpression, span:SourceSpan);
	Negate(value:AstExpression, span:SourceSpan);
	Less(left:AstExpression, right:AstExpression, span:SourceSpan);
	LessEqual(left:AstExpression, right:AstExpression, span:SourceSpan);
	Greater(left:AstExpression, right:AstExpression, span:SourceSpan);
	GreaterEqual(left:AstExpression, right:AstExpression, span:SourceSpan);
	Equal(left:AstExpression, right:AstExpression, span:SourceSpan);
	NotEqual(left:AstExpression, right:AstExpression, span:SourceSpan);
	Not(value:AstExpression, span:SourceSpan);
	And(left:AstExpression, right:AstExpression, span:SourceSpan);
	Or(left:AstExpression, right:AstExpression, span:SourceSpan);
	Conditional(condition:AstExpression, whenTrue:AstExpression, whenFalse:AstExpression, span:SourceSpan);
	BlockExpression(statements:Array<AstStatement>, result:AstExpression, span:SourceSpan);

	/** The switch pattern `name = pattern`: matches what `pattern` matches and binds the matched value to `name`. Only valid in a case. */
	Capture(name:String, pattern:AstExpression, span:SourceSpan);

	/**
	 * The switch pattern `expression => pattern`: `expression`, where `_` is the value being matched, must match `pattern`
	 * (`case _.length => 3:`, `case parse(_) => value:`). Only valid in a case.
	 */
	Extractor(expression:AstExpression, pattern:AstExpression, span:SourceSpan);

	/** `...values` as a call's last argument: the array whose elements a rest parameter receives. Only valid there. */
	Spread(expression:AstExpression, span:SourceSpan);

	/**
	 * `name: value` as a call's argument: the value of the declared function's parameter `name`. Only valid in a call to a
	 * declared function; `NamedArguments` binds it to its parameter.
	 */
	NamedArgument(name:String, value:AstExpression, span:SourceSpan);

	/** A parameter a call skipped by naming a later one: it takes its default. Made by `NamedArguments`, never parsed. */
	DefaultArgument(span:SourceSpan);

	ThrowExpression(expression:AstExpression, span:SourceSpan);

	/**
	 * `try value` with no `catch`: the `Ok` value of the `Result` `value`; its `Err` is returned from the enclosing function,
	 * whose result is a `Result` with the same error type.
	 */
	Propagate(value:AstExpression, span:SourceSpan);

	/**
	 * `await value`: suspends the enclosing `async` function or lambda until the `std.async.Future` `value` settles
	 * (ADR 0045).
	 */
	Await(value:AstExpression, span:SourceSpan);

	/** `break` or `continue` where a value is expected, as in `if (skip) continue else value`: it gives no value. */
	BreakExpression(span:SourceSpan);
	ContinueExpression(span:SourceSpan);
	Cast(expression:AstExpression, target:Null<AstType>, span:SourceSpan);

	/** `(expression : type)`: the value as a `type`, as an assignment to one converts it (an abstract's `@:to`, `@:from`). */
	CheckType(expression:AstExpression, type:AstType, span:SourceSpan);

	/** `expression is Type`: whether the value is one of the type at run time; the type is a name, never applied. */
	IsType(expression:AstExpression, type:AstType, span:SourceSpan, ?nameSpan:SourceSpan);

	/** `expression as? Type`: the value as the type when it is one at run time (`IsType`), else null; a `Null<Type>`. */
	SafeCast(expression:AstExpression, type:AstType, span:SourceSpan);

	/** An interpolated `$value` or `${expression}`: the value as text, as concatenation converts it (`StringConversion`). */
	TextOf(expression:AstExpression, span:SourceSpan);
	SwitchExpression(expression:AstExpression, cases:Array<AstSwitchExpressionCase>,
		defaultExpression:Null<AstExpression>, span:SourceSpan);
	ObjectLiteral(fields:Array<AstObjectField>, span:SourceSpan);
	ArrayLiteral(values:Array<AstExpression>, span:SourceSpan);
	MapLiteral(entries:Array<AstMapEntry>, span:SourceSpan);
	ArrayComprehension(keyName:String, valueName:Null<String>, iterable:AstExpression, condition:Null<AstExpression>,
		value:AstExpression, flattened:Bool,
		span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>);
	MapComprehension(keyName:String, valueName:Null<String>, iterable:AstExpression, condition:Null<AstExpression>,
		key:AstExpression, value:AstExpression,
		span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>);
	Range(start:AstExpression, end:AstExpression, span:SourceSpan);
	Call(name:String, arguments:Array<AstExpression>, span:SourceSpan, ?reference:AstReference, ?nameSpan:SourceSpan,
		?qualifierSpan:SourceSpan);
	NativeLayoutQuery(kind:NativeLayoutQueryKind, type:AstType, field:Null<String>, span:SourceSpan);
	/** An uninstantiated root may still contain the field suffix until name resolution. */
	KeyPathLiteral(root:AstType, fields:Array<String>, span:SourceSpan);
	ClosureCall(callee:AstExpression, arguments:Array<AstExpression>, span:SourceSpan);
	MethodCall(object:AstExpression, name:String, arguments:Array<AstExpression>, span:SourceSpan,
		?nameSpan:SourceSpan);

	/**
	 * A call that names its callee's own type arguments (docs/design/CALL_TYPE_ARGUMENTS.md): `call` is the `Call` or
	 * `MethodCall` written without them (`decode<User>(bytes)`, `MessagePack.decode<User>(bytes)`), typed as it is with
	 * `typeArguments` bound to the callee's type parameters. `span` is the call's.
	 */
	GenericCall(call:AstExpression, typeArguments:Array<AstType>, span:SourceSpan);
	New(typeName:String, arguments:Array<AstExpression>, span:SourceSpan, ?nameSpan:SourceSpan);
	NewGeneric(typeName:String, typeArguments:Array<AstType>, arguments:Array<AstExpression>, span:SourceSpan,
		?nameSpan:SourceSpan);
	/** `new T(args) { field = value, ... }` or `new T { field = value, ... }` (docs/design/OBJECT_INITIALIZERS.md). */
	/**
	 * With `isUpdate`, `target with { field: value, ... }`: a copy of the record `target` with the named fields replaced, which
	 * leaves `target` as it was (docs/design/RECORD_UPDATES.md). Both evaluate the target once, then the values as written.
	 */
	ObjectInitializer(target:AstExpression, fields:Array<AstObjectField>, span:SourceSpan, ?isUpdate:Bool);
	NewArray(element:AstType, length:AstExpression, span:SourceSpan);
	NewMap(key:AstType, value:AstType, span:SourceSpan);
	Index(array:AstExpression, index:AstExpression, span:SourceSpan);
	PostfixIncrement(target:AstExpression, delta:Int, span:SourceSpan);

	/**
	 * An assignment used as a value (`(a = b)`, `(a += b)`, `++a`): `assignment`, an `Assignment`, `FieldAssignment` or
	 * `IndexAssignment`, stores, and the value is Haxe's: the result of the setter where a property's setter stores it, else the
	 * value stored. A compound target's receiver and index are bound before it (`AssignmentTarget`).
	 */
	AssignmentValue(assignment:AstStatement, span:SourceSpan);

	/**
	 * `identity` is the parser's `<member>#<ordinal>` name for the lambda; see `LambdaName`. `isInline` marks a local
	 * `inline function`, which each call replaces by its body (`LocalInlineFunctions`). `isNamed` marks the lambda of a
	 * named local function (`function f() ...`), whose name is bound in its own body, as Haxe binds it; a lambda a `var`
	 * holds is not in scope in its own initializer.
	 */
	Lambda(arguments:Array<AstArgument>, statements:Array<AstStatement>, identity:String, span:SourceSpan,
		?isInline:Bool, ?isNamed:Bool, ?generic:AstLocalGenerics, ?isAsync:Bool);
}

/** Compile-time query over a fixed native ABI layout. */
enum NativeLayoutQueryKind {
	SizeOf;
	AlignOf;
	OffsetOf;
	TypeInfo;
}

/** Named value supplied by an object-literal expression. */
typedef AstObjectField = {
	final name:String;
	final value:AstExpression;
	final span:SourceSpan;
}

/** Key/value pair supplied by a map-literal expression. */
typedef AstMapEntry = {
	final key:AstExpression;
	final value:AstExpression;
	final span:SourceSpan;
}

/** One guarded arm of a switch used as an expression: `case A, B if guard: result` has the patterns `A` and `B`. */
typedef AstSwitchExpressionCase = {
	final patterns:Array<AstExpression>;
	final guard:Null<AstExpression>;
	final result:AstExpression;
	final span:SourceSpan;
}

/** Parsed statement tree before binding resolution and type checking. */
@:lifetime(syntax)
enum AstStatement {
	/** A statement with metadata that changes how it is checked (`@:privateAccess`, `@:nullSafety(Off)`). */
	AnnotatedStatement(metadata:ScopeMetadata, statement:AstStatement, span:SourceSpan);

	/** Recovery-only placeholder retaining the malformed statement location. */
	ErrorStatement(span:SourceSpan);

	/**
	 * `nameSpan` (on these and the other binding forms: a loop's or comprehension's `keySpan` and `valueSpan`): where the
	 * declared name is written. Its start is the declaration's identity (`BindingWalker`), so syntax that declares the same
	 * binding again passes it on.
	 */
	UninitializedDeclaration(name:String, type:AstType, span:SourceSpan, nameSpan:SourceSpan);

	/** `isFinal`: written `final`, or a binding the source has no way to write `var`, as a loop variable's. */
	VarDeclaration(name:String, ?type:AstType, initializer:AstExpression, span:SourceSpan, nameSpan:SourceSpan,
		?isFinal:Bool);
	ScopedDeclaration(name:String, ?type:AstType, initializer:AstExpression, span:SourceSpan, nameSpan:SourceSpan);

	/** `compound`: the parser read `name op= value`, so `expression` is `name op value` whose read of `name` only updates it. */
	Assignment(name:String, expression:AstExpression, span:SourceSpan, ?compound:Bool, ?reference:AstReference,
		?nameSpan:SourceSpan);

	/** The declaration of a temporary the typer introduced. */
	TemporaryDeclaration(local:TemporaryLocal, ?type:AstType, initializer:AstExpression, span:SourceSpan);

	/** An assignment of a temporary the typer introduced. */
	TemporaryAssignment(local:TemporaryLocal, expression:AstExpression, span:SourceSpan);

	/** An assignment of the source local `name` declared at offset `declaration`, in syntax the typer built (`DeclaredVariable`). */
	DeclaredAssignment(name:String, declaration:Int, expression:AstExpression, span:SourceSpan);

	IndexAssignment(array:AstExpression, index:AstExpression, expression:AstExpression, span:SourceSpan);
	FieldAssignment(object:AstExpression, field:String, expression:AstExpression, span:SourceSpan,
		?nameSpan:SourceSpan);
	Return(expression:AstExpression, span:SourceSpan);
	ReturnVoid(span:SourceSpan);
	Throw(expression:AstExpression, span:SourceSpan);
	/** Register this body for execution when the enclosing lexical block exits. */
	Defer(body:Array<AstStatement>, span:SourceSpan);
	Try(tryBranch:Array<AstStatement>, catches:Array<AstCatch>, span:SourceSpan);
	If(condition:AstExpression, thenBranch:Array<AstStatement>, elseBranch:Array<AstStatement>, span:SourceSpan);
	While(condition:AstExpression, body:Array<AstStatement>, span:SourceSpan);
	DoWhile(body:Array<AstStatement>, condition:AstExpression, span:SourceSpan);
	ForIn(keyName:String, valueName:Null<String>, iterable:AstExpression, body:Array<AstStatement>, span:SourceSpan,
		keySpan:SourceSpan, valueSpan:Null<SourceSpan>);
	Break(span:SourceSpan);
	Continue(span:SourceSpan);
	Switch(expression:AstExpression, cases:Array<AstSwitchCase>, defaultBranch:Array<AstStatement>, hasDefault:Bool,
		span:SourceSpan);
	Increment(name:String, delta:Int, span:SourceSpan, ?reference:AstReference, ?nameSpan:SourceSpan);
	Expression(expression:AstExpression, span:SourceSpan);
}

/**
 * One guarded statement arm of a parsed switch: `case A, B if guard:` has the patterns `A` and `B` (and the alternatives of
 * `A | B`), which share the guard and the statements (docs/design/SWITCH_CASES.md).
 */
typedef AstSwitchCase = {
	final patterns:Array<AstExpression>;
	final guard:Null<AstExpression>;
	final statements:Array<AstStatement>;
	final span:SourceSpan;
}

/** Parsed function or method declaration with an unresolved signature and body. */
/**
 * Token range of a function or accessor `{ ... }` body deferred by `Parser.skipBodies` when
 * `Parser.recordSkippedBodySlices` is enabled (`startToken` is `{`, `endToken` is the matching `}` inclusive).
 * Parsing the slice materializes its `AstBody` on demand without re-lexing or re-parsing the whole module.
 */
typedef AstBodySlice = {
	final tokens:TokenTable;
	final startToken:Int;
	final endToken:Int;
	final ?embedded:compiler.core.EmbeddedText;
	final ?inactive:Array<Int>;
	final ?escapingByDefault:Bool;
	final ?lambdaMember:String;
	final ?implicitReturnVar:String;
	final ?prependAssignments:Array<{name:String, span:SourceSpan}>;
}

typedef AstFunction = {
	/** Its access level as written. */
	final visibility:AstVisibility;

	/** Explicit override modifier, checked against inherited instance methods. */
	final ?isOverride:Bool;
	final ?isDynamic:Bool;

	/**
	 * Declared `abstract function` in an abstract class: written without a body, for each concrete subclass to write. Its
	 * statements are the parser's, a throw of its message no instance reaches, so every stage sees an ordinary method.
	 */
	final ?isAbstract:Bool;

	/**
	 * Declared with a body in an interface: a default, which each class that implements the interface and neither declares
	 * nor inherits the method is given (`InterfaceDefaults`).
	 */
	final ?isDefault:Bool;

	/** An interface's default as a class was given it (`InterfaceDefaults`): typed with the interface's type parameters bound. */
	final ?interfaceDefault:AstInterfaceDefault;

	final name:String;

	/** Where the parser read the name, for diagnostics at it. */
	final nameSpan:Null<SourceSpan>;
	final isStatic:Bool;

	final ?isExtern:Bool;

	/** Declared `inline`; the inliner treats it as a strong hint. */
	final ?isInline:Bool;

	/** Declared `async`; lowered to a stackless state machine returning `std.async.Future<T>` (ADR 0045). */
	final ?isAsync:Bool;

	final ?metadata:Array<AstMetadata>;
	final ?typeParameters:Array<String>;
	final ?typeConstraints:Array<AstTypeConstraint>;
	final arguments:Array<AstArgument>;
	final result:AstType;

	/** Its statements, which a copy of the function shares by keeping the same body (docs/adr/0038). */
	final body:AstBody;

	/** Token slice for a body deferred by `Parser.skipBodies`, or null when the body is parsed or absent. */
	final ?bodySlice:AstBodySlice;

	final span:SourceSpan;
}

typedef AstLocalGenerics = {
	final parameters:Array<String>;
	final constraints:Array<AstTypeConstraint>;
}

/** Where a class's copy of an interface's default method comes from, and how the class implements that interface. */
typedef AstInterfaceDefault = {
	/** The interface whose default this is. */
	final owner:String;

	/** The interface's type parameters, bound in the body to `typeArguments`, as the class implements it. */
	final typeParameters:Array<String>;

	final typeArguments:Array<AstType>;
}

/** Upper bound attached to a generic function or method parameter. */
typedef AstTypeConstraint = {
	final parameter:String;
	final type:AstType;
	final span:SourceSpan;
}

/** One source import and the optional local name declared by that occurrence. */
typedef AstImport = {
	final path:String;
	final alias:Null<String>;
	final ?span:Null<SourceSpan>;
}

/** One `using pack.Tools;` of a module: the static functions of what it names become extensions in the module (Haxe's order). */
typedef AstUsing = {
	final path:String;
	final span:SourceSpan;
}

/** Complete parsed module, grouped by declaration kind for semantic indexing. */
typedef AstProgram = {
	final packageName:Null<String>;
	final imports:Array<AstImport>;
	final aliases:Array<AstTypeAlias>;
	final enums:Array<AstEnum>;
	final abstracts:Array<AstAbstract>;
	final ?dimensions:Array<AstDimension>;
	final interfaces:Array<AstInterface>;
	final classes:Array<AstClass>;
	final functions:Array<AstFunction>;

	/**
	 * Module-level `var` and `final` declarations, as the parser reads them: static fields of no class yet. ModuleFields.fold makes
	 * them static fields of the module's class, the class named like the module, so nothing after parsing sees this list.
	 */
	final ?fields:Array<AstField>;

	/**
	 * The module's `using` declarations in source order, as the parser reads them. Each is also among `imports`, as a `using`
	 * imports what it names. SemanticAssembly resolves them into the program's StaticExtensionTable; a canonical program has none.
	 */
	final ?usings:Array<AstUsing>;
}
