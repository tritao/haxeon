package compiler.types.typing;

import compiler.semantic.UnitKind;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstFunctions;
import compiler.types.DeclarationTypes;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;

/** The type an unannotated argument's default value gives it, with `owner` the declaration whose statics it names bare. */
typedef DefaultValueType = (value:AstExpression, owner:Null<String>) -> Null<CompilerType>;

/** A field's initializer typed in its own unit (`UnitKind.Initializer`), as `DeclarationTypeTable.fieldInitializer` gives it to its slot. */
typedef FieldInitializerUnit = {
	/** The field's type: its annotation, or its initializer's; Dynamic for an unannotated field whose initializer failed. */
	final type:CompilerType;

	/** The typed initializer, or null when its typing failed (its error is recorded). */
	final initializer:Null<TypedBody>;

	final warnings:Null<Array<Diagnostic>>;

	/** What typing the unit produced, merged at the field's own place in declaration order; null when it failed. */
	final output:Null<TypingOutput>;
}

/** An unannotated function's body typed for its signature (`DeclarationTyping.typeInferredFunction`). */
typedef InferredFunction = {
	final typed:TypedFunction;

	/** Whether the typing is the one the function's own slot keeps; otherwise only its signature is, and its output is dropped. */
	final kept:Bool;
}

/**
 * What typing an unannotated function's body for its signature passes between the table and `BodyTyper.typeFunction`: the
 * provisional signature a read of the function gets while its body is typed (its type variables, of the body's own frame), and the
 * signature once that frame is settled.
 */
class FunctionInference {
	final onProvisional:(InferredSignature) -> Void;

	/** The settled signature, set when the body has been typed. */
	public var signature(default, null):Null<InferredSignature> = null;

	public function new(@:escaping onProvisional:(InferredSignature) -> Void)
		this.onProvisional = onProvisional;

	public function provisional(signature:InferredSignature):Void
		onProvisional(signature);

	public function settle(signature:InferredSignature):Void
		this.signature = signature;
}

/** A function whose signature its body gave, typed in its own unit, as its slot takes it (`DeclarationTypeTable.functionUnit`). */
typedef FunctionUnit = {
	final signature:InferredSignature;

	/** The typed function, or null when its typing failed (its error is recorded). */
	final typed:Null<TypedFunction>;

	/** What typing the unit produced, merged at the function's own place in declaration order; null when it failed. */
	final output:Null<TypingOutput>;
}

/** How the table types an unannotated declaration's initializer or body: the typer's side of the query. */
interface DeclarationTyping {
	/**
	 * Types `field`'s initializer in a body context of its own, within the unit begun for it: against `type`, or, unannotated
	 * (`type` null), giving the field its initializer's type, with `provisional` called with the type a read of the field itself
	 * gets meanwhile.
	 */
	function typeFieldInitializer(owner:AstClass, field:AstField, type:Null<CompilerType>,
			provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<Diagnostic>,
				type:CompilerType
			};

	/** The type of the unannotated inline field `field`: its constant's (`InlineConstantResolver`), typed once on demand. */
	function inlineFieldType(owner:AstClass, field:AstField):CompilerType;

	/**
	 * Types the body of the unannotated function `fn` (key `key`) within the unit begun for it, giving `inference` its provisional
	 * and then its settled signature: as its own slot types it, when this build types it there (`kept`), or otherwise with its own and
	 * its owner's type parameters, for the signature alone (a generic function, a generic class's method, an abstract's instance
	 * method, or one this build does not type again and no earlier build gave a signature).
	 */
	function typeInferredFunction(fn:AstFunction, key:String, inference:FunctionInference):InferredFunction;

	/** The shape of owner specialization `request`: its fields' types and method signatures, without bodies (`ownerShape`). */
	function typeOwnerShape(request:GenericOwnerRepresentation):compiler.types.TypedAst.TypedClass;
}

/** Where an unannotated function's signature stands; see `FieldState`. */
private enum FunctionState {
	/** Its body is being typed; a read of the function from its own body gets `provisional` (null before it exists). */
	InProgress(provisional:Null<InferredSignature>);

	/** Typed, with the unit kept for the function's own slot. */
	Typed(unit:FunctionUnit);

	/** Known without a unit of this build: typed by an earlier build (`seedFunction`), or for the signature alone. */
	Known(signature:InferredSignature);

	/** Its body failed, or it is in a cycle: reported once, by its own unit, and Dynamic to every reader where unannotated. */
	Failed;
}

