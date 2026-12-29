package compiler.ir.passes.arrays;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.Ir;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrBody;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.pipeline.IrProgramAssembler;

/** Typed allocation request. Its result records the element until storage selection is complete.
 * Lane factories consume their own requests; this factory emits ordinary physical arrays afterwards.
 * There is no erased temporary or reflective descriptor in a logical allocation.
 */
class IrArrayFactory {
	public static inline final NAME = "$array:allocate";

	/**
	 * Generated IR's empty `ReadOnlyArray` of its result's element, with no operand: one shared array per element, which the
	 * factory names after storage selection (`EMPTY_PREFIX`), from the element as it is then. The generator names no
	 * storage for it (ADR 0003 layer 4); none is left after the factory (`IrVerifier`).
	 */
	public static inline final EMPTY = "$array:empty";

	/** `EMPTY` on a target whose arrays record their element type, for a reference element (`IrTargetLowering`). */
	public static inline final EMPTY_TYPED = "$array:empty-typed";

	/** The factory's lazily made singleton helpers for `EMPTY` and `EMPTY_TYPED`, named by allocator and element. */
	public static inline final EMPTY_PREFIX = "$array:empty:";

	static inline final EMPTY_TYPED_PREFIX = "$array:empty:typed:";
	static inline final EMPTY_LANE_PREFIX = "$array:empty:lane:";
	static inline final EMPTY_GLOBAL_PREFIX = "$empty-readonly-array:";

	/** Whether the helper `name` names allocates its array typed (`__array_alloc_typed_ref`). */
	public static inline function isTypedEmptyHelper(name:String):Bool
		return StringTools.startsWith(name, EMPTY_TYPED_PREFIX);

	/** Whether `name` is an empty array helper already bound to a lane allocator (`IrValueArrayProgramRewrite`). */
	public static inline function isLaneEmptyHelper(name:String):Bool
		return StringTools.startsWith(name, EMPTY_LANE_PREFIX);

	/** The singleton helper name for an empty `ReadOnlyArray` backed by a lane factory's `allocator`. */
	public static inline function emptyLaneHelperName(allocator:String):String
		return EMPTY_LANE_PREFIX + allocator;

	/** Whether `name` is an empty array request the factory resolves (`EMPTY`, `EMPTY_TYPED`). */
	public static inline function isEmptyRequest(name:String):Bool
		return name == EMPTY || name == EMPTY_TYPED;

	/**
	 * The singleton helper an empty array request `name` of `arrayType` calls: one allocated typed when the request is
	 * `EMPTY_TYPED` and the element is still a reference, else one from the allocator of the element's kind
	 * (`IrArrayNatives.kindOf`).
	 */
	public static function emptyHelperName(name:String, arrayType:IrType):String {
		var element = switch arrayType {
			case Array(element): element;
			default: throw new InternalError('Empty array request "$name" requires an array type');
		};
		var kind = IrArrayNatives.kindOf(element);
		return name == EMPTY_TYPED && kind == "ref" && !IrTypeTools.isDynamic(element)
			? EMPTY_TYPED_PREFIX + typeKey(element) : EMPTY_PREFIX + "__array_alloc_" + kind + ":" + typeKey(element);
	}

	public static function emptyGlobalName(helperName:String):String
		return EMPTY_GLOBAL_PREFIX + helperName.removePrefix(EMPTY_PREFIX);

	static function typeKey(type:IrType):String
		return switch type {
			case Void: "void";
			case I32: "i32";
			case I64: "i64";
			case Bool: "bool";
			case F32: "f32";
			case F64: "f64";
			case Bytes: "bytes";
			case RawPtr: "ptr";
			case ManagedBytes: "mbytes";
			case Dyn: "dyn";
			case SharedRef: "shared";
			case TypeRef: "typeref";
			case I8: "i8";
			case U8: "u8";
			case I16: "i16";
			case U16: "u16";
			case U32: "u32";
			case U64: "u64";
			case Obj(nameSym): var name = nameSym.name();
				"obj:" + name;
			case Enum(nameSym): var name = nameSym.name();
				"enum:" + name;
			case Abstract(nameSym): var name = nameSym.name();
				"abs:" + name;
			case Virtual(nameSym): var name = nameSym.name();
				"virt:" + name;
			case Structure(nameSym): var name = nameSym.name();
				"struct:" + name;
			case EnumTag(nameSym): var name = nameSym.name();
				"etag:" + name;
			case Nullable(element): "null<" + typeKey(element) + ">";
			case Array(element): "arr<" + typeKey(element) + ">";
			case Iterator(element): "iter<" + typeKey(element) + ">";
			case Function(arguments, result): "fn(" + [for (a in arguments) typeKey(a)].join(",") + ")->"
				+ typeKey(result);
		};

