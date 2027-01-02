package compiler.ir.passes.objects;

import compiler.ir.IrTypeTools;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.IrFunction;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.Ir;
import compiler.ir.Ir.IrObjectTools;

/**
 * A class's method table maps each method name to one slot, and every call through the slot passes its arguments and takes
 * its result in one physical signature: the lowered signature of the slot's topmost declaration. An override can lower to
 * another one when it specializes a generic base: `connector(name:Int):Int` over `connector(name:T):T`, whose `T` erases to
 * `Dyn`. Calling such an override through the slot handed it a box where it expected an Int, and took its Int back as a
 * box.
 *
 * The slot of such an override gets a bridge with the slot's signature, which converts the arguments, calls the override
 * directly and converts its result back. A virtual call made with the override's own types, through a receiver of its
 * class or below, goes through a call adapter that converts to and from the slot's signature around the virtual call.
 * Direct calls of the override keep its own signature.
 */
class IrOverrideBridges extends IrFunctionPass {
	public static inline final BRIDGE_PREFIX = "$override-bridge:";
	public static inline final CALL_PREFIX = "$override-call:";

	/**
	 * The facts a rewrite reads: whether any slot needs a bridge (no call changes when none does), and, per receiver class and
	 * method a virtual call names, the signature of the slot it calls through, keyed `receiver\nmethod`: 0 for no slot, else the
	 * number of the signature's text. A function is rewritten again only when one of those it read changes.
	 */
	static inline final BRIDGED = 0;

	static inline final SLOT = 1;

	/** The one helper a rewrite asks for: the call adapter of `Function([receiver].concat(arguments), result)` and a method. */
	static inline final CALL_ADAPTER = 0;

	/** The objects, with the slots of the bridged overrides pointing at their bridges after `prepare`. */
	public var objects(default, null):Array<IrObject>;

	var byName:IrObjectTable = IrObjectTable.of([]);
	var index:Null<IrFunctionIndex> = null;
	var currentRunNumber = 0;
	var currentRunSince = 0;
	var currentRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;
	var bridges:Array<IrFunction> = [];
	var rewrittenByName:IrObjectTable = IrObjectTable.of([]);
	var adapters = new SymbolMap<IrFunction>();

	final declarations:IrProgramIndex;

	final builder:Null<IrBodyBuilder>;
	final stageMemos:Null<IrStageMemos>;

	public function new(declarations:IrProgramIndex, ?builder:IrBodyBuilder, ?stageMemos:IrStageMemos) {
		this.declarations = declarations;
		this.builder = builder;
		this.stageMemos = stageMemos;
		objects = declarations.objects();
	}

	function signatureOf(object:Null<IrObject>, method:String):Null<IrFunction> {
		var root:Null<IrFunction> = null, current:Null<IrObject> = object, functions = index;
		while (current != null && functions != null) {
			for (entry in current.methods)
				if (entry.name == method) {
					var fn = functions.getSymbol(entry.functionName);
					if (fn != null)
						root = fn;
				}
			current = current.base == null ? null : byName.get(current.base);
		}
		return root;
	}