/** Where an unannotated field's type stands (docs/design/LAZY_DECLARATION_TYPING.md, "The query"). */
private enum FieldState {
	/** Its initializer is being typed; a read of the field from its own initializer gets `provisional` (null before it exists). */
	InProgress(provisional:Null<CompilerType>);

	/** Typed, with the unit kept for the field's own slot. */
	Typed(unit:FieldInitializerUnit);

	/** Known without a unit of this build: typed by an earlier build (`seedField`), or an inline constant's. */
	Known(type:CompilerType);

	/** Its initializer failed, or it is in a cycle: reported once, by its own unit, and Dynamic to every reader. */
	Failed;
}

/**
 * The typer's answer to DeclarationTypes, owned by the TypingSession program view and given to DeclarationIndex by
 * TypingSession.bindSemantic.
 *
 * An unannotated declaration's type is its initializer's or body's, typed the first time anything needs it, in its own unit (a
 * field's `UnitKind.Initializer`, a function's own body) with its own type-variable frame, whose settling makes the type final. The
 * typing is kept: the unit's output is merged at the declaration's own place in declaration order when `ProgramTyper` reaches it
 * (`fieldInitializer`, `functionUnit`), whoever forced it. A declaration whose typing fails, or that is in a cycle of declarations
 * each needing the next one's type, is Dynamic to its readers where unannotated, with one diagnostic.
 *
 * Each declaration has a stable key, the name the program's signature table gives it: `Owner.member` for a field or method, the
 * function's name for a module function. Entries and the reads recorded for invalidation use it, never an AST node's identity,
 * since a warm session replaces the AST of an edited module.
 */
class DeclarationTypeTable implements DeclarationTypes {
	final declared:DeclaredTypes;

	/**
	 * The key of each declaration's function, and of those whose signature the source leaves, in part, to their bodies (a result or
	 * an argument without a type): the only signatures typed here, and the only signature reads that are recorded.
	 */
	public final keys:DeclarationKeys;
	var session:Null<TypingSession>;
	var typing:Null<DeclarationTyping>;
	var program:Null<compiler.syntax.Ast.AstProgram>;
	var classes:Null<compiler.semantic.DeclarationTable<AstClass>>;

	/** The unannotated fields typed, being typed, failed or known, by key: on a worker clone, those it forced itself. */
	final fields:Map<String, FieldState>;

	/** The parent's field states, which a worker clone reads and never writes (`fieldState`). */
	var parentFields:Null<Map<String, FieldState>>;

	/** The unannotated functions typed, being typed, failed or known, by key. */
	final functions:Map<String, FunctionState>;

	/** Whether this table belongs to a parallel worker (all unannotated declarations are pre-forced; owner shapes are replayed on main). */
	final isWorker:Bool;

	/** The keys of the declarations whose initializers or bodies are being typed, outermost first. */
	final forcing:Array<String> = [];

	/** The declarations found in a cycle: whatever their typing gives once the cycle is reported, they are failed. */
	final inCycle:Map<String, Bool> = [];

	/** Each declaration's place in declaration order, built the first time a cycle is reported. */
	var declarationOrder:Null<Map<String, Int>> = null;

	/**
	 * The type of an unannotated argument's default value, which the body typer gives; null in a session no body typer binds, where
	 * such an argument is Dynamic.
	 */
	var defaultValueType:Null<DefaultValueType>;

	/** The unannotated functions being typed, by key, for the span of a cycle diagnostic. */
	final forcedFunctions:Map<String, AstFunction> = [];

	/** Read-only parent function signatures consulted first on a worker clone. */
	var parentFunctions:Null<Map<String, FunctionState>>;

	/** The shapes of the owner specializations requested in this build, by name (`requestOwnerShape`). */
	final ownerShapes:Map<String, compiler.types.TypedAst.TypedClass> = [];

	/** The owner specializations whose shape is being made. */
	final shaping:Map<String, Bool> = [];

	/**
	 * Whether a function's signature was asked for that this table had no seed of and no typer to make: the reader got Dynamic,
	 * which is not what a build gives it.
	 */
	public var unanswered(default, null) = false;

	/** The signature an earlier build gave an unannotated function this build does not type again (`seedFunctions`). */
	var previousSignature:Null<(String) -> Null<InferredSignature>> = null;

	/** The functions this build types again, which are never seeded. */
	var selected:Null<Map<String, Bool>> = null;

	/** The functions whose signature an earlier build gave (`seedFunctions`), until `--check-reuse` has typed them again. */
	final seeded:Map<String, Bool> = [];

	/** Whether a seeded signature is checked against its body typed again, on its first read (`--check-reuse`). */
	var checkingSeeds = false;

