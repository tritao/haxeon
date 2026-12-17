package compiler.ir.passes.cleanup;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrBodyEdges;
import compiler.query.WrittenQueryKind;
import haxe.ds.ReadOnlyArray;

/** Body-local facts only. Row numbers are valid for this exact frozen body. */
@:nullSafety(Strict)
class IrNullFoldFacts {
	public final body:IrBody;
	var walk:Null<IrBodyEdges>;
	static final NO_SYMBOLS:Array<SymbolId> = [];
	static final NO_READS:Array<Int> = [];

	public final methods:ReadOnlyArray<SymbolId>;
	public final globals:ReadOnlyArray<SymbolId>;
	public final fields:ReadOnlyArray<SymbolId>;
	public final reads:ReadOnlyArray<Int>;
	public final opaque:Bool;

	/** The collector owns the mutable lists. Only completed summaries share empty lists. */
	public function new(body:IrBody, methods:Array<SymbolId>, globals:Array<SymbolId>, fields:Array<SymbolId>,
			reads:Array<Int>, opaque:Bool) {
		this.body = body;
		this.methods = methods.length == 0 ? NO_SYMBOLS : methods;
		this.globals = globals.length == 0 ? NO_SYMBOLS : globals;
		this.fields = fields.length == 0 ? NO_SYMBOLS : fields;
		this.reads = reads.length == 0 ? NO_READS : reads;
		this.opaque = opaque;
	}

	static function sameSymbols(a:ReadOnlyArray<SymbolId>, b:ReadOnlyArray<SymbolId>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	/** Everything a rewrite can change for other functions, including method declaration retention. */
	public function sameContributions(other:IrNullFoldFacts):Bool
		return opaque == other.opaque && sameSymbols(globals, other.globals) && sameSymbols(fields, other.fields)
			&& sameSymbols(methods, other.methods) && IrBodyEdges.same(edges(), other.edges());

	/** One-shot builds walk directly and never need to materialize edges. */
	public function edges():IrBodyEdges {
		var result = walk;
		if (result == null)
			walk = result = IrBodyEdges.forDispatchWalk(body);
		return result;
	}
}

/** Publish a new snapshot per build so removals release bodies and rollback restores the old snapshot. */
@:nullSafety(Strict)
class IrNullFoldCache {
	final previous:Null<SymbolMap<IrNullFoldFacts>>;
	final current = new SymbolMap<IrNullFoldFacts>();

	public function new(store:WrittenQueryKind<SymbolMap<IrNullFoldFacts>>) {
		previous = store.value(0);
		store.write(0, current);
	}

	public function facts(fn:IrFunction):IrNullFoldFacts {
		var key = fn.symbol.symbolId(), body = fn.encodedBody();
		var found = current.get(key);
		if (found != null && found.body == body)
			return found;
		var old = previous == null ? null : previous.get(key);
		var result = old != null && old.body == body ? old : IrWholeProgramNullFold.collect(body);
		// Record only the initial input. Subsequent fixed-point rounds may replace it.
		if (found == null && body.frozen)
			current.set(key, result);
		return result;
	}

	public function edges(fn:IrFunction):IrBodyEdges
		return facts(fn).edges();
}

/**
 * Whole-program post-inliner null folding for release builds that prune from the entry (`IrPipeline.target`).
 *
 * Scans all reachable functions for static globals (`GlobalSet`) and reference instance fields (`FieldSet`)
 * that are never written with a non-null value. Folds their reads (`GlobalGet` / `FieldGet`) to `ConstNull`,
 * runs intra-procedural `IrSccp` + `IrDeadPureValues` on the affected functions to collapse newly dead branches,
 * and re-prunes newly unreachable functions to a small fixed point.
 *
 * This lets optional subsystems gated by lazy static hooks (such as `CustomPaintCache.factory` and
 * `UiContext.customPaint`) tree-shake completely when unused.
 */
@:nullSafety(Strict)
class IrWholeProgramNullFold {
	static inline final MAX_ITERATIONS = 3;
	static inline final FOLD_NONE = 0;
	static inline final FOLD_NULL = 1;
	static inline final FOLD_BOOL = 2;
	static inline final FOLD_INT = 3;
	static inline final FOLD_FLOAT = 4;

