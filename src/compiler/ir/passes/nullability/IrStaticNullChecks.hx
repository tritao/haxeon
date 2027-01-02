package compiler.ir.passes.nullability;

import compiler.core.JsonText;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.analysis.IrInitializationCalls;
import compiler.ir.analysis.IrInitializationCalls.IrInitCalls;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.Ir;
import compiler.ir.reuse.IrWarmRecords.IrStaticNullChecksCache;

/**
 * Diagnose dereferencing a null static instead of letting native code read null + a field offset. On IR bodies
 * (docs/design/IR_CORE_COLUMNS.md, migration), per function (`IrFunctionPass`): in a function that initialization can call
 * (`IrInitializationCalls`, from `__init`), a dereference of a static is preceded in place by a call of the static's check. The
 * rewrite reads whether the function is reached (`REACHED`) and whether each receiver's object is a value (`VALUE`), and asks for
 * the check of each static by its name and the receiver's type; the checks come last, by name.
 */
class IrStaticNullChecks extends IrFunctionPass {
	public static inline final STAGE = "static-null-checks";

	/** Fact: whether initialization can call the function named by the key. */
	static inline final REACHED = 0;

	/** Fact: whether the object named by the key is a value. */
	static inline final VALUE = 1;

	/** Request kinds: the check of a static for any receiver, and for a value object's. */
	static inline final ANY = 0;

	static inline final OF_VALUE = 1;

	// Summary bits: the function reads a static; it stores something the walk of what initialization calls follows.
	static inline final READS_STATIC = 1;

	static inline final STORES = 2;

	final declarations:Null<IrProgramIndex>;
	final builder:Null<IrBodyBuilder>;
	final stageMemos:Null<IrStageMemos>;

	/** By name, the checks asked for: the static and the receiver's value type, or null for any other receiver. */
	final helpers:Map<String, {name:String, valueType:Null<IrType>}> = [];