	/**
	 * A table of `semantic`'s declarations. Their keys come from `moduleKeys`, the keys the session keeps for each module's canonical
	 * declarations, and are made here only for the functions the semantic program made; with `check` (`--check-reuse`) they are
	 * compared with keys made from the whole program.
	 */
	public function new(declared:DeclaredTypes, semantic:Null<SemanticProgram>,
			defaultValueType:Null<DefaultValueType>,
			?session:TypingSession,
			?typing:DeclarationTyping, ?moduleKeys:Array<ModuleDeclarationKeys>, check:Bool = false,
			?workerParent:DeclarationTypeTable, ?cachedKeys:DeclarationKeys) {
		this.declared = declared;
		this.defaultValueType = defaultValueType;
		this.session = session;
		this.typing = typing;
		this.isWorker = workerParent != null;
		this.fields = [];
		this.functions = [];
		this.parentFields = workerParent != null ? workerParent.fields : null;
		this.parentFunctions = workerParent != null ? workerParent.functions : null;
		this.program = workerParent != null ? workerParent.program
			: (semantic != null
			? semantic.program : throw new InternalError("DeclarationTypeTable requires semantic program"));
		this.classes = workerParent != null ? (session == null ? workerParent.classes : session.declarations.classes)
			: (semantic != null ? semantic.declarations.classes
			: throw new InternalError("DeclarationTypeTable requires semantic program"));
		this.keys = workerParent != null ? workerParent.keys.workerClone()
			: cachedKeys != null ? cachedKeys
			: new DeclarationKeys(semantic != null
			? semantic : throw new InternalError("DeclarationTypeTable requires semantic program"),
			moduleKeys == null ? [] : moduleKeys);
		if (workerParent == null && check && semantic != null)
			keys.check(semantic);
	}

	/**
	 * A worker-local view of this table for parallel body typing. It reads this table's field and function states, which the
	 * workers share, and never writes them: what a worker forces that was not pre-forced is its own.
	 */
	public function workerClone(workerSession:TypingSession, workerDeclared:DeclaredTypes,
			@:escaping workerDefaultValueType:Null<DefaultValueType>):DeclarationTypeTable
		return new DeclarationTypeTable(workerDeclared, null, workerDefaultValueType, workerSession, null, null, false,
			this);

	/** Binds `typing` to a worker-cloned table so specialized generic functions can force their own signatures locally. */
	public function bindTyping(typing:DeclarationTyping):Void
		this.typing = typing;

	/**
	 * Makes the shape of owner specialization `request` once, when it is first requested in this build, and keeps it (ADR 0036): a
	 * function naming the owner can be lowered before the drain types the owner's bodies. A shape is written once and never
	 * changed; one being made is not asked for again by the owners it names (a field of its own type).
	 */
	public function requestOwnerShape(request:GenericOwnerRepresentation):Void {
		if (isWorker)
			return;
		var typing = this.typing;
		if (typing == null || ownerShapes.exists(request.name) || shaping.exists(request.name))
			return;
		shaping.set(request.name, true);
		var shape = try typing.typeOwnerShape(request) catch (error:Exception) {
			shaping.remove(request.name);
			throw error;
		}
		shaping.remove(request.name);
		ownerShapes.set(request.name, shape);
	}

	/** The shape `requestOwnerShape` made for owner specialization `name`, or null when it was not requested in this build. */
	public function ownerShape(name:String):Null<compiler.types.TypedAst.TypedClass>
		return ownerShapes.get(name);

	/**
	 * Records that the unit being typed read the signature of `fn`: a class's members name its methods but leave their signatures
	 * to facts of their own, which the code that resolves a method's types reads here.
	 */
	inline function readSignatureOf(fn:AstFunction):Void {
		var typingSession = session;
		if (typingSession != null) {
			var key = keys.key(fn);
			if (key != null)
				typingSession.readSignature(key);
		}
	}

	/**
	 * Makes `copy`, a function rewritten from the declaration `original` with the same arguments and result (an abstract's
	 * constructor as a construction inlines it), read the original's signature.
	 */
	public function alias(copy:AstFunction, original:AstFunction):Void
		keys.alias(copy, original);

	/** The stable key of the declaration `fn` is, or null for a function no declaration holds (a closure, a specialization). */
	public function functionKey(fn:AstFunction):Null<String>
		return keys.key(fn);

	/** Whether `fn`'s signature is left, in part, to its body: then this table types it (`functionUnit`). */
	public function isInferred(fn:AstFunction):Bool
		return keys.inferredKey(fn) != null;

	/** The stable key of `owner`'s field `field`. */
	public static function fieldKey(owner:String, field:AstField):String
		return owner + "." + field.name;

