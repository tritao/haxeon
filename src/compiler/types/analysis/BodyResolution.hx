package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.types.analysis.BindingWalker.BindingKind;

/** What one reference of `BodyResolution` is. */
enum abstract BodyReference(Int) to Int {
	/** A bare read of a name. */
	var Use = 0;

	/** An assignment or increment of a name, or of a field of it. */
	var Write = 1;

	/** A call of a plain name. */
	var Callee = 2;

	/** A call `local.method(...)` the parser spelled as one dotted name; its detail is the method. */
	var MemberCall = 3;

	/** A name that is the target of a collection operation (a call receiver, an index, a loop's iterable); its detail is it. */
	var Receiver = 4;

	/**
	 * The local at the root of a place a statement may write without assigning the local: a field assignment's object, a
	 * method call's receiver, an increment's target. Not a reference of the name; storage reads it (`StorageRequirements`).
	 */
	var PlaceWrite = 5;

	/** Like `PlaceWrite`, for the key of a `set` call whose receiver may be a key path (`pathTargetAt`). */
	var PathSet = 6;
}

/**
 * What a lambda sees of the names it does not declare (`free`: by the local a reference
 * names, the part before any dot; `freeAssigned`: those it assigns directly; `freeDeclarations`: the declaration of each
 * free local), and the declarations of its own it writes (`assigned`).
 */
typedef LambdaFacts = {
	free:Map<String, Bool>,
	freeAssigned:Map<String, Bool>,
	assigned:Map<Int, Bool>,
	freeDeclarations:Map<String, Int>
}

/** A lambda of a `BodyResolution`: its references `[first, end)`, its declarations, and how many lambdas enclose its body. */
typedef BodyLambda = {
	final first:Int;
	final end:Int;
	final firstDeclaration:Int;
	final endDeclaration:Int;
	final depth:Int;
}

/** One worker's binding and reference columns, borrowed only during a synchronous binding walk. */
@:allow(compiler.types.analysis.BodyResolution)
class BodyResolutionScratch {
	final declarationIdentities:Array<Int> = [];
	final declarationNames:Array<String> = [];
	final declarationKinds:Array<BindingKind> = [];
	final declarationLambdaDepths:Array<Int> = [];
	final declarationInitializerIds:Array<AstExprId> = [];
	final visibleIds:Array<Int> = [];
	final tryDepths:Array<Int> = [];
	final codes:Array<Int> = [];
	final names:Array<String> = [];
	final declarations:Array<Int> = [];
	final positions:Array<Int> = [];

	public function new() {}

	function reset():Void {
		declarationIdentities.truncate(0);
		declarationNames.truncate(0);
		declarationKinds.truncate(0);
		declarationLambdaDepths.truncate(0);
		declarationInitializerIds.truncate(0);
		visibleIds.truncate(0);
		tryDepths.truncate(0);
		codes.truncate(0);
		names.truncate(0);
		declarations.truncate(0);
		positions.truncate(0);
	}
}

/**
 * A function body's names, resolved once (docs/design/BODY_RESOLUTION.md): its declarations, numbered from 0 in source
 * order, and every reference to a name in walk order, with the declaration it refers to (-1 for none: a field, function or
 * type) and the lambda depth it is at. Built by `BindingWalker`, the one implementation of the scoping rules.
 */
@:lifetime(typed)
class BodyResolution {
	// Declarations, by id.

	/** Each declaration's identity (`BindingWalker`), which the typer's scopes know it by. */
	public var declarationIdentities(default, null):Array<Int>;

	public var declarationNames(default, null):Array<String>;
	public var declarationKinds(default, null):Array<BindingKind>;
	/** Null for the function's own parameters, whose types belong to the copy being typed (`declarationType`). */
	var declarationTypes:Null<Array<Null<AstType>>> = null;

	/** Tree initializers also occur inside a columnar walk when expanding a local inline call. */
	var declarationInitializers:Null<Array<Null<AstExpression>>> = null;

	/** When resolved directly from a columnar `AstBody`, the source body and each declaration's initializer expression id. */
	public var columnarBody(default, null):Null<AstBody> = null;

	public var declarationInitializerIds(default, null):Null<Array<AstExprId>> = null;

	static final DUMMY_SPAN = new SourceSpan(new compiler.core.Source.SourceFile("", ""), 0, 0);
	@:processWide("the arguments of the stand-in `new` that `storageInitializerAt` gives, which callers only match on")
	static final DUMMY_EMPTY_EXPRS:Array<AstExpression> = [];
	static final DUMMY_ARRAY_LITERAL:AstExpression = AstExpression.ArrayLiteral(DUMMY_EMPTY_EXPRS, DUMMY_SPAN);
	static final DUMMY_OBJECT_LITERAL:AstExpression = AstExpression.ObjectLiteral([], DUMMY_SPAN);
	static final DUMMY_OTHER_EXPR:AstExpression = AstExpression.EmptyExpression(DUMMY_SPAN);

