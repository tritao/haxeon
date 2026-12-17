package compiler.ir.passes.cleanup;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrBodyEdges;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageMemos.IrStepKey;
import haxe.ds.ReadOnlyArray;

/** Body-local facts only. Row numbers are valid for this exact frozen body. */
class IrNullFoldFacts {
	public final body:IrBody;
	var walk:Null<IrBodyEdges>;
	@:processWide("shared immutable empty symbol list sentinel, never mutated")
	static final NO_SYMBOLS:Array<SymbolId> = [];
	@:processWide("shared immutable empty read list sentinel, never mutated")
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

	/** Whether a walk finds the same through both: the same edges, and calls of the same methods. */
	public static function sameWalked(a:IrNullFoldFacts, b:IrNullFoldFacts):Bool
		return a == b || sameSymbols(a.methods, b.methods) && IrBodyEdges.same(a.edges(), b.edges());

	/** Whether both write values to the same globals and fields. */
	public static function sameWrites(a:IrNullFoldFacts, b:IrNullFoldFacts):Bool
		return a == b || a.opaque == b.opaque && sameSymbols(a.globals, b.globals) && sameSymbols(a.fields, b.fields);

	/** One-shot builds walk directly and never need to materialize edges. */
	public function edges():IrBodyEdges {
		var result = walk;
		if (result == null)
			walk = result = IrBodyEdges.forDispatchWalk(body);
		return result;
	}
}

/** What a walk of the program keeps. */
typedef IrFoldReach = {
	/** What the entry, the exports and the generated runtime roots reach. */
	final reachable:SymbolMap<Bool>;

	/** The unreached methods a reached call names, which stay as declarations; null when there are none. */
	final declared:Null<SymbolMap<Bool>>;
}

/** What decides which reads fold: the globals and fields some function writes a value to, and what cannot fold whatever is written. */
class IrNullFoldAnswers {
	final knownGlobals:SymbolMap<Bool>;
	final excludedObjects:Map<String, Bool>;
	final writtenGlobals = new SymbolMap<Bool>();
	final writtenFields = new SymbolMap<Bool>();

	/** Whether some function writes fields no row names (`__reflect_copy`), so no field folds. */
	public var opaque(default, null) = false;

	public function new(knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>, facts:Array<IrNullFoldFacts>) {
		this.knownGlobals = knownGlobals;
		this.excludedObjects = excludedObjects;
		for (fact in facts) {
			for (id in fact.globals)
				writtenGlobals.set(id, true);
			for (id in fact.fields)
				writtenFields.set(id, true);
			if (fact.opaque)
				opaque = true;
		}
	}

	public function same(other:IrNullFoldAnswers):Bool
		return opaque == other.opaque && IrDeclarationEquality.sameSymbolSet(writtenGlobals, other.writtenGlobals)
			&& IrDeclarationEquality.sameSymbolSet(writtenFields, other.writtenFields)
			&& sameDeclarations(other.knownGlobals, other.excludedObjects);

	/** Whether the program declares the same globals, and the same classes that cannot fold. */
	public function sameDeclarations(knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>):Bool {
		if (!IrDeclarationEquality.sameSymbolSet(this.knownGlobals, knownGlobals))
			return false;
		var count = 0;
		for (name in excludedObjects.keys()) {
			if (!this.excludedObjects.exists(name))
				return false;
			count++;
		}
		for (_ in this.excludedObjects)
			count--;
		return count == 0;
	}

	function foldableKind(type:IrType):Int {
		return switch IrTypeTools.valueType(type) {
			case Bool: IrWholeProgramNullFold.FOLD_BOOL;
			case I32: IrWholeProgramNullFold.FOLD_INT;
			case F64: IrWholeProgramNullFold.FOLD_FLOAT;
			default: isNullableReferenceType(type)
				? IrWholeProgramNullFold.FOLD_NULL : IrWholeProgramNullFold.FOLD_NONE;
		};
	}

	function isNullableReferenceType(type:IrType):Bool {
		return switch IrTypeTools.valueType(type) {
			case Obj(nameSym): var name = nameSym.name(); !excludedObjects.exists(name);
			case Virtual(_) | Function(_, _) | Dyn | Array(_) | Structure(_): true;
			case Nullable(inner): isNullableReferenceType(inner);
			default: false;
		};
	}

