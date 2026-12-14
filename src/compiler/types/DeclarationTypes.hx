package compiler.types;

import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstEnumParameter;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import haxe.ds.ObjectMap;

/**
 * The parts of an unannotated function's signature its body gives it, in the function's own and its owner's type parameters: an
 * entry for each argument, null where the argument is annotated, and the result, null where it is annotated. Argument types are as
 * callers see them (`Null<T>` for an optional argument). A warm build keeps them per module (`ModuleSessionRecord.inferredSignatures`).
 */
typedef InferredSignature = {
	final arguments:Array<Null<CompilerType>>;
	final result:Null<CompilerType>;
}

/**
 * The types of declarations, resolved: the one query every reader of a field's type or a function's signature goes through
 * (docs/design/LAZY_DECLARATION_TYPING.md). An annotated declaration resolves its annotation; an unannotated one gets the type
 * its initializer or body gives it. It lives below the typer so that DeclarationIndex, TypeRelations, StructProperties and
 * IterationProtocol can ask it; the typer's implementation is DeclarationTypeTable.
 */
interface DeclarationTypes {
	/** The type of `owner`'s field `field`, in its class's own type parameters, then substituted. */
	function fieldType(owner:String, field:AstField, ?substitutions:Map<String, CompilerType>):CompilerType;

	/**
	 * The argument types of `fn`, in its own and its owner's type parameters, then substituted, as callers and its function type
	 * see them: an optional argument (`?x:T`, or `x:T = null`) is `Null<T>`, Haxe's rule.
	 */
	function argumentTypes(fn:AstFunction, ?substitutions:Map<String, CompilerType>):Array<CompilerType>;

	/** The result type of `fn`, in its own and its owner's type parameters, then substituted. */
	function resultType(fn:AstFunction, ?substitutions:Map<String, CompilerType>):CompilerType;
}

/**
 * The declared types as the syntax gives them: an annotation. What DeclarationIndex answers before the typer binds its table, and
 * what that table answers for annotated declarations. An unannotated field, result or argument has no declared type: only the
 * table gives it (an argument with a default value and no type has the default's, as the body typer gives it).
 */
@:nullSafety(Strict)
class DeclaredTypes implements DeclarationTypes {
	final declarations:DeclarationIndex;
	final parent:Null<DeclaredTypes>;

	/**
	 * Annotations resolved with no substitutions, by declaration: the typer reads a member's declared type at every use. Such a
	 * resolution depends only on the index's tables, which never change, and a failed one throws before anything is stored;
	 * the types are immutable, so uses share them, as `DeclarationIndex.resolvedAliases` does. A use records what the resolution
	 * read (`readRuns`).
	 */
	final fieldTypes = new ObjectMap<AstField, CompilerType>();
	final argumentTypesByArgument = new ObjectMap<AstArgument, CompilerType>();
	final resultTypes = new ObjectMap<AstFunction, CompilerType>();
	final enumParameterTypes = new ObjectMap<AstEnumParameter, CompilerType>();

	/**
	 * What each kept resolution read, by its declaration as each cache keeps it, while a unit records more than units (`recordsReads`): each use records
	 * it again, as resolving the annotation again would, so what a unit reads does not depend on which unit resolved it first.
	 * The runs are of `reads`, fact ids of `readsOf`; the runs kept for another table of facts are dropped.
	 */
	final fieldReads = new ObjectMap<AstField, ReadRun>();
	final argumentReads = new ObjectMap<AstArgument, ReadRun>();
	final resultReads = new ObjectMap<AstFunction, ReadRun>();
	final enumParameterReads = new ObjectMap<AstEnumParameter, ReadRun>();

	final reads:Array<Int> = [];

	var readsOf:Null<compiler.semantic.DeclarationFacts> = null;

	public function new(declarations:DeclarationIndex, ?parent:DeclaredTypes) {
		this.declarations = declarations;
		this.parent = parent;
	}

	/** A worker-local cache that falls back read-only to this table's already-resolved annotations. */
	public function workerClone(declarations:DeclarationIndex):DeclaredTypes
		return new DeclaredTypes(declarations, this);

	/**
	 * Forgets what was resolved for `fn` and its arguments, which a program made from this index's replaced
	 * (`SemanticProgram.replaceBodies`): the index outlives the programs made from it, and a replaced declaration kept as a key
	 * would keep its whole syntax tree alive.
	 */
	public function forgetFunction(fn:AstFunction):Void {
		resultTypes.remove(fn);
		resultReads.remove(fn);
		for (argument in fn.arguments) {
			argumentTypesByArgument.remove(argument);
			argumentReads.remove(argument);
		}
	}