	/** Whether the body, lambdas included, declares a scoped binding (`scoped var`), which `ScopedEscapeChecker` checks. */
	public var declaresScoped(default, null) = false;

	/** How many lambdas enclose each declaration. */
	public var declarationLambdaDepths(default, null):Array<Int>;

	// References, in walk order: the kind, two flags and the lambda depth packed in one Int, the name, the declaration and
	// the position.
	var codes:Array<Int>;

	public var names(default, null):Array<String>;
	public var declarations(default, null):Array<Int>;
	public var positions(default, null):Array<Int>;

	/** The method of a `MemberCall` or the operation of a `Receiver`, by reference. */
	var details:Null<Map<Int, String>> = null;

	/** The receiver of a `PathSet` and the declaration it names (-1 for none), by reference. */
	var pathTargets:Null<Map<Int, {target:AstExpression, declaration:Int}>> = null;

	/** The position of the lambda each local function is, by the declaration of its name. */
	var localFunctions:Null<Map<Int, Int>> = null;

	/** Declarations of columnar inline call arguments, lazily materialized by `treeInitializerAt`. */
	var inlineArguments:Null<Map<Int, Bool>> = null;

	static inline final KIND_MASK = 7;

	/** The reference is in a lambda nested in its declaration's function or lambda. */
	public static inline final CAPTURED = 8;

	/** The reference is in its declaration's function or lambda, in a `try` body the declaration is outside of. */
	public static inline final DEEPER_TRY = 16;

	static inline final DEPTH_SHIFT = 5;

	function new(?scratch:BodyResolutionScratch) {
		declarationIdentities = scratch == null ? [] : scratch.declarationIdentities;
		declarationNames = scratch == null ? [] : scratch.declarationNames;
		declarationKinds = scratch == null ? [] : scratch.declarationKinds;
		declarationLambdaDepths = scratch == null ? [] : scratch.declarationLambdaDepths;
		codes = scratch == null ? [] : scratch.codes;
		names = scratch == null ? [] : scratch.names;
		declarations = scratch == null ? [] : scratch.declarations;
		positions = scratch == null ? [] : scratch.positions;
	}

	/** Only the final walk escapes. Keep its columns independent of retries and later bodies. */
	function detachColumns(scratch:BodyResolutionScratch):Void {
		declarationIdentities = scratch.declarationIdentities.copy();
		declarationNames = scratch.declarationNames.copy();
		declarationKinds = scratch.declarationKinds.copy();
		declarationLambdaDepths = scratch.declarationLambdaDepths.copy();
		declarationInitializerIds = scratch.declarationInitializerIds.copy();
		codes = scratch.codes.copy();
		names = scratch.names.copy();
		declarations = scratch.declarations.copy();
		positions = scratch.positions.copy();
	}

	/** The resolution of a function with `arguments` and `body`, natively without decoding when `body` is columnar. */
	public static function ofBody(arguments:Array<AstArgument>, body:AstBody, ?outer:Map<String, Int>,
			?scratch:BodyResolutionScratch):BodyResolution {
		var closureInlines:Null<Map<Int, Bool>> = null;
		while (true) {
			var result = new BodyResolution(scratch);
			result.columnarBody = body;
			result.declarationInitializerIds = scratch == null ? [] : scratch.declarationInitializerIds;
			var resolver = new BodyResolver(result, closureInlines, scratch == null ? [] : scratch.visibleIds,
				scratch == null ? [] : scratch.tryDepths);
			try {
				resolver.recordBody(arguments, body, outer);
			} catch (error:haxe.Exception) {
				if (scratch != null)
					scratch.reset();
				throw error;
			}
			if (scratch != null) {
				if (resolver.newClosureInlines == null)
					result.detachColumns(scratch);
				scratch.reset();
			}
			if (resolver.newClosureInlines == null) {
				result.closureInlines = closureInlines;
				return result;
			}
			if (closureInlines == null)
				closureInlines = [];
			for (declaration in resolver.newClosureInlines.keys())
				closureInlines.set(declaration, true);
		}
	}

	/** An initializer recorded as syntax rather than an expression ID (or a columnar inline call argument). */
	public function treeInitializerAt(declaration:Int):Null<AstExpression> {
		if (declarationInitializers != null && declaration < declarationInitializers.length)
			return declarationInitializers[declaration];
		if (inlineArguments != null && inlineArguments.exists(declaration)
			&& columnarBody != null && declarationInitializerIds != null
			&& declaration < declarationInitializerIds.length) {
			var initId = declarationInitializerIds[declaration];
			if (initId != AstExprId.NONE)
				return columnarBody.decodeExpression(initId);
		}
		return null;
	}

