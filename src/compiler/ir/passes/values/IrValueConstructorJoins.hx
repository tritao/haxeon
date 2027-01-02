package compiler.ir.passes.values;

import compiler.core.QualifiedName;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWarmRecords.IrValueConstructorJoinsCache;

/**
 * Fused pre-scalar-arguments per-function stage combining:
 * 1. `IrValueConstructors` (bounded value constructor & struct accessor expansion), and
 * 2. `IrValuePhiScalarization` (scalar-argument-joins: value phi scalarization before scalar call ABI selection).
 *
 * Extends `IrValueConstructors` directly so `IrFunctionPass.functionValue` facts record on the active stage pass,
 * while running both transforms under a single `IrFunctionStages.programStage` boundary so `IrStageMemos` freezes
 * and retains at most one output `IrBody` per function instead of two.
 */
class IrValueConstructorJoins extends IrValueConstructors {
	public static inline final STAGE = "value-constructor-joins";

	static inline final FACT_CONSTRUCTOR = 0;
	static inline final FACT_VALUE_OBJECT = 1;
	static inline final FACT_PHI_DECLARATIONS = 2;

	static inline final CALLS_CONSTRUCTOR = 1;
	static inline final HAS_OBJECT_PHI = 2;

	final scalarizeJoins:Bool;
	var table:IrObjectTable;
	var layouts:IrInlineValueLayout;
	var packets:SymbolMap<Bool>;
	final phiDeclarations:() -> Int;
	var cachedPhiFact = 0;
	var hasCachedPhiFact = false;
	var cacheHit:Null<IrValueConstructorJoinsCache> = null;
	var candidateKeys:Null<SymbolMap<Bool>> = null;

