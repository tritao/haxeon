package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.BindingStoragePlan;
import compiler.types.analysis.Scope;

/** Mutable state owned by one function or lambda while its body is checked. */
class TypingContext {
	/** Shared empty substitution map for non-generic bodies; never mutated. */
	public static final EMPTY_SUBSTITUTIONS:Map<String, CompilerType> =
		compiler.types.DeclarationIndex.NO_SUBSTITUTIONS;

	/** Whether an iterator chain inlined a lambda directly into this body, so unused mutable-capture cells can be pruned. */
	public var fusedIteratorLambda = false;

	/** Whether this body is a unit's outermost, which records the unit's reads until it is left (`TypingSession.enterBody`). */
	public var recordsReads = false;

	/**
	 * The generated helper this body types (`TypingSession.enterHelperBody`), and how much the program had made besides helper
	 * requests when it began (`TypingSession.madeBesidesRequests`).
	 */
	public var helper:Null<String> = null;

	public var madeAtEntry = 0;

	public final functionName:String;
	/** Source function whose body is being typed; generated bodies keep their declaration identity. */
	public final sourceFunctionName:String;
	public final owner:Null<String>;
	var cachedOwnerSymbol:compiler.core.Symbol.SymbolId = compiler.core.Symbol.SymbolId.NONE;
	public var name(get, never):String;
	public var lexicalOwner(get, never):Null<String>;
	public final typeSubstitutions:Map<String, CompilerType>;
	/**
	 * What the body's own type parameters stand for while the elaboration pass makes a decision typing left to it
	 * (`TypingSession.elaborateDecision`, `BodyTyper.elaborateGenericCall`): the decision is made on the body's own typing as
	 * typing it at those types would make it. Typing itself never sets it.
	 */
	public var localTypeRepresentation:Null<(CompilerType) -> CompilerType> = null;

	/**
	 * Warnings raised while typing this body and the lambdas written in it. They are kept with what the body becomes (a
	 * function or a field initializer), so a body reused unchanged by an incremental compile keeps them.
	 */
	public final warnings:Array<Diagnostic> = [];

	// The tables below are made with their first entry: most bodies record nothing in them.

	/**
	 * The function values this body passes to parameters that do not keep them (`ClosureEscapes.isBorrowedParameter`): each such
	 * argument as `ClosureEscapes.core` gives it, recorded when the call is resolved.
	 */
	var borrowed:Null<runtime.ObjectMap<compiler.types.TypedAst.TypedExpression, Bool>> = null;

	/** For each lambda written in this body, by name, the captures its own body keeps (`ClosureEscapes`). */
	var keptByLambda:Null<Map<String, Map<String, compiler.types.analysis.ClosureEscapes.ClosureEscape>>> = null;

	/** Declarations (by identity, `BindingWalker`) the body assigns, including from lambdas: they may need a cell to be captured. */
	var assigned:Null<Map<Int, Bool>> = null;

	/** The function values this body passes to parameters that do not keep them (`borrowed`). */
	public function borrowedArguments():runtime.ObjectMap<compiler.types.TypedAst.TypedExpression, Bool> {
		var table = borrowed;
		if (table == null)
			borrowed = table = new runtime.ObjectMap();
		return table;
	}

	/** The captures each lambda written in this body keeps, by lambda name (`keptByLambda`). */
	public function lambdaKeeps():Map<String, Map<String, compiler.types.analysis.ClosureEscapes.ClosureEscape>> {
		var table = keptByLambda;
		if (table == null)
			keptByLambda = table = [];
		return table;
	}

	/** Whether the body assigns the declaration `declaration` (`assigned`). */
	public function assignsDeclaration(declaration:Int):Bool {
		var table = assigned;
		return table != null && table.exists(declaration);
	}

	public function recordAssignedDeclaration(declaration:Int):Void {
		var table = assigned;
		if (table == null)
			assigned = table = [];
		table.set(declaration, true);
	}

	/** Where the body's `@:borrowed` local declarations start, by offset in its file. */
	var borrowedLocals:Null<Map<Int, Bool>> = null;

	public function recordBorrowedLocal(start:Int):Void {
		var table = borrowedLocals;
		if (table == null)
			borrowedLocals = table = [];
		table.set(start, true);
	}

	/** Whether the local declaration that starts at `start` is marked `@:borrowed`. */
	public function isBorrowedLocal(start:Int):Bool {
		var table = borrowedLocals;
		return table != null && table.exists(start);
	}

	/** The body's calls of `@:borrowed` local functions: where each ends, by where it starts. */
	var borrowedCalls:Null<Map<Int, Int>> = null;

	public function recordBorrowedCall(span:SourceSpan):Void {
		var table = borrowedCalls;
		if (table == null)
			borrowedCalls = table = [];
		table.set(span.start, span.end);
	}

	/** Whether the expression from `start` to `end` is a call of a local function marked `@:borrowed`. */
	public function isBorrowedCall(start:Int, end:Int):Bool {
		var table = borrowedCalls;
		return table != null && table.get(start) == end;
	}