	override public function hasSummary():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	// `finishAppended` says what is added, so a run hands its baseline on uncopied although rewrites make requests.
	override public function finishAppends():Bool
		return true;

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.MethodCall];

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool {
		var sameEmpty = stage.sameFlag(bridges.length == 0);
		return bridges.length == 0 && sameEmpty;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		currentRunNumber = run.number;
		currentRunSince = run.since;
		currentRunChanged = run.changed;
		prepare(functions, summaries, names);
		currentRunChanged = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var memos = stageMemos,
			cache = memos != null ? memos.overrideBridgesCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& IrWalkTables.sameObjectList(cache.objectsIn, objects)) {
			var prevFns = cache.functionsIn, curLen = functions.length, prevLen = prevFns.length;
			if (curLen == prevLen) {
				var ok = true, dirty:Null<Array<Int>> = null;
				var fastChanged = (currentRunSince != 0
					&& cache.preparedRun == currentRunSince) ? currentRunChanged : null;
				var scanCount = fastChanged != null ? fastChanged.length : curLen;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					var fn = functions[i], prev = prevFns[i];
					if (fn != prev) {
						if (fn.symbol.functionKey() != prev.symbol.functionKey()
							|| (cache.methodNames.exists(fn.symbol.symbolId())
							&& !IrWalkTables.sameSignature(fn, prev))) {
							ok = false;
							break;
						}
						if (dirty == null)
							dirty = [];
						dirty.push(i);
					}
				}
				if (ok) {
					memos.overrideBridgesCache.changeInPlace();
					if (dirty != null)
						for (idx in dirty)
							prevFns[idx] = functions[idx];
					cache.preparedRun = currentRunNumber;
					index = names;
					byName = cache.byName;
					bridges = cache.bridges;
					if (bridges.length > 0) {
						rewrittenByName = cache.rewrittenByName;
						objects = cache.objectsOut;
					}
					return;
				}
			} else if (curLen > prevLen ? curLen - prevLen <= 32 : prevLen - curLen <= 32) {
				var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
				while (prefixLen < minLen
					&& functions[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
					.symbol.functionKey())
					suffixLen++;
				var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= 32 && midPrev <= 32) {
					var ok = true, methodNames = cache.methodNames;
					for (i in 0...prefixLen) {
						var fn = functions[i], prev = prevFns[i];
						if (fn != prev && methodNames.exists(fn.symbol.symbolId())
							&& !IrWalkTables.sameSignature(fn, prev)) {
							ok = false;
							break;
						}
					}
					var shift = prevLen - curLen;
					if (ok)
						for (i in (curLen - suffixLen)...curLen) {
							var fn = functions[i], prev = prevFns[i + shift];
							if (fn != prev && methodNames.exists(fn.symbol.symbolId())
								&& !IrWalkTables.sameSignature(fn, prev)) {
								ok = false;
								break;
							}
						}
					if (ok) {
						var midPrevByKey = new Map<Int, Int>(), matchedPrev = new Map<Int, Bool>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevByKey.set(prevFns[old].symbol.functionKey(), old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevByKey.get(fn.symbol.functionKey());
							if (old != null) {
								matchedPrev.set(old, true);
								if (fn != prevFns[old] && methodNames.exists(fn.symbol.symbolId())
									&& !IrWalkTables.sameSignature(fn, prevFns[old])) {
									ok = false;
									break;
								}
							} else if (methodNames.exists(fn.symbol.symbolId())) {
								ok = false;
								break;
							}
						}
						if (ok)
							for (old in prefixLen...prefixLen + midPrev)
								if (!matchedPrev.exists(old) && methodNames.exists(prevFns[old].symbol.symbolId())) {
									ok = false;
									break;
								}
					}
					if (ok) {
						memos.overrideBridgesCache.changeInPlace();
						if (midCur == 1 && midPrev == 0) {
							prevFns.insert(prefixLen, functions[prefixLen]);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else if (midCur == 0 && midPrev == 1) {
							prevFns.splice(prefixLen, 1);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else
							cache.functionsIn = functions.copy();
						cache.preparedRun = currentRunNumber;
						index = names;
						byName = cache.byName;
						bridges = cache.bridges;
						if (bridges.length > 0) {
							rewrittenByName = cache.rewrittenByName;
							objects = cache.objectsOut;
						}
						return;
					}
				}
			}
		}
		var inputObjects = memos != null && !memos.checks ? objects.copy() : null;
		byName = IrObjectTable.ofIndex(declarations);
		var functionIndex = names, bridged:Map<String, Bool> = [];
		index = functionIndex;
		var rewritten = [for (object in objects) {
			var base = object.base;
			if (base == null || object.methods.length == 0) object;
			else {
				var changed = false, methods = [for (entry in object.methods) {
					var implName = entry.functionName.name;
					var implementation = functionIndex.get(implName),
						root = signatureOf(byName.get(base), entry.name);
					if (implementation == null || root == null) entry;
					else if (sameSignature(implementation, root)) entry;
					else {
						var name = BRIDGE_PREFIX + implementation.name;
						if (!bridged.exists(name)) {
							bridged.set(name, true);
							bridges.push(bridge(name, implementation, root, byName));
						}
						changed = true;
						{
							name: entry.name, functionName: compiler.ir.IrSymbol.of(name)
						};
					}
				}];
				changed ? IrObjectTools.withMethods(object, methods) : object;
			}
		}];
		if (bridges.length > 0) {
			rewrittenByName = IrObjectTable.ofIndex(IrProgramIndex.ofTables(rewritten));
			objects = rewritten;
		}
		if (memos != null && !memos.checks && inputObjects != null) {
			var methodNames = new SymbolMap<Bool>();
			for (object in inputObjects)
				for (entry in object.methods)
					methodNames.set(entry.functionName.symbolId(), true);
			memos.overrideBridgesCache.set({
				preparedRun: currentRunNumber,
				objectsIn: inputObjects,
				functionsIn: compiler.ir.pipeline.IrFunctionStages.copyWithHeadroom(functions),
				methodNames: methodNames,
				byName: byName,
				bridges: bridges,
				objectsOut: objects,
				rewrittenByName: rewrittenByName
			});
		}
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == BRIDGED)
			return bridges.length == 0 ? 0 : 1;
		var parts = key.split("\n"),
			slot = signatureOf(byName.get(parts[0]), parts[1]);
		if (slot == null)
			return 0;
		var memos = stageMemos;
		// Without a session no value is compared with an earlier one.
		if (memos == null)
			return 1;
		// What a call and its adapter take from the slot: everything of its signature but the receiver.
		return memos.stageFacts
			.intern(IrTypeIdentity.listText([for (index in 1...slot.arguments.length) slot.arguments[index].type])
			+ ":" + IrTypeIdentity.text(slot.result));
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (reader.read(BRIDGED, "") == 0)
			return fn;
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (adapterOf(source, row, reader) != null)
					found = true;
				row = source.nextRow(row);
			}
		}
		if (!found)
			return fn;
		var edit = IrBodyEdit.open(source, builder), body = edit.acquire(builder);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var adapter = adapterOf(body, row, reader);
				if (adapter != null)
					body.setOperation(row, IrOpcode.Call, IrSymbol.of(adapter).id);
				row = body.nextRow(row);
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	function slotSignature(receiver:IrType, method:String):Null<IrFunction>
		return switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				signatureOf(byName.get(name), method);
			default: null;
		};

	/**
	 * The call adapter a virtual call in `row` goes through, asked for where it is met: one made with other types than its
	 * slot's; null for any other row.
	 */
	function adapterOf(body:IrBody, row:Int, reader:IrFactReader):Null<String> {
		if (body.opcode(row) != IrOpcode.MethodCall)
			return null;
		var receiver = body.valueType(body.operand(row, 0)), method = body.symbol(row).name;
		switch receiver {
			case Obj(nameSym):
				reader.read(SLOT, nameSym.name() + "\n" + method);
			default:
		}
		var slot = slotSignature(receiver, method);
		if (slot == null)
			return null;
		var argumentTypes = [for (index in 1...body.operandCount(row)) body.valueType(body.operand(row, index))],
			output = body.valueType(body.output(row));
		if (callMatches(slot, argumentTypes, output))
			return null;
		reader.request(CALL_ADAPTER, Function([receiver].concat(argumentTypes), output), method);
		return callAdapterName(receiver, method, argumentTypes, output);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		var method = name;
		if (method == null)
			return;
		switch type {
			case Function(parameters, result):
				var receiver = parameters[0],
					argumentTypes = parameters.slice(1),
					adapter = callAdapterName(receiver, method, argumentTypes, result),
					id = SymbolTable.intern(adapter),
					slot = slotSignature(receiver, method);
				if (slot != null && !adapters.exists(id))
					adapters.set(id,
						callAdapter(adapter, receiver, method, argumentTypes, result, slot, rewrittenByName));
			default:
		}
	}

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		if (bridges.length == 0)
			return [];
		var made = [for (adapter in adapters) adapter];
		made.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		for (bridge in bridges)
			made.push(bridge);
		return made;
	}

	/** One adapter per receiver class, method and caller signature. */
	static function callAdapterName(receiver:IrType, method:String, arguments:Array<IrType>, result:IrType):String {
		var signature = IrTypeIdentity.text(receiver) + ":" + IrTypeIdentity.listText(arguments) + ":"
			+ IrTypeIdentity.text(result);
		var digest = compiler.core.TextDigest.sha256(signature);
		return CALL_PREFIX + method + ":" + digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32));
	}

	static function sameSignature(implementation:IrFunction, root:IrFunction):Bool {
		if (implementation.arguments.length != root.arguments.length
			|| !IrTypeIdentity.same(implementation.result, root.result))
			return false;
		// The receiver is each declaration's own class; the slot's contract is the rest.
		for (index in 1...implementation.arguments.length)
			if (!IrTypeIdentity.same(implementation.arguments[index].type, root.arguments[index].type))
				return false;
		return true;
	}

	static function callMatches(slot:IrFunction, arguments:Array<IrType>, result:IrType):Bool {
		if (arguments.length + 1 != slot.arguments.length)
			return true; // not a call of this slot's contract; leave it to the verifier
		for (index in 0...arguments.length)
			if (!IrTypeIdentity.same(arguments[index], slot.arguments[index + 1].type))
				return false;
		return (switch result {
			case Void: true;
			default: false;
		}) || IrTypeIdentity.same(result, IrTypeTools.valueType(slot.result));
	}

	/** The slot entry for `implementation`: `root`'s signature, with `implementation`'s own receiver. */
	static function bridge(name:String, implementation:IrFunction, root:IrFunction,
			objects:IrObjectTable):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", implementation.arguments[0].type),
			arguments = [
				for (index in 1...root.arguments.length)
					builder.argument('argument$index', root.arguments[index].type)
			],
			adapted = [
				for (index in 0...arguments.length)
					IrGenericOwnerErasure.convert(builder, arguments[index], implementation.arguments[index + 1].type,
					objects)
			],
			result = builder.call(implementation.name, [receiver].concat(adapted), implementation.result);
		builder.returnValue(isVoid(root.result) ? builder.constVoid() : IrGenericOwnerErasure.convert(builder, result,
			root.result, objects));
		return builder.finish(name, root.result, Provider(implementation.arguments[0].type,
			ProviderOperations.detailed(ProviderOperation.OverrideBridge, implementation.name)));
	}

	/** A virtual call of `method` made with the caller's types, converted to and from the slot's signature. */
	static function callAdapter(name:String, receiverType:IrType, method:String, argumentTypes:Array<IrType>,
			resultType:IrType, slot:IrFunction,
			objects:IrObjectTable):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", receiverType),
			arguments = [
				for (index in 0...argumentTypes.length)
					builder.argument('argument${index + 1}', argumentTypes[index])
			],
			adapted = [
				for (index in 0...arguments.length)
					IrGenericOwnerErasure.convert(builder, arguments[index], slot.arguments[index + 1].type, objects)
			],
			result = builder.methodCall(receiver, method, adapted, slot.result);
		builder.returnValue(isVoid(resultType) ? builder.constVoid() : IrGenericOwnerErasure.convert(builder, result,
			resultType, objects));
		return builder.finish(name, resultType, Provider(receiverType,
			ProviderOperations.detailed(ProviderOperation.OverrideBridge, "call:" + method)));
	}

	static inline function isVoid(type:IrType):Bool
		return switch type {
			case Void: true;
			default: false;
		};
}