	/**
	 * Lightweight initializer shape for `StorageRequirements` (`mayHoldValue` / `mayBeKeyPath`), avoiding tree decoding
	 * when resolved from a columnar `AstBody`.
	 */
	public function storageInitializerAt(declaration:Int):Null<AstExpression> {
		var body = columnarBody;
		var ids = declarationInitializerIds;
		if (body == null || ids == null)
			return treeInitializerAt(declaration);
		var initId = ids[declaration];
		if (initId == AstExprId.NONE)
			return treeInitializerAt(declaration);
		return switch body.exprKindAt(initId) {
			case KNew: AstExpression.New(body.strings[body.exprArg0At(initId)], DUMMY_EMPTY_EXPRS,
				body.exprSpanAt(initId));
			case KArrayLiteral | KLambda: DUMMY_ARRAY_LITERAL;
			case KObjectLiteral: DUMMY_OBJECT_LITERAL;
			default: null;
		};
	}

	/** Lightweight target shape for `PathSet` (`StorageRequirements.pathReceiver`), avoiding `decodeExpression`. */
	public static function pathTargetShape(body:AstBody, exprId:AstExprId):AstExpression
		return switch body.exprKindAt(exprId) {
			case KVariable: AstExpression.Variable(body.strings[body.exprArg0At(exprId)], DUMMY_SPAN);
			case KNew: AstExpression.New(body.strings[body.exprArg0At(exprId)], DUMMY_EMPTY_EXPRS, DUMMY_SPAN);
			case KArrayLiteral | KLambda | KObjectInitializer | KRecordUpdate: DUMMY_ARRAY_LITERAL;
			case KObjectLiteral: DUMMY_OBJECT_LITERAL;
			default: DUMMY_OTHER_EXPR;
		};

	/** The resolution of a function with `arguments` and `body`. */
	public static function of(arguments:Array<AstArgument>, body:Array<AstStatement>,
			?outer:Map<String, Int>):BodyResolution {
		var closureInlines:Null<Map<Int, Bool>> = null;
		while (true) {
			var result = new BodyResolution(), resolver = new BodyResolver(result, closureInlines, [], []);
			resolver.record(arguments, body, outer);
			if (resolver.newClosureInlines == null) {
				result.closureInlines = closureInlines;
				return result;
			}
			// Walked again with those functions as closures: that can only move calls of the others into more lambdas.
			if (closureInlines == null)
				closureInlines = [];
			for (declaration in resolver.newClosureInlines.keys())
				closureInlines.set(declaration, true);
		}
	}

	/** The local inline functions the body calls through a closure (`BindingWalker.checkShadowed`), by declaration; null for none. */
	var closureInlines:Null<Map<Int, Bool>> = null;

	/** Whether the local inline function declared as `declaration` is called through a closure rather than inlined. */
	public function callsThroughClosure(declaration:Int):Bool
		return closureInlines != null && closureInlines.exists(declaration);

	/**
	 * How many declarations are not the body's own but the `outer` ones it was resolved within (`of`): syntax the typer
	 * builds is resolved where it is typed, so its names reach the locals visible there. They are the first ids.
	 */
	public var outerCount(default, null) = 0;

	/** Called while recording (`of`): the declarations before this one are outer. */
	public function recordOuter():Void
		outerCount = declarationIdentities.length;

	/** How many parameters the function has: its first declarations after the outer ones. */
	public var parameterCount(default, null) = 0;

	/** Called while recording (`of`): the next `count` declarations are the function's parameters. */
	public function recordParameters(count:Int):Void
		parameterCount = count;

	/**
	 * The type `declaration` is declared with. Copies of a function share its body, and so its resolution, but not their
	 * parameters' types (`AstFunctions.withArguments`): a parameter's is read from `arguments`, those of the copy being typed.
	 */
	public function declarationType(declaration:Int, arguments:Null<Array<AstArgument>>):Null<AstType> {
		var parameter = declaration - outerCount;
		if (parameter < 0 || parameter >= parameterCount)
			return (declarationTypes == null
				|| declaration >= declarationTypes.length) ? null : declarationTypes[declaration];
		if (arguments == null)
			throw new compiler.core.InternalError("A parameter's type was read without the function's parameters");
		return arguments[parameter].type;
	}

	/** The resolution of no syntax: where nothing declares a local, outside every body. */
	public static function empty():BodyResolution
		return new BodyResolution();

	/** The resolution of an expression typed on its own, as a field initializer is. */
	public static function ofExpression(expression:AstExpression):BodyResolution
		return of([], [Expression(expression, compiler.syntax.Parser.expressionSpan(expression))]);

