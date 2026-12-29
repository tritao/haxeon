package compiler.types;

import compiler.types.DeclarationIndex.DeclarationId;

/** Kind of declaration referenced by an instantiated nominal type. */
enum abstract NominalKind(String) {
	var Class = "class";
	var Interface = "interface";
	var Enum = "enum";
	var NativeValue = "native-value";
}

/** One non-zero `(dimension, exponent)` factor in a canonical sorted sparse dimension vector. */
typedef DimensionFactor = {
	final dimension:DeclarationId;
	final exponent:Int;
}

/**
 * Canonical semantic types produced by type checking.
 *
 * Unlike {@code AstType}, every named type here has been resolved. Backend
 * lowering must preserve the distinctions represented by these constructors.
 */
enum CompilerType {
	TInt;
	TInt64;
	TBool;
	TFloat;
	TString;
	TBytes;
	THlBytes;
	TDynamic;
	TNativeAbstract(name:String);

	/** Fixed-width or target-defined scalar used only in native memory layouts. */
	TNativeScalar(abiName:String);

	TNever;
	TRange;
	TVoid;
	TTypeParameter(owner:DeclarationId, name:String);
	TAbstract(declaration:DeclarationId, arguments:Array<CompilerType>, representation:CompilerType);

	/**
	 * Anonymous compile-time dimensional Float64 quantity whose canonical sorted sparse `(dimension, exponent)` vector is
	 * non-empty and does not uniquely match an in-scope named dimensional `abstract(Float)`. Erased completely to `Float64`
	 * before IR lowering.
	 */
	TQuantity(dimensions:std.collections.ReadonlyArray<DimensionFactor>);

	TInstance(kind:NominalKind, declaration:DeclarationId, arguments:Array<CompilerType>);
	TNull;
	TNullable(element:CompilerType);
	TArray(element:CompilerType);
	TIterator(element:CompilerType);
	TMap(key:CompilerType, value:CompilerType);
	/** Invariant stored-field reference; writable paths can be viewed as readable paths. */
	TKeyPath(root:CompilerType, value:CompilerType, writable:Bool);
	/**
	 * A function type. `flags` marks the arguments a call may omit, as Haxe's `TFun` does (`(?x:Int)->Void`), and the
	 * function-typed arguments the function may keep (`@:escaping`, ADR 0015). It may be shorter than `arguments`, an argument
	 * past its end having no flag, so `[]` is a type with neither. `ArgumentFlags` reads and compares the flags.
	 */
	TFunction(arguments:Array<CompilerType>, result:CompilerType, flags:Array<Int>);

	/**
	 * A structural record type. The structure can contain itself: `typedef Tree = {children:Array<Tree>}` resolves to
	 * a value whose `children` element is this very constructor, sharing the same `fields` array. Such a type is
	 * named after its typedef (`SemanticSignature.recursiveAnonymousName`) rather than spelled from its fields.
	 *
	 * Any code that walks a type through `fields` must therefore stop when it meets a structure it is already inside:
	 * compare by pairs in progress (`TypeRelations.equals`), or remember the `fields` arrays already explored
	 * (`NativeLayout.containsNativeLayoutType`). Never stringify a `CompilerType` with `Std.string`; use
	 * `SemanticSignature.type`, which stops at the name.
	 */
	TAnonymous(name:String, fields:Array<AnonymousField>);

	/**
	 * A type the code fixes later than it declares it, as Haxe's monomorphs: `var list = []` is an `Array<TMonomorph>` until
	 * a `push` fills the variable. Only the typer makes and sees these; see `Monomorphs`.
	 */
	TMonomorph(cell:MonomorphCell);
}

/** A type variable: empty until the first use that fixes it fills it, then that type for good. */
class MonomorphCell {
	/** What this is the type of, as an error names it when nothing fixes it: `the type of local "x"`. */
	public final origin:String;

	public final span:compiler.core.Source.SourceSpan;

	public var bound:Null<CompilerType> = null;

	/**
	 * Whether nothing filling it is an error rather than Dynamic: a `new Map()`'s key and value, whose implementation Haxe
	 * picks from them (`Type parameters of multi type abstracts must be known`).
	 */
	public final mustBeFixed:Bool;

	/**
	 * The local whose declared type it is part of (`var x;`, `var list = []`), named when the declaration is typed, or null for one
	 * no local's type holds. When nothing fills it, the typer records that local as settled to Dynamic (`TypedProgram.unboundLocals`).
	 */
	public var localName:Null<String> = null;

	/** Where that local is declared. */
	public var localSpan:Null<compiler.core.Source.SourceSpan> = null;

	public function new(origin:String, span:compiler.core.Source.SourceSpan, mustBeFixed:Bool = false) {
		this.origin = origin;
		this.span = span;
		this.mustBeFixed = mustBeFixed;
	}
}

/** Resolved field contract used to compare structural anonymous types. */
typedef AnonymousField = {
	final name:String;
	final type:CompilerType;
	final optional:Bool;

	/** Not written through the structure: a `final` field, a `(default, null)` or `(default, never)` one, or a `function` field. */
	final isFinal:Bool;

	/**
	 * Set with `isFinal` for a field that is read-only without being `final`: a `(default, null)` or `(default, never)` field, or a
	 * `function` field. Haxe keeps the two apart where structures convert: a final field stands only for a final one, a read-only
	 * one only for one that is not final (STRUCTURE_VALUES.md, "Relations"). True or absent, never false: a type the query store
	 * gives back is compared with a typed one as text too.
	 */
	final ?readOnly:Bool;

	/** Property read access when not `DefaultAccess` (`NullAccess`, `NeverAccess`, `GetAccess`, `DynamicAccess`). Absent means `DefaultAccess`. */
	final ?readAccess:compiler.syntax.Ast.AstFieldAccess;

	/** Property write access when not `DefaultAccess` (`NullAccess`, `NeverAccess`, `SetAccess`, `DynamicAccess`). Absent means `DefaultAccess`. */
	final ?writeAccess:compiler.syntax.Ast.AstFieldAccess;
}