	/**
	 * An unannotated field's type is kept in its class's own type parameters (`TTypeParameter`), as an annotation resolves, and
	 * substituted for each reader.
	 */
	public function fieldType(owner:String, field:AstField, ?substitutions:Map<String, CompilerType>):CompilerType {
		if (field.type != null)
			return declared.fieldType(owner, field, substitutions);
		var key = fieldKey(owner, field);
		// An inline constant's type is its value's, typed as a shared unit of its own (`InlineConstantResolver`).
		if (session != null)
			session.readUnit(field.isInline
				? UnitKind.inlineConstant(key) : UnitKind.initializer(owner,
				field.name));
		return switch fieldState(key) {
			case Typed(unit): substitute(unit.type, substitutions);
			case Known(type): substitute(type, substitutions);
			case Failed: TDynamic;
			case InProgress(provisional):
				// Read from its own initializer: the type variable the initializer's type fills, as Haxe gives a self-reference.
				if (forcing[forcing.length - 1] == key) provisional == null ? TDynamic : provisional;
				else cycle(key);
			case null:
				if (typing == null)
					fallbackUnforcedFieldType(owner, field, substitutions);
				else
					substitute(force(owner, field, key), substitutions);
		};
	}

	/**
	 * Post-typing fallback when read-only queries (`ApiModelBuilder`, hover) ask for an unannotated field that typing never
	 * forced after `endTyping()` released the typer and session: infers simple literal initializers and otherwise defers to
	 * `DeclaredTypes`.
	 */
	function fallbackUnforcedFieldType(owner:String, field:AstField,
			substitutions:Null<Map<String, CompilerType>>):CompilerType {
		var initializer = field.initializer;
		if (initializer != null) {
			var literal = literalInitializerType(initializer);
			if (literal != null)
				return literal;
		}
		return declared.fieldType(owner, field, substitutions);
	}

	static function literalInitializerType(expression:AstExpression):Null<CompilerType>
		return switch compiler.syntax.AstPredicates.unannotatedExpression(expression) {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case Int64Literal(_, _): TInt64;
			case FloatLiteral(_, _): TFloat;
			case StringLiteral(_, _): TString;
			case BoolLiteral(_, _): TBool;
			case Negate(operand, _):
				var inner = literalInitializerType(operand);
				inner != null && (inner.match(TInt) || inner.match(TFloat) || inner.match(TInt64)) ? inner : null;
			default: null;
		};

	/** The state of unannotated field `key`: this table's, else, on a worker clone, its parent's. */
	inline function fieldState(key:String):Null<FieldState> {
		var state = fields.get(key), parent = parentFields;
		return state == null && parent != null ? parent.get(key) : state;
	}

	/**
	 * `type` with each type parameter `substitutions` names replaced, including inside anonymous structures
	 * (e.g. body-inferred methods returning `{key: Int, value: T}`).
	 */
	public static function substitute(type:CompilerType, substitutions:Null<Map<String, CompilerType>>):CompilerType {
		if (substitutions == null || compiler.types.DeclarationIndex.isEmpty(substitutions))
			return type;
		return GenericElaboration.substitute(type, null, substitutions);
	}

	/** Gives the unannotated field `key` of a class this build does not type again the type an earlier build gave it. */
	public function seedField(key:String, type:CompilerType):Void
		if (!fields.exists(key))
			fields.set(key, Known(type));

	/**
	 * Gives the unannotated functions this build does not type again the signatures an earlier build gave them
	 * (`ModuleSessionRecord.inferredSignatures`, which `previous` reads by key), each when it is first read: each is unchanged and, by the
	 * invalidation rule, so is every type its body read (docs/design/LAZY_DECLARATION_TYPING.md, "Warm builds: reused
	 * declarations"). With `check` (`--check-reuse`), the first read of a seeded signature types the body again and fails, naming the
	 * function, when the signature differs.
	 */
	public function seedFunctions(@:escaping previous:(String) -> Null<InferredSignature>, selected:Map<String, Bool>,
			check:Bool):Void {
		previousSignature = previous;
		this.selected = selected;
		checkingSeeds = check;
	}

	/** Seeds an unannotated, unchanged field with its previously typed initializer unit. */
	public function seedFieldUnit(owner:String, field:AstField, unit:FieldInitializerUnit):Void {
		var key = fieldKey(owner, field);
		if (!fields.exists(key))
			fields.set(key, Typed(unit));
	}