	public var length(get, never):Int;

	inline function get_length():Int
		return codes.length;

	public inline function referenceAt(index:Int):BodyReference
		return cast(codes[index] & KIND_MASK);

	public inline function lambdaDepthAt(index:Int):Int
		return codes[index] >> DEPTH_SHIFT;

	/** Whether reference `index` has `flag` (`CAPTURED`, `DEEPER_TRY`). */
	public inline function hasFlag(index:Int, flag:Int):Bool
		return codes[index] & flag != 0;

	/** Of a `PathSet`. */
	public function pathTargetAt(index:Int):Null<{target:AstExpression, declaration:Int}> {
		var targets = pathTargets;
		return targets == null ? null : targets.get(index);
	}

	/** The position of the lambda declaration `declaration` is a local function of, or null. */
	public function localFunctionAt(declaration:Int):Null<Int> {
		var functions = localFunctions;
		return functions == null ? null : functions.get(declaration);
	}

	public function detailAt(index:Int):Null<String> {
		var known = details;
		return known == null ? null : known.get(index);
	}

	/** The identity of reference `index`'s declaration (`BindingWalker`), or `BindingWalker.NONE` when it names none. */
	public inline function identityAt(index:Int):Int {
		var declaration = declarations[index];
		return declaration < 0 ? BindingWalker.NONE : declarationIdentities[declaration];
	}

	/** Records a declaration from a columnar body. */
	public inline function recordColumnarDeclaration(identity:Int, name:String, kind:BindingKind, type:Null<AstType>,
			initializerId:AstExprId, lambdaDepth:Int):Int
		return recordDeclaration(identity, name, kind, type, null, lambdaDepth, initializerId);

	/** The two optional syntax columns end at their last non-null entry. IDs increase in declaration order. */
	public function recordDeclaration(identity:Int, name:String, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, lambdaDepth:Int, initializerId:AstExprId = AstExprId.NONE):Int {
		var id = declarationIdentities.length, parameter = id - outerCount;
		declarationIdentities.push(identity);
		declarationNames.push(name);
		declarationLambdaDepths.push(lambdaDepth);
		declarationKinds.push(kind);
		if (type != null && (parameter < 0 || parameter >= parameterCount)) {
			var types = declarationTypes;
			if (types == null)
				declarationTypes = types = [];
			types.resize(id);
			types.push(type);
		}
		if (initializer != null) {
			var initializers = declarationInitializers;
			if (initializers == null)
				declarationInitializers = initializers = [];
			initializers.resize(id);
			initializers.push(initializer);
		}
		var ids = declarationInitializerIds;
		if (ids != null)
			ids.push(initializerId);
		return id;
	}

	/** Called while recording (`of`): the `PathSet` just recorded has receiver `target`. */
	public function recordPathTarget(target:AstExpression, declaration:Int):Void {
		var targets = pathTargets;
		if (targets == null)
			pathTargets = targets = [];
		targets.set(codes.length - 1, {target: target, declaration: declaration});
	}

	/** Called while recording (`of`). */
	public function recordScoped():Void
		declaresScoped = true;

	/** Called while recording (`of`). */
	public function recordLocalFunction(declaration:Int, lambdaPosition:Int):Void {
		var functions = localFunctions;
		if (functions == null)
			localFunctions = functions = [];
		functions.set(declaration, lambdaPosition);
	}

	/** Records that `declaration` is an inline call argument whose initializer lives in `declarationInitializerIds`. */
	public function recordInlineArgument(declaration:Int):Void {
		var args = inlineArguments;
		if (args == null)
			inlineArguments = args = [];
		args.set(declaration, true);
	}

	/** Called while recording (`of`). */
	public function recordReference(kind:BodyReference, name:String, declaration:Int, position:Int, detail:Null<String>,
			flags:Int, lambdaDepth:Int):Void {
		if (detail != null) {
			var known = details;
			if (known == null)
				details = known = [];
			known.set(codes.length, detail);
		}
		codes.push((kind:Int) | flags | (lambdaDepth << DEPTH_SHIFT));
		names.push(name);
		declarations.push(declaration);
		positions.push(position);
	}

	/**
	 * Each loop's references, by the loop's position: `[first, end)` in the entries (`writesInLoop`), at `2 * index` and
	 * `2 * index + 1` of `loopRanges` for the index this gives; null until the body has a loop.
	 */
	var loops:Null<Map<Int, Int>> = null;

	final loopRanges:Array<Int> = [];

	/** Called while recording (`of`): the loop at `position` holds the entries from `first` to the last added. */
	public function recordLoop(position:Int, first:Int):Void {
		var known = loops;
		if (known == null)
			loops = known = [];
		known.set(position, loopRanges.length >> 1);
		loopRanges.push(first);
		loopRanges.push(codes.length);
	}