	/** What the read in `row` folds to (`FOLD_NULL` and the others), or `FOLD_NONE`. */
	public function kindOf(body:IrBody, row:Int):Int {
		var op = body.opcode(row);
		if (op != IrOpcode.GlobalGet && (op != IrOpcode.FieldGet || opaque))
			return IrWholeProgramNullFold.FOLD_NONE;
		var out = body.output(row);
		if (!out.exists())
			return IrWholeProgramNullFold.FOLD_NONE;
		var id = body.symbol(row).symbolId();
		if (op == IrOpcode.GlobalGet)
			return knownGlobals.exists(id) && !writtenGlobals.exists(id)
				? foldableKind(body.valueType(out)) : IrWholeProgramNullFold.FOLD_NONE;
		if (writtenFields.exists(id))
			return IrWholeProgramNullFold.FOLD_NONE;
		var receiver = body.operand(row, 0);
		if (!receiver.exists())
			return IrWholeProgramNullFold.FOLD_NONE;
		return switch IrTypeTools.valueType(body.valueType(receiver)) {
			case Obj(ownerSym) if (!excludedObjects.exists(ownerSym.name())): foldableKind(body.valueType(out));
			default: IrWholeProgramNullFold.FOLD_NONE;
		};
	}

	/** Whether a read of the function with these facts folds. */
	public function folds(facts:IrNullFoldFacts):Bool {
		for (row in facts.reads)
			if (kindOf(facts.body, row) != IrWholeProgramNullFold.FOLD_NONE)
				return true;
		return false;
	}
}

/**
 * A round of folds: the functions it was given, what it read of each and the answers it worked out, and the functions it folded, by
 * place. The next build's round folds and reads the functions that changed alone while the answers stay the same.
 */
class IrNullFoldRound {
	public final functions:Array<IrFunction>;
	public final facts:Array<IrNullFoldFacts>;
	public final answers:IrNullFoldAnswers;
	public final places:Array<Int> = [];
	public final made:Array<IrFunction> = [];

	public function new(functions:Array<IrFunction>, facts:Array<IrNullFoldFacts>, answers:IrNullFoldAnswers) {
		this.functions = functions;
		this.facts = facts;
		this.answers = answers;
	}
}

/** What a build keeps for the next one's folds: each function's facts by name, and its rounds. */
class IrNullFoldBuild {
	public final facts = new SymbolMap<IrNullFoldFacts>();
	public final rounds:Array<IrNullFoldRound> = [];

	public function new() {}
}

/**
 * The folds of one build in a session. What it keeps is a new object per build, so removed functions are let go and a rollback has
 * the last build's again.
 */
class IrNullFoldSession {
	final memos:IrStageMemos;
	final previous:Null<IrNullFoldBuild>;
	final current = new IrNullFoldBuild();

	public final checks:Bool;

	public function new(memos:IrStageMemos) {
		this.memos = memos;
		checks = memos.checks;
		previous = memos.nullFoldCache.value(0);
		memos.nullFoldCache.write(0, current);
	}

	public function facts(fn:IrFunction):IrNullFoldFacts {
		var key = fn.symbol.symbolId(), body = fn.encodedBody();
		var found = current.facts.get(key);
		if (found != null && found.body == body)
			return found;
		var old = previous == null ? null : previous.facts.get(key);
		var result = old != null && old.body == body ? old : IrWholeProgramNullFold.collect(body);
		// The first round's input: a later round gives the functions it folded, which that round keeps itself.
		if (found == null && body.frozen)
			current.facts.set(key, result);
		return result;
	}

	/** Last build's round `round`, when it folded that far. */
	public function last(round:Int):Null<IrNullFoldRound>
		return previous == null || round >= previous.rounds.length ? null : previous.rounds[round];

	public function keep(round:IrNullFoldRound):Void
		current.rounds.push(round);

	/** The walk before round `round`: last build's while no function it reached gives it anything else. */
	public function reach(program:IrProgram, exported:Null<Array<String>>, round:Int):IrFoldReach {
		var memo = IrWholeProgramNullFold.WALKS[round].of(memos), database = memos.database;
		var kept = memo.kept(database, program, program.functions,
			exported == null ? [program.entryPoint] : [program.entryPoint].concat(exported), [], facts);
		if (kept != null) {
			if (checks && !sameReach(IrWholeProgramNullFold.reach(program, exported), kept))
				throw new InternalError('--check-reuse: the post-inline walk $round reused a result that differs from walking the program now');
			return kept;
		}
		memo.begin(database);
		var made = IrWholeProgramNullFold.reach(program, exported, memo.summary);
		memo.end(database, made);
		return made;
	}

	static function sameReach(a:IrFoldReach, b:IrFoldReach):Bool
		return IrDeclarationEquality.sameSymbolSet(a.reachable, b.reachable)
			&& IrDeclarationEquality.sameSymbolSet(a.declared, b.declared);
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
class IrWholeProgramNullFold {
	static inline final MAX_ROUNDS = 3;
	public static inline final FOLD_NONE = 0;
	public static inline final FOLD_NULL = 1;
	public static inline final FOLD_BOOL = 2;
	public static inline final FOLD_INT = 3;
	public static inline final FOLD_FLOAT = 4;