	/** Whether `body` makes any empty array request (`isEmptyRequest`) or calls a lane empty helper (`isLaneEmptyHelper`). */
	public static function hasEmptyRequests(body:IrBody):Bool {
		if (!body.mayContain(IrOpcode.Call))
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (isEmptyRequest(name) || isLaneEmptyHelper(name))
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Whether `body` has any unresolved `isEmptyRequest` call that requires rewriting in place. */
	public static function hasUnresolvedEmptyRequests(body:IrBody):Bool {
		if (!body.mayContain(IrOpcode.Call))
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && isEmptyRequest(body.symbol(row).name))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Reports any lane empty helpers (`isLaneEmptyHelper`) already named by `body` to `visit(helperName, arrayType)`. */
	public static function collectLaneEmptyHelpers(body:IrBody, visit:(String, IrType) -> Void):Void {
		if (!body.mayContain(IrOpcode.Call))
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (isLaneEmptyHelper(name))
						visit(name, body.valueType(body.output(row)));
				}
				row = body.nextRow(row);
			}
		}
	}

	/** Makes each empty array request of `body` a call of its helper, in place, and reports it to `visit(helperName, arrayType)`. */
	public static function emitEmpty(body:IrBody, visit:(String, IrType) -> Void):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (isEmptyRequest(name)) {
						if (body.operandCount(row) != 0)
							throw new InternalError("Invalid empty array request arguments");
						var arrayType = body.valueType(body.output(row)),
							helperName = emptyHelperName(name, arrayType);
						body.setOperation(row, IrOpcode.Call, IrSymbol.of(helperName).id);
						visit(helperName, arrayType);
					} else if (isLaneEmptyHelper(name)) {
						visit(name, body.valueType(body.output(row)));
					}
				}
				row = body.nextRow(row);
			}
		}
	}

	/** Synthesizes the lazy-initialized singleton helper for an empty `ReadOnlyArray`. */
	public static function buildEmptyHelper(helperName:String, arrayType:IrType):IrFunction {
		var allocator = if (isLaneEmptyHelper(helperName)) helperName.removePrefix(EMPTY_LANE_PREFIX) else {
			var rest = helperName.removePrefix(EMPTY_PREFIX),
				separator = rest.find(":");
			separator != null ? rest.slice(rest.startIndex(), separator) : rest;
		},
			globalName = emptyGlobalName(helperName),
			element = switch arrayType {
			case Array(element): element;
			default: throw new InternalError('Empty read-only array helper "$helperName" requires an array type');
		};
		var builder = new IrBuilder(),
			entry = builder.currentBlock(),
			makeBlock = builder.createBlock(),
			doneBlock = builder.createBlock();
		builder.select(entry);
		var existing = builder.globalGet(globalName, arrayType);
		builder.branch(builder.equal(existing, builder.constNull(arrayType)), makeBlock, doneBlock);
		builder.select(makeBlock);
		var created:IrValue = if (allocator == "typed") {
			var descriptor = builder.typeValue(element),
				raw = builder.call("__array_alloc_typed_ref", [builder.constInt(0), descriptor], Array(Dyn)),
				erased = builder.toDyn(raw);
			builder.safeCast(erased, arrayType);
		} else
			builder.call(allocator, [builder.constInt(0)], arrayType);
		builder.globalSet(globalName, created);
		builder.jump(doneBlock);
		builder.select(doneBlock);
		var result = builder.phi(arrayType,
			[{block: entry.id, value: existing}, {block: makeBlock.id, value: created}]);
		builder.returnValue(result);
		return builder.finish(helperName, arrayType, GeneratedHelper, null, false);
	}

	/** A standalone backend can receive semantic IR without the frontend's lane pipeline. */
	public static function physical(program:IrProgram):IrProgram {
		var name = IrSymbol.of(NAME).id, pending = false;
		for (fn in program.functions) {
			var body = fn.encodedBody();
			if (requests(body, name) || hasEmptyRequests(body)) {
				pending = true;
				break;
			}
		}
		if (!pending)
			return program;
		var result = new IrProgram(program.entryPoint);
		result.enums = program.enums;
		result.functions = program.functions.copy();
		result.objects = program.objects;
		result.interfaces = program.interfaces;
		result.staticFields = program.staticFields;
		result.natives = program.natives.copy();
		result.cNatives = program.cNatives;
		result.keepFacts(program);
		lower(result);
		return result;
	}

	/**
	 * Emits the remaining allocation requests of `program`'s functions, on their bodies, per function (`IrArrayFactoryPass`): with `stageMemos`, a function the session has at the same version is
	 * last build's lowering, unread. A function that changes becomes its edited body, owned by the next stage. With `lanes`, each
	 * function lowered is checked to leave no ordinary array operation on inline value lanes (`IrValueArrayLanes`).
	 */
	public static function lower(program:IrProgram, ?scratch:IrPassScratch,
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?lanes:compiler.ir.IrVerifier.IrValueArrayLanes,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Void {
		var builder = scratch == null ? new compiler.ir.IrBodyBuilder() : scratch.bodyBuilder;
		if (stageMemos != null)
			stageMemos.chainRuns(program.functions);
		program.functions = compiler.ir.pipeline.IrFunctionStages.run(IrArrayFactoryPass.STAGE,
			new IrArrayFactoryPass(program, builder, lanes, stageMemos),
			program.functions, stageMemos, builder, null, changes);
	}

	/** Whether `body` calls the factory, whose symbol id is `name`. */
	public static function requests(body:IrBody, name:Int):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) == name)
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Replaces each factory call of `body` in place; whether one makes a typed reference array. */
	public static function emit(body:IrBody, name:Int):Bool {
		var typed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) == name) {
					if (body.operandCount(row) != 1)
						throw new InternalError("Invalid array factory arguments");
					var out = body.output(row);
					var element = switch body.valueType(out) {
						case Array(element): element;
						default: throw new InternalError("Array factory must return an array");
					};
					switch element {
						case I32:
							body.setAux(row, IrSymbol.of("__array_alloc_i32").id);
						case EnumTag(_): throw new InternalError("Tag array factory was not consumed by lane selection");
						default:
							typed = true;
							var where = body.position(row),
								descriptor = body.newValue("$array-element", body.typeId(TypeRef)),
								raw = body.newValue("$array-storage", body.typeId(Array(Dyn))),
								erased = body.newValue("$array-erased", body.typeId(Dyn));
							body.beginRow();
							body.linkBefore(block, row,
								body.endRow(IrOpcode.TypeValue, descriptor, body.typeId(element), where));
							IrValueArrayRows.call2(body, block, row, raw, "__array_alloc_typed_ref",
								body.operand(row, 0), descriptor,
								where);
							body.beginRow();
							body.pushOperand(raw);
							body.linkBefore(block, row, body.endRow(IrOpcode.ToDyn, erased, 0, where));
							body.beginRow();
							body.pushOperand(erased);
							body.linkBefore(block, row, body.endRow(IrOpcode.SafeCast, out, 0, where));
							body.removeRow(block, row);
					}
				}
				row = following;
			}
		}
		return typed;
	}
}