	/**
	 * Lets go of what only typing the program needs, once it is typed: the typing session, typer, default-value closure,
	 * typed initializer/function bodies and outputs, owner shapes, and looked-up keys, which `DeclarationIndex.types`
	 * would otherwise keep alive across warm requests while only resolved field types and inferred signatures are needed.
	 */
	public function endTyping():Void {
		previousSignature = null;
		selected = null;
		session = null;
		typing = null;
		defaultValueType = null;
		program = null;
		classes = null;
		parentFields = null;
		parentFunctions = null;
		declarationOrder = null;
		forcing.truncate(0);
		forcedFunctions.clear();
		inCycle.clear();
		ownerShapes.clear();
		shaping.clear();
		seeded.clear();
		var knownFields:Array<{key:String, type:CompilerType}> = [];
		for (key => state in fields)
			switch state {
				case Typed(unit): knownFields.push({key: key, type: unit.type});
				default:
			}
		for (entry in knownFields)
			fields.set(entry.key, Known(entry.type));
		var knownFunctions:Array<{key:String, signature:InferredSignature}> = [];
		for (key => state in functions)
			switch state {
				case Typed(unit): knownFunctions.push({key: key, signature: unit.signature});
				default:
			}
		for (entry in knownFunctions)
			functions.set(entry.key, Known(entry.signature));
		keys.forgetLookups();
	}

	/** Seeds the unannotated function `fn` (key `key`) with the signature an earlier build gave it, if any; whether it did. */
	function seed(fn:AstFunction, key:String):Bool {
		var previous = previousSignature, selected = this.selected;
		if (previous == null || selected == null)
			return false;
		if (selected.exists(key))
			return false;
		var signature = previous(key);
		if (signature == null)
			return false;
		if (!hasShapeOf(fn, signature))
			throw new InternalError('Function "$key" is seeded with a signature of another shape: its source changed, but it was not selected');
		functions.set(key, Known(signature));
		seeded.set(key, true);
		return true;
	}

	/** Whether `signature` has an entry exactly where `fn` leaves its signature to its body. */
	static function hasShapeOf(fn:AstFunction, signature:InferredSignature):Bool {
		if (signature.arguments.length != fn.arguments.length
			|| (signature.result != null) != AstFunctions.isInferred(fn.result))
			return false;
		for (index in 0...fn.arguments.length)
			if ((signature.arguments[index] != null) != AstFunctions.isInferred(fn.arguments[index].type))
				return false;
		return true;
	}

	/** The types of the unannotated fields typed or known so far, by key; not those that failed. */
	public function knownFieldTypes():Map<String, CompilerType> {
		var result:Map<String, CompilerType> = [];
		for (key => state in fields)
			switch state {
				case Typed(unit): result.set(key, unit.type);
				case Known(type): result.set(key, type);
				case InProgress(_), Failed:
			}
		return result;
	}

	/**
	 * The signatures of the unannotated functions whose bodies this build typed, by key, which the next build seeds the ones it does
	 * not type again with; not the seeded ones, nor those that failed.
	 */
	public function typedSignatures():Map<String, InferredSignature> {
		var result:Map<String, InferredSignature> = [];
		for (key => state in functions)
			if (!seeded.exists(key))
				switch state {
					case Typed(unit): result.set(key, unit.signature);
					case Known(signature): result.set(key, signature);
					case InProgress(_), Failed:
				}
		return result;
	}

	/**
	 * Hydrates a stripped field initializer whose resolved `type` was already restored from a stored module (whether the
	 * source declaration had an explicit type annotation or was inferred and seeded as `Known(type)`).
	 */
	public function hydrateStoredFieldInitializer(owner:AstClass, field:AstField,
			type:CompilerType):FieldInitializerUnit
		return typeUnit(owner, field, type);

	/**
	 * `field`'s initializer typed in its own unit, for its slot in `ProgramTyper.typeClass`: typed now when it is annotated (with
	 * type `type`); for an unannotated field the unit the query typed it in, typed now if nothing has read its type yet.
	 */
	public function fieldInitializer(owner:AstClass, field:AstField, type:CompilerType):FieldInitializerUnit {
		if (field.type != null)
			return typeUnit(owner, field, type);
		var key = fieldKey(owner.name, field);
		if (fieldState(key) == null)
			force(owner.name, field, key);
		return switch fieldState(key) {
			case Typed(unit): unit;
			case Failed: {
				type: TDynamic,
				initializer: null,
				warnings: null,
				output: null
			};
			case state: throw new InternalError('Field "$key" reaches its slot as $state');
		};
	}