	/** The walk before each round of folds and the one after the last, as steps of a session. */
	@:processWide("a step's declaration, only ever read")
	public static final WALKS:Array<IrStepKey<IrNullFoldFacts, IrFoldReach>> = [
		for (round in 0...MAX_ROUNDS + 1)
			new IrStepKey<IrNullFoldFacts, IrFoldReach>("post-inline-walk-" + round, IrNullFoldFacts.sameWalked)
	];

	/** Prunes and folds `program` in place; whether anything folded. With `memos`, a session's, what is the same as last build is taken from it. */
	public static function run(program:IrProgram, exportedFunctions:Null<Array<String>>, scratch:IrPassScratch,
			?memos:IrStageMemos):Bool {
		var session = memos == null ? null : new IrNullFoldSession(memos);
		prune(program, exportedFunctions, 0, session);
		var knownGlobals = new SymbolMap<Bool>();
		for (field in program.staticFields)
			knownGlobals.set(SymbolTable.intern(field.name), true);
		var excludedObjects = unfoldableObjects(program), folded = false;
		for (round in 0...MAX_ROUNDS) {
			if (!fold(program, round, knownGlobals, excludedObjects, scratch, session))
				break;
			folded = true;
			program.index = null;
			prune(program, exportedFunctions, round + 1, session);
		}
		return folded;
	}

	/** The classes whose fields, and whose values, are laid out so that a null or zero is not what an unwritten one holds. */
	static function unfoldableObjects(program:IrProgram):Map<String, Bool> {
		var excluded = new Map<String, Bool>();
		for (object in program.objects)
			if (object.isValue || object.nativeLayout != null || object.boxedValue != null
				|| object.inlineEnum != null || object.optionalComponents != null || object.nullableResult != null)
				excluded.set(object.name, true);
		function exclude(result:IrType):Void
			switch IrTypeTools.valueType(result) {
				case Obj(nameSym): var name = nameSym.name(); excluded.set(name, true);
				default:
			}
		for (native in program.natives)
			exclude(native.result);
		for (native in program.cNatives)
			exclude(native.result);
		return excluded;
	}

	/** Round `round`: folds the reads of what no function writes a value to, and simplifies the functions it folded in. */
	static function fold(program:IrProgram, round:Int, knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>,
			scratch:IrPassScratch, session:Null<IrNullFoldSession>):Bool {
		var functions = program.functions, last = session == null ? null : session.last(round);
		if (last != null && last.functions.length != functions.length)
			last = null;
		var facts:Array<IrNullFoldFacts> = [], changed:Array<Int> = [], sameWrites = last != null;
		facts.reserve(functions.length);
		for (index in 0...functions.length) {
			var fn = functions[index];
			if (last != null && last.functions[index] == fn) {
				facts.push(last.facts[index]);
				continue;
			}
			var read = session == null ? collect(fn.encodedBody()) : session.facts(fn);
			facts.push(read);
			if (last != null) {
				changed.push(index);
				sameWrites = sameWrites && IrNullFoldFacts.sameWrites(read, last.facts[index]);
			}
		}
		var answers:Null<IrNullFoldAnswers> = null;
		if (last != null && sameWrites && last.answers.sameDeclarations(knownGlobals, excludedObjects))
			answers = last.answers;
		if (answers == null) {
			answers = new IrNullFoldAnswers(knownGlobals, excludedObjects, facts);
			if (last != null && last.answers.same(answers))
				answers = last.answers;
			else
				last = null;
		}
		var made = new IrNullFoldRound(session == null ? functions : functions.copy(), facts, answers);
		if (last != null) {
			// The functions that did not change fold as they did; the others are read again.
			var next = 0;
			for (index in changed) {
				next = takeFolded(made, last, next, index);
				if (answers.folds(facts[index]))
					foldPlace(made, index, scratch, true);
			}
			takeFolded(made, last, next, functions.length);
			if (session != null && session.checks)
				check(made, knownGlobals, excludedObjects, scratch);
		} else
			for (index in 0...functions.length)
				if (answers.folds(facts[index]))
					foldPlace(made, index, scratch, session != null);
		for (at in 0...made.places.length)
			functions[made.places[at]] = made.made[at];
		if (session != null)
			session.keep(made);
		return made.places.length > 0;
	}

	/** Takes what `last` folded from its entry `next` on at the places before `end` that hold the function it was given; the entry after them. */
	static function takeFolded(round:IrNullFoldRound, last:IrNullFoldRound, next:Int, end:Int):Int {
		while (next < last.places.length && last.places[next] < end) {
			var place = last.places[next];
			if (round.functions[place] == last.functions[place]) {
				round.places.push(place);
				round.made.push(last.made[next]);
			}
			next++;
		}
		return next;
	}