	/** Forgets what was resolved for `field`, which a program made from this index's replaced, as `forgetFunction` does. */
	public function forgetField(field:AstField):Void {
		fieldTypes.remove(field);
		fieldReads.remove(field);
	}

	/** Forgets what was resolved for the constructors of `decl`, which a program made from this index's replaced. */
	public function forgetEnum(decl:compiler.syntax.Ast.AstEnum):Void
		for (enumCase in decl.cases)
			for (parameter in enumCase.params) {
				enumParameterTypes.remove(parameter);
				enumParameterReads.remove(parameter);
			}

	/**
	 * The recorder of the unit being typed, when it records more than the units it uses; else null. A resolution reads no unit, so
	 * a compile that records only those (`DeclarationReads.unitsOnly`) keeps nothing of what resolutions read.
	 */
	function recordsReads():Null<compiler.semantic.DeclarationReads> {
		var recorder = declarations.reads;
		return recorder != null && recorder.recording && !recorder.unitsOnly ? recorder : null;
	}

	/**
	 * Records again what a kept resolution read (`run`), for the unit being typed; false when it is not known (the annotation was
	 * resolved where nothing recorded, or for another table of facts), so the caller resolves it again (`resolveRecorded`).
	 */
	function replayed(run:Null<ReadRun>):Bool {
		var recorder = recordsReads();
		if (recorder == null)
			return true;
		if (run == null || readsOf != recorder.facts)
			return false;
		recorder.replay(reads, run.at, run.count);
		return true;
	}

	/** What the last `resolveRecorded` read, for its caller to keep by the declaration; null when nothing recorded. */
	var lastRun:Null<ReadRun> = null;

	/** `resolve()`, an annotation, with what it read while a unit records in `lastRun` (`replayed`). */
	function resolveRecorded(resolve:() -> CompilerType):CompilerType {
		lastRun = null;
		var recorder = recordsReads();
		if (recorder == null || !recorder.collect())
			return resolve();
		var type = try resolve() catch (error:haxe.Exception) {
			recorder.collected();
			throw error;
		}
		var read = recorder.collected();
		if (readsOf != recorder.facts) {
			// Fact ids are a table's: a run of another is no use, and `replayed` tells it by `readsOf`.
			readsOf = recorder.facts;
			reads.truncate(0);
		}
		lastRun = new ReadRun(reads.length, read.length);
		for (id in read)
			reads.push(id);
		return type;
	}

	public function fieldType(owner:String, field:AstField, ?substitutions:Map<String, CompilerType>):CompilerType {
		if (!declarations.resolvesShareable(substitutions))
			return declarations.resolve(declarations.declaredFieldType(owner, field), field.span, substitutions);
		var cached = fieldTypes.get(field);
		var parent = this.parent;
		if (cached == null && parent != null) {
			cached = parent.fieldTypes.get(field);
			if (cached != null) {
				var recorder = recordsReads();
				if (recorder == null)
					return cached;
				if (parent.readsOf == recorder.facts) {
					var parentRun = parent.fieldReads.get(field);
					if (parentRun != null) {
						recorder.replay(parent.reads, parentRun.at, parentRun.count);
						return cached;
					}
				}
			}
		}
		if (cached != null && (recordsReads() == null || replayed(fieldReads.get(field))))
			return cached;
		var type = resolveRecorded(() -> declarations.resolve(declarations.declaredFieldType(owner, field), field.span,
			null));
		var run = lastRun;
		if (run != null)
			fieldReads.set(field, run);
		if (cached != null)
			return cached;
		fieldTypes.set(field, type);
		return type;
	}

	public function argumentTypes(fn:AstFunction, ?substitutions:Map<String, CompilerType>):Array<CompilerType>
		return [for (argument in fn.arguments) argumentType(argument, substitutions, null)];

