package compiler.ir.passes.objects;

import compiler.core.ErrorStream;
import std.process.Environment;
import std.text.StringBuilder;
import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProgramIndex.IrImplementors;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrReceiverCheck;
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
 * A receiver's exact class comes from `IrExactValues`: an object made here (`NewObject`), an `ExactCast`, under views
 * (`Upcast`, `ToVirtual`), or a web of phis merging only such objects of one class, loops included. A web of views (an
 * interface or base-class phi) is given a phi of the records (`IrExactValues.materializeRecord`), which the direct call
 * takes, so the call is inlined and the records then go to SRoA as any phi of records does.
 *
 * Soundness rules:
 * - Skipped under `livePatching`, where a live reload may introduce new subclasses or overrides.
 * - Value-object `MethodCall`s are left untouched so value-lane / Wasm ABI passes see their expected form.
 * - Null-receiver semantics are preserved: a `$receiver:check` is emitted before any devirtualized call whose
 *   receiver is not provably non-null (`IrExactValues.isNonNull`, or `IrNonNullFacts`). A phi that may be null is exact
 *   only when it already is a record; one that merges another class or an unknown value is not exact.
 * - Exact `IrVerifier` call signature compatibility (`isCompatibleType` on all operands, `same` on result) is
 *   verified before rewriting without heap allocations.
 * - Warm builds (`stageMemos != null`) record exact hierarchy and target-signature facts via `IrFactReader` so
 *   adding or removing subclasses/overrides cleanly invalidates affected callers.
 */
class IrDevirtualization extends IrFunctionPass {
	public static inline final STAGE = "devirtualization";

	static inline final EXACT_TARGET = 0;
	static inline final UNIQUE_TARGET = 1;
	static inline final METHOD_RECEIVER = 2;
	static inline final INTERFACE_UNIQUE_TARGET = 3;

	@:processWide("per-thread scratch for parallel IrDevirtualization")
	static final threadScratch = new std.thread.ThreadLocal<Null<DevirtScratch>>();