	/**
	 * The declarations the loop at `position` (a `while`, `do`, `for` or comprehension) writes, by identity, lambdas in it
	 * included; null when the body has no such loop (syntax the typer built).
	 */
	public function writesInLoop(position:Int):Null<Map<Int, Bool>> {
		var known = loops;
		var loop = known == null ? null : known.get(position);
		if (loop == null)
			return null;
		var first = loopRanges[2 * loop], end = loopRanges[2 * loop + 1];
		var written:Map<Int, Bool> = [];
		for (index in first...end)
			if (referenceAt(index) == Write && declarations[index] >= 0 && !names[index].contains("."))
				written.set(declarationIdentities[declarations[index]], true);
		return written;
	}

	/** Each lambda's entries and declarations, by the lambda's position (`lambdaFacts`). */
	var lambdas:Null<Map<Int, BodyLambda>> = null;

	/** The entries and declarations of the lambda at `position`, or null when the body has no such lambda. */
	public function lambdaAt(position:Int):Null<BodyLambda> {
		var known = lambdas;
		return known == null ? null : known.get(position);
	}

	/** Called while recording (`of`): the lambda at `position` holds the entries and declarations made since. */
	public function recordLambda(position:Int, first:Int, firstDeclaration:Int, depth:Int):Void {
		var known = lambdas;
		if (known == null)
			lambdas = known = [];
		known.set(position, {
			first: first,
			end: codes.length,
			firstDeclaration: firstDeclaration,
			endDeclaration: declarationIdentities.length,
			depth: depth
		});
	}

	/**
	 * What the lambda at `position` sees of the names it does not declare (`free`: by the local a
	 * reference names, the part before any dot; `freeAssigned`: those it assigns directly), and the declarations of its own it
	 * writes; null when the body has no such lambda.
	 */
	public function lambdaFacts(position:Int):Null<LambdaFacts> {
		var lambda = lambdaAt(position);
		return lambda == null ? null : facts(lambda.first, lambda.end, lambda.firstDeclaration, lambda.endDeclaration);
	}

	/** `lambdaFacts` of the whole body, as a lambda the typer built and resolved within the locals around it is. */
	public function bodyFacts():LambdaFacts
		return facts(0, codes.length, outerCount, declarationIdentities.length);

	/** The declarations the body assigns or increments, its own and the outer ones; a write to a field is no write of the local. */
	public function writes():Map<Int, Bool> {
		var written:Map<Int, Bool> = [];
		for (index in 0...codes.length)
			if (isLocalWrite(index))
				written.set(declarationIdentities[declarations[index]], true);
		return written;
	}

	/** Whether `writes` is not empty, without making it: most bodies assign no local. */
	public function hasWrites():Bool {
		for (index in 0...codes.length)
			if (isLocalWrite(index))
				return true;
		return false;
	}

	function isLocalWrite(index:Int):Bool
		return referenceAt(index) == Write && declarations[index] >= 0 && !names[index].contains(".");

	function facts(first:Int, end:Int, firstDeclaration:Int, endDeclaration:Int):LambdaFacts {
		var lambda = {
			first: first,
			end: end,
			firstDeclaration: firstDeclaration,
			endDeclaration: endDeclaration
		};
		var free:Map<String, Bool> = [],
			freeAssigned:Map<String, Bool> = [],
			assigned:Map<Int, Bool> = [],
			freeDeclarations:Map<String, Int> = [];
		for (index in lambda.first...lambda.end) {
			var event = referenceAt(index);
			if (event == PlaceWrite || event == PathSet)
				continue;
			var declaration = declarations[index],
				name = names[index],
				own = declaration >= lambda.firstDeclaration && declaration < lambda.endDeclaration;
			if (!own) {
				free.set(BindingWalker.rootOf(name), true);
				if (declaration >= 0)
					freeDeclarations.set(BindingWalker.rootOf(name), declarationIdentities[declaration]);
				if (event == Write && !name.contains("."))
					freeAssigned.set(name, true);
			} else if (event == Write && !name.contains("."))
				assigned.set(declarationIdentities[declaration], true);
		}
		return {
			free: free,
			freeAssigned: freeAssigned,
			assigned: assigned,
			freeDeclarations: freeDeclarations
		};
	}

	/**
	 * The references `declarationAt` can find (all but place writes and path sets), sorted by position and, at one position,
	 * by recording order; made on first use.
	 */
	var byPosition:Null<Array<Int>> = null;