	public function resultType(fn:AstFunction, ?substitutions:Map<String, CompilerType>):CompilerType {
		if (!declarations.resolvesShareable(substitutions))
			return declarations.resolve(fn.result, fn.span, substitutions);
		var cached = resultTypes.get(fn);
		var parent = this.parent;
		if (cached == null && parent != null) {
			cached = parent.resultTypes.get(fn);
			if (cached != null) {
				var recorder = recordsReads();
				if (recorder == null)
					return cached;
				if (parent.readsOf == recorder.facts) {
					var parentRun = parent.resultReads.get(fn);
					if (parentRun != null) {
						recorder.replay(parent.reads, parentRun.at, parentRun.count);
						return cached;
					}
				}
			}
		}
		if (cached != null && (recordsReads() == null || replayed(resultReads.get(fn))))
			return cached;
		var type = resolveRecorded(() -> declarations.resolve(fn.result, fn.span, null));
		var run = lastRun;
		if (run != null)
			resultReads.set(fn, run);
		if (cached != null)
			return cached;
		resultTypes.set(fn, type);
		return type;
	}

	/** The annotation of an enum constructor's `parameter`, resolved with `substitutions`. */
	public function enumParameterType(parameter:AstEnumParameter,
			substitutions:Null<Map<String, CompilerType>>):CompilerType {
		if (!declarations.resolvesShareable(substitutions))
			return declarations.resolve(parameter.type, parameter.span, substitutions);
		var cached = enumParameterTypes.get(parameter);
		var parent = this.parent;
		if (cached == null && parent != null) {
			cached = parent.enumParameterTypes.get(parameter);
			if (cached != null) {
				var recorder = recordsReads();
				if (recorder == null)
					return cached;
				if (parent.readsOf == recorder.facts) {
					var parentRun = parent.enumParameterReads.get(parameter);
					if (parentRun != null) {
						recorder.replay(parent.reads, parentRun.at, parentRun.count);
						return cached;
					}
				}
			}
		}
		if (cached != null && (recordsReads() == null || replayed(enumParameterReads.get(parameter))))
			return cached;
		var type = resolveRecorded(() -> declarations.resolve(parameter.type, parameter.span, null));
		var run = lastRun;
		if (run != null)
			enumParameterReads.set(parameter, run);
		if (cached != null)
			return cached;
		enumParameterTypes.set(parameter, type);
		return type;
	}

	/**
	 * `argument`'s type as callers see it: its annotation resolved, or, unannotated with a default value, `inferredDefault` (the
	 * value's type, Dynamic when unknown); then `Null<T>` when the argument is optional by Haxe's rule.
	 */
	public function argumentType(argument:AstArgument, substitutions:Null<Map<String, CompilerType>>,
			inferredDefault:Null<CompilerType>):CompilerType {
		if (typedByDefault(argument))
			return optional(argument, inferredDefault == null ? TDynamic : inferredDefault);
		if (!declarations.resolvesShareable(substitutions))
			return optional(argument, declarations.resolve(argument.type, argument.span, substitutions));
		var cached = argumentTypesByArgument.get(argument);
		var parent = this.parent;
		if (cached == null && parent != null) {
			cached = parent.argumentTypesByArgument.get(argument);
			if (cached != null) {
				var recorder = recordsReads();
				if (recorder == null)
					return cached;
				if (parent.readsOf == recorder.facts) {
					var parentRun = parent.argumentReads.get(argument);
					if (parentRun != null) {
						recorder.replay(parent.reads, parentRun.at, parentRun.count);
						return cached;
					}
				}
			}
		}
		if (cached != null && (recordsReads() == null || replayed(argumentReads.get(argument))))
			return cached;
		var type = resolveRecorded(() -> optional(argument, declarations.resolve(argument.type, argument.span, null)));
		var run = lastRun;
		if (run != null)
			argumentReads.set(argument, run);
		if (cached != null)
			return cached;
		argumentTypesByArgument.set(argument, type);
		return type;
	}

	/** `type` as an argument's callers see it: `Null<T>` when the argument is optional by Haxe's rule. */
	/** `type`, the type `argument` declares, as callers see it: nullable when the argument is optional. */
	public static function optional(argument:AstArgument, type:CompilerType):CompilerType
		return compiler.syntax.AstPredicates.isNullableArgument(argument) ? CompilerTypes.nullable(type) : type;

	/** Whether `argument` is unannotated with a default value, so its type is the value's. */
	public static function typedByDefault(argument:AstArgument):Bool
		return argument.defaultValue != null && (switch argument.type {
			case InferredType: true;
			default: false;
		});
}

/** Where what a kept resolution read is in `DeclaredTypes.reads`: `count` fact ids from `at`. */
@:nullSafety(Strict)
private class ReadRun {
	public final at:Int;
	public final count:Int;

	public function new(at:Int, count:Int) {
		this.at = at;
		this.count = count;
	}
}
