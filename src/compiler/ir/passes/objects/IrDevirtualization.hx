package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Closed-world IR devirtualization: rewrites monomorphic and exact-receiver `MethodCall` instructions (and
 * known-concrete `$interface-call:` / `$class-call:` dispatch calls) into direct static `Call` instructions.
 *
 * Runs right before `IrInliner` so devirtualized calls are immediately eligible for inlining, escape analysis /
 * SRoA (`IrEscapeSroa`), and direct lowering across all backends (HashLink, C/AOT, Wasm) without vtable or
 * dispatch-table indirection.
 *
 * Soundness rules:
 * - Skipped under `livePatching`, where a live reload may introduce new subclasses or overrides.
 * - Value-object `MethodCall`s are left untouched so value-lane / Wasm ABI passes see their expected form.
 * - Null-receiver semantics are preserved: a `$receiver:check` is emitted before any devirtualized call whose
 *   receiver is not provably non-null (via `NewObject` or `IrNonNullFacts`).
 * - Exact `IrVerifier` call signature compatibility (`isCompatibleType` on all operands, `same` on result) is
 *   verified before rewriting without heap allocations.
 * - Warm builds (`stageMemos != null`) record exact hierarchy and target-signature facts via `IrFactReader` so
 *   adding or removing subclasses/overrides cleanly invalidates affected callers.
 */
@:nullSafety(Strict)
class IrDevirtualization extends IrFunctionPass {
	public static inline final STAGE = "devirtualization";

	static inline final EXACT_TARGET = 0;
	static inline final UNIQUE_TARGET = 1;
	static inline final METHOD_RECEIVER = 2;

	@:processWide("per-thread scratch for parallel IrDevirtualization")
	static final threadScratch = new sys.thread.Tls<DevirtScratch>();