	public static function run(program:IrProgram, exportedFunctions:Null<Array<String>>, scratch:IrPassScratch,
			freezeEdited:Bool, ?cache:IrNullFoldCache):Bool {
		prunePreservingMethodDeclarations(program, exportedFunctions, cache);
		var knownGlobals = new SymbolMap<Bool>();
		for (field in program.staticFields)
			knownGlobals.set(SymbolTable.intern(field.name), true);

		var excludedObjects = new Map<String, Bool>();
		for (object in program.objects)
			if (object.isValue || object.nativeLayout != null || object.boxedValue != null
				|| object.inlineEnum != null || object.optionalComponents != null || object.nullableResult != null)
				excludedObjects.set(object.name, true);
		for (native in program.natives)
			switch IrTypeTools.valueType(native.result) {
				case Obj(name): excludedObjects.set(name, true);
				default:
			}
		for (native in program.cNatives)
			switch IrTypeTools.valueType(native.result) {
				case Obj(name): excludedObjects.set(name, true);
				default:
			}

		var changedAny = false;
		var sccp = IrSccp.worker();
		var statsEnv = Sys.getEnv("HAXEON_NULL_FOLD_STATS");
		var stats = statsEnv != null && statsEnv.length > 0 && statsEnv != "0";

		// Pruning only removes functions. Reuse the initial capacity across fixed-point rounds.
		var inputs:Array<IrNullFoldFacts> = [];
		inputs.reserve(program.functions.length);
		for (iter in 0...MAX_ITERATIONS) {
			inputs.truncate(0);
			var writtenGlobals = new SymbolMap<Bool>();
			var writtenFields = new SymbolMap<Bool>();
			var hasOpaqueFieldWrite = false;

			// 1. Collect all non-null writes across reachable functions.
			for (fn in program.functions) {
				var facts = cache == null ? collect(fn.encodedBody()) : cache.facts(fn);
				inputs.push(facts);
				for (id in facts.globals)
					writtenGlobals.set(id, true);
				for (id in facts.fields)
					writtenFields.set(id, true);
				if (facts.opaque)
					hasOpaqueFieldWrite = true;
			}

			// 2. Fold provably-null GlobalGet / FieldGet reads and simplify affected functions.
			// A fresh walk is necessary unless every edited input has an immutable before-image.
			var stable = cache != null;
			var foldedFunctions = 0;
			var foldedReads = 0;
			for (i in 0...program.functions.length) {
				var fn = program.functions[i];
				var body = fn.encodedBody();
				var checkGlobals = body.mayContain(IrOpcode.GlobalGet);
				var checkFields = !hasOpaqueFieldWrite && body.mayContain(IrOpcode.FieldGet);
				if (!checkGlobals && !checkFields)
					continue;

				if (!hasFoldableRead(inputs[i], checkGlobals, checkFields, knownGlobals, writtenGlobals, writtenFields,
					excludedObjects))
					continue;

				stable = stable && body.frozen;
				var edited = body.forEditing(scratch.bodyBuilder);
				var folded = foldReadsInBody(edited, checkGlobals, checkFields, knownGlobals, writtenGlobals,
					writtenFields, excludedObjects);
				if (folded == 0)
					continue;

				if (IrSccp.mayHaveBodyCandidates(edited) && sccp.analyze(edited) > 0)
					sccp.apply(edited, scratch);
				IrDeadPureValues.runBody(edited, scratch);
				if (freezeEdited)
					edited.freeze(false);
				program.functions[i] = IrFunction.ofOwnedBody(edited, fn);
				if (stable) {
					var after = collect(edited);
					stable = inputs[i].sameContributions(after)
						&& !hasFoldableRead(after, true, !hasOpaqueFieldWrite, knownGlobals, writtenGlobals,
						writtenFields, excludedObjects);
				}
				foldedFunctions++;
				foldedReads += folded;
			}

			if (foldedFunctions == 0) {
				if (stats)
					Sys.println('null-fold iter=$iter: folded=0 opaqueFieldWrite=$hasOpaqueFieldWrite funcs=${program.functions.length}');
				break;
			}

			changedAny = true;
			program.index = null;
			// The initial prune already established reachability. With the same edges and writes,
			// unchanged readers see the same answers, and every changed reader was checked above.
			if (stable) {
				if (stats)
					Sys.println('null-fold iter=$iter: folded=$foldedReads in $foldedFunctions funcs, stable');
				break;
			}
			var before = program.functions.length;
			prunePreservingMethodDeclarations(program, exportedFunctions, cache);
			if (stats)
				Sys.println('null-fold iter=$iter: folded=$foldedReads in $foldedFunctions funcs, pruned=${before - program.functions.length} (remaining=${program.functions.length})');
		}
		return changedAny;
	}

