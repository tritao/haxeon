package compiler.ir.passes.nullability;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.passes.nullability.IrOptionalValueFlow.IrOptionalHelpers;
import compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables;
import compiler.ir.passes.values.IrInlineValueLayout;
import std.memory.Arena.ArenaSlice;
import std.text.StringBuilder;

/**
 * Lowers typed closures carrying `Null<Struct>` or `Null<Scalar>` arguments/results onto inline value-carrier signatures
 * (`$optional-components:<Struct>` and `$nullable-scalar:result:<Scalar>`) before the scalar argument/closure passes and
 * Wasm Dynamic erasure run.
 *
 * Carrying presence and payload through those value objects lets HashLink/C (`IrScalarArguments` + `IrScalarClosures`) and
 * Wasm32/Wasm-GC (`WasmScalarAbi` + `WasmScalarClosureEscapes`) transport `Null<T>` unboxed in scalar registers/areas and
 * multi-value results, while keeping Dynamic/reflection/cast boundaries logically boxed.
 */
class IrNullableClosureAbi extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final STAGE = "nullable-closure-abi";
	public static inline final ADAPTER_PREFIX = "$nullable-closure:";

	/** HashLink encodes call argument counts in one byte; leave headroom for a closure receiver and result area. */
	static inline final MAX_EXPANDED_ARGUMENTS = 254;

	/** What each function's rows do with nullable-typed closures (`IrNullableClosureUses`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final USES =
		new compiler.ir.reuse.IrContributionKey<IrNullableClosureUses>("ir-nullable-closure-uses",
		IrNullableClosureUses.same, IrNullableClosureUses.write, IrNullableClosureUses.readStored);

	/** Candidate closure types chosen over the program, memoized across builds by `USES`. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE = compiler.ir.reuse.IrStepKey.withValues("nullable-closure-choice",
		IrNullableClosureUses.same, USES,
		new compiler.ir.reuse.IrResultCodec<Array<IrType>>((types, table, output) -> {
			output.count(types.length);
			for (type in types)
				output.int(table.typeIndex(type));
		}, (table, input) -> [for (_ in 0...input.count()) table.typeAt(input.int())]),
			uses -> uses.inert(), ReadsProviders, IgnoresMethods);

	// Fact kinds.
	static inline final CANDIDATE = 0;
	static inline final OPTIONAL_CLONE = 1;
	static inline final VALUE_LAYOUT = 2;

	// Summary bits.
	static inline final USES_CLOSURES = 1;
	static inline final EXPOSED = 2;
	static inline final HAS_NULLABLE_CLOSURE_TYPE = 4;

	// Request kinds.
	static inline final ADAPTER = 0;
	static inline final WRAPPER = 1;
	static inline final OPTIONAL_BOX = 2;
	static inline final OPTIONAL_UNBOX = 3;
	static inline final SCALAR_PAIR = 4;
	static inline final SCALAR_MAKE = 5;
	static inline final SCALAR_PAYLOAD = 6;

	@:processWide("an empty array, only ever read")
	static final NO_KEYS:Array<String> = [];

	final program:IrProgram;
	final scratch:IrPassScratch;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	var objectsCache:Null<IrObjectTable> = null;
	var layoutsCache:Null<IrInlineValueLayout> = null;
	final candidates:Map<String, IrType> = [];
	final excluded:Map<String, Bool> = [];
	var keptChoice = false;
	final useCounts:Array<Int> = [];
	final functionKeys:Array<Null<Array<String>>> = [];
	var preparedNames:Null<compiler.ir.pipeline.IrFunctionIndex> = null;
	var preparedFunctions:Array<IrFunction> = [];
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	// Requests collected during `transform` (and replayed on cache hits).
	final requestedAdapters:Map<String, {target:String, closureType:IrType}> = [];
	final requestedWrappers:Map<String, Bool> = [];
	final requestedBoxes:Map<String, Bool> = [];
	final requestedUnboxes:Map<String, Bool> = [];
	final requestedScalarPairs:Map<String, IrType> = [];
	final requestedScalarMakes:Map<String, IrType> = [];
	final requestedScalarPayloads:Map<String, IrType> = [];

	public static function rewrite(program:IrProgram, ?scratch:IrPassScratch):Void
		program.functions = compiler.ir.pipeline.IrFunctionStages.apply(STAGE,
			new IrNullableClosureAbi(program, scratch == null ? new IrPassScratch() : scratch),
			program.functions);

	public function new(program:IrProgram, scratch:IrPassScratch, ?stageMemos:compiler.ir.reuse.IrStageMemos) {
		this.program = program;
		this.scratch = scratch;
		this.stageMemos = stageMemos;
	}

	function objectsMap():IrObjectTable {
		var known = objectsCache;
		if (known != null)
			return known;
		var built = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		objectsCache = built;
		return built;
	}

	function layoutsTable():IrInlineValueLayout {
		var known = layoutsCache;
		if (known != null)
			return known;
		var built = new IrInlineValueLayout(objectsMap());
		layoutsCache = built;
		return built;
	}

	override public function prepareParallel():Void {
		if (!Maps.isEmpty(candidates)) {
			objectsMap();
			layoutsTable();
		}
		var total = IrTypeIds.given();
		if (functionKeys.length < total)
			functionKeys.resize(total);
		for (id in 0...total)
			if (functionKeys[id] == null) {
				var found:Array<String> = [];
				addFunctionKeys(IrTypeIds.type(id), found);
				functionKeys[id] = found.length == 0 ? NO_KEYS : found;
			}
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return stageMemos == null;

	override public function readsFactValues():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function keepsPlaces():Bool
		return true;

	override public function finishAppends():Bool
		return true;

	override public function skipsEmptySummary():Bool
		return true;

	override public function skipsSummary(summary:Int):Bool
		return (summary & HAS_NULLABLE_CLOSURE_TYPE) == 0;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return keptChoice && stage.sameTables(program) && !summariesChanged && !signaturesChanged;

	/** Whether `type` is a `Null<Object>` or `Null<Scalar>` that can become an inline closure carrier. */
	public static function hasDirectNullableCarrier(type:IrType):Bool
		return switch IrTypeTools.valueType(type) {
			case Nullable(Obj(_) | I32 | I64 | F32 | F64 | Bool): true;
			default: false;
		};

	/** Whether `type` is or contains a `Function` type whose signature mentions a nullable carrier. */
	public static function mentionsNullableFunction(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				if (hasDirectNullableCarrier(result) || mentionsNullableFunction(result))
					return true;
				for (argument in arguments)
					if (hasDirectNullableCarrier(argument) || mentionsNullableFunction(argument))
						return true;
				false;
			case Array(element), Iterator(element), Nullable(element):
				mentionsNullableFunction(element);
			default: false;
		};

	public static function bodyMentionsNullableFunction(body:IrBody):Bool {
		if (mentionsNullableFunction(IrTypeIds.type(body.result)))
			return true;
		for (value in 0...body.valueLimit()) {
			var id = IrValueId.of(value);
			if (body.valueTypeId(id) >= 0 && mentionsNullableFunction(body.valueType(id)))
				return true;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.TypeValue && mentionsNullableFunction(body.typeOperand(row)))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		if (!bodyMentionsNullableFunction(body))
			return fn.retention != Reachable && signatureMentionsNullableFunction(fn) ? EXPOSED : 0;
		var counts = stageMemos == null ? IrPassScratch.worker().firstInts : useCounts;
		return HAS_NULLABLE_CLOSURE_TYPE
			| (IrNullableClosureUses.of(fn, scratch, counts, stageMemos).events.length > 0 ? USES_CLOSURES : 0)
			| (fn.retention != Reachable ? EXPOSED : 0);
	}

	static function signatureMentionsNullableFunction(fn:IrFunction):Bool {
		if (mentionsNullableFunction(fn.result))
			return true;
		for (arg in fn.arguments)
			if (mentionsNullableFunction(arg.type))
				return true;
		return false;
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	override public function prepare(inputs:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		preparedNames = names;
		preparedFunctions = inputs;
		var memos = stageMemos;
		if (memos != null) {
			var walk = CHOICE.of(memos),
				chosen = walk.kept(memos.database, program, inputs, [program.entryPoint], [],
					fn -> IrNullableClosureUses.of(fn, scratch, useCounts, memos), stageRun);
			if (chosen != null) {
				keptChoice = true;
				for (type in chosen)
					candidates.set(key(type), type);
				return;
			}
			walk.begin(memos.database);
			computeCandidates(inputs, summaries, names, walk);
			var list = [for (type in candidates) type];
			list.sort((a, b) -> std.Comparison.compare(key(a), key(b)));
			walk.end(memos.database, list);
			return;
		}
		computeCandidates(inputs, summaries, names, null);
	}

	function computeCandidates(inputs:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex,
			walk:Null<compiler.ir.reuse.IrWalkMemo<IrNullableClosureUses, Array<IrType>>>):Void {
		for (native in program.natives) {
			for (type in native.arguments)
				excludeNested(type);
			excludeNested(native.result);
		}
		for (native in program.cNatives) {
			for (type in native.arguments)
				excludeNested(type);
			excludeNested(native.result);
		}
		for (object in program.objects)
			for (field in object.fields)
				noteNested(field.type);
		for (entry in program.interfaces)
			for (method in entry.methods) {
				for (argument in method.arguments)
					noteNested(argument);
				noteNested(method.result);
			}
		for (entry in program.enums)
			for (item in entry.cases)
				for (param in item.params)
					noteNested(param);
		for (field in program.staticFields)
			noteNested(field.type);
		if (walk != null)
			walk.presence(program.entryPoint);
		var entry = names.get(program.entryPoint);
		if (entry != null) {
			if (walk != null)
				walk.signature(entry);
			excludeSignature(entry);
		}
		var read:Null<Array<Null<IrNullableClosureUses>>> = null;
		if (stageMemos == null) {
			var using = [for (position in 0...inputs.length) if (summaries[position] & USES_CLOSURES != 0) position],
				uses = compiler.ir.pipeline.IrColdReads.each([for (position in using) inputs[position]], () -> 0,
					(fn, _) -> IrNullableClosureUses.of(fn, scratch, IrPassScratch.worker().firstInts, null));
			read = [];
			read.resize(inputs.length);
			for (at in 0...using.length)
				read[using[at]] = uses[at];
		}
		var session = stageMemos;
		if (walk != null && session != null)
			IrNullableClosureUses.readAhead(inputs, session);
		for (position in 0...inputs.length) {
			var fn = inputs[position], summary = summaries[position];
			if (summary & EXPOSED != 0) {
				if (walk != null)
					walk.signature(fn);
				excludeSignature(fn);
			}
			if (walk == null && summary & USES_CLOSURES == 0)
				continue;
			var given = read == null ? null : read[position],
				uses = walk != null ? walk.summary(fn) : given ?? IrNullableClosureUses.of(fn, scratch, useCounts,
					stageMemos),
				events = uses.events,
				index = 0;
			if (events.length == 0)
				continue;
			while (index < events.length) {
				var type = IrTypeIds.type(events[index + 1]);
				switch events[index] {
					case IrNullableClosureUses.NOTE:
						note(type);
					case IrNullableClosureUses.EXCLUDE:
						excludeNested(type);
					case IrNullableClosureUses.STATIC:
						if (note(type)) {
							var targetName = uses.names[events[index + 2]];
							if (walk != null)
								walk.presence(targetName);
							var target = names.find(targetName);
							if (target == null)
								excluded.set(key(type), true);
							else {
								if (walk != null)
									walk.signature(target);
								if (!matchesTarget(target, type, false))
									excluded.set(key(type), true);
							}
						}
					default:
						if (note(type)) {
							var receiverType = IrTypeIds.type(events[index + 3]);
							if (isValue(receiverType))
								excluded.set(key(type), true);
							else {
								var targetName = uses.names[events[index + 2]];
								if (walk != null)
									walk.presence(targetName);
								var target = names.find(targetName);
								if (target == null)
									excluded.set(key(type), true);
								else {
									if (walk != null)
										walk.signature(target);
									if (!matchesTarget(target, type, true))
										excluded.set(key(type), true);
								}
							}
						}
				}
				index += events[index] == IrNullableClosureUses.INSTANCE
					? 4 : events[index] == IrNullableClosureUses.STATIC ? 3 : 2;
			}
		}
		for (name in excluded.keys())
			candidates.remove(name);
	}

	static function matchesTarget(target:IrFunction, closureType:IrType, isInstance:Bool):Bool
		return switch closureType {
			case Function(arguments, result):
				var offset = isInstance ? 1 : 0;
				if (target.arguments.length != arguments.length + offset)
					false;
				else if (!IrTypeIdentity.same(IrTypeTools.valueType(target.result), IrTypeTools.valueType(result)))
					false;
				else {
					var ok = true;
					for (i in 0...arguments.length)
						if (!IrTypeIdentity.same(IrTypeTools.valueType(target.arguments[i + offset].type),
							IrTypeTools.valueType(arguments[i])))
							ok = false;
					ok;
				}
			default: false;
		};

	function note(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				var found = isNullableCarrier(result),
					valid = carrierScalarizable(result),
					expandedArgs = 1; // Reserve 1 slot for a potential closure environment receiver.
				if (expandedSlotCount(result) > 1)
					expandedArgs++; // Reserve 1 slot for a potential HashLink result area.
				for (argument in arguments) {
					if (isNullableCarrier(argument))
						found = true;
					if (!carrierScalarizable(argument))
						valid = false;
					expandedArgs += expandedSlotCount(argument);
				}
				if (expandedArgs > MAX_EXPANDED_ARGUMENTS)
					valid = false;
				if (found && valid)
					candidates.set(key(type), type);
				found && valid;
			default: false;
		};

	function noteNested(type:IrType):Void
		switch type {
			case Function(arguments, result):
				note(type);
				for (argument in arguments)
					noteNested(argument);
				noteNested(result);
			case Array(element), Iterator(element), Nullable(element):
				noteNested(element);
			default:
		}

	function excludeSignature(fn:IrFunction):Void {
		for (argument in fn.arguments)
			excludeNested(argument.type);
		excludeNested(fn.result);
	}

	function excludeNested(type:IrType):Void
		switch type {
			case Function(arguments, result):
				excluded.set(key(type), true);
				for (argument in arguments)
					excludeNested(argument);
				excludeNested(result);
			case Array(element), Iterator(element), Nullable(element):
				excludeNested(element);
			default:
		}

	/** Whether `type` is a `Null<Struct>` (excluding inline enums) or `Null<Scalar>` lowered to an inline carrier. */
	function isNullableCarrier(type:IrType):Bool
		return nullableValueName(type) != null || IrNullableScalarFlow.inner(IrTypeTools.valueType(type)) != null;

	/** The value class name `V` when `type` is `Nullable(Obj(V))` for a non-inline-enum value class, else null. */
	function nullableValueName(type:IrType):Null<String>
		return switch type {
			case Nullable(Obj(nameSym)):
				var name = nameSym.name(), object = objectsMap().get(name);
				object != null && object.isValue && object.inlineEnum == null ? name : null;
			default: null;
		};

	function isValue(type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				var object = objectsMap().get(nameSym.name());
				object != null && object.isValue;
			default: false;
		};

	function carrierScalarizable(type:IrType):Bool {
		var optName = nullableValueName(type);
		if (optName != null) {
			for (slot in layoutsTable().slots(Obj(SymbolTable.intern(optName)))) {
				if (slot.isPresence)
					return false;
				if (slot.type.match(Function(_, _)))
					return false;
			}
			return true;
		}
		if (isValue(type)) {
			for (slot in layoutsTable().slots(type)) {
				if (slot.isPresence)
					return false;
				if (slot.type.match(Function(_, _)))
					return false;
			}
		}
		return true;
	}

	function expandedSlotCount(type:IrType):Int {
		var optName = nullableValueName(type);
		if (optName != null)
			return 1 + layoutsTable().slots(Obj(SymbolTable.intern(optName))).length;
		if (IrNullableScalarFlow.inner(IrTypeTools.valueType(type)) != null)
			return 2;
		if (isValue(type))
			return layoutsTable().slots(type).length;
		return 1;
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == VALUE_LAYOUT)
			return intern(layoutsTable().layoutText(key));
		if (kind == OPTIONAL_CLONE) {
			var names = preparedNames;
			var clone = names == null ? null : names.find(IrOptionalScalarFlow.PREFIX + key);
			if (clone == null)
				return 0;
			var text = new StringBuilder();
			for (arg in clone.arguments) {
				IrTypeIdentity.write(text, arg.type);
				text.append("|");
			}
			IrTypeIdentity.write(text, clone.result);
			return intern(text.toString());
		}
		var type = candidates.get(key);
		return type == null ? 0 : intern(IrTypeIdentity.text(mapType(type)));
	}

	function intern(text:String):Int {
		var known = stageMemos;
		return known == null ? 1 : known.stageFacts.intern(text);
	}

	static function addFunctionKeys(type:IrType, keys:Array<String>):Void
		switch type {
			case Function(arguments, result):
				if (mentionsNullableFunction(type)) {
					var name = key(type);
					if (keys.indexOf(name) < 0)
						keys.push(name);
				}
				for (argument in arguments)
					addFunctionKeys(argument, keys);
				addFunctionKeys(result, keys);
			case Array(element), Iterator(element), Nullable(element):
				addFunctionKeys(element, keys);
			default:
		}

	function readTypeFacts(id:Int, reader:compiler.ir.reuse.IrFactReader):Void {
		if (id < 0)
			return;
		if (reader.isRecording()) {
			var keys = id < functionKeys.length ? functionKeys[id] : null;
			if (keys != null) {
				for (name in keys)
					reader.read(CANDIDATE, name);
				return;
			}
			var local:Array<String> = [];
			addFunctionKeys(IrTypeIds.type(id), local);
			for (name in local)
				reader.read(CANDIDATE, name);
			return;
		}
		var keys = id < functionKeys.length ? functionKeys[id] : null;
		if (keys == null) {
			keys = [];
			addFunctionKeys(IrTypeIds.type(id), keys);
			while (functionKeys.length <= id)
				functionKeys.push(null);
			functionKeys[id] = keys;
		}
		for (name in keys)
			reader.read(CANDIDATE, name);
	}

	function mapCarrier(type:IrType):IrType {
		var optName = nullableValueName(type);
		if (optName != null)
			return Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optName)));
		var scalar = IrNullableScalarFlow.inner(IrTypeTools.valueType(type));
		if (scalar != null)
			return Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar)));
		return mapType(type);
	}

	function mapType(type:IrType):IrType
		return switch type {
			case Function(arguments, result) if (candidates.exists(key(type))):
				Function([for (argument in arguments) mapCarrier(argument)], mapCarrier(result));
			case Function(arguments, result):
				Function([for (argument in arguments) mapType(argument)], mapType(result));
			case Array(element): Array(mapType(element));
			case Iterator(element): Iterator(mapType(element));
			case Nullable(element): Nullable(mapType(element));
			default: type;
		};

	function changesType(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				candidates.exists(key(type)) || changesAny(arguments) || changesType(result);
			case Array(element), Iterator(element), Nullable(element): changesType(element);
			default: false;
		};

	function changesAny(types:Array<IrType>):Bool {
		for (type in types)
			if (changesType(type))
				return true;
		return false;
	}

	function needsRewrite(body:IrBody):Bool {
		if (changesType(IrTypeIds.type(body.result)))
			return true;
		for (value in 0...body.valueLimit())
			if (body.valueTypeId(IrValueId.of(value)) >= 0 && changesType(body.valueType(IrValueId.of(value))))
				return true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.TypeValue && changesType(body.typeOperand(row)))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Whether `optClone` (`$optional-scalar:<target>`) matches the exact mapped signature of `(recv?, closureType)`. */
	function optCloneMatchesClosure(optClone:Null<IrFunction>, closureType:IrType, isInstance:Bool):Bool {
		if (optClone == null)
			return false;
		return switch closureType {
			case Function(arguments, result):
				var offset = isInstance ? 1 : 0;
				if (optClone.arguments.length != arguments.length + offset)
					false;
				else if (!IrTypeIdentity.same(IrTypeTools.valueType(optClone.result), mapCarrier(result)))
					false;
				else {
					var ok = true;
					for (i in 0...arguments.length)
						if (!IrTypeIdentity.same(IrTypeTools.valueType(optClone.arguments[i + offset].type),
							mapCarrier(arguments[i])))
							ok = false;
					ok;
				}
			default: false;
		};
	}

	/** Whether `optClone` can be called by `$nullable-closure:<target>` (converting only `Null<Scalar>` args/result). */
	function optCloneCompatibleWithAdapter(optClone:Null<IrFunction>, targetFn:IrFunction, closureType:IrType):Bool {
		if (optClone == null || optClone.arguments.length != targetFn.arguments.length)
			return false;
		return switch closureType {
			case Function(arguments, result):
				var offset = targetFn.arguments.length - arguments.length;
				if (offset < 0)
					return false;
				if (offset == 1 && !IrTypeIdentity.same(optClone.arguments[0].type, targetFn.arguments[0].type))
					return false;
				for (i in 0...arguments.length) {
					var optName = nullableValueName(arguments[i]),
						expected = optName != null
							? Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optName)))
							: targetFn.arguments[i + offset].type;
					if (!IrTypeIdentity.same(IrTypeTools.valueType(optClone.arguments[i + offset].type),
						IrTypeTools.valueType(expected)))
						return false;
				}
				var optRes = nullableValueName(result),
					expectedRes = optRes != null
						? Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optRes)))
						: targetFn.result;
				IrTypeIdentity.same(IrTypeTools.valueType(optClone.result), IrTypeTools.valueType(expectedRes));
			default: false;
		};
	}

	function requestCarriersOf(closureType:IrType, reader:compiler.ir.reuse.IrFactReader):Void
		switch closureType {
			case Function(arguments, result):
				for (arg in arguments)
					requestCarrier(arg, reader);
				requestCarrier(result, reader);
			default:
		}

	function requestCarrier(type:IrType, reader:compiler.ir.reuse.IrFactReader):Void {
		var optName = nullableValueName(type);
		if (optName != null) {
			reader.request(WRAPPER, Obj(SymbolTable.intern(optName)));
			return;
		}
		var scalar = IrNullableScalarFlow.inner(IrTypeTools.valueType(type));
		if (scalar != null)
			reader.request(SCALAR_PAIR, scalar);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		if (summary & HAS_NULLABLE_CLOSURE_TYPE == 0)
			return fn;
		var body = fn.encodedBody();
		if (stageMemos != null) {
			readTypeFacts(body.result, reader);
			for (value in 0...body.valueLimit())
				readTypeFacts(body.valueTypeId(IrValueId.of(value)), reader);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.TypeValue)
						readTypeFacts(body.aux(row), reader);
					row = body.nextRow(row);
				}
			}
		}
		if (Maps.isEmpty(candidates) || !needsRewrite(body))
			return fn;
		return rewriteFunction(body, reader);
	}

	function rewriteFunction(source:IrBody, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder),
			body = edit.acquire(workerBuilder),
			limit = body.valueLimit();
		// Record use counts, optional-box definitions, and optional-unbox uses before editing CallClosure rows.
		var uses:Array<Int> = [for (_ in 0...limit) 0];
		var boxDefs:Null<Map<Int, {block:Int, row:Int, wrapper:IrValueId, valueName:String}>> = null;
		var nullDefs:Null<Map<Int, Bool>> = null;
		var unboxUses:Null<Map<Int, Array<{block:Int, row:Int, out:IrValueId, valueName:String}>>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				for (i in 0...body.operandCount(row)) {
					var op:Int = body.operand(row, i);
					if (op >= 0 && op < limit)
						uses[op]++;
				}
				var out = body.output(row);
				if (opcode == IrOpcode.ConstNull && out.exists()) {
					if (nullDefs == null)
						nullDefs = [];
					nullDefs.set(out, true);
				} else if (opcode == IrOpcode.Call && body.operandCount(row) == 1 && out.exists()) {
					switch body.symbol(row).request {
						case OptionalValue(valueName, kind) if (kind == IrOptionalHelpers.BOX):
							if (boxDefs == null)
								boxDefs = [];
							boxDefs.set(out, {
								block: block,
								row: row,
								wrapper: body.operand(row, 0),
								valueName: valueName
							});
						case OptionalValue(valueName, kind) if (kind == IrOptionalHelpers.UNBOX):
							var input:Int = body.operand(row, 0);
							if (unboxUses == null)
								unboxUses = [];
							var list = unboxUses.get(input);
							if (list == null) {
								list = [];
								unboxUses.set(input, list);
							}
							list.push({block: block, row: row, out: out, valueName: valueName});
						default:
					}
				}
				row = body.nextRow(row);
			}
		}

		var removedRows:Array<{block:Int, row:Int}> = [];
		var removedBindings:Null<Map<Int, Bool>> = null;
		var hasAliases = false;
		var names = preparedNames;

		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row), where = body.position(row);
				switch body.opcode(row) {
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var closureType = body.valueType(body.output(row));
						if (candidates.exists(key(closureType))) {
							requestCarriersOf(closureType, reader);
							var targetName = body.symbol(row).name;
							reader.read(OPTIONAL_CLONE, targetName);
							var optClone = names == null ? null : names.find(IrOptionalScalarFlow.PREFIX + targetName);
							if (optCloneMatchesClosure(optClone, closureType,
								body.opcode(row) == IrOpcode.InstanceClosure)) {
								body.setAux(row, IrSymbol.of(IrOptionalScalarFlow.PREFIX + targetName).id);
							} else {
								reader.request(ADAPTER, closureType, targetName);
								body.setAux(row, IrSymbol.of(ADAPTER_PREFIX + targetName).id);
							}
						}
					case IrOpcode.CallClosure:
						var closure = body.operand(row, 0),
							closureType = body.valueType(closure);
						if (candidates.exists(key(closureType))) {
							requestCarriersOf(closureType, reader);
							switch closureType {
								case Function(logicalArgs, logicalResult):
									// Adapt arguments before the CallClosure.
									for (i in 0...logicalArgs.length) {
										var arg = body.operand(row, i + 1),
											logicalArg = logicalArgs[i],
											optName = nullableValueName(logicalArg);
										if (optName != null) {
											var wrapperType:IrType =
												Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optName)));
											var boxDef = boxDefs == null ? null : boxDefs.get(arg);
											if (boxDef != null && boxDef.valueName == optName) {
												body.setOperand(row, i + 1, boxDef.wrapper);
												var argIdx:Int = arg;
												if (argIdx >= 0 && argIdx < limit) {
													uses[argIdx]--;
													if (uses[argIdx] == 0) {
														removedRows.push({block: boxDef.block, row: boxDef.row});
														if (removedBindings == null)
															removedBindings = [];
														removedBindings.set(argIdx, true);
													}
												}
											} else if (nullDefs != null && nullDefs.exists(arg)) {
												var empty = body.newValue("$nullable-closure:absent",
													body.typeId(wrapperType));
												body.beginRow();
												body.linkBefore(block, row,
													body.endRow(IrOpcode.ValueInit, empty, 0, where));
												body.setOperand(row, i + 1, empty);
											} else {
												reader.request(OPTIONAL_UNBOX, Obj(SymbolTable.intern(optName)));
												var unboxed = body.newValue("$nullable-closure:unbox",
													body.typeId(wrapperType));
												body.beginRow();
												body.pushOperand(arg);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.Call, unboxed,
													IrSymbol.of(IrOptionalValueFlow.unboxName(optName)).id, where));
												body.setOperand(row, i + 1, unboxed);
											}
										} else {
											var scalar = IrNullableScalarFlow.inner(IrTypeTools.valueType(logicalArg));
											if (scalar != null) {
												reader.request(SCALAR_PAYLOAD, scalar);
												var pairType:IrType =
													Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar))),
													nullVal = body.newValue("$nullable-closure:null",
														body.typeId(Nullable(scalar))),
													absent = body.newValue("$nullable-closure:absent",
														body.typeId(Bool)),
													no = body.newValue("$nullable-closure:false", body.typeId(Bool)),
													present = body.newValue("$nullable-closure:present",
														body.typeId(Bool)),
													payload = body.newValue("$nullable-closure:payload",
														body.typeId(scalar)),
													pair = body.newValue("$nullable-closure:pair",
														body.typeId(pairType));
												body.beginRow();
												body.linkBefore(block, row,
													body.endRow(IrOpcode.ConstNull, nullVal, 0, where));
												body.beginRow();
												body.pushOperand(arg);
												body.pushOperand(nullVal);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.Equal, absent, 0, where));
												body.beginRow();
												body.linkBefore(block, row,
													body.endRow(IrOpcode.ConstBool, no, 0, where));
												body.beginRow();
												body.pushOperand(absent);
												body.pushOperand(no);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.Equal, present, 0, where));
												body.beginRow();
												body.pushOperand(arg);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.Call, payload,
													IrSymbol.of(IrNullableScalarFlow.fieldHelperName(false, scalar)).id,
													where));
												body.beginRow();
												body.linkBefore(block, row,
													body.endRow(IrOpcode.ValueInit, pair, 0, where));
												body.beginRow();
												body.pushOperand(pair);
												body.pushOperand(present);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.FieldSet, IrValueId.of(-1),
													IrSymbol.of(IrNullableScalarFlow.RESULT_PRESENT).id, where));
												body.beginRow();
												body.pushOperand(pair);
												body.pushOperand(payload);
												body.linkBefore(block, row,
													body.endRow(IrOpcode.FieldSet, IrValueId.of(-1),
													IrSymbol.of(IrNullableScalarFlow.RESULT_PAYLOAD).id, where));
												body.setOperand(row, i + 1, pair);
											}
										}
									}
									// Adapt result after the CallClosure.
									var out = body.output(row),
										optResult = nullableValueName(logicalResult);
									if (optResult != null) {
										var wrapperType:IrType =
											Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optResult))),
											raw = body.newValue("$nullable-closure:res", body.typeId(wrapperType));
										body.beginRow();
										for (k in 0...body.operandCount(row))
											body.pushOperand(body.operand(row, k));
										var call = body.endRow(IrOpcode.CallClosure, raw, 0, where);
										body.linkAfter(block, row, call);
										body.removeRow(block, row);
										var outIdx:Int = out;
										var unboxes = out.exists() && unboxUses != null ? unboxUses.get(outIdx) : null;
										var cancelled = 0;
										if (unboxes != null)
											for (entry in unboxes)
												if (entry.valueName == optResult) {
													body.alias(entry.out, raw);
													hasAliases = true;
													removedRows.push({block: entry.block, row: entry.row});
													cancelled++;
												}
										var totalUses = out.exists() && outIdx >= 0 && outIdx < limit
											? uses[outIdx] : 0;
										if (out.exists() && totalUses > cancelled) {
											reader.request(OPTIONAL_BOX, Obj(SymbolTable.intern(optResult)));
											body.beginRow();
											body.pushOperand(raw);
											body.linkAfter(block, call,
												body.endRow(IrOpcode.Call, out,
												IrSymbol.of(IrOptionalValueFlow.boxName(optResult)).id, where));
										} else if (out.exists()) {
											if (removedBindings == null)
												removedBindings = [];
											removedBindings.set(outIdx, true);
										}
									} else {
										var scalarResult =
											IrNullableScalarFlow.inner(IrTypeTools.valueType(logicalResult));
										if (scalarResult != null) {
											var pairType:IrType =
												Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalarResult))),
												raw = body.newValue("$nullable-closure:res", body.typeId(pairType));
											body.beginRow();
											for (k in 0...body.operandCount(row))
												body.pushOperand(body.operand(row, k));
											var call = body.endRow(IrOpcode.CallClosure, raw, 0, where);
											body.linkAfter(block, row, call);
											body.removeRow(block, row);
											var outIdx:Int = out;
											var totalUses = out.exists() && outIdx >= 0 && outIdx < limit
												? uses[outIdx] : 0;
											if (out.exists() && totalUses > 0) {
												reader.request(SCALAR_MAKE, scalarResult);
												var present = body.newValue("$nullable-closure:present",
													body.typeId(Bool)),
													payload = body.newValue("$nullable-closure:payload",
														body.typeId(scalarResult));
												body.beginRow();
												body.pushOperand(raw);
												var getPresent = body.endRow(IrOpcode.FieldGet, present,
													IrSymbol.of(IrNullableScalarFlow.RESULT_PRESENT).id, where);
												body.linkAfter(block, call, getPresent);
												body.beginRow();
												body.pushOperand(raw);
												var getPayload = body.endRow(IrOpcode.FieldGet, payload,
													IrSymbol.of(IrNullableScalarFlow.RESULT_PAYLOAD).id, where);
												body.linkAfter(block, getPresent, getPayload);
												body.beginRow();
												body.pushOperand(present);
												body.pushOperand(payload);
												body.linkAfter(block, getPayload,
													body.endRow(IrOpcode.Call, out,
													IrSymbol.of(IrNullableScalarFlow.fieldHelperName(true,
													scalarResult)).id, where));
											} else if (out.exists()) {
												if (removedBindings == null)
													removedBindings = [];
												removedBindings.set(outIdx, true);
											}
										}
									}
								default:
							}
						}
					case IrOpcode.TypeValue:
						body.setAux(row, body.typeId(mapType(body.typeOperand(row))));
					default:
				}
				row = following;
			}
		}

		if (removedRows.length > 0) {
			var removedSet:Map<Int, Bool> = [];
			for (entry in removedRows)
				if (!removedSet.exists(entry.row)) {
					removedSet.set(entry.row, true);
					body.removeRow(entry.block, entry.row);
				}
		}
		if (removedBindings != null) {
			var binding = body.bindingCount();
			while (binding-- > 0)
				if (removedBindings.exists(body.bindingValue(binding)))
					body.removeBinding(binding);
		}
		if (hasAliases)
			body.sweepAliases();
		for (value in 0...limit) {
			var id = IrValueId.of(value), type = body.valueTypeId(id);
			if (type >= 0)
				body.setValueType(id, body.typeId(mapType(IrTypeIds.type(type))));
		}
		body.setResult(body.typeId(mapType(IrTypeIds.type(body.result))));
		return IrFunction.ofOwnedBody(edit.take());
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		switch kind {
			case ADAPTER:
				if (name == null)
					throw new InternalError("Nullable closure adapter request requires a target function name");
				if (!requestedAdapters.exists(name))
					requestedAdapters.set(name, {target: name, closureType: type});
			case WRAPPER:
				switch type {
					case Obj(valueSym): requestedWrappers.set(valueSym.name(), true);
					default:
				}
			case OPTIONAL_BOX:
				switch type {
					case Obj(valueSym): requestedBoxes.set(valueSym.name(), true);
					default:
				}
			case OPTIONAL_UNBOX:
				switch type {
					case Obj(valueSym): requestedUnboxes.set(valueSym.name(), true);
					default:
				}
			case SCALAR_PAIR:
				requestedScalarPairs.set(IrTypeIdentity.text(type), type);
			case SCALAR_MAKE:
				requestedScalarMakes.set(IrTypeIdentity.text(type), type);
			case SCALAR_PAYLOAD:
				requestedScalarPayloads.set(IrTypeIdentity.text(type), type);
			default:
				throw new InternalError('Unknown nullable closure request kind $kind');
		}

	override public function finishAppended(rewritten:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		if (Maps.isEmpty(candidates))
			return [];
		var addedObjects = collectMissingCarrierObjects();
		mapTables(addedObjects);
		var names = preparedNames;
		var appended:Array<IrFunction> = [];
		// Emit requested `$nullable-closure:<target>` adapters in deterministic order.
		var adapterNames = [for (target in requestedAdapters.keys()) target];
		std.Comparison.sort(adapterNames);
		for (targetName in adapterNames) {
			var info = requestedAdapters.get(targetName);
			if (info == null)
				continue;
			var targetFn = names == null ? null : names.find(targetName);
			if (targetFn == null)
				throw new InternalError('Missing nullable closure target "$targetName"');
			final resolvedTarget = targetFn;
			var optClone = names == null ? null : names.find(IrOptionalScalarFlow.PREFIX + targetName);
			var adapterName = ADAPTER_PREFIX + targetName;
			var version = optClone != null ? optClone.version : resolvedTarget.version;
			var made = compiler.ir.pipeline.IrFunctionStages.derived(STAGE, adapterName, this, version, stageMemos,
				scratch.bodyBuilder,
				reader -> buildAdapter(adapterName, resolvedTarget, optClone, info.closureType, reader));
			appended.push(made);
			// Collect helper needs from the adapter's body (works identically on cache hits too).
			scanAdapterHelperNeeds(made.encodedBody());
		}
		// Append any missing `$optional-value:box/unbox` helpers.
		var missingBoxes:Map<String, Bool> = [], missingUnboxes:Map<String, Bool> = [];
		for (valueName in requestedBoxes.keys())
			if (names == null || !names.exists(IrOptionalValueFlow.boxName(valueName)))
				missingBoxes.set(valueName, true);
		for (valueName in requestedUnboxes.keys())
			if (names == null || !names.exists(IrOptionalValueFlow.unboxName(valueName)))
				missingUnboxes.set(valueName, true);
		if (!Maps.isEmpty(missingBoxes) || !Maps.isEmpty(missingUnboxes)) {
			var extra = IrOptionalValueFlow.appendHelpers([], program.objects, [], missingBoxes, missingUnboxes,
				(name, valueName, make) -> compiler.ir.pipeline.IrFunctionStages.derived(STAGE, name, this,
				compiler.ir.pipeline.IrFunctionStages.FROM_NAME, stageMemos, scratch.bodyBuilder, reader -> {
					reader.read(VALUE_LAYOUT, valueName);
					make();
				}));
			for (fn in extra)
				appended.push(fn);
		}
		// Append any missing `$nullable-scalar:make/payload` helpers.
		var makeKeys = [for (k in requestedScalarMakes.keys()) k];
		std.Comparison.sort(makeKeys);
		for (k in makeKeys) {
			var scalar = requestedScalarMakes.get(k);
			if (scalar == null)
				continue;
			var helperName = IrNullableScalarFlow.fieldHelperName(true, scalar);
			if (names == null || !names.exists(helperName))
				appended.push(compiler.ir.pipeline.IrFunctionStages.derived(STAGE, helperName, this,
					compiler.ir.pipeline.IrFunctionStages.FROM_NAME, stageMemos, scratch.bodyBuilder,
					_ -> IrNullableScalarFlow.fieldHelper(true, scalar)));
		}
		var payloadKeys = [for (k in requestedScalarPayloads.keys()) k];
		std.Comparison.sort(payloadKeys);
		for (k in payloadKeys) {
			var scalar = requestedScalarPayloads.get(k);
			if (scalar == null)
				continue;
			var helperName = IrNullableScalarFlow.fieldHelperName(false, scalar);
			if (names == null || !names.exists(helperName))
				appended.push(compiler.ir.pipeline.IrFunctionStages.derived(STAGE, helperName, this,
					compiler.ir.pipeline.IrFunctionStages.FROM_NAME, stageMemos, scratch.bodyBuilder,
					_ -> IrNullableScalarFlow.fieldHelper(false, scalar)));
		}
		return appended;
	}

	function scanAdapterHelperNeeds(body:IrBody):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var sym = body.symbol(row);
					switch sym.request {
						case OptionalValue(valueName, kind):
							if (kind == IrOptionalHelpers.BOX)
								requestedBoxes.set(valueName, true);
							else if (kind == IrOptionalHelpers.UNBOX)
								requestedUnboxes.set(valueName, true);
						default:
							var name = sym.name;
							if (name.startsWith(IrNullableScalarFlow.MAKE_PREFIX)) {
								var scalar = IrNullableScalarFlow.inner(body.valueType(body.output(row)));
								if (scalar != null)
									requestedScalarMakes.set(IrTypeIdentity.text(scalar), scalar);
							} else if (name.startsWith(IrNullableScalarFlow.PAYLOAD_PREFIX)
								&& body.operandCount(row) == 1) {
								var scalar = IrNullableScalarFlow.inner(body.valueType(body.operand(row, 0)));
								if (scalar != null)
									requestedScalarPayloads.set(IrTypeIdentity.text(scalar), scalar);
							}
					}
				}
				row = body.nextRow(row);
			}
		}
	}

	function buildAdapter(adapterName:String, targetFn:IrFunction, optClone:Null<IrFunction>, closureType:IrType,
			reader:compiler.ir.reuse.IrFactReader):IrFunction {
		readClosureFacts(closureType, reader);
		reader.read(OPTIONAL_CLONE, targetFn.name);
		var callee:IrFunction = optClone != null
			&& optCloneCompatibleWithAdapter(optClone, targetFn, closureType) ? optClone : targetFn;
		var logicalArgs:Array<IrType>, logicalResult:IrType;
		switch closureType {
			case Function(args, res):
				logicalArgs = args;
				logicalResult = res;
			default:
				throw new InternalError('Invalid nullable closure type $closureType');
		}
		var offset = targetFn.arguments.length - logicalArgs.length;
		var b = new IrBuilder(), callArgs:Array<IrValue> = [];
		if (offset == 1) {
			var recvType = mapType(callee.arguments[0].type);
			callArgs.push(b.argument(callee.arguments[0].name, recvType));
		}
		for (i in 0...logicalArgs.length) {
			var logicalArg = logicalArgs[i],
				calleeArgType = mapType(callee.arguments[i + offset].type),
				paramName = targetFn.arguments[i + offset].name,
				optName = nullableValueName(logicalArg);
			if (optName != null) {
				var wrapperType:IrType = Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optName)));
				var param = b.argument(paramName, wrapperType);
				if (IrTypeIdentity.same(calleeArgType, wrapperType))
					callArgs.push(param);
				else
					callArgs.push(b.call(IrOptionalValueFlow.boxName(optName), [param], calleeArgType));
			} else {
				var scalar = IrNullableScalarFlow.inner(IrTypeTools.valueType(logicalArg));
				if (scalar != null) {
					var pairType:IrType = Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar))),
						param = b.argument(paramName, pairType),
						present = b.fieldGet(param, IrNullableScalarFlow.RESULT_PRESENT, Bool),
						payload = b.fieldGet(param, IrNullableScalarFlow.RESULT_PAYLOAD, scalar);
					callArgs.push(b.call(IrNullableScalarFlow.fieldHelperName(true, scalar), [present, payload],
						Nullable(scalar)));
				} else
					callArgs.push(b.argument(paramName, calleeArgType));
			}
		}
		var calleeResultType = mapType(IrTypeTools.valueType(callee.result)),
			called = b.call(callee.name, callArgs, calleeResultType),
			optResult = nullableValueName(logicalResult);
		if (optResult != null) {
			var wrapperType:IrType = Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName(optResult)));
			if (IrTypeIdentity.same(calleeResultType, wrapperType))
				b.returnValue(called);
			else
				b.returnValue(b.call(IrOptionalValueFlow.unboxName(optResult), [called], wrapperType));
			return b.finish(adapterName, wrapperType, OptionalScalar(targetFn.name, targetFn.kind));
		}
		var scalarResult = IrNullableScalarFlow.inner(IrTypeTools.valueType(logicalResult));
		if (scalarResult != null) {
			var pairName = IrNullableScalarFlow.resultObjectName(scalarResult),
				pairType:IrType = Obj(SymbolTable.intern(pairName)),
				absent = b.equal(called, b.constNull(Nullable(scalarResult))),
				present = b.equal(absent, b.constBool(false)),
				payload = b.call(IrNullableScalarFlow.fieldHelperName(false, scalarResult), [called], scalarResult),
				pair = b.valueInit(pairName);
			b.fieldSet(pair, IrNullableScalarFlow.RESULT_PRESENT, present);
			b.fieldSet(pair, IrNullableScalarFlow.RESULT_PAYLOAD, payload);
			b.returnValue(pair);
			return b.finish(adapterName, pairType, OptionalScalar(targetFn.name, targetFn.kind));
		}
		if (calleeResultType.match(Void))
			b.returnVoid();
		else
			b.returnValue(called);
		return b.finish(adapterName, calleeResultType, OptionalScalar(targetFn.name, targetFn.kind));
	}

	function readClosureFacts(type:IrType, reader:compiler.ir.reuse.IrFactReader):Void {
		var keys:Array<String> = [];
		addFunctionKeys(type, keys);
		for (name in keys)
			reader.read(CANDIDATE, name);
	}

	function collectMissingCarrierObjects():Array<IrObject> {
		var objects = objectsMap(), added:Array<IrObject> = [];
		// Collect all missing `$optional-components:V` wrappers (both from requests and candidate signatures).
		var wrappersNeeded:Map<String, Bool> = [];
		for (name in requestedWrappers.keys())
			wrappersNeeded.set(name, true);
		var pairsNeeded:Map<String, IrType> = [];
		for (k => s in requestedScalarPairs)
			pairsNeeded.set(k, s);
		for (type in candidates)
			switch type {
				case Function(args, res):
					for (arg in args)
						noteCarrierObject(arg, wrappersNeeded, pairsNeeded);
					noteCarrierObject(res, wrappersNeeded, pairsNeeded);
				default:
			}
		var wrapperNames = [for (name in wrappersNeeded.keys()) name];
		std.Comparison.sort(wrapperNames);
		for (name in wrapperNames) {
			var wrapperName = IrOptionalScalarFlow.wrapperName(name);
			if (objects.get(wrapperName) == null) {
				var shape = layoutsTable().slots(Nullable(Obj(SymbolTable.intern(name))));
				var fields:Array<IrObjectField> = [for (i in 0...shape.length) {name: "$slot" + i,
					type: shape[i].type}];
				added.push({
					name: wrapperName,
					isValue: true,
					base: null,
					interfaces: [],
					fields: fields,
					methods: [],
					optionalComponents: name
				});
			}
		}
		for (pair in IrNullableScalarFlow.RESULT_OBJECTS) {
			var scalar = pair.nullableResult;
			if (scalar != null && pairsNeeded.exists(IrTypeIdentity.text(scalar)) && objects.get(pair.name) == null)
				added.push(pair);
		}
		return added;
	}

	function noteCarrierObject(type:IrType, wrappers:Map<String, Bool>, pairs:Map<String, IrType>):Void {
		var optName = nullableValueName(type);
		if (optName != null) {
			wrappers.set(optName, true);
			return;
		}
		var scalar = IrNullableScalarFlow.inner(IrTypeTools.valueType(type));
		if (scalar != null)
			pairs.set(IrTypeIdentity.text(scalar), scalar);
	}

	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		var result = super.finish(rewritten);
		program.functions = result;
		return result;
	}

	function mapTables(addedObjects:Array<IrObject>):Void {
		var memos = stageMemos, types = [for (name in candidates.keys()) name];
		std.Comparison.sort(types);
		var kept = memos == null ? null : memos.nullableClosureTables.get();
		if (kept != null && !kept.reads(program, types, addedObjects))
			kept = null;
		var tables = kept != null && memos != null && !memos.checks ? kept : mappedTables(types, addedObjects);
		if (kept != null && tables != kept && !tables.same(kept))
			throw new InternalError("--check-reuse: nullable closure ABI reused declarations that differ from mapping them now");
		if (memos != null && tables != kept)
			memos.nullableClosureTables.set(tables);
		tables.give(program);
	}

	function mappedTables(types:Array<String>, addedObjects:Array<IrObject>):IrScalarClosureTables {
		var objects = [for (object in program.objects) mapObject(object)];
		for (object in addedObjects)
			objects.push(object);
		return new IrScalarClosureTables(program, types, addedObjects, objects,
			[for (entry in program.interfaces) mapInterface(entry)],
			[for (entry in program.enums) mapEnum(entry)],
			[for (field in program.staticFields) mapStaticField(field)]);
	}

	function mapObject(object:IrObject):IrObject {
		var changes = false;
		for (field in object.fields)
			if (changesType(field.type))
				changes = true;
		return if (!changes) object else IrObjectTools.withFields(object, [for (field in object.fields) {
			name: field.name,
			type: mapType(field.type),
			nativeLayout: field.nativeLayout
		}]);
	}

	function mapInterface(entry:IrInterface):IrInterface {
		var changes = false;
		for (method in entry.methods)
			if (changesType(method.result) || changesAny(method.arguments))
				changes = true;
		return if (!changes) entry else {
			name: entry.name,
			bases: entry.bases,
			methods: [for (method in entry.methods) {
				name: method.name,
				arguments: [for (argument in method.arguments) mapType(argument)],
				result: mapType(method.result)
			}]
		};
	}

	function mapEnum(entry:IrEnum):IrEnum {
		var changes = false;
		for (item in entry.cases)
			if (changesAny(item.params))
				changes = true;
		return if (!changes) entry else {
			name: entry.name,
			isRecursive: entry.isRecursive,
			inlineStorage: entry.inlineStorage,
			declaration: entry.declaration,
			cases: [for (item in entry.cases) {
				name: item.name,
				params: [for (type in item.params) mapType(type)]
			}]
		};
	}

	function mapStaticField(field:IrStaticField):IrStaticField
		return !IrTypeTools.declaresWidth(field.type) && !changesType(field.type) ? field : {
			name: field.name,
			type: mapType(IrTypeTools.valueType(field.type))
		};

	public static function functionType(type:IrType):Null<IrType>
		return switch type {
			case Function(_, _): type;
			case Nullable(inner): switch inner {
					case Function(_, _): inner;
					default: null;
				};
			default: null;
		};

	static function key(type:IrType):String
		return IrTypeIdentity.text(type);
}