	function force(owner:String, field:AstField, key:String):CompilerType {
		// Not a read of the unit that asks: it read the field and the unit its type comes from (`fieldType`), whether or not this
		// table has the type yet, which depends on what was asked before it.
		var classDecl = classes == null ? null : classes.entry(owner);
		if (typing == null || session == null || classDecl == null || field.initializer == null)
			throw new InternalError('Unannotated field "$key" has no initializer the typer can type');
		if (field.isInline) {
			// An inline constant is typed once, on demand, by its own resolver, which reports its cycles.
			var type = requiredTyping().inlineFieldType(classDecl, field);
			fields.set(key, Known(type));
			return type;
		}
		fields.set(key, InProgress(null));
		forcing.push(key);
		var unit = try typeUnit(classDecl, field, null) catch (error:Exception) {
			forcing.pop();
			fields.set(key, Failed);
			throw error;
		}
		forcing.pop();
		if (unit.output == null || inCycle.exists(key)) {
			fields.set(key, Failed);
			return TDynamic;
		}
		fields.set(key, Typed(unit));
		return unit.type;
	}

	/**
	 * Types `field`'s initializer as a unit of its own, wherever it is first needed: a clean body context, frame and output, and a
	 * checkpoint to return to if it fails, which records its error once. A cycle found inside it is passed on to the declaration it
	 * was found on, which recovers from it for all the cycle's members.
	 */
	function typeUnit(owner:AstClass, field:AstField, type:Null<CompilerType>):FieldInitializerUnit {
		var typing = requiredTyping(),
			typingSession = requiredSession(),
			key = fieldKey(owner.name, field),
			mark = typingSession.checkpoint(),
			begun = typingSession.beginDeclarationUnit();
		try {
			var typed = typing.typeFieldInitializer(owner, field, type,
				provisional -> fields.set(key, InProgress(provisional)));
			typingSession.endDeclarationUnit(begun);
			return {
				type: typed.type,
				initializer: typed.initializer,
				warnings: typed.warnings,
				output: begun.unit
			};
		} catch (error:CompileError) {
			if ((error is DeclarationCycle) && (cast error:DeclarationCycle).target != key)
				throw error;
			typingSession.recover(mark, error);
			typingSession.leavesOutBodies = true;
			return {
				type: type == null ? TDynamic : type,
				initializer: null,
				warnings: null,
				output: null
			};
		}
	}

	/**
	 * The argument types of `fn` as callers see them. Argument and result reads are recorded under the same key: before typing, the
	 * coarse rule of slice 2 cannot tell which part of an inferred signature an edit changed.
	 */
	public function argumentTypes(fn:AstFunction, ?substitutions:Map<String, CompilerType>):Array<CompilerType> {
		readSignatureOf(fn);
		var key = keys.inferredKey(fn);
		if (key == null)
			return [for (argument in fn.arguments) {
				var defaultValue = argument.defaultValue;
				declared.argumentType(argument, substitutions,
					(DeclaredTypes.typedByDefault(argument) && defaultValue != null
					&& defaultValueType != null) ? defaultValueType(defaultValue, defaultOwner(fn)) : null);
			}];
		if (session != null)
			session.readUnit(key);
		var signature = functionSignature(fn, key);
		return [for (index in 0...fn.arguments.length) {
			var argument = fn.arguments[index],
				inferred = signature == null ? null : signature.arguments[index];
			if (inferred != null) substitute(inferred, substitutions);
			else if (AstFunctions.isInferred(argument.type))
				failedArgumentType(argument);
			else declared.argumentType(argument, substitutions, null);
		}];
	}

	/** The declaration whose statics a default value of `fn` names bare: its owner's, null for a module function. */
	function defaultOwner(fn:AstFunction):Null<String> {
		var key = keys.key(fn);
		return key == null ? null : compiler.core.QualifiedName.parent(key);
	}

	/**
	 * The type the body of `fn` gave its unannotated argument `index`, in the function's own and its owner's type parameters, not
	 * substituted: what a call infers those parameters from, as it does from an annotation. Null where the argument is annotated, or
	 * the body failed.
	 */
	public function inferredArgumentType(fn:AstFunction, index:Int):Null<CompilerType> {
		var key = keys.inferredKey(fn);
		if (key == null)
			return null;
		if (session != null)
			session.readUnit(key);
		var signature = functionSignature(fn, key);
		return signature == null ? null : signature.arguments[index];
	}

	public function resultType(fn:AstFunction, ?substitutions:Map<String, CompilerType>):CompilerType {
		readSignatureOf(fn);
		var key = keys.inferredKey(fn);
		if (key == null)
			return declared.resultType(fn, substitutions);
		if (session != null)
			session.readUnit(key);
		if (!AstFunctions.isInferred(fn.result))
			return declared.resultType(fn, substitutions);
		var signature = functionSignature(fn, key), result = signature == null ? null : signature.result;
		return result == null ? TDynamic : substitute(result, substitutions);
	}