/**
 * The array factory lowering per function (`IrFunctionPass`): a function that calls the factory has its calls made allocations,
 * and its empty array requests calls of their singleton helpers; it depends on the function alone. One that makes a typed
 * reference array asks for the array runtime (`TYPED`), and each helper it calls for itself (`EMPTY`), which `finish` adds
 * once. With lanes to check, every function lowered is checked against them, which it reads as a fact (`LANES`).
 */
class IrArrayFactoryPass extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final STAGE = "array-factory";

	static inline final TYPED = 0;
	static inline final EMPTY = 1;
	static inline final LANES = 0;

	final program:IrProgram;
	final builder:compiler.ir.IrBodyBuilder;
	final lanes:Null<compiler.ir.IrVerifier.IrValueArrayLanes>;
	final memos:Null<compiler.ir.reuse.IrStageMemos>;
	final facts:Null<compiler.ir.reuse.IrStageFacts>;
	final name = IrSymbol.of(IrArrayFactory.NAME).id;
	var names:Null<compiler.ir.pipeline.IrFunctionIndex> = null;
	var typed = false;
	final emptyHelpers:Map<String, IrType> = [];

	public function new(program:IrProgram, builder:compiler.ir.IrBodyBuilder,
			lanes:Null<compiler.ir.IrVerifier.IrValueArrayLanes>,
			memos:Null<compiler.ir.reuse.IrStageMemos>) {
		this.program = program;
		this.builder = builder;
		this.lanes = lanes;
		this.memos = memos;
		this.facts = memos == null ? null : memos.stageFacts;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function hasSummary():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function finishAppends():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var checked = lanes;
		var sameFlag = stage.sameFlag(checked != null);
		var sameLayout = checked == null ? true : stage.sameLayoutPrint(checked.key());
		return sameFlag && sameLayout;
	}

	override public function prepareParallel():Void
		if (lanes != null)
			lanes.prepareParallel();

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		this.names = names;
		if (memos == null && lanes != null)
			lanes.prepareParallel();
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void
		prepare(functions, summaries, names);

	override public function fact(kind:Int, key:String):Int {
		var checked = lanes, interned = facts;
		return checked == null || interned == null ? 0 : interned.intern(checked.key());
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		var body = fn.encodedBody(),
			lowered = fn,
			allocates = IrArrayFactory.requests(body, name),
			unresolvedEmpties = IrArrayFactory.hasUnresolvedEmptyRequests(body);
		if (allocates || unresolvedEmpties) {
			var edited = body.forEditing(memos == null || reader.isRecording()
				? compiler.ir.IrBodyBuilder.worker() : builder);
			if (allocates && IrArrayFactory.emit(edited, name))
				reader.request(TYPED, Void);
			if (unresolvedEmpties)
				IrArrayFactory.emitEmpty(edited,
					(helperName, arrayType) -> reader.request(EMPTY, arrayType, helperName));
			else
				IrArrayFactory.collectLaneEmptyHelpers(edited,
					(helperName, arrayType) -> reader.request(EMPTY, arrayType, helperName));
			lowered = IrFunction.ofOwnedBody(edited);
		} else {
			IrArrayFactory.collectLaneEmptyHelpers(body,
				(helperName, arrayType) -> reader.request(EMPTY, arrayType, helperName));
		}
		var checked = lanes;
		if (checked != null) {
			reader.read(LANES, "");
			checked.check(lowered);
		}
		return lowered;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind == TYPED)
			typed = true;
		else if (kind == EMPTY && name != null) {
			emptyHelpers.set(name, type);
			if (IrArrayFactory.isTypedEmptyHelper(name))
				typed = true;
		}
	}

	override public function finishAppended(functions:haxe.ds.ReadOnlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var hasEmpty = !Maps.isEmpty(emptyHelpers);
		if (!typed && !hasEmpty)
			return [];
		var added:Array<IrFunction> = [];
		if (hasEmpty) {
			var helperNames = [for (key in emptyHelpers.keys()) key];
			helperNames.sort(Reflect.compare);
			var index = names;
			var presentFunctions:Null<Map<String, Bool>> = null;
			if (index == null) {
				presentFunctions = [];
				for (fn in functions)
					if (emptyHelpers.exists(fn.name))
						presentFunctions.set(fn.name, true);
			}
			var wantedGlobals:Map<String, Bool> = [for (h in helperNames) IrArrayFactory.emptyGlobalName(h) => true],
				presentFields:Map<String, Bool> = [],
				nextFields:Null<Array<IrStaticField>> = null;
			for (field in program.staticFields)
				if (wantedGlobals.exists(field.name))
					presentFields.set(field.name, true);
			for (helperName in helperNames) {
				var arrayType = emptyHelpers.get(helperName);
				if (arrayType == null)
					continue;
				var globalName = IrArrayFactory.emptyGlobalName(helperName);
				if (!presentFields.exists(globalName)) {
					if (nextFields == null)
						nextFields = program.staticFields.copy();
					nextFields.push({name: globalName, type: arrayType});
					presentFields.set(globalName, true);
				}
				var alreadyPresent = index != null ? index.exists(helperName)
					: (presentFunctions != null && presentFunctions.exists(helperName));
				if (!alreadyPresent) {
					var make = () -> IrArrayFactory.buildEmptyHelper(helperName, arrayType);
					added.push(memos == null ? make() : memos.namedHelpers.take(helperName, make, builder));
					if (presentFunctions != null)
						presentFunctions.set(helperName, true);
				}
			}
			if (nextFields != null)
				program.staticFields = nextFields;
		}
		IrProgramAssembler.ensureArrayRuntime(program, typed, typed, false);
		return added;
	}
}