	/** Folds the function at `place`; `kept` past this compile, it is frozen, as the stages after edit copies. */
	static function foldPlace(round:IrNullFoldRound, place:Int, scratch:IrPassScratch, kept:Bool):Void {
		var fn = round.functions[place], edited = fn.encodedBody().forEditing(scratch.bodyBuilder);
		foldReads(edited, round.answers);
		var sccp = IrSccp.worker();
		if (IrSccp.mayHaveBodyCandidates(edited) && sccp.analyze(edited) > 0)
			sccp.apply(edited, scratch);
		IrDeadPureValues.runBody(edited, scratch);
		round.places.push(place);
		round.made.push(IrFunction.ofOwnedBody(edited.freeze(kept, scratch.bodyBuilder), fn));
	}

	/** `--check-reuse`: the round folds what one that takes nothing from last build folds, to the same functions. */
	static function check(round:IrNullFoldRound, knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>,
			scratch:IrPassScratch):Void {
		var facts = [for (fn in round.functions) collect(fn.encodedBody())],
			fresh = new IrNullFoldRound(round.functions, facts,
				new IrNullFoldAnswers(knownGlobals, excludedObjects, facts));
		for (place in 0...facts.length)
			if (fresh.answers.folds(facts[place]))
				foldPlace(fresh, place, scratch, false);
		var same = fresh.places.length == round.places.length;
		for (at in 0...fresh.places.length)
			same = same && fresh.places[at] == round.places[at]
				&& IrFunctionStateEquality.same(fresh.made[at], round.made[at]);
		if (!same)
			throw new InternalError("--check-reuse: the post-inline null folds reused from last build differ from folding the program now");
	}

	/**
	 * What the walk of `program` keeps. `summary` gives a reached function's facts in place of its body, for a walk of a session; a
	 * one-shot build reads the bodies, and makes no edges of them.
	 */
	public static function reach(program:IrProgram, exportedFunctions:Null<Array<String>>,
			?summary:IrFunction->IrNullFoldFacts):IrFoldReach {
		var read = summary,
			edges:Null<IrFunction->IrBodyEdges> = null;
		if (read != null) {
			var facts:IrFunction->IrNullFoldFacts = read;
			edges = fn -> facts(fn).edges();
		}
		var reachable = IrReachability.walkWithGeneratedRuntimeRoots(program, program.entryPoint, exportedFunctions,
			false,
			edges).reachable;
		var called = new SymbolMap<Bool>();
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
			if (read != null) {
				for (id in read(fn).methods)
					called.set(id, true);
				continue;
			}
			var body = fn.encodedBody();
			if (!body.mayContain(IrOpcode.MethodCall))
				continue;
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.MethodCall)
						called.set(body.symbol(row).symbolId(), true);
					row = body.nextRow(row);
				}
			}
		}
		var declared:Null<SymbolMap<Bool>> = null;
		for (object in program.objects)
			for (method in object.methods) {
				var id = method.functionName.symbolId();
				if (!reachable.exists(id) && called.exists(SymbolTable.intern(method.name))) {
					if (declared == null)
						declared = new SymbolMap<Bool>();
					declared.set(id, true);
				}
			}
		return {reachable: reachable, declared: declared};
	}

	/**
	 * Removes the functions nothing reaches. A method of a class nothing constructs stays as a declaration when a reached
	 * `MethodCall` names it, as the verifier asks (`IrEntryPrune`).
	 */
	static function prune(program:IrProgram, exportedFunctions:Null<Array<String>>, round:Int,
			session:Null<IrNullFoldSession>):Void {
		var reach = session == null ? reach(program, exportedFunctions) : session.reach(program, exportedFunctions,
			round),
			declared = reach.declared,
			before = program.functions.length;
		if (declared != null)
			for (i in 0...before) {
				var fn = program.functions[i];
				if (declared.exists(fn.symbol.symbolId()))
					program.functions[i] = declarationStub(fn);
			}
		IrReachability.prune(program, reach.reachable, declared);
		if (program.functions.length != before || declared != null)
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

	static function foldReads(body:IrBody, answers:IrNullFoldAnswers):Void
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var next = body.nextRow(row), kind = answers.kindOf(body, row);
				if (kind != FOLD_NONE) {
					var out = body.output(row), where = body.position(row);
					body.beginRow();
					var replacement = switch kind {
						case FOLD_BOOL: body.endRow(IrOpcode.ConstBool, out, 0, where);
						case FOLD_INT: body.endRow(IrOpcode.ConstInt, out, 0, where);
						case FOLD_FLOAT: body.endRow(IrOpcode.ConstFloat, out, body.addFloat(0.0), where);
						default: body.endRow(IrOpcode.ConstNull, out, 0, where);
					};
					body.removeRow(b, row);
					body.linkBefore(b, next, replacement);
				}
				row = next;
			}
		}
}