	/** An unannotated argument of a function whose body failed: Dynamic, nullable when the argument is optional. */
	static function failedArgumentType(argument:compiler.syntax.Ast.AstArgument):CompilerType
		return compiler.syntax.AstPredicates.isNullableArgument(argument) ? TNullable(TDynamic) : TDynamic;

	/**
	 * The signature the body of the unannotated function `fn` gives it, typing the body now if nothing has read it yet; null when the
	 * body failed or is in a cycle. Read from its own body, it is the provisional signature, whose type variables the body fixes.
	 */
	function functionSignature(fn:AstFunction, key:String):Null<InferredSignature> {
		var state = functions.get(key);
		if (state == null && parentFunctions != null)
			state = parentFunctions.get(key);
		return switch state {
			case Typed(unit): unit.signature;
			case Known(signature):
				if (checkingSeeds && seeded.exists(key))
					checkSeed(fn, key, signature);
				signature;
			case Failed: null;
			case InProgress(provisional):
				if (forcing[forcing.length - 1] != key) {
					cycle(key);
					null;
				} else {
					if (provisional == null)
						throw new InternalError('Function "$key" is read before its provisional signature exists');
					provisional;
				}
			case null:
				if (!seed(fn, key)) {
					if (typing == null) {
						unanswered = true;
						return null;
					}
					forceFunction(fn, key);
				}
				functionSignature(fn, key);
		};
	}

	/**
	 * `--check-reuse`: types the body of the seeded function `key` again, for its signature alone, and fails when the signature
	 * differs from `signature`, the one the earlier build gave it, which a reader of this build was about to be typed against.
	 */
	function checkSeed(fn:AstFunction, key:String, signature:InferredSignature):Void {
		seeded.remove(key);
		functions.remove(key);
		forceFunction(fn, key);
		var typed = switch functions.get(key) {
			case Known(fresh): fresh;
			case state: throw new InternalError('--check-reuse: the seeded function "$key" typed again as $state');
		};
		if (signatureDigest(typed) != signatureDigest(signature))
			throw new InternalError('--check-reuse: the signature an earlier build gave "$key", ${signatureDigest(signature)}, '
				+ 'differs from its body\'s, ${signatureDigest(typed)}');
	}

	static function signatureDigest(signature:InferredSignature):String
		return [
			for (argument in signature.arguments)
				argument == null ? "_" : compiler.semantic.SemanticSignature.type(argument)
		].join(",")
			+ "->" + (signature.result == null ? "_" : compiler.semantic.SemanticSignature.type(signature.result));

	/**
	 * The unannotated function `fn` typed in its own unit, for its slot in `ProgramTyper`, which calls this only where it types the
	 * function itself in this build: the unit the query typed it in, typed now if nothing has read its signature yet. Null when its
	 * typing failed (its error is recorded).
	 */
	public function functionUnit(fn:AstFunction):Null<FunctionUnit> {
		var key = keys.inferredKey(fn);
		if (key == null)
			throw new InternalError('Function "${fn.name}" leaves nothing of its signature to its body');
		var state = functions.get(key);
		if (state == null && parentFunctions != null)
			state = parentFunctions.get(key);
		// A function promoted into `selected` after its signature was already seeded or signature-only forced
		// (e.g. `ProgramTyper.typeReachedBodies` on a warm build) must be re-forced now to obtain its `Typed(unit)`.
		if (state == null || state.match(Known(_))) {
			seeded.remove(key);
			forceFunction(fn, key);
			state = functions.get(key);
		}
		return switch state {
			case Typed(unit): unit;
			case Failed: null;
			case state: throw new InternalError('Function "$key" reaches its slot as $state');
		};
	}