	static function workerScratch():DevirtScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new DevirtScratch();
			threadScratch.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached devirtualization scratch between builds. */
	public static function releaseThreadScratch():Void
		threadScratch.value = null;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var stats = Environment.variable("HAXEON_IR_DEVIRT_STATS");
		var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
		return new IrDevirtualization(IrProgramIndex.of(program), context.passScratch, context.stageMemos,
			true, statsEnabled, program);
	}

	/** Runs devirtualization on `program` in place (for standalone tests). */
	public static function runProgram(program:IrProgram, ?scratch:IrPassScratch):IrProgram {
		var passScratch = scratch == null ? new IrPassScratch() : scratch;
		var pass = new IrDevirtualization(IrProgramIndex.of(program), passScratch, null, false, false, program);
		program.functions = IrFunctionStages.apply(STAGE, pass, program.functions);
		return program;
	}

	public static inline function mayHaveBodyCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.MethodCall) || body.mayContain(IrOpcode.Call);

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.MethodCall) || fn.mayContain(IrOpcode.Call);

	final programIndex:IrProgramIndex;
	var objectsCache:Null<IrObjectTable> = null;
	var interfacesCache:Null<Map<String, IrInterface>> = null;
	var resolutionCache:Null<IrMethodResolution> = null;
	var preparedImplementors:Null<IrImplementors> = null;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final receiverCheckSymbol:Int;
	final program:Null<IrProgram>;

	var functions:Null<IrFunctionIndex> = null;
	var hasForeignInterfaceMethod = false;
	var devirtMonomorphic = 0;
	var devirtExact = 0;
	var devirtInterfaceConcrete = 0;
	var devirtInterfaceMonomorphic = 0;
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

	inline function objectsMap():IrObjectTable {
		var known = objectsCache;
		if (known == null)
			objectsCache = known = IrObjectTable.ofIndex(programIndex);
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
		preparedImplementors = programIndex.implementors();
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

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		this.functions = names;
		hasForeignInterfaceMethod = false;
		var p = program;
		if (p != null) {
			for (native in p.natives) {
				if (native.name == IrInterfaceDispatch.METHOD) {
					hasForeignInterfaceMethod = true;
					break;
				}
			}
		}
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program;
		var sameT = p != null && stage.sameTables(p);
		return !signaturesChanged && sameT;
	}

	override public function factObjects():Null<IrObjectTable>
		return memos == null ? null : objectsMap();

	/** Whether a function takes a class as its receiver is read off the class. A call's target is read off more: the classes that extend it and the function it names. */
	override public function readsObjectsAlone(kind:Int):Bool
		return kind == METHOD_RECEIVER;

	override public function fact(kind:Int, key:String):Int {
		var stageMemos = memos;
		if (stageMemos == null)
			return 0;
		var parts = key.splitOnce("\u0001");
		if (parts == null)
			return 0;
		var owner = parts.before, name = parts.after;
		if (kind == METHOD_RECEIVER) {
			var object = objectsMap().get(owner);
			if (object == null || object.isValue)
				return 0;
			return IrObjectTable.hasReceiver(object, name) ? 1 : 0;
		}
		if (kind == INTERFACE_UNIQUE_TARGET) {
			if (hasForeignInterfaceMethod)
				return stageMemos.stageFacts.intern("");
			var resolved = uniqueInterfaceImplementation(owner, name);
			if (resolved == null)
				return stageMemos.stageFacts.intern("");
			return stageMemos.stageFacts.intern(resolved.className + ":" + targetFactText(resolved.targetName));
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
		var buf = new StringBuilder();
		buf.append(targetName);
		buf.appendChar("(".code);
		for (index in 0...fn.arguments.length) {
			if (index > 0)
				buf.appendChar(",".code);
			IrTypeIdentity.write(buf, fn.arguments[index].type);
		}
		buf.append(")->");
		IrTypeIdentity.write(buf, fn.result);
		return buf.toString();
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var source = fn.encodedBody();
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var edited = transformBody(source, null, localScratch, reader, 0);
		return edited == null ? fn : IrFunction.ofOwnedBody(edited, fn);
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
		var exact = IrExactValues.worker().reset(source);

		// Zero-copy read-only scan: collects all devirtualizable calls into flat scratch arrays and records facts.
		var needsNonNullAnalysis = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (resolveCall(source, exact, row, recordFacts ? reader : null, factBase, devirt)) {
					devirt.push(block, row);
					if (!devirt.nonNullFromDef && devirt.originalMethodCall)
						needsNonNullAnalysis = true;
				}
				row = source.nextRow(row);
			}
		}
		var count = devirt.count;
		if (count == 0) {
			exact.release();
			return null;
		}

		var edited:IrBody;
		if (existingEdited != null) {
			edited = existingEdited;
		} else {
			edited = source.forEditing(localScratch.bodyBuilder);
			// If thawing compacted row indices, re-collect row indices against `edited`.
			if (edited != source && source.edited) {
				devirt.clear();
				needsNonNullAnalysis = false;
				exact.reset(edited);
				for (block in 0...edited.blockCount()) {
					var row = edited.firstRow(block);
					while (row >= 0) {
						if (resolveCall(edited, exact, row, null, factBase, devirt)) {
							devirt.push(block, row);
							if (!devirt.nonNullFromDef && devirt.originalMethodCall)
								needsNonNullAnalysis = true;
						}
						row = edited.nextRow(row);
					}
				}
				count = devirt.count;
				if (count == 0) {
					exact.release();
					return null;
				}
			}
		}
		// A receiver given a record phi (`FLAG_MATERIALIZE`) gets it written into `edited`: the facts move there, solved again
		// as asked (a thaw that did not compact keeps value ids and rows).
		if (edited != source && !source.edited)
			exact.reset(edited);
		var before = edited.edits;

		var proven:Null<compiler.ir.IrPassScratch.IrValueMarks> = null;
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
		var dynType = -1;
		for (i in 0...count) {
			var block = devirt.blocks[i];
			var row = devirt.rows[i];
			var recv = IrValueId.of(devirt.receivers[i]);
			var flags = devirt.flags[i];
			var nonNullFromDef = (flags & DevirtScratch.FLAG_NON_NULL) != 0;
			var origMethod = (flags & DevirtScratch.FLAG_ORIG_METHOD) != 0;
			if ((flags & DevirtScratch.FLAG_MATERIALIZE) != 0)
				recv = exact.materializeRecord(recv);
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
			if ((flags & DevirtScratch.FLAG_CAST_RECEIVER) != 0) {
				var castClass = devirt.castClassNames[i];
				if (castClass != null) {
					var pos = edited.position(row);
					if (dynType < 0)
						dynType = edited.typeId(Dyn);
					var dynVal = edited.newValue("$devirt-dyn", dynType);
					edited.beginRow();
					edited.pushOperand(recv);
					var toDynRow = edited.endRow(IrOpcode.ToDyn, dynVal, 0, pos);
					edited.linkBefore(block, row, toDynRow);
					var castVal = edited.newValue("$devirt-cast", edited.typeId(Obj(SymbolTable.intern(castClass))));
					edited.beginRow();
					edited.pushOperand(dynVal);
					var castRow = edited.endRow(IrOpcode.SafeCast, castVal, IrBuilder.PROVEN_CAST, pos);
					edited.linkBefore(block, row, castRow);
					recv = castVal;
				}
			}
			if ((recv:Int) != (edited.operand(row, 0):Int))
				edited.setOperand(row, 0, recv);
			if (statsEnabled) {
				if ((flags & DevirtScratch.FLAG_CAST_RECEIVER) != 0)
					devirtInterfaceMonomorphic++;
				else if ((flags & DevirtScratch.FLAG_INTERFACE) != 0)
					devirtInterfaceConcrete++;
				else if ((flags & DevirtScratch.FLAG_EXACT) != 0)
					devirtExact++;
				else
					devirtMonomorphic++;
			}
		}

		// Commit call targets after inserting receiver checks and casts. An earlier check-free call
		// would otherwise detach a shared body at exact size before a later insertion grows it.
		for (i in 0...count)
			edited.setOperation(devirt.rows[i], IrOpcode.Call, devirt.targetSymbols[i]);

		exact.release();
		if (needsNonNullAnalysis)
			localScratch.releaseLargeBuffers();
		if (edited.edits == before)
			return null;
		if (statsEnabled)
			rewrittenFunctions++;
		return edited;
	}

	function resolveCall(body:IrBody, exact:IrExactValues, row:Int, reader:Null<IrFactReader>, factBase:Int,
			out:DevirtScratch):Bool {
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

		// The exact class of the receiver, through views, exact casts and phi webs (`IrExactValues`); else the sharpest static
		// type under its views (`Upcast`, `ToVirtual`).
		var rawReceiver = body.operand(row, 0);
		var exactType = exact.exactType(rawReceiver);
		var exactClass:Null<String> = null;
		var exactSymId:SymbolId = compiler.core.Symbol.SymbolId.NONE;
		var nonNullFromDef = false;
		var materialize = false;
		var cur = rawReceiver;
		if (exactType >= 0) {
			var record = exact.record(rawReceiver);
			nonNullFromDef = exact.isNonNull(rawReceiver);
			// A web of views has a record only once one is made, which needs every input non-null.
			if (record.exists() || nonNullFromDef) {
				exactSymId = exact.exactClass(rawReceiver);
				exactClass = exactSymId.name();
				materialize = !record.exists();
				if (record.exists())
					cur = record;
			} else {
				nonNullFromDef = false;
			}
		}
		var unwrappedVirtual = false;
		if (exactClass == null) {
			var hops = 0;
			while (hops++ < 16) {
				var def = body.definingRow(cur);
				if (def < 0)
					break;
				var opcode = body.opcode(def);
				if (opcode != IrOpcode.Upcast && opcode != IrOpcode.ToVirtual)
					break;
				unwrappedVirtual = unwrappedVirtual || opcode == IrOpcode.ToVirtual;
				cur = body.operand(def, 0);
			}
		} else {
			unwrappedVirtual = switch body.valueType(rawReceiver) {
				case Virtual(_): true;
				default: false;
			};
		}

		var receiverType = materialize ? IrTypeIds.type(exactType) : body.valueType(cur);
		var owner:Null<String> = switch receiverType {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};
		var targetName:Null<String>;
		var castClass:Null<String> = null;
		var isExact = false;
		if (owner == null) {
			if (!isDispatchEntry || hasForeignInterfaceMethod)
				return false;
			var interfaceName:Null<String> = switch receiverType {
				case Virtual(nameSym): var name = nameSym.name();
					name;
				default: null;
			};
			if (interfaceName == null)
				return false;
			if (reader != null)
				reader.read(factBase + INTERFACE_UNIQUE_TARGET, interfaceName + "\u0001" + methodName);
			var resolved = uniqueInterfaceImplementation(interfaceName, methodName);
			if (resolved == null)
				return false;
			castClass = resolved.className;
			targetName = resolved.targetName;
			receiverType = Obj(SymbolTable.intern(castClass));
		} else {
			var methodRes = resolutionTable();
			var objMap = objectsMap();
			var ownerSymId = materialize ? exactSymId : body.valueSymbolId(cur);
			var ownerObject = !ownerSymId.isNone() ? methodRes.objectById(ownerSymId) : objMap.get(owner);
			if (ownerObject == null || ownerObject.isValue)
				return false;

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
		if (!isCompatibleType(receiverType, targetFn.arguments[0].type))
			return false;
		for (index in 1...count)
			if (!isCompatibleType(body.valueType(body.operand(row, index)), targetFn.arguments[index].type))
				return false;
		if (!IrTypeIdentity.same(body.valueType(body.output(row)), IrTypeTools.valueType(targetFn.result)))
			return false;

		out.targetSymbol = targetFn.symbol.id;
		out.receiver = materialize ? rawReceiver : cur;
		out.nonNullFromDef = nonNullFromDef;
		out.originalMethodCall = isMethodCall && !materialize && (cur:Int) == (rawReceiver:Int);
		out.isExact = isExact;
		out.isInterfaceConcrete = isDispatchEntry || unwrappedVirtual;
		out.materialize = materialize;
		out.castClassName = castClass;
		return true;
	}

	/**
	 * Closed-world monomorphic interface resolution: returns the sole concrete implementation `(className, targetName)`
	 * when every non-value class implementing `interfaceName` resolves `methodName` to the exact same function under a
	 * common base class, and no value-interface box implements `interfaceName`.
	 */
	function uniqueInterfaceImplementation(interfaceName:String,
			methodName:String):Null<{
				className:String,
				targetName:String
			}> {
		var implementors = (preparedImplementors ?? programIndex.implementors()).get(interfaceName);
		if (implementors.length == 0)
			return null;
		var methodRes = resolutionTable();
		var uniqueImpl:Null<String> = null;
		var uniqueClass:Null<String> = null;
		for (cand in implementors) {
			if (cand.isValue)
				continue;
			if (cand.boxedValue != null)
				return null;
			var impl = methodRes.find(cand.name, methodName);
			if (impl == null)
				return null;
			if (uniqueImpl == null) {
				uniqueImpl = impl;
				uniqueClass = cand.name;
			} else if (impl != uniqueImpl) {
				return null;
			} else if (uniqueClass != null && cand.name != uniqueClass) {
				if (isSubclass(cand.name, uniqueClass)) {
					// `uniqueClass` already covers `cand.name`.
				} else if (isSubclass(uniqueClass, cand.name)) {
					uniqueClass = cand.name;
				} else {
					return null;
				}
			}
		}
		if (uniqueImpl == null || uniqueClass == null)
			return null;
		return {className: uniqueClass, targetName: uniqueImpl};
	}

	function isSubclass(child:String, ancestor:String):Bool {
		var cur:Null<String> = child;
		var depth = 0;
		var objMap = objectsMap();
		while (cur != null && depth++ < 64) {
			if (cur == ancestor)
				return true;
			var obj = objMap.get(cur);
			cur = obj == null ? null : obj.base;
		}
		return false;
	}

	/** Zero-allocation equivalent of `IrVerifier.compatibleType` for call operand verification. */
	function isCompatibleType(actual:IrType, expected:IrType):Bool {
		if (IrTypeIdentity.same(actual, expected))
			return true;
		return switch [actual, expected] {
			case [Obj(actualNameSym), Obj(expectedNameSym)]: var actualName = actualNameSym.name();
				var expectedName = expectedNameSym.name();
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
			case [Virtual(actualNameSym), Virtual(expectedNameSym)]: var actualName = actualNameSym.name();
				var expectedName = expectedNameSym.name();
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
			var total = devirtMonomorphic + devirtExact + devirtInterfaceConcrete + devirtInterfaceMonomorphic;
			ErrorStream.write('IR_DEVIRT monomorphic=$devirtMonomorphic exact=$devirtExact interface_concrete=$devirtInterfaceConcrete interface_monomorphic=$devirtInterfaceMonomorphic total=$total checks_inserted=$checksInserted checks_elided=$checksElided functions=$rewrittenFunctions\n');
		}
		return functions;
	}
}