	/**
	 * The identity of the declaration (`BindingWalker`) the reference to `name` at `position` resolves to: `BindingWalker.NONE`
	 * when it names no local, and `UNSEEN` when the body has no such reference, as for syntax the typer builds itself. `a.b.c` is found by its root
	 * too, which is what a member chain's typing looks up; the latest reference at the position that matches wins.
	 */
	public function declarationAt(position:Int, name:String):Int {
		var order = byPosition;
		if (order == null) {
			order = [];
			order.resize(codes.length);
			var count = 0;
			for (entry in 0...codes.length) {
				var kind = referenceAt(entry);
				if (kind != PlaceWrite && kind != PathSet)
					order[count++] = entry;
			}
			order.truncate(count);
			var at = positions;
			order.sort((left, right) -> at[left] != at[right] ? at[left] - at[right] : left - right);
			byPosition = order;
		}
		// The first sorted reference past `position`; the ones at it are just before, the latest last.
		var low = 0, high = order.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (positions[order[middle]] <= position)
				low = middle + 1;
			else
				high = middle;
		}
		var index = low - 1;
		while (index >= 0 && positions[order[index]] == position) {
			var entry = order[index], referenced = names[entry];
			if (referenced == name || isMemberOf(referenced, name))
				return identityAt(entry);
			index--;
		}
		return UNSEEN;
	}

	/** Whether `referenced` is a dotted name whose root is `name`. */
	static function isMemberOf(referenced:String, name:String):Bool {
		var parts = referenced.splitOnce(".");
		return parts != null && parts.before == name;
	}

	/** What `declarationAt` gives for a reference the body does not have: no declaration has it. */
	public static inline final UNSEEN = BindingWalker.NONE + 1;
}

/** Walks a body once and writes what `BindingWalker` tells it into a `BodyResolution`. */
private class BodyResolver extends BindingWalker {
	final bindings:BodyResolution;

	/** The id of each visible binding, beside the walker's stack of them. */
	final ids:Array<Int>;

	/** The `try` depth (`BindingWalker.tryDepth`) of each declaration, by id. */
	final declarationTryDepths:Array<Int>;

	/** The local inline functions this walk found that must be called through a closure, beyond the ones it was given. */
	public var newClosureInlines:Null<Map<Int, Bool>> = null;

	public function new(bindings:BodyResolution, closureInlines:Null<Map<Int, Bool>>, ids:Array<Int>,
			declarationTryDepths:Array<Int>) {
		super();
		this.ids = ids;
		this.declarationTryDepths = declarationTryDepths;
		this.bindings = bindings;
		this.closureInlines = closureInlines;
	}

	override function closureInline(declaration:Int):Void {
		if (newClosureInlines == null)
			newClosureInlines = [];
		newClosureInlines.set(declaration, true);
	}

	public function recordBody(arguments:Array<AstArgument>, body:AstBody, outer:Null<Map<String, Int>>):Void {
		if (outer != null) {
			for (name => declaration in outer) {
				ids.push(bindings.recordColumnarDeclaration(declaration, name, Local, null, AstExprId.NONE, -1));
				declarationTryDepths.push(0);
				bind(name, declaration);
			}
			bindings.recordOuter();
		}
		bindings.recordParameters(arguments.length);
		walkFunctionBody(arguments, body);
	}

	override function declaredColumnar(body:AstBody, name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializerId:AstExprId, nameSpan:Null<SourceSpan>):Void {
		ids.push(bindings.recordColumnarDeclaration(declaration, name, kind, type, initializerId, lambdaDepth));
		declarationTryDepths.push(tryDepth);
	}