	/**
	 * Types the body of the unannotated function `fn` as a unit of its own, wherever its signature is first needed, as `typeUnit`
	 * types a field's initializer. The unit is kept for the function's slot, or dropped when the typing was for the signature alone.
	 */
	function forceFunction(fn:AstFunction, key:String):Void {
		var typing = requiredTyping(), typingSession = requiredSession();
		functions.set(key, InProgress(null));
		forcing.push(key);
		forcedFunctions.set(key, fn);
		var mark = typingSession.checkpoint(),
			begun = typingSession.beginDeclarationUnit(),
			inference = new FunctionInference(signature -> functions.set(key, InProgress(signature)));
		var typed = try {
			var result = typing.typeInferredFunction(fn, key, inference);
			typingSession.endDeclarationUnit(begun);
			result;
		} catch (error:CompileError) {
			forcing.pop();
			functions.set(key, Failed);
			if ((error is DeclarationCycle) && (cast error:DeclarationCycle).target != key)
				throw error;
			typingSession.recover(mark, error);
			typingSession.leavesOutBodies = true;
			return;
		} catch (error:Exception) {
			forcing.pop();
			functions.set(key, Failed);
			throw error;
		}
		forcing.pop();
		var signature = inference.signature;
		if (signature == null)
			throw new InternalError('Function "$key" was typed without settling its signature');
		var resolvedSignature:InferredSignature = signature;
		if (inCycle.exists(key))
			functions.set(key, Failed);
		else if (typed.kept)
			functions.set(key, Typed({signature: resolvedSignature, typed: typed.typed, output: begun.unit}));
		else
			functions.set(key, Known(resolvedSignature));
	}

	/**
	 * Reports the cycle that reading `key`, whose initializer or body is being typed, closes: `key` and every declaration forced
	 * since need each other's type. The diagnostic is put on the member first in declaration order and follows the cycle from there,
	 * so it does not depend on which member was forced first; every member becomes failed.
	 */
	function cycle(key:String):CompilerType {
		var members = forcing.slice(forcing.indexOf(key));
		for (member in members)
			inCycle.set(member, true);
		var order = requiredDeclarationOrder(), first = 0;
		for (index in 1...members.length)
			if (requiredOrder(order, members[index]) < requiredOrder(order, members[first]))
				first = index;
		var chain = members.slice(first).concat(members.slice(0, first)),
			others = [for (index in 1...chain.length) '"${chain[index]}"'],
			function_ = forcedFunctions.get(chain[0]);
		throw new DeclarationCycle(key, new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
			'${function_ == null ? "Field" : "Function"} "${chain[0]}" needs a type annotation: its type depends on ${others.join(" and ")}, which '
			+ (others.length == 1 ? "depends" : "depend") + ' on it; annotate one of them',
			function_ == null ? fieldSpan(chain[0]) : function_.span));
	}

	function fieldSpan(key:String):SourceSpan {
		var classTable = classes,
			owner = classTable == null ? null : classTable.get(compiler.core.QualifiedName.parentOrEmpty(key)),
			name = compiler.core.QualifiedName.last(key);
		if (owner != null)
			for (field in owner.fields)
				if (field.name == name)
					return field.span;
		throw new InternalError('Unknown field "$key"');
	}

	/**
	 * The order of the declarations a cycle can involve: each class's fields and methods in the order they are written, the classes
	 * in program order, then module functions and abstract methods.
	 */
	function requiredDeclarationOrder():Map<String, Int> {
		var order = declarationOrder;
		if (order == null) {
			order = [];
			var next = 0, prog = program;
			if (prog == null)
				return order;
			for (classDecl in prog.classes) {
				var members:Array<{key:String, start:Int}> = [for (field in classDecl.fields)
					{
						key: fieldKey(classDecl.name, field), start: field.span.start
					}];
				for (method in classDecl.methods)
					members.push({key: classDecl.name + "." + method.name, start: method.span.start});
				members.sort((left, right) -> left.start - right.start);
				for (member in members)
					if (!order.exists(member.key))
						order.set(member.key, next++);
			}
			for (fn in prog.functions)
				if (!order.exists(fn.name))
					order.set(fn.name, next++);
			for (decl in prog.abstracts)
				for (method in decl.methods)
					if (!order.exists(decl.name + "." + method.name))
						order.set(decl.name + "." + method.name, next++);
			declarationOrder = order;
		}
		return order;
	}

	static function requiredOrder(order:Map<String, Int>, key:String):Int {
		var index = order.get(key);
		if (index == null)
			throw new InternalError('Declaration "$key" is not declared');
		return index;
	}

	function requiredSession():TypingSession {
		var bound = session;
		if (bound == null)
			throw new InternalError("No typing session types declarations");
		return bound;
	}

	function requiredTyping():DeclarationTyping {
		var bound = typing;
		if (bound == null)
			throw new InternalError("No typer types declarations");
		return bound;
	}
}

/**
 * A cycle of unannotated declarations, each needing the next one's type, found while typing their initializers or bodies. It
 * unwinds the units of the members forced since `target`, the declaration whose read closed it, which records it once.
 */
class DeclarationCycle extends CompileError {
	public final target:String;

	public function new(target:String, diagnostic:Diagnostic) {
		super(diagnostic);
		this.target = target;
	}
}