	/**
	 * Prunes unreachable functions while preserving declaration-only method table entries referenced by reachable
	 * `MethodCall`s on uninstantiated base classes (matching `IrEntryPrune`'s verifier invariant).
	 */
	static function prunePreservingMethodDeclarations(program:IrProgram,
			exportedFunctions:Null<Array<String>>, ?cache:IrNullFoldCache):Void {
		var walk = IrReachability.walkWithGeneratedRuntimeRoots(program, program.entryPoint, exportedFunctions, false,
			cache == null ? null : cache.edges);
		var reachable = walk.reachable;
		var calledMethodNames = new SymbolMap<Bool>();
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
			var body = fn.encodedBody();
			if (cache != null) {
				for (id in cache.facts(fn).methods)
					calledMethodNames.set(id, true);
				continue;
			}
			if (!body.mayContain(IrOpcode.MethodCall))
				continue;
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.MethodCall)
						calledMethodNames.set(body.symbol(row).symbolId(), true);
					row = body.nextRow(row);
				}
			}
		}
		var alsoKept = new SymbolMap<Bool>();
		var hasKept = false;
		for (object in program.objects)
			for (method in object.methods) {
				var fnId = method.functionName.symbolId();
				if (!reachable.exists(fnId) && calledMethodNames.exists(SymbolTable.intern(method.name))) {
					alsoKept.set(fnId, true);
					hasKept = true;
				}
			}
		if (hasKept) {
			for (i in 0...program.functions.length) {
				var fn = program.functions[i];
				var fnId = fn.symbol.symbolId();
				if (!reachable.exists(fnId) && alsoKept.exists(fnId))
					program.functions[i] = declarationStub(fn);
			}
		}
		var before = program.functions.length;
		IrReachability.prune(program, reachable, hasKept ? alsoKept : null);
		if (program.functions.length != before || hasKept)
			program.index = null;
	}

	static function declarationStub(fn:IrFunction):IrFunction {
		var builder = new compiler.ir.IrBuilder();
		for (argument in fn.arguments)
			builder.argument(argument.name, argument.type);
		builder.unreachable();
		return builder.finish(fn.name, fn.result, fn.kind);
	}

	public static function collect(body:IrBody):IrNullFoldFacts {
		var methods:Array<SymbolId> = [], globals:Array<SymbolId> = [], fields:Array<SymbolId> = [];
		var reads:Array<Int> = [], opaque = false;
		var constZeros = body.mayContain(IrOpcode.GlobalSet) || body.mayContain(IrOpcode.FieldSet)
			? collectConstZeroValues(body) : [];
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.GlobalGet | IrOpcode.FieldGet:
						reads.push(row);
					case IrOpcode.MethodCall:
						methods.push(body.symbol(row).symbolId());
					case IrOpcode.GlobalSet:
						var val:Int = body.operand(row, 0);
						if (val < 0 || val >= constZeros.length || !constZeros[val])
							globals.push(body.symbol(row).symbolId());
					case IrOpcode.FieldSet:
						var val:Int = body.operand(row, 1);
						if (val < 0 || val >= constZeros.length || !constZeros[val])
							fields.push(body.symbol(row).symbolId());
					case IrOpcode.StructureSet:
						fields.push(body.symbol(row).symbolId());
					case IrOpcode.Call:
						if (body.symbol(row).name == "__reflect_copy")
							opaque = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return new IrNullFoldFacts(body, methods, globals, fields, reads, opaque);
	}

	static function collectConstZeroValues(body:IrBody):Array<Bool> {
		var count = body.valueLimit();
		var result = [for (_ in 0...count) false];
		var hasNull = body.mayContain(IrOpcode.ConstNull),
			hasBool = body.mayContain(IrOpcode.ConstBool),
			hasInt = body.mayContain(IrOpcode.ConstInt),
			hasFloat = body.mayContain(IrOpcode.ConstFloat);
		if (!hasNull && !hasBool && !hasInt && !hasFloat)
			return result;
		var constNulls:Null<Array<Bool>> = hasNull && body.mayContain(IrOpcode.ToDyn)
			? [for (_ in 0...count) false] : null;
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ConstNull:
						var out:Int = body.output(row);
						if (out >= 0 && out < count) {
							result[out] = true;
							if (constNulls != null)
								constNulls[out] = true;
						}
					case IrOpcode.ConstBool if (body.aux(row) == 0):
						var out:Int = body.output(row);
						if (out >= 0 && out < count)
							result[out] = true;
					case IrOpcode.ConstInt if (body.aux(row) == 0):
						var out = body.output(row);
						var outId:Int = out;
						if (outId >= 0 && outId < count && body.valueType(out) == I32)
							result[outId] = true;
					case IrOpcode.ConstFloat:
						var out = body.output(row);
						var outId:Int = out;
						if (outId >= 0 && outId < count && body.valueType(out) == F64) {
							var v = body.float(row);
							if (v == 0.0 && 1.0 / v > 0.0)
								result[outId] = true;
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (constNulls != null) {
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.ToDyn) {
						var src:Int = body.operand(row, 0);
						var out:Int = body.output(row);
						if (src >= 0 && src < count && constNulls[src] && out >= 0 && out < count)
							result[out] = true;
					}
					row = body.nextRow(row);
				}
			}
		}
		return result;
	}

	static function isNullableReferenceType(type:IrType, excludedObjects:Map<String, Bool>):Bool {
		return switch IrTypeTools.valueType(type) {
			case Obj(name): !excludedObjects.exists(name);
			case Virtual(_) | Function(_, _) | Dyn | Array(_) | Structure(_): true;
			case Nullable(inner): isNullableReferenceType(inner, excludedObjects);
			default: false;
		};
	}

	static function foldableKind(type:IrType, excludedObjects:Map<String, Bool>):Int {
		return switch IrTypeTools.valueType(type) {
			case Bool: FOLD_BOOL;
			case I32: FOLD_INT;
			case F64: FOLD_FLOAT;
			default: isNullableReferenceType(type, excludedObjects) ? FOLD_NULL : FOLD_NONE;
		};
	}

	static inline function foldableFieldGetKind(body:IrBody, row:Int, writtenFields:SymbolMap<Bool>,
			excludedObjects:Map<String, Bool>):Int {
		if (writtenFields.exists(body.symbol(row).symbolId()))
			return FOLD_NONE;
		var out = body.output(row);
		if (!out.exists())
			return FOLD_NONE;
		var kind = foldableKind(body.valueType(out), excludedObjects);
		if (kind == FOLD_NONE)
			return FOLD_NONE;
		var receiver = body.operand(row, 0);
		if (!receiver.exists())
			return FOLD_NONE;
		return switch IrTypeTools.valueType(body.valueType(receiver)) {
			case Obj(owner) if (!excludedObjects.exists(owner)): kind;
			default: FOLD_NONE;
		};
	}

	static inline function foldableGlobalGetKind(body:IrBody, row:Int, knownGlobals:SymbolMap<Bool>,
			writtenGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>):Int {
		var symId = body.symbol(row).symbolId();
		if (!knownGlobals.exists(symId) || writtenGlobals.exists(symId))
			return FOLD_NONE;
		var out = body.output(row);
		return out.exists() ? foldableKind(body.valueType(out), excludedObjects) : FOLD_NONE;
	}

	static function hasFoldableRead(facts:IrNullFoldFacts, checkGlobals:Bool, checkFields:Bool,
			knownGlobals:SymbolMap<Bool>,
			writtenGlobals:SymbolMap<Bool>, writtenFields:SymbolMap<Bool>, excludedObjects:Map<String, Bool>):Bool {
		var body = facts.body;
		for (row in facts.reads) {
			var op = body.opcode(row);
			if (checkGlobals && op == IrOpcode.GlobalGet
				&& foldableGlobalGetKind(body, row, knownGlobals, writtenGlobals, excludedObjects) != FOLD_NONE)
				return true;
			if (checkFields && op == IrOpcode.FieldGet
				&& foldableFieldGetKind(body, row, writtenFields, excludedObjects) != FOLD_NONE)
				return true;
		}
		return false;
	}

	static function foldReadsInBody(body:IrBody, checkGlobals:Bool, checkFields:Bool, knownGlobals:SymbolMap<Bool>,
			writtenGlobals:SymbolMap<Bool>, writtenFields:SymbolMap<Bool>, excludedObjects:Map<String, Bool>):Int {
		var folded = 0;
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = body.opcode(row);
				var kind = FOLD_NONE;
				if (checkGlobals && op == IrOpcode.GlobalGet)
					kind = foldableGlobalGetKind(body, row, knownGlobals, writtenGlobals, excludedObjects);
				else if (checkFields && op == IrOpcode.FieldGet)
					kind = foldableFieldGetKind(body, row, writtenFields, excludedObjects);
				if (kind != FOLD_NONE) {
					var out = body.output(row);
					var where = body.position(row);
					body.beginRow();
					var replacement = switch kind {
						case FOLD_BOOL: body.endRow(IrOpcode.ConstBool, out, 0, where);
						case FOLD_INT: body.endRow(IrOpcode.ConstInt, out, 0, where);
						case FOLD_FLOAT: body.endRow(IrOpcode.ConstFloat, out, body.addFloat(0.0), where);
						default: body.endRow(IrOpcode.ConstNull, out, 0, where);
					};
					body.removeRow(b, row);
					body.linkBefore(b, next, replacement);
					folded++;
				}
				row = next;
			}
		}
		return folded;
	}
}