	override function declaredInlineArgument():Void
		bindings.recordInlineArgument(bindings.declarationIdentities.length - 1);

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		switch body.stmtKindAt(id) {
			case SWhile | SDoWhile | SForIn:
				var first = bindings.length;
				super.columnarStatement(body, id);
				bindings.recordLoop(body.stmtSpanAt(id).start, first);
			case SFieldAssignment:
				placeWriteColumnar(body, body.stmtArg0At(id), body.stmtSpanAt(id));
				super.columnarStatement(body, id);
			case SScopedDeclaration:
				bindings.recordScoped();
				super.columnarStatement(body, id);
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				if (body.exprKindAt(initId) == KLambda) {
					var name = body.strings[body.stmtArg0At(id)];
					var arg2 = body.stmtArg2At(id);
					var nameSpan = arg2 >= 0 ? body.extraSpanAt(arg2) : body.extraSpanAt(body.poolAt(~arg2 + 1));
					super.columnarStatement(body, id);
					resolve(name);
					var declId = resolvedId();
					if (declId >= 0 && bindings.declarationIdentities[declId] == nameSpan.start)
						bindings.recordLocalFunction(declId, body.exprSpanAt(initId).start);
				} else {
					super.columnarStatement(body, id);
				}
			default:
				super.columnarStatement(body, id);
		}
	}

	override function columnarExpression(body:AstBody, id:AstExprId):Void {
		var kind = body.exprKindAt(id);
		if (kind == KMethodCall) {
			var methodName = body.strings[body.exprArg1At(id)];
			var meta = body.exprAuxAt(id);
			if (methodName == "set" && meta >= 0 && body.poolAt(meta + 1) == 2)
				pathSetColumnar(body, body.exprArg0At(id), body.poolAt(body.poolAt(meta)), body.exprSpanAt(id));
			placeWriteColumnar(body, body.exprArg0At(id), body.exprSpanAt(id));
			super.columnarExpression(body, id);
			return;
		}
		if (kind == KCall) {
			var name = body.strings[body.exprArg0At(id)];
			var aux = body.exprAuxAt(id);
			var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
			if (count == 2 && StringTools.endsWith(name, ".set")) {
				var span = body.exprSpanAt(id);
				pathSetTargetExprColumnar(body, AstExpression.Variable(name.removeSuffix(".set"), span),
					body.poolAt(body.exprArg1At(id)), span);
			}
			super.columnarExpression(body, id);
			return;
		}
		if (kind == KPostfixIncrement) {
			placeWriteColumnar(body, body.exprArg0At(id), body.exprSpanAt(id));
			super.columnarExpression(body, id);
			return;
		}
		if (kind == KArrayComprehension || kind == KMapComprehension) {
			var first = bindings.length;
			super.columnarExpression(body, id);
			bindings.recordLoop(body.exprSpanAt(id).start, first);
			return;
		}
		if (kind == KLambda) {
			var first = bindings.length, firstDeclaration = bindings.declarationIdentities.length;
			super.columnarExpression(body, id);
			bindings.recordLambda(body.exprSpanAt(id).start, first, firstDeclaration, lambdaDepth + 1);
			return;
		}
		super.columnarExpression(body, id);
	}

	override function columnarReceiver(body:AstBody, targetId:AstExprId, operation:String):Void {
		if (body.exprKindAt(targetId) == KVariable) {
			var name = body.strings[body.exprArg0At(targetId)];
			resolve(name);
			add(Receiver, name, body.exprSpanAt(targetId), operation);
		} else {
			columnarExpression(body, targetId);
		}
	}

	static function placeRootColumnar(body:AstBody, placeId:AstExprId):Null<String> {
		var cur = placeId;
		while (true) {
			switch body.exprKindAt(cur) {
				case KVariable:
					return BindingWalker.rootOf(body.strings[body.exprArg0At(cur)]);
				case KMember:
					cur = body.exprArg0At(cur);
				default:
					return null;
			}
		}
	}

	function placeWriteColumnar(body:AstBody, placeId:AstExprId, span:SourceSpan):Void {
		var root = placeRootColumnar(body, placeId);
		if (root != null && resolve(root) != BindingWalker.NONE)
			add(PlaceWrite, root, span);
	}

	function pathSetColumnar(body:AstBody, targetId:AstExprId, keyId:AstExprId, span:SourceSpan):Void {
		var root = placeRootColumnar(body, keyId);
		if (root == null)
			return;
		var targetIdResolved = -1;
		if (body.exprKindAt(targetId) == KVariable) {
			var name = body.strings[body.exprArg0At(targetId)];
			if (!name.contains(".")) {
				resolve(name);
				targetIdResolved = resolvedId();
			}
		}
		if (resolve(root) == BindingWalker.NONE)
			return;
		add(PathSet, root, span);
		bindings.recordPathTarget(BodyResolution.pathTargetShape(body, targetId), targetIdResolved);
	}

	function pathSetTargetExprColumnar(body:AstBody, target:AstExpression, keyId:AstExprId, span:SourceSpan):Void {
		var root = placeRootColumnar(body, keyId);
		if (root == null)
			return;
		var targetIdResolved = switch target {
			case Variable(name, _) if (!name.contains(".")):
				resolve(name);
				resolvedId();
			default: -1;
		};
		if (resolve(root) == BindingWalker.NONE)
			return;
		add(PathSet, root, span);
		bindings.recordPathTarget(target, targetIdResolved);
	}

	public function record(arguments:Array<AstArgument>, body:Array<AstStatement>,
			outer:Null<Map<String, Int>>):Void {
		if (outer != null) {
			// Visible where the body is typed: declared before it, outside every lambda of it.
			for (name => declaration in outer) {
				ids.push(bindings.recordDeclaration(declaration, name, Local, null, null, -1));
				declarationTryDepths.push(0);
				bind(name, declaration);
			}
			bindings.recordOuter();
		}
		bindings.recordParameters(arguments.length);
		walkFunction(arguments, body);
	}

	/** The id of the binding the last `resolve` found, or -1. */
	inline function resolvedId():Int
		return resolvedIndex < 0 ? -1 : ids[resolvedIndex];

	/** Records a reference to the binding the last `resolve` found. */
	function add(kind:BodyReference, name:String, span:SourceSpan, ?detail:String):Void {
		var id = resolvedId(), flags = 0;
		if (id >= 0) {
			var depth = bindings.declarationLambdaDepths[id];
			if (lambdaDepth > depth)
				flags |= BodyResolution.CAPTURED;
			else if (tryDepth > declarationTryDepths[id])
				flags |= BodyResolution.DEEPER_TRY;
		}
		bindings.recordReference(kind, name, id, span.start, detail, flags, lambdaDepth);
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		ids.push(bindings.recordDeclaration(declaration, name, kind, type, initializer, lambdaDepth));
		declarationTryDepths.push(tryDepth);
	}

	override function leaveScope(height:Int):Void {
		super.leaveScope(height);
		ids.resize(height);
	}

	override function used(name:String, declaration:Int, span:SourceSpan):Void
		add(Use, name, span);

	override function written(name:String, declaration:Int, span:SourceSpan):Void
		add(Write, name, span);

	override function callee(name:String, declaration:Int, span:SourceSpan):Void
		add(Callee, name, span);

	/** The method is kept only for a local's member call: what reads it (`MapEscapeAnalysis`) skips the others. */
	override function memberCall(local:String, declaration:Int, name:String, dot:Int, span:SourceSpan):Void
		add(MemberCall, local, span,
			declaration == BindingWalker.NONE ? null : name.slice(name.utf8Bytes().textIndex(dot + 1)));

	override function statement(value:AstStatement):Void
		switch value {
			case While(_, _, span), DoWhile(_, _, span), ForIn(_, _, _, _, span, _, _):
				var first = bindings.length;
				super.statement(value);
				bindings.recordLoop(span.start, first);
			case FieldAssignment(object, _, _, span):
				placeWrite(object, span);
				super.statement(value);
			case ScopedDeclaration(_, _, _, _, _):
				bindings.recordScoped();
				super.statement(value);
			case VarDeclaration(name, _, Lambda(_, _, _, lambdaSpan), _, nameSpan):
				super.statement(value);
				resolve(name);
				var id = resolvedId();
				if (id >= 0 && bindings.declarationIdentities[id] == nameSpan.start)
					bindings.recordLocalFunction(id, lambdaSpan.start);
			default:
				super.statement(value);
		}

	override function expression(value:AstExpression):Void {
		switch value {
			case MethodCall(target, "set", arguments, span) if (arguments.length == 2):
				pathSet(target, arguments[0], span);
			case Call(name, arguments, span) if (StringTools.endsWith(name, ".set") && arguments.length == 2):
				pathSet(Variable(name.removeSuffix(".set"), span), arguments[0], span);
			default:
		}
		switch value {
			case PostfixIncrement(target, _, span), MethodCall(target, _, _, span):
				placeWrite(target, span);
			default:
		}
		switch value {
			case ArrayComprehension(_, _, _, _, _, _, span, _, _), MapComprehension(_, _, _, _, _, _, span, _, _):
				var first = bindings.length;
				super.expression(value);
				bindings.recordLoop(span.start, first);
			case Lambda(_, _, _, span):
				var first = bindings.length, firstDeclaration = bindings.declarationIdentities.length;
				super.expression(value);
				bindings.recordLambda(span.start, first, firstDeclaration, lambdaDepth + 1);
			default:
				super.expression(value);
		}
	}

	override function receiver(target:AstExpression, operation:String):Void
		switch target {
			case Variable(name, span):
				resolve(name);
				add(Receiver, name, span, operation);
			default:
				expression(target);
		}

	/** The local at the root of `place`, a variable or a chain of fields of one, or null. */
	static function placeRoot(place:AstExpression):Null<String>
		return switch place {
			case Variable(name, _): BindingWalker.rootOf(name);
			case Member(parent, _, _): placeRoot(parent);
			default: null;
		};

	function placeWrite(place:AstExpression, span:SourceSpan):Void {
		var root = placeRoot(place);
		if (root != null && resolve(root) != BindingWalker.NONE)
			add(PlaceWrite, root, span);
	}

	/** A `set` call on `target` with key `key`: whether it writes the key's root depends on what `target` is (`StorageRequirements`). */
	function pathSet(target:AstExpression, key:AstExpression, span:SourceSpan):Void {
		var root = placeRoot(key);
		if (root == null)
			return;
		var targetId = switch target {
			case Variable(name, _) if (!name.contains(".")):
				resolve(name);
				resolvedId();
			default: -1;
		};
		if (resolve(root) == BindingWalker.NONE)
			return;
		add(PathSet, root, span);
		bindings.recordPathTarget(target, targetId);
	}
}