/** Per-function closure-use summary for `IrNullableClosureAbi`, persisted in the query store (`IrNullableClosureAbi.USES`). */
class IrNullableClosureUses {
	public static inline final NOTE = 0;
	public static inline final EXCLUDE = 1;
	public static inline final STATIC = 2;
	public static inline final INSTANCE = 3;

	public final events:Array<Int> = [];
	public var names(default, null):Array<String> = [];

	@:processWide("an empty record, only ever read")
	static final NONE = new IrNullableClosureUses();

	function new() {}

	public static function readAhead(functions:Array<IrFunction>, stageMemos:compiler.ir.reuse.IrStageMemos):Void
		IrNullableClosureAbi.USES.of(stageMemos)
			.readAhead(functions, stageMemos, () -> fn -> read(fn.encodedBody(), IrPassScratch.worker().firstInts));

	public static function of(fn:IrFunction, scratch:IrPassScratch, useCounts:Array<Int>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrNullableClosureUses {
		if (stageMemos == null || fn.version == 0)
			return read(fn.encodedBody(), useCounts);
		return IrNullableClosureAbi.USES.of(stageMemos).made(fn, fn -> read(fn.encodedBody(), useCounts));
	}

	public inline function inert():Bool
		return events.length == 0;

	public static function same(left:IrNullableClosureUses, right:IrNullableClosureUses):Bool
		return left == right || (IrTypeIds.sameList(left.events, right.events)
			&& left.names.join(",") == right.names.join(","));

	public static function write(uses:IrNullableClosureUses, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var events = uses.events, index = 0;
		output.count(events.length);
		while (index < events.length) {
			var kind = events[index];
			output.int(kind);
			output.int(table.typeIndex(IrTypeIds.type(events[index + 1])));
			index += 2;
			if (kind == STATIC || kind == INSTANCE)
				output.int(events[index++]);
			if (kind == INSTANCE)
				output.int(table.typeIndex(IrTypeIds.type(events[index++])));
		}
		output.count(uses.names.length);
		for (name in uses.names)
			output.text(name);
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrNullableClosureUses {
		var uses = new IrNullableClosureUses(), events = uses.events, count = input.count();
		while (events.length < count) {
			var kind = input.int();
			events.push(kind);
			events.push(IrTypeIds.id(table.typeAt(input.int())));
			if (kind == STATIC || kind == INSTANCE)
				events.push(input.int());
			if (kind == INSTANCE)
				events.push(IrTypeIds.id(table.typeAt(input.int())));
		}
		for (_ in 0...input.count())
			uses.names.push(input.text());
		return uses.sealed();
	}

	function sealed():IrNullableClosureUses {
		if (events.length == 0)
			return NONE;
		if (names.length == 0)
			names = NONE.names;
		return this;
	}

	static inline function noteEvent(events:ArenaSlice<Int>, at:Int, kind:Int, type:Int):Int {
		events.set(at, kind);
		events.set(at + 1, type);
		return at + 2;
	}

	function named(name:String):Int {
		var index = names.indexOf(name);
		if (index < 0) {
			index = names.length;
			names.push(name);
		}
		return index;
	}

	static function read(body:IrBody, useCounts:Array<Int>):IrNullableClosureUses {
		if (!IrNullableClosureAbi.bodyMentionsNullableFunction(body))
			return NONE;
		var uses = new IrNullableClosureUses(), arena = IrScratchArena.worker(), mark = arena.save();
		var events = arena.alloc<Int>(body.rowLimit() * 4), count = 0;
		var signatureQueries:Null<Map<Int, Bool>> = null,
			counts = IrPassScratch.filledInts(useCounts, body.valueLimit(), 0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (input in 0...body.operandCount(row))
					counts[body.operand(row, input)]++;
				if (body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 2
					&& body.symbol(row).name == "__closure_is_of_type") {
					if (signatureQueries == null)
						signatureQueries = [];
					signatureQueries.set(body.operand(row, 1), true);
				}
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.StaticClosure:
						var typeId = body.valueTypeId(body.output(row));
						if (IrNullableClosureAbi.mentionsNullableFunction(IrTypeIds.type(typeId))) {
							count = noteEvent(events, count, STATIC, typeId);
							events.set(count++, uses.named(body.symbol(row).name));
						}
					case IrOpcode.InstanceClosure:
						var typeId = body.valueTypeId(body.output(row));
						if (IrNullableClosureAbi.mentionsNullableFunction(IrTypeIds.type(typeId))) {
							count = noteEvent(events, count, INSTANCE, typeId);
							events.set(count++, uses.named(body.symbol(row).name));
							events.set(count++, body.valueTypeId(body.operand(row, 0)));
						}
					case IrOpcode.CallClosure:
						var typeId = body.valueTypeId(body.operand(row, 0));
						if (IrNullableClosureAbi.mentionsNullableFunction(IrTypeIds.type(typeId)))
							count = noteEvent(events, count, NOTE, typeId);
					case IrOpcode.ToDyn:
						var inputId = body.valueTypeId(body.operand(row, 0)),
							outputId = body.valueTypeId(body.output(row)),
							input = IrTypeIds.type(inputId),
							output = IrTypeIds.type(outputId);
						if (IrNullableClosureAbi.mentionsNullableFunction(input)
							|| IrNullableClosureAbi.mentionsNullableFunction(output)) {
							var callable = IrNullableClosureAbi.functionType(input);
							if (output.match(Dyn) && callable != null)
								count = noteEvent(events, count, NOTE, IrTypeIds.id(callable));
							else {
								if (IrNullableClosureAbi.mentionsNullableFunction(input))
									count = noteEvent(events, count, EXCLUDE, inputId);
								if (!output.match(Dyn) && IrNullableClosureAbi.mentionsNullableFunction(output))
									count = noteEvent(events, count, EXCLUDE, outputId);
							}
						}
					case IrOpcode.SafeCast:
						var outputId = body.valueTypeId(body.output(row)),
							inputId = body.valueTypeId(body.operand(row, 0)),
							output = IrTypeIds.type(outputId),
							input = IrTypeIds.type(inputId);
						if (IrNullableClosureAbi.mentionsNullableFunction(output)
							|| IrNullableClosureAbi.mentionsNullableFunction(input)) {
							var callable = IrNullableClosureAbi.functionType(output);
							if (callable != null && input.match(Dyn))
								count = noteEvent(events, count, NOTE, IrTypeIds.id(callable));
							else if (IrNullableClosureAbi.mentionsNullableFunction(output))
								count = noteEvent(events, count, EXCLUDE, outputId);
							if (IrNullableClosureAbi.mentionsNullableFunction(input))
								count = noteEvent(events, count, EXCLUDE, inputId);
						}
					case IrOpcode.TypeValue:
						var out:Int = body.output(row);
						if ((signatureQueries == null || !signatureQueries.exists(out) || out >= counts.length
							|| counts[out] != 1)
							&& IrNullableClosureAbi.mentionsNullableFunction(body.typeOperand(row)))
							count = noteEvent(events, count, EXCLUDE, body.aux(row));
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (count > 0) {
			uses.events.resize(count);
			for (index in 0...count)
				uses.events[index] = events.get(index);
		}
		IrScratchArena.release(arena, mark);
		return uses.sealed();
	}
}