	var reached:SymbolMap<Bool> = new SymbolMap();
	var cacheHit:Null<IrStaticNullChecksCache> = null;
	var pendingCache:Null<IrStaticNullChecksCache> = null;
	var currentRunNumber = 0;
	var currentRunSince = 0;
	var currentRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		currentRunNumber = run.number;
		currentRunSince = run.since;
		currentRunChanged = run.changed;
		prepare(functions, summaries, names);
		currentRunChanged = null;
	}

	/** A run over functions with the objects `declarations` indexes; in a session with `stageMemos`. */
	public function new(declarations:Null<IrProgramIndex>, ?builder:IrBodyBuilder, ?stageMemos:IrStageMemos) {
		this.declarations = declarations;
		this.builder = builder;
		this.stageMemos = stageMemos;
	}

	/** `functions` with the checks, without a memo: read as their bodies. */
	public static function run(functions:Array<IrFunction>, ?objects:Array<IrObject>,
			?builder:IrBodyBuilder):Array<IrFunction>
		return IrFunctionStages.apply(STAGE,
			new IrStaticNullChecks(objects == null ? null : IrProgramIndex.ofTables(objects),
			builder), functions);

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return stageMemos == null;

	override public function usesParallelIndex():Bool
		return false;

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody(),
			flags = IrInitCalls.stores(fn, builder, stageMemos).relevant ? STORES : 0;
		if (!body.mayContain(IrOpcode.GlobalGet))
			return flags;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.GlobalGet)
					return flags | READS_STATIC;
				row = body.nextRow(row);
			}
		}
		return flags;
	}

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool {
		var index = declarations;
		var sameO = stage.sameObjects(index == null ? [] : index.objects());
		var token:Dynamic = cacheHit != null ? cacheHit : (pendingCache != null ? pendingCache : this);
		var sameExtra = stage.sameExtra(token);
		return cacheHit != null && sameO && sameExtra;
	}

	/** The functions initialization may call, from what the functions that store something give (`STORES`). */
	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var memos = stageMemos,
			cache = memos != null ? memos.staticNullChecksCache.active(memos.checks) : null,
			index = declarations,
			objects = index == null ? [] : index.objects();
		if (cache != null && memos != null
			&& cache.functionsIn.length == functions.length
			&& IrWalkTables.sameObjectList(cache.objectsIn, objects)) {
			var ok = true, dirty:Null<Array<Int>> = null;
			var fastChanged = currentRunSince != 0 && cache.preparedRun == currentRunSince ? currentRunChanged : null;
			var scanCount = fastChanged != null ? fastChanged.length : functions.length;
			for (pos in 0...scanCount) {
				var i = fastChanged != null ? fastChanged[pos] : pos;
				var fn = functions[i], prev = cache.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()) {
						ok = false;
						break;
					}
					if ((summaries[i] & STORES != 0 || cache.summariesIn[i] & STORES != 0)
						&& !IrInitCalls.same(IrInitCalls.stores(fn, builder, null),
						IrInitCalls.stores(prev, builder, null))) {
						ok = false;
						break;
					}
					if (cache.consulted.exists(fn.symbol.symbolId())) {
						if (!IrInitCalls.same(IrInitCalls.calls(fn, builder, null),
							IrInitCalls.calls(prev, builder, null))) {
							ok = false;
							break;
						}
					} else if (cache.usedByMethodFallback) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				memos.staticNullChecksCache.changeInPlace();
				if (dirty != null)
					for (idx in dirty) {
						cache.functionsIn[idx] = functions[idx];
						cache.summariesIn[idx] = summaries[idx];
					}
				cache.preparedRun = currentRunNumber;
				reached = cache.reached;
				cacheHit = cache;
				return;
			}
		}
		var stores:Array<Null<IrInitCalls>> = [];
		if (memos == null)
			stores = compiler.ir.pipeline.IrColdReads.each(functions, () -> 0,
				(fn, _) -> IrInitCalls.stores(fn, null, null));
		else {
			IrInitializationCalls.STORES.of(memos)
				.readAhead([for (index in 0...functions.length) if (summaries[index] & STORES != 0) functions[index]],
				memos, () -> fn -> IrInitCalls.read(fn, null, false));
			stores = [
				for (index in 0...functions.length)
					summaries[index] & STORES != 0 ? IrInitCalls.stores(functions[index], builder, memos) : null
			];
		}
		var calls = new IrInitializationCalls(functions, stores, fn -> IrInitCalls.calls(fn, builder, memos),
			names.get, declarations);
		reached = calls.reachable("__init", names.exists, memos);
		if (memos != null && !memos.checks) {
			pendingCache = {
				preparedRun: currentRunNumber,
				objectsIn: objects.copy(),
				functionsIn: functions.copy(),
				summariesIn: summaries.copy(),
				consulted: calls.consulted(),
				usedByMethodFallback: calls.usedByMethod(),
				reached: reached,
				finishHelperKeys: null,
				finishMadeHelpers: null,
				finishDerivedSlots: null
			};
			memos.staticNullChecksCache.set(pendingCache);
		}
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case REACHED: reached.exists(SymbolTable.intern(key)) ? 1 : 0;
			case _:
				var index = declarations, object = index == null ? null : index.object(key);
				object != null && object.isValue ? 1 : 0;
		};

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary & READS_STATIC == 0 || reader.read(REACHED, fn.name) == 0)
			return fn;
		var body = fn.encodedBody();
		var origins = staticOrigins(body);
		var edit = IrBodyEdit.openLazy(body);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var nextRow = body.nextRow(row);
				for (index in 0...receiverCount(body, row)) {
					var receiver = receiverAt(body, row, index), name = origins.get(receiver);
					if (name == null)
						continue;
					var receiverType = body.valueType(receiver),
						valueType = switch receiverType {
							case Obj(typeNameSym) if (reader.read(VALUE, typeNameSym.name()) == 1): receiverType;
							default: null;
						};
					reader.request(valueType == null ? ANY : OF_VALUE, valueType ?? Dyn, name);
					// A function given to the stage belongs to the stage before; it is never instrumented in place.
					var edited = edit.acquire(IrBodyBuilder.worker());
					var actual = receiver;
					if (valueType == null) {
						actual = edited.newValue("staticReceiver", edited.typeId(Dyn));
						edited.beginRow();
						edited.pushOperand(receiver);
						edited.linkBefore(block, row, edited.endRow(IrOpcode.ToDyn, actual, 0, edited.position(row)));
					}
					var unused = edited.newValue("staticCheck", edited.typeId(Void));
					edited.beginRow();
					edited.pushOperand(actual);
					edited.linkBefore(block, row,
						edited.endRow(IrOpcode.Call, unused, IrSymbol.of(helperName(name, valueType)).id,
						edited.position(row)));
				}
				row = nextRow;
			}
		}
		// A function with no static receiver gets no check, and stays the object it was given.
		return !edit.isOpen() ? fn : IrFunction.ofOwnedBody(edit.take());
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (name == null)
			throw new InternalError("A static null check is asked for by the static's name");
		var valueType = kind == OF_VALUE ? type : null;
		helpers.set(helperName(name, valueType), {name: name, valueType: valueType});
	}

	override public function finishAppends():Bool
		return true;

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var memos = stageMemos, cached = cacheHit;
		if (cached != null && memos != null) {
			var helperKeys = cached.finishHelperKeys,
				madeHelpers = cached.finishMadeHelpers,
				derivedSlots = cached.finishDerivedSlots;
			if (helperKeys != null && madeHelpers != null && derivedSlots != null
				&& sameHelperKeys(helpers, helperKeys)) {
				if (derivedSlots.length > 0) {
					var derivedKind = memos.sharedStage("ir-derived", true).functions, db = memos.database;
					for (slot in derivedSlots)
						derivedKind.hold(db, slot);
				}
				return madeHelpers;
			}
		}
		var names = [for (name in helpers.keys()) name];
		std.Comparison.sort(names);
		if (names.length == 0) {
			var target = cached != null ? cached : pendingCache;
			if (target != null && memos != null && !memos.checks) {
				target.finishHelperKeys = [];
				target.finishMadeHelpers = [];
				target.finishDerivedSlots = [];
			}
			return [];
		}
		var made:Array<IrFunction> = [];
		for (helperName in names) {
			var helper = helpers.get(helperName);
			if (helper != null) {
				var fn = IrFunctionStages.derived(STAGE, helperName, this, IrFunctionStages.FROM_NAME, memos,
					builder, _ -> {
						var made = check(helperName, helper.name, helper.valueType);
						made.encodedBody();
						made;
					});
				made.push(fn);
			}
		}
		var target = cached != null ? cached : pendingCache;
		if (target != null && memos != null && !memos.checks) {
			var derivedQueries = memos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				slots:Array<Int> = [];
			for (fn in made) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE, fn.symbol.functionKey()));
				if (slot >= 0)
					slots.push(slot);
			}
			target.finishHelperKeys = names;
			target.finishMadeHelpers = made;
			target.finishDerivedSlots = slots;
		}
		return made;
	}

	static function sameHelperKeys<T>(map:Map<String, T>, expected:Array<String>):Bool {
		var count = 0;
		for (_ in map.keys())
			count++;
		if (count != expected.length)
			return false;
		for (key in expected)
			if (!map.exists(key))
				return false;
		return true;
	}

	/** The name of the check of the static `name`, for a receiver of `valueType` (a value object) or any other (null). */
	static function helperName(name:String, valueType:Null<IrType>):String
		return valueType == null ? "__static$nonnull$" + name : "$static$nonnull$value$"
			+ JsonText.strings([name, compiler.ir.IrTypeIdentity.text(valueType)]);

	/** By value id, the static each value of `body` holds: what a static's read gives, through SSA casts and joins. */
	static function staticOrigins(body:IrBody):Map<Int, String> {
		var origins:Map<Int, String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.GlobalGet)
					origins.set(body.output(row), body.symbol(row).name);
				row = body.nextRow(row);
			}
		}
		// SSA casts and joins can carry a static to its eventual dereference.
		var changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var output:Int = body.output(row);
					if (output >= 0 && !origins.exists(output)) {
						var source:Null<String> = switch body.opcode(row) {
							case IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual, IrOpcode.Upcast,
								IrOpcode.ExactCast:
								origins.get(body.operand(row, 0));
							case IrOpcode.Phi:
								var name:Null<String> = null;
								for (index in 0...body.operandCount(row)) {
									var origin = origins.get(body.operand(row, index));
									if (origin == null || (name != null && name != origin)) {
										name = null;
										break;
									}
									name = origin;
								}
								name;
							case _: null;
						};
						if (source != null) {
							origins.set(output, source);
							changed = true;
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		return origins;
	}

	/** How many values `row` dereferences: 0, 1, or 2 for an optional field copy. */
	static function receiverCount(body:IrBody, row:Int):Int {
		return switch body.opcode(row) {
			case IrOpcode.FieldGet, IrOpcode.FieldSet, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize,
				IrOpcode.SpanGet, IrOpcode.IteratorNew, IrOpcode.MethodCall, IrOpcode.EnumIndex, IrOpcode.EnumField: 1;
			case IrOpcode.Call if (body.operandCount(row) == 2
				&& body.symbol(row).request.match(OptionalPlace(Copy(_, _, _, _)))): 2;
			case _: 0;
		};
	}

	/**
	 * The `index`th value `row` dereferences, in the order it reads them: a copy reads the source before it writes the
	 * destination, even when both are null statics.
	 */
	static inline function receiverAt(body:IrBody, row:Int, index:Int):IrValueId
		return body.opcode(row) == IrOpcode.Call ? body.operand(row, 1 - index) : body.operand(row, 0);

	/** The function that throws when the static `name` is null, for a receiver of `valueType` (a value object) or any other. */
	static function check(helperName:String, name:String, valueType:Null<IrType>):IrFunction {
		var builder = new IrBuilder(),
			value = builder.argument("value", valueType == null ? Dyn : valueType),
			missing = builder.createBlock(),
			present = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(value.type)), missing, present);
		builder.select(missing);
		builder.throwValue(builder.toDyn(builder.constString('Cannot dereference null static "$name"')));
		builder.select(present);
		builder.returnValue(builder.constVoid());
		return builder.finish(helperName, Void, Provider(valueType == null ? Dyn : valueType,
			ProviderOperations.detailed(ProviderOperation.ReceiverCheck, helperName)));
	}
}