	public function new(program:IrProgram, scratch:IrPassScratch, memos:Null<IrStageMemos>, scalarizeJoins:Bool) {
		super(program, scratch, memos);
		this.scalarizeJoins = scalarizeJoins;
		var cache = memos != null ? memos.valueConstructorJoinsCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& cache.scalarizeJoins == scalarizeJoins
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objectsIn, program.objects)
			&& compiler.ir.IrDeclarationEquality.sameEnums(cache.enumsIn, program.enums)) {
			// Taken: the run fills its tables in place and patches the functions it was made from.
			memos.valueConstructorJoinsCache.changeInPlace();
			cacheHit = cache;
			this.table = cache.table;
			this.valueObjects = cache.valueObjects;
			this.layouts = cache.layouts;
			this.packets = cache.packets;
			this.cachedPhiFact = cache.phiFact;
			this.hasCachedPhiFact = true;
			this.phiDeclarations = () -> cachedPhiFact;
		} else {
			var index = IrProgramIndex.of(program);
			this.table = IrObjectTable.ofIndex(index);
			this.layouts = new IrInlineValueLayout(table);
			var packetMap = new SymbolMap<Bool>();
			for (declaration in program.enums) {
				var storage = declaration.inlineStorage;
				if (storage != null)
					packetMap.set(SymbolTable.intern(storage), true);
			}
			this.packets = packetMap;
			if (memos == null) {
				this.phiDeclarations = () -> 0;
			} else {
				var facts = memos.stageFacts;
				this.phiDeclarations = () -> {
					if (!hasCachedPhiFact) {
						cachedPhiFact = facts.intern(IrInlineValueLayout.valueDeclarations(program.objects)
							+ "\npackets "
							+ [for (declaration in program.enums) declaration.inlineStorage].join(","));
						hasCachedPhiFact = true;
					}
					return cachedPhiFact;
				};
			}
		}
	}

	inline function isCandidateConstructorOrAccessor(fn:IrFunction):Bool {
		if (mayBeAccessor(fn))
			return true;
		return switch fn.result {
			case Obj(nameSym): var name = nameSym.name();
				var obj = table.get(name);
				obj != null && obj.isValue && QualifiedName.isMember(fn.name, name, "new");
			default: false;
		};
	}

	var preparedRunNumber = 0;
	var preparedRunSince = 0;
	var preparedRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		preparedRunNumber = run.number;
		preparedRunSince = run.since;
		preparedRunChanged = run.changed;
		prepare(functions, summaries, names);
		preparedRunChanged = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		var cache = cacheHit, memos = stageMemos;
		if (cache != null && cache.functionsIn.length == functions.length) {
			var ok = true, dirty:Null<Array<Int>> = null;
			var fastChanged = cache.preparedRun != 0 && cache.preparedRun == preparedRunSince
				? preparedRunChanged : null;
			var scanCount = fastChanged != null ? fastChanged.length : functions.length;
			for (pos in 0...scanCount) {
				var i = fastChanged != null ? fastChanged[pos] : pos;
				var fn = functions[i], prev = cache.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| cache.candidateKeys.exists(fn.symbol.symbolId())
						|| isCandidateConstructorOrAccessor(fn)
						|| isCandidateConstructorOrAccessor(prev)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				if (dirty != null)
					for (idx in dirty)
						cache.functionsIn[idx] = functions[idx];
				cache.preparedRun = preparedRunNumber;
				valueObjects = cache.valueObjects;
				prepared = cache.prepared;
				branches = cache.branches;
				accessors = cache.accessors;
				forms = cache.forms;
				compositeForms = cache.compositeForms;
				candidateKeys = cache.candidateKeys;
				return;
			}
		}
		cacheHit = null;
		super.prepare(functions, summaries, names);
		if (memos != null && !memos.checks) {
			var keys = new SymbolMap<Bool>();
			for (fn in functions)
				if (isCandidateConstructorOrAccessor(fn))
					keys.set(fn.symbol.symbolId(), true);
			for (id => _ in accessors)
				keys.set(id, true);
			for (id => _ in prepared)
				keys.set(id, true);
			for (id => _ in branches)
				keys.set(id, true);
			candidateKeys = keys;
			var factVal = hasCachedPhiFact ? cachedPhiFact : phiDeclarations();
			memos.valueConstructorJoinsCache.set({
				preparedRun: preparedRunNumber,
				scalarizeJoins: scalarizeJoins,
				objectsIn: program.objects.copy(),
				enumsIn: program.enums.copy(),
				functionsIn: functions.copy(),
				candidateKeys: keys,
				table: table,
				layouts: layouts,
				packets: packets,
				valueObjects: valueObjects,
				prepared: prepared,
				branches: branches,
				accessors: accessors,
				forms: forms,
				compositeForms: compositeForms,
				phiFact: factVal
			});
		}
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var known = stageMemos == null ? null : stageMemos.valueConstructorJoinsCache.get();
		var token:Dynamic = cacheHit != null ? cacheHit : (known != null ? known : this);
		var sameExtra = stage.sameExtra(token);
		return cacheHit != null && sameExtra;
	}

	static inline function objectName(type:IrType):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};

	override public function parallel():Bool
		return stageMemos == null;

	override public function parallelSummarize():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var mayCall = fn.mayContain(IrOpcode.MethodCall) || fn.mayContain(IrOpcode.Call);
		var mayPhi = scalarizeJoins && fn.mayContain(IrOpcode.Phi);
		if (!mayCall && !mayPhi)
			return 0;
		var target = (mayCall ? CALLS_CONSTRUCTOR : 0) | (mayPhi ? HAS_OBJECT_PHI : 0);
		var bits = 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (mayCall && (bits & CALLS_CONSTRUCTOR) == 0) {
					if (op == IrOpcode.MethodCall
						|| (op == IrOpcode.Call && body.symbol(row).name.endsWith(".new")))
						bits |= CALLS_CONSTRUCTOR;
				}
				if (mayPhi && (bits & HAS_OBJECT_PHI) == 0 && op == IrOpcode.Phi) {
					if (objectName(body.valueType(body.output(row))) != null)
						bits |= HAS_OBJECT_PHI;
				}
				if (bits == target)
					return bits;
				row = body.nextRow(row);
			}
		}
		return bits;
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case FACT_CONSTRUCTOR:
				super.fact(0, key);
			case FACT_VALUE_OBJECT:
				isValueObject(key) ? 1 : 0;
			case FACT_PHI_DECLARATIONS:
				phiDeclarations();
			default:
				0;
		};

	/** Whether `name` is a value class: the fact `FACT_VALUE_OBJECT` of `name`. */
	function isValueObject(name:String):Bool {
		var object = table.get(name);
		return object != null && object.isValue;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		var source = fn.encodedBody();
		var currentBody = source;
		var edited:Null<IrBody> = null;
		var mutated = false, expandedCalls = false;

		// 1. Bounded value constructor and struct accessor expansion.
		if ((summary & CALLS_CONSTRUCTOR) != 0) {
			var before = source.edits, expanded = expandBody(source, reader, FACT_CONSTRUCTOR);
			// A body no cache holds is expanded in place, and the function then stays the same object.
			expandedCalls = expanded != source || source.edits != before;
			if (expanded != source) {
				edited = expanded;
				currentBody = expanded;
				mutated = true;
			}
		}

		// 2. Scalar-argument value phi scalarization (runs on the same thawed body if constructors expanded it).
		if (scalarizeJoins && (expandedCalls || (summary & HAS_OBJECT_PHI) != 0)
			&& currentBody.mayContain(IrOpcode.Phi)) {
			var found = false;
			for (block in 0...currentBody.blockCount()) {
				var row = currentBody.firstRow(block);
				while (row >= 0 && !found) {
					if (currentBody.opcode(row) == IrOpcode.Phi) {
						var name = objectName(currentBody.valueType(currentBody.output(row)));
						// The read records the dependency only: a parallel memoized worker's reads give no values
						// (`readsFactValues`), so the answer comes from the table the fact is computed from.
						if (name != null) {
							reader.read(FACT_VALUE_OBJECT, name);
							if (isValueObject(name))
								found = true;
						}
					}
					row = currentBody.nextRow(row);
				}
				if (found)
					break;
			}
			if (found) {
				reader.read(FACT_PHI_DECLARATIONS, "");
				var s = parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch;
				if (edited == null) {
					var thawed = currentBody.forEditing(s.bodyBuilder);
					var before = thawed.edits;
					var result = IrValuePhiScalarization.runBody(thawed, table, layouts, packets, s);
					if (result != thawed || thawed.edits != before) {
						edited = result;
						currentBody = result;
						mutated = true;
					}
				} else {
					var before = edited.edits;
					var result = IrValuePhiScalarization.runBody(edited, table, layouts, packets, s);
					if (result != edited || edited.edits != before) {
						edited = result;
						currentBody = result;
						mutated = true;
					}
				}
			}
		}

		if (!mutated || edited == null)
			return fn;
		return IrFunction.ofOwnedBody(edited);
	}
}
