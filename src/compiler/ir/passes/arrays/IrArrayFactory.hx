package compiler.ir.passes.arrays;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrSymbol;
import compiler.ir.pipeline.IrProgramAssembler;

/** Typed allocation request. Its result records the element until storage selection is complete.
 * Lane factories consume their own requests; this factory emits ordinary physical arrays afterwards.
 * There is no erased temporary or reflective descriptor in a logical allocation.
 */
@:nullSafety(Strict)
class IrArrayFactory {
	public static inline final NAME = "$array:allocate";
	public static inline final EMPTY_PREFIX = "$array:empty:";
	public static inline final EMPTY_TYPED_PREFIX = "$array:empty:typed:";
	static inline final EMPTY_GLOBAL_PREFIX = "$empty-readonly-array:";

	/** Canonical helper name for a lazy-initialized singleton empty `ReadOnlyArray` of `element`. */
	public static function emptyHelperName(allocator:String, element:IrType):String
		return EMPTY_PREFIX + (allocator == NAME ? "typed" : allocator) + ":" + typeKey(element);

	public static function emptyGlobalName(helperName:String):String
		return EMPTY_GLOBAL_PREFIX + helperName.substr(EMPTY_PREFIX.length);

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
			case Obj(name): "obj:" + name;
			case Enum(name): "enum:" + name;
			case Abstract(name): "abs:" + name;
			case Virtual(name): "virt:" + name;
			case Structure(name): "struct:" + name;
			case EnumTag(name): "etag:" + name;
			case Nullable(element): "null<" + typeKey(element) + ">";
			case Array(element): "arr<" + typeKey(element) + ">";
			case Iterator(element): "iter<" + typeKey(element) + ">";
			case Function(arguments, result): "fn(" + [for (a in arguments) typeKey(a)].join(",") + ")->"
				+ typeKey(result);
		};

	/** Whether `body` calls any `$array:empty:*` singleton helper. */
	public static function hasEmptyRequests(body:IrBody):Bool {
		if (!body.mayContain(IrOpcode.Call))
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call
					&& StringTools.startsWith(body.symbol(row).name, EMPTY_PREFIX))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Reports every `$array:empty:*` call in `body` to `visit(helperName, arrayType)`. */
	public static function collectEmptyRequests(body:IrBody, visit:(String, IrType) -> Void):Void {
		if (!body.mayContain(IrOpcode.Call))
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var callee = body.symbol(row).name;
					if (StringTools.startsWith(callee, EMPTY_PREFIX))
						visit(callee, body.valueType(body.output(row)));
				}
				row = body.nextRow(row);
			}
		}
	}

	/** Synthesizes the lazy-initialized singleton helper for an empty `ReadOnlyArray`. */
	public static function buildEmptyHelper(helperName:String, arrayType:IrType):IrFunction {
		var rest = helperName.substr(EMPTY_PREFIX.length),
			separator = rest.indexOf(":"),
			allocator = separator >= 0 ? rest.substr(0, separator) : rest,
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
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?lanes:compiler.ir.verify.IrVerifier.IrValueArrayLanes):Void {
		var builder = scratch == null ? new compiler.ir.model.IrBodyBuilder() : scratch.bodyBuilder;
		program.functions = compiler.ir.pipeline.IrFunctionStages.run(IrArrayFactoryPass.STAGE,
			new IrArrayFactoryPass(program, builder, lanes, stageMemos),
			program.functions, stageMemos, builder);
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
 * The array factory lowering per function (`IrFunctionPass`): a function that calls the factory has its calls made allocations;
 * it depends on the function alone. One that makes a typed reference array asks for the array runtime (`TYPED`), which `finish`
 * adds once. With lanes to check, every function lowered is checked against them, which it reads as a fact (`LANES`).
 */
class IrArrayFactoryPass extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final STAGE = "array-factory";

	static inline final TYPED = 0;
	static inline final EMPTY = 1;
	static inline final LANES = 0;

	final program:IrProgram;
	final builder:compiler.ir.model.IrBodyBuilder;
	final lanes:Null<compiler.ir.verify.IrVerifier.IrValueArrayLanes>;
	final memos:Null<compiler.ir.reuse.IrStageMemos>;
	final facts:Null<compiler.ir.reuse.IrStageFacts>;
	final name = IrSymbol.of(IrArrayFactory.NAME).id;
	var typed = false;
	final emptyHelpers:Map<String, IrType> = [];

	public function new(program:IrProgram, builder:compiler.ir.model.IrBodyBuilder,
			lanes:Null<compiler.ir.verify.IrVerifier.IrValueArrayLanes>,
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
		if (memos == null && lanes != null)
			lanes.prepareParallel();
	}

	override public function fact(kind:Int, key:String):Int {
		var checked = lanes, interned = facts;
		return checked == null || interned == null ? 0 : interned.intern(checked.key());
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		var body = fn.encodedBody(), lowered = fn;
		if (IrArrayFactory.requests(body, name)) {
			var edited = body.forEditing(memos == null || reader.isRecording()
				? compiler.ir.model.IrBodyBuilder.worker() : builder);
			if (IrArrayFactory.emit(edited, name))
				reader.request(TYPED, Void);
			lowered = IrFunction.ofOwnedBody(edited);
		}
		IrArrayFactory.collectEmptyRequests(lowered.encodedBody(),
			(helperName, arrayType) -> reader.request(EMPTY, arrayType, helperName));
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
			if (StringTools.startsWith(name, IrArrayFactory.EMPTY_TYPED_PREFIX))
				typed = true;
		}
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var hasEmpty = !Maps.isEmpty(emptyHelpers);
		if (!typed && !hasEmpty)
			return functions;
		var result = hasEmpty ? functions.copy() : functions;
		if (hasEmpty) {
			var helperNames = [for (key in emptyHelpers.keys()) key];
			helperNames.sort(Reflect.compare);
			var presentFunctions:Map<String, Bool> = [];
			for (fn in result)
				if (emptyHelpers.exists(fn.name))
					presentFunctions.set(fn.name, true);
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
				if (!presentFunctions.exists(helperName)) {
					var make = () -> IrArrayFactory.buildEmptyHelper(helperName, arrayType);
					result.push(memos == null ? make() : memos.namedHelpers.take(helperName, make, builder));
					presentFunctions.set(helperName, true);
				}
			}
			if (nextFields != null)
				program.staticFields = nextFields;
		}
		program.functions = result;
		IrProgramAssembler.ensureArrayRuntime(program, typed, typed, false);
		return program.functions;
	}
}