private class DevirtScratch {
	public static inline final FLAG_NON_NULL = 1;
	public static inline final FLAG_ORIG_METHOD = 2;
	public static inline final FLAG_EXACT = 4;
	public static inline final FLAG_INTERFACE = 8;

	/** The receiver is a web of views of exact records: the call is given a phi of the records (`materializeRecord`). */
	public static inline final FLAG_MATERIALIZE = 16;

	/** Closed-world monomorphic interface receiver: cast `Virtual(I)` to `Obj(castClassName)` via `ToDyn` + `SafeCast`. */
	public static inline final FLAG_CAST_RECEIVER = 32;

	public var targetSymbol = 0;
	public var receiver:IrValueId = IrValueId.of(-1);
	public var nonNullFromDef = false;
	public var originalMethodCall = false;
	public var isExact = false;
	public var isInterfaceConcrete = false;
	public var materialize = false;
	public var castClassName:Null<String> = null;

	public final blocks:Array<Int> = [];
	public final rows:Array<Int> = [];
	public final receivers:Array<Int> = [];
	public final targetSymbols:Array<Int> = [];
	public final flags:Array<Int> = [];
	public final castClassNames:Array<Null<String>> = [];
	public var count = 0;

	public function new() {}

	public inline function clear():Void
		count = 0;

	public inline function push(block:Int, row:Int):Void {
		var i = count++;
		var f = (nonNullFromDef ? FLAG_NON_NULL : 0) | (originalMethodCall ? FLAG_ORIG_METHOD : 0)
			| (isExact ? FLAG_EXACT : 0) | (isInterfaceConcrete ? FLAG_INTERFACE : 0)
			| (materialize ? FLAG_MATERIALIZE : 0) | (castClassName != null ? FLAG_CAST_RECEIVER : 0);
		if (i < blocks.length) {
			blocks[i] = block;
			rows[i] = row;
			receivers[i] = receiver;
			targetSymbols[i] = targetSymbol;
			flags[i] = f;
			castClassNames[i] = castClassName;
		} else {
			blocks.push(block);
			rows.push(row);
			receivers.push(receiver);
			targetSymbols.push(targetSymbol);
			flags.push(f);
			castClassNames.push(castClassName);
		}
	}
}