	static function workerScratch():DevirtScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new DevirtScratch();
			threadScratch.value = current;
		}
		return current;
	}

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var stats = Sys.getEnv("HAXEON_IR_DEVIRT_STATS");
		var statsEnabled = stats != null && stats.length > 0 && stats != "0";
		return new IrDevirtualization(IrProgramIndex.of(program), context.passScratch, context.stageMemos,
			true, statsEnabled, program);
	}

	/** Runs devirtualization on `program` in place (for standalone tests). */
	public static function runProgram(program:IrProgram, ?scratch:IrPassScratch):IrProgram {
		var passScratch = scratch == null ? new IrPassScratch() : scratch;
		var pass = new IrDevirtualization(IrProgramIndex.of(program), passScratch, null, false, false);
		program.functions = IrFunctionStages.apply(STAGE, pass, program.functions);
		return program;
	}

	public static inline function mayHaveBodyCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.MethodCall)
			|| (body.mayContain(IrOpcode.Call)
			&& (body.mayContain(IrOpcode.ToVirtual) || body.mayContain(IrOpcode.Upcast)
			|| body.mayContain(IrOpcode.NewObject) || body.mayContain(IrOpcode.ExactCast)));

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.MethodCall)
			|| (fn.mayContain(IrOpcode.Call) && (fn.mayContain(IrOpcode.ToVirtual) || fn.mayContain(IrOpcode.Upcast)
			|| fn.mayContain(IrOpcode.NewObject) || fn.mayContain(IrOpcode.ExactCast)));

	final programIndex:IrProgramIndex;
	var objectsCache:Null<Map<String, IrObject>> = null;
	var interfacesCache:Null<Map<String, IrInterface>> = null;
	var resolutionCache:Null<IrMethodResolution> = null;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final receiverCheckSymbol:Int;
	final program:Null<IrProgram>;

	var functions:Null<IrFunctionIndex> = null;
	var devirtMonomorphic = 0;
	var devirtExact = 0;
	var devirtInterfaceConcrete = 0;
	var checksInserted = 0;
	var checksElided = 0;
	var rewrittenFunctions = 0;

	public function new(index:IrProgramIndex, scratch:IrPassScratch, memos:Null<IrStageMemos> = null,
			parallelTransform:Bool = false, statsEnabled:Bool = false, ?program:IrProgram) {
		this.programIndex = index;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.receiverCheckSymbol = IrReceiverCheck.symbol();
		this.program = program;
	}

	inline function objectsMap():Map<String, IrObject> {
		var known = objectsCache;
		if (known == null)
			objectsCache = known = programIndex.objectsByName();
		return known;
	}

	inline function interfacesMap():Map<String, IrInterface> {
		var known = interfacesCache;
		if (known == null)
			interfacesCache = known = programIndex.interfacesByName();
		return known;
	}

	inline function resolutionTable():IrMethodResolution {
		var known = resolutionCache;
		if (known == null)
			resolutionCache = known = IrMethodResolution.of(programIndex);
		return known;
	}

	override public function prepareParallel():Void {
		objectsMap();
		interfacesMap();
		resolutionTable();
	}

	override public function parallel():Bool
		return parallelTransform && !statsEnabled;

	override public function parallelMemoized():Bool
		return parallel();

	override public function readsFactValues():Bool
		return false;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return true;

	override public function usesParallelIndex():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void
		this.functions = names;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program;
		var sameT = p != null && stage.sameTables(p);
		return !signaturesChanged && sameT;
	}

	override public function fact(kind:Int, key:String):Int {
		var stageMemos = memos;
		if (stageMemos == null)
			return 0;
		var separator = key.indexOf("\u0001");
		if (separator < 0)
			return 0;
		var owner = key.substr(0, separator), name = key.substr(separator + 1);
		if (kind == METHOD_RECEIVER) {
			var object = objectsMap().get(owner);
			if (object == null || object.isValue)
				return 0;
			if (name == owner + ".new")
				return 1;
			for (method in object.methods)
				if (method.functionName.name == name)
					return 1;
			return 0;
		}
		var object = objectsMap().get(owner);
		if (object == null || object.isValue)
			return stageMemos.stageFacts.intern("");
		var methodRes = resolutionTable();
		var targetName = kind == EXACT_TARGET ? methodRes.find(owner,
			name) : methodRes.uniqueImplementationReadOnly(owner,
			name);
		return stageMemos.stageFacts.intern(targetFactText(targetName));
	}

	function targetFactText(targetName:Null<String>):String {
		if (targetName == null)
			return "";
		var names = functions;
		var fn = names == null ? null : names.find(targetName);
		if (fn == null)
			return "";
		var buf = new StringBuf();
		buf.add(targetName);
		buf.addChar("(".code);
		for (index in 0...fn.arguments.length) {
			if (index > 0)
				buf.addChar(",".code);
			buf.add(IrTypeIdentity.text(fn.arguments[index].type));
		}
		buf.add(")->");
		buf.add(IrTypeIdentity.text(fn.result));
		return buf.toString();
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var source = fn.encodedBody();
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var edited = transformBody(source, null, localScratch, reader, 0);
		return edited == null ? fn : IrFunction.ofOwnedBody(edited);
	}

	/**
	 * Runs devirtualization on `source`, reusing `existingEdited` in place when non-null or lazily thawing
	 * via `localScratch.bodyBuilder` only when candidates are found. Returns the edited body if any call was
	 * devirtualized, or `null` when nothing changed.
	 */
	public function transformBody(source:IrBody, existingEdited:Null<IrBody>, localScratch:IrPassScratch,
			reader:IrFactReader, factBase:Int):Null<IrBody> {
		if (!mayHaveBodyCandidates(source))
			return null;
		var recordFacts = memos != null;
		var devirt = workerScratch();
		devirt.clear();

		// Zero-copy read-only scan: collects all devirtualizable calls into flat scratch arrays and records facts.
		var needsNonNullAnalysis = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (resolveCall(source, row, recordFacts ? reader : null, factBase, devirt)) {
					devirt.push(block, row);
					if (!devirt.nonNullFromDef && devirt.originalMethodCall)
						needsNonNullAnalysis = true;
				}
				row = source.nextRow(row);
			}
		}
		var count = devirt.count;
		if (count == 0)
			return null;

		var edited:IrBody;
		if (existingEdited != null) {
			edited = existingEdited;
		} else {
			edited = source.forEditing(localScratch.bodyBuilder);
			// If thawing compacted row indices, re-collect row indices against `edited`.
			if (edited != source && source.edited) {
				devirt.clear();
				needsNonNullAnalysis = false;
				for (block in 0...edited.blockCount()) {
					var row = edited.firstRow(block);
					while (row >= 0) {
						if (resolveCall(edited, row, null, factBase, devirt)) {
							devirt.push(block, row);
							if (!devirt.nonNullFromDef && devirt.originalMethodCall)
								needsNonNullAnalysis = true;
						}
						row = edited.nextRow(row);
					}
				}
				count = devirt.count;
				if (count == 0)
					return null;
			}
		}
		var before = edited.edits;

		var proven:Null<compiler.ir.model.IrPassScratch.IrValueMarks> = null;
		if (needsNonNullAnalysis) {
			var receiverClass = IrNonNullFacts.receiverClass(edited);
			var isMethodRecv = false;
			if (receiverClass != null) {
				if (recordFacts)
					reader.read(factBase + METHOD_RECEIVER, receiverClass + "\u0001" + edited.name);
				isMethodRecv = IrNonNullFacts.isMethodReceiver(edited, objectsMap().get(receiverClass));
			}
			proven = IrNonNullFacts.analyzeBody(edited, localScratch.bodyGraph.reset(edited), localScratch.nonNull,
				isMethodRecv);
		}

		var voidType = -1;
		for (i in 0...count) {
			var block = devirt.blocks[i];
			var row = devirt.rows[i];
			var recv = IrValueId.of(devirt.receivers[i]);
			var targetSym = devirt.targetSymbols[i];
			var flags = devirt.flags[i];
			var nonNullFromDef = (flags & DevirtScratch.FLAG_NON_NULL) != 0;
			var origMethod = (flags & DevirtScratch.FLAG_ORIG_METHOD) != 0;
			var needsCheck = !nonNullFromDef && !(origMethod && proven != null && proven.has(row));
			if (needsCheck) {
				if (voidType < 0)
					voidType = edited.typeId(Void);
				var checked = edited.newValue("$receiver-check", voidType);
				edited.beginRow();
				edited.pushOperand(recv);
				var checkRow = edited.endRow(IrOpcode.Call, checked, receiverCheckSymbol, edited.position(row));
				edited.linkBefore(block, row, checkRow);
				if (statsEnabled)
					checksInserted++;
			} else if (statsEnabled) {
				checksElided++;
			}
			if ((recv:Int) != (edited.operand(row, 0):Int))
				edited.setOperand(row, 0, recv);
			edited.setOperation(row, IrOpcode.Call, targetSym);
			if (statsEnabled) {
				if ((flags & DevirtScratch.FLAG_INTERFACE) != 0)
					devirtInterfaceConcrete++;
				else if ((flags & DevirtScratch.FLAG_EXACT) != 0)
					devirtExact++;
				else
					devirtMonomorphic++;
			}
		}

		if (needsNonNullAnalysis)
			localScratch.releaseLargeBuffers();
		if (edited.edits == before)
			return null;
		if (statsEnabled)
			rewrittenFunctions++;
		return edited;
	}

	function resolveCall(body:IrBody, row:Int, reader:Null<IrFactReader>, factBase:Int, out:DevirtScratch):Bool {
		var op = body.opcode(row);
		var isMethodCall = op == IrOpcode.MethodCall;
		var isDispatchEntry = false;
		var methodName:String;
		if (isMethodCall) {
			if (body.operandCount(row) == 0)
				return false;
			methodName = body.symbol(row).name;
		} else if (op == IrOpcode.Call) {
			if (body.operandCount(row) == 0)
				return false;
			var calleeName = body.symbol(row).name;
			if (!IrInterfaceDispatch.isEntry(calleeName))
				return false;
			var parsed = IrInterfaceDispatch.callOf(calleeName);
			if (parsed == null)
				return false;
			methodName = parsed.method;
			isDispatchEntry = true;
		} else {
			return false;
		}

		// Trace transparent Upcast / ToVirtual chains to recover the sharpest static type or exact runtime class.
		var rawReceiver = body.operand(row, 0);
		var cur = rawReceiver;
		var exactClass:Null<String> = null;
		var exactSymId:SymbolId = compiler.core.Symbol.SymbolId.NONE;
		var nonNullFromDef = false;
		var unwrappedVirtual = false;
		var hops = 0;
		while (hops++ < 16) {
			var def = body.definingRow(cur);
			if (def < 0)
				break;
			switch body.opcode(def) {
				case IrOpcode.Upcast:
					cur = body.operand(def, 0);
				case IrOpcode.ToVirtual:
					cur = body.operand(def, 0);
					unwrappedVirtual = true;
				case IrOpcode.NewObject:
					exactClass = body.symbol(def).name;
					exactSymId = body.valueSymbolId(cur);
					nonNullFromDef = true;
					break;
				case IrOpcode.ExactCast:
					switch body.valueType(cur) {
						case Obj(name):
							exactClass = name;
							exactSymId = body.valueSymbolId(cur);
						default:
					}
					break;
				default:
					break;
			}
		}

		var owner:Null<String> = switch body.valueType(cur) {
			case Obj(name): name;
			default: null;
		};
		if (owner == null)
			return false;
		var methodRes = resolutionTable();
		var objMap = objectsMap();
		var ownerSymId = body.valueSymbolId(cur);
		var ownerObject = !ownerSymId.isNone() ? methodRes.objectById(ownerSymId) : objMap.get(owner);
		if (ownerObject == null || ownerObject.isValue)
			return false;

		var targetName:Null<String>;
		var isExact = false;
		if (exactClass != null) {
			var exactObject = !exactSymId.isNone() ? methodRes.objectById(exactSymId) : objMap.get(exactClass);
			if (exactObject == null || exactObject.isValue)
				return false;
			if (reader != null)
				reader.read(factBase + EXACT_TARGET, exactClass + "\u0001" + methodName);
			targetName = !exactSymId.isNone() ? methodRes.findById(exactSymId, methodName)
				: methodRes.find(exactClass, methodName);
			isExact = true;
		} else {
			if (reader != null)
				reader.read(factBase + UNIQUE_TARGET, owner + "\u0001" + methodName);
			targetName = !isDispatchEntry && !ownerSymId.isNone()
				? methodRes.uniqueImplementationReadOnlyById(ownerSymId, body.symbol(row))
				: methodRes.uniqueImplementationReadOnly(owner, methodName);
		}
		if (targetName == null)
			return false;

		var names = functions;
		var targetFn = names == null ? null : names.find(targetName);
		if (targetFn == null)
			return false;

		var count = body.operandCount(row);
		if (targetFn.arguments.length != count)
			return false;
		if (!isCompatibleType(body.valueType(cur), targetFn.arguments[0].type))
			return false;
		for (index in 1...count)
			if (!isCompatibleType(body.valueType(body.operand(row, index)), targetFn.arguments[index].type))
				return false;
		if (!IrTypeIdentity.same(body.valueType(body.output(row)), IrTypeTools.valueType(targetFn.result)))
			return false;

		out.targetSymbol = targetFn.symbol.id;
		out.receiver = cur;
		out.nonNullFromDef = nonNullFromDef;
		out.originalMethodCall = isMethodCall && (cur:Int) == (rawReceiver:Int);
		out.isExact = isExact;
		out.isInterfaceConcrete = isDispatchEntry || unwrappedVirtual;
		return true;
	}

	/** Zero-allocation equivalent of `IrVerifier.compatibleType` for call operand verification. */
	function isCompatibleType(actual:IrType, expected:IrType):Bool {
		if (IrTypeIdentity.same(actual, expected))
			return true;
		return switch [actual, expected] {
			case [Obj(actualName), Obj(expectedName)]:
				var cur:Null<String> = actualName;
				var depth = 0;
				var objMap = objectsMap();
				while (cur != null && depth++ < 64) {
					if (cur == expectedName)
						return true;
					var obj = objMap.get(cur);
					cur = obj == null ? null : obj.base;
				}
				false;
			case [Virtual(actualName), Virtual(expectedName)]:
				interfaceExtends(actualName, expectedName, 0);
			case [Array(actualEl), Array(expectedEl)]:
				switch expectedEl {
					case Dyn: isReference(actualEl) || isEnumTag(actualEl);
					default: IrTypeIdentity.same(actualEl, expectedEl);
				};
			case [_, Dyn]:
				isReference(actual);
			default:
				false;
		};
	}

	function interfaceExtends(actual:String, expected:String, depth:Int):Bool {
		if (actual == expected)
			return true;
		if (depth > 32)
			return false;
		var decl = interfacesMap().get(actual);
		if (decl == null)
			return false;
		for (base in decl.bases)
			if (interfaceExtends(base, expected, depth + 1))
				return true;
		return false;
	}

	static inline function isReference(type:IrType):Bool
		return switch type {
			case Bytes, RawPtr, ManagedBytes, Dyn, Nullable(_), Obj(_), Enum(_), Abstract(_), Virtual(_), Array(_),
				Iterator(_), Function(_, _): true;
			default: false;
		};

	static inline function isEnumTag(type:IrType):Bool
		return switch type {
			case EnumTag(_): true;
			default: false;
		};

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Devirtualization asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = devirtMonomorphic + devirtExact + devirtInterfaceConcrete;
			Sys.stderr()
				.writeString('IR_DEVIRT monomorphic=$devirtMonomorphic exact=$devirtExact interface_concrete=$devirtInterfaceConcrete total=$total checks_inserted=$checksInserted checks_elided=$checksElided functions=$rewrittenFunctions\n');
		}
		return functions;
	}
}