	/** The function's root lexical scope and resolved receiver, when it has one. */
	public var scope:Null<Scope>;

	public var receiver:Null<CompilerType>;

	/**
	 * An instance field's initializer, or a lambda written in one: it may not read `this`, nor a member through it, as in Haxe
	 * ("Cannot access this or other member field in variable initialization").
	 */
	public var memberInitializer = false;

	/** Owns the transition from conservative names to resolved lexical IDs. */
	public final storage = new BindingStoragePlan();

	/** The body's names as its resolver resolves them (`BodyResolution`); a lambda's are its function's. */
	public var resolution:Null<compiler.types.analysis.BodyResolution> = null;

	/**
	 * The parameters of the function `resolution` is read for, whose types are the copy's (`BodyResolution.declarationType`);
	 * null where the resolution is of no function's body (an initializer).
	 */
	public var parameters:Null<Array<compiler.syntax.Ast.AstArgument>> = null;

	/** The type a block expression's result local (a try expression's) has: the type the block is expected to have. */
	public var resultLocalTypes:Null<Map<String, CompilerType>> = null;
	/** The `scoped` locals, with their names, used to reject conversions that erase their lifetime. */
	public var scopedBindings:Null<Map<compiler.types.TypedAst.TypedLocal, String>> = null;
	/** Numbers the temporaries the body makes; its lambdas share it with it, as they share its resolution. */
	public var temporaries:compiler.syntax.Ast.TemporaryNumbers;

	public var nullableInterfaceTemporary:Int = 0;
	public var nullableAbstractTemporary:Int = 0;
	public var nullableDefaultTemporary:Int = 0;
	public var arrayTakeTemporary:Int = 0;
	public var assignedValueTemporary:Int = 0;

	public var loopDepth:Int = 0;

	/** True while typing the compiler-lowered state machine of an `async` function or lambda (ADR 0045). */
	public var inAsyncLowering = false;

	/** The `std.async.AsyncTask<T>` that an `async` body with an `await` runs as. */
	public var asyncTaskType:Null<CompilerType> = null;

	/**
	 * Typed for the editor alone, after the body failed (`TypingSession.typePartialBodies`): a block keeps the statements that
	 * typed and goes on past one that failed, and the checks of the body as a whole are left out. Its lambdas are typed so too.
	 */
	public var keepsPartial = false;

	/** The switches with structure patterns being typed, by span, with the fields their tuples read (`StructurePatterns`). */
	public var structureSwitches:Null<Array<{span:compiler.core.Source.SourceSpan, columns:Array<String>}>> = null;

	/** The patterns of `value.match(pattern)` being typed, which bind no names (`BodyTyper.declarePatternName`). */
	public var postfixMatchPatterns:Null<Array<compiler.core.Source.SourceSpan>> = null;

	public inline function ensureResultLocalTypes():Map<String, CompilerType> {
		var map = resultLocalTypes;
		if (map == null)
			resultLocalTypes = map = [];
		return map;
	}

	public inline function ensureScopedBindings():Map<compiler.types.TypedAst.TypedLocal, String> {
		var map = scopedBindings;
		if (map == null)
			scopedBindings = map = [];
		return map;
	}

	public inline function ensureStructureSwitches():Array<{span:compiler.core.Source.SourceSpan,
		columns:Array<String>}> {
		var list = structureSwitches;
		if (list == null)
			structureSwitches = list = [];
		return list;
	}

	public inline function ensurePostfixMatchPatterns():Array<compiler.core.Source.SourceSpan> {
		var list = postfixMatchPatterns;
		if (list == null)
			postfixMatchPatterns = list = [];
		return list;
	}

	/** Nesting depth of an explicit `@:privateAccess` expression or statement. */
	public var privateAccessDepth:Int = 0;

	/** The null-safety mode the body is checked in (`NullSafety.enter`); a lambda's is its function's. */
	public var nullSafetyMode:compiler.NullSafetyRule.NullSafetyMode = Off;

	/** Nesting depth of an expression or statement marked `@:nullSafety(Off)`, which is not checked. */
	public var nullSafetyOffDepth:Int = 0;

	/** Nesting depth of an `unsafe { ... }` region or `unsafe` function body (`ScopeMetadata.Unsafe`). */
	public var unsafeDepth:Int = 0;

	/**
	 * Whether the body is a lambda, or is in one, that may run later than where it is written: a function value not passed
	 * straight to a call. Strict trusts no narrowing of a `var` it captures (`keepsCaptureNarrowing`).
	 */
	public var nullSafetyClosure = false;

	var narrowedCaptures:Null<Map<String, Bool>> = null;

	/** The capture `field` is of a local that is never written again: its narrowing holds whenever this lambda runs. */
	public function keepCaptureNarrowing(field:String):Void (narrowedCaptures == null
		? narrowedCaptures = [] : narrowedCaptures).set(field, true);