private class DevirtScratch {
	public static inline final FLAG_NON_NULL = 1;
	public static inline final FLAG_ORIG_METHOD = 2;
	public static inline final FLAG_EXACT = 4;
	public static inline final FLAG_INTERFACE = 8;

	public var targetSymbol = 0;
	public var receiver:IrValueId = IrValueId.of(-1);
	public var nonNullFromDef = false;
	public var originalMethodCall = false;
	public var isExact = false;
	public var isInterfaceConcrete = false;

	public final blocks:Array<Int> = [];
	public final rows:Array<Int> = [];
	public final receivers:Array<Int> = [];
	public final targetSymbols:Array<Int> = [];
	public final flags:Array<Int> = [];
	public var count = 0;

	public function new() {}

	public inline function clear():Void
		count = 0;

	public inline function push(block:Int, row:Int):Void {
		var i = count++;
		var f = (nonNullFromDef ? FLAG_NON_NULL : 0) | (originalMethodCall ? FLAG_ORIG_METHOD : 0)
			| (isExact ? FLAG_EXACT : 0) | (isInterfaceConcrete ? FLAG_INTERFACE : 0);
		if (i < blocks.length) {
			blocks[i] = block;
			rows[i] = row;
			receivers[i] = receiver;
			targetSymbols[i] = targetSymbol;
			flags[i] = f;
		} else {
			blocks.push(block);
			rows.push(row);
			receivers.push(receiver);
			targetSymbols.push(targetSymbol);
			flags.push(f);
		}
	}
}