	/** Whether Strict trusts what flow had proved of the capture `field` where this lambda is made. */
	public function keepsCaptureNarrowing(field:String):Bool {
		var kept = narrowedCaptures;
		return !nullSafetyClosure || (kept != null && kept.exists(field));
	}

	/** Enters (`delta` 1) or leaves (-1) a statement or expression with `metadata` (`@:privateAccess`, `@:nullSafety(Off)`). */
	public function scopeMetadata(metadata:compiler.syntax.Ast.ScopeMetadata, delta:Int):Void
		switch metadata {
			case PrivateAccess:
				privateAccessDepth += delta;
			case NullSafetyOff:
				nullSafetyOffDepth += delta;
			case Generated:
				generatedDepth += delta;
			case Unsafe:
				unsafeDepth += delta;
			case NullableOnly, Borrowed, Tested:
		}

	/** How many `Generated` scopes (code the compiler wrote, `ScopeMetadata.Generated`) the expression being typed is in. */
	public var generatedDepth:Int = 0;

	/** The scope of the expression being typed, whose flow facts the null-safety checker reads. */
	public var flowScope:Null<compiler.types.analysis.Scope> = null;

	/**
	 * The result the body's `return`s give, as its statements are typed against it (`BodyTyper.typeColumnarBlock`), so a
	 * block or `try` inside an expression returns the same: null while a lambda's result is inferred from its returns
	 * (`inferredResult`).
	 */
	public var expectedReturnType:Null<CompilerType> = TVoid;
	public var inferredResult:Null<CompilerType>;
	public var contextualVoidLambda:Bool = false;

	inline function get_name():String
		return functionName;

	/**
	 * Takes the state `typed` was left in when its body was typed, for code made later in this context in its place: the body's
	 * decisions, made for a representation of a generic body typed once as `typed` (`GenericBody`). What is numbered goes on from
	 * where `typed` stopped, apart from it (`temporaries`, which its lambdas share with it); its cells and warnings are this
	 * context's own.
	 */
	public function adoptState(typed:TypingContext, temporaries:compiler.syntax.Ast.TemporaryNumbers):Void {
		localTypeRepresentation = typed.localTypeRepresentation;
		borrowed = typed.borrowed;
		keptByLambda = typed.keptByLambda;
		assigned = typed.assigned;
		scope = typed.scope;
		receiver = typed.receiver;
		memberInitializer = typed.memberInitializer;
		resolution = typed.resolution;
		parameters = typed.parameters;
		resultLocalTypes = typed.resultLocalTypes;
		scopedBindings = typed.scopedBindings;
		this.temporaries = temporaries;
		nullableInterfaceTemporary = typed.nullableInterfaceTemporary;
		nullableAbstractTemporary = typed.nullableAbstractTemporary;
		nullableDefaultTemporary = typed.nullableDefaultTemporary;
		arrayTakeTemporary = typed.arrayTakeTemporary;
		assignedValueTemporary = typed.assignedValueTemporary;
		loopDepth = typed.loopDepth;
		structureSwitches = typed.structureSwitches;
		postfixMatchPatterns = typed.postfixMatchPatterns;
		privateAccessDepth = typed.privateAccessDepth;
		nullSafetyMode = typed.nullSafetyMode;
		nullSafetyOffDepth = typed.nullSafetyOffDepth;
		unsafeDepth = typed.unsafeDepth;
		generatedDepth = typed.generatedDepth;
		nullSafetyClosure = typed.nullSafetyClosure;
		narrowedCaptures = typed.narrowedCaptures;
		flowScope = typed.flowScope;
		expectedReturnType = typed.expectedReturnType;
		inferredResult = typed.inferredResult;
		contextualVoidLambda = typed.contextualVoidLambda;
	}

	inline function get_lexicalOwner():Null<String>
		return owner;

	/** The `SymbolId` of `lexicalOwner`, interned once per context when first requested. */
	public function lexicalOwnerSymbol():compiler.core.Symbol.SymbolId {
		var cached = cachedOwnerSymbol;
		if (cached != compiler.core.Symbol.SymbolId.NONE)
			return cached;
		var current = owner;
		if (current == null)
			return compiler.core.Symbol.SymbolId.NONE;
		return cachedOwnerSymbol = compiler.core.Symbol.SymbolTable.intern(current);
	}

	public function new(name:String, ?typeSubstitutions:Map<String, CompilerType>, ?lexicalOwner:String,
			?sourceFunctionName:String, ?temporaries:compiler.syntax.Ast.TemporaryNumbers) {
		this.functionName = name;
		this.sourceFunctionName = sourceFunctionName == null ? name : sourceFunctionName;
		this.owner = lexicalOwner;
		this.typeSubstitutions = typeSubstitutions == null ? EMPTY_SUBSTITUTIONS : typeSubstitutions;
		this.temporaries = temporaries == null
			? new compiler.syntax.Ast.TemporaryNumbers(compiler.syntax.Ast.TemporaryNumbers.TYPER) : temporaries;
	}
}
