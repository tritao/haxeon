package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;

private typedef EquatableEntry = {
	final typeName:String;
	final boxed:Bool;
	final trueBlock:Int;
	final directEqualityFn:Null<String>;
}

private typedef NonEquatableEntry = {
	final typeName:String;
	final boxed:Bool;
}

private typedef ParsedValueEqual = {
	final sourceBody:IrBody;
	final leftArg:Int;
	final rightArg:Int;
	final equatable:Array<EquatableEntry>;
	final nonEquatable:Array<NonEquatableEntry>;
	final throwMessage:Null<String>;
}

/**
 * O(1) table-driven Wasm GC lowering for `$value-dynamic-equal`.
 *
 * `IrValueDynamicDispatch` emits an IR hash-dispatch tree over every `Dynamic`-escaped value struct,
 * which grows linearly with struct count (and expands scalar field unpacks at every arm). On Wasm GC,
 * every object and value struct inherits `objectRootTypeIndex` with its collision-free module runtime
 * type ID at field 0. This emitter extracts the exact dispatch set from the lowered IR function and
 * emits `$value-dynamic-equal` as a constant-size binary search over a sorted passive `(typeId, tag)`
 * array plus a single `call_indirect` into a contiguous run of tiny `(anyref, anyref) -> i32` adapters,
 * handling both plain value structs and `$value-interface-box:` wrappers uniformly.
 */
class WasmGcValueEquality {
	public static inline final FUNCTION = "$value-dynamic-equal";

	static inline final BOX_PREFIX = "$value-interface-box:";
	static inline final TYPE_ID_HELPER = "$value-interface-object-type-id";
	static inline final EXACT_TEST_PREFIX = "$value-interface-type-test:exact:";
	static inline final UNBOX_PREFIX = "$value-interface-unbox:";
	static inline final SCALAR_ARGS_PREFIX = "$scalar-arguments:";
	static inline final OPTIONAL_SCALAR_PREFIX = "$optional-scalar:";
	static inline final NULLABLE_SCALAR_SPLIT_PREFIX = "$nullable-scalar:split:";
	static inline final WASM_SCALAR_FN_PREFIX = "$wasm:scalar-function:";
	static inline final TAG_LOOKUP_FUNCTION = "__haxeon_value_eq_tag";

	/**
	 * Attempts to define `$value-dynamic-equal` directly in `module` as an O(1) table-driven dispatcher.
	 * Returns `true` when `$value-dynamic-equal` was defined (so the generic IR lowering loop skips it),
	 * or `false` if `$value-dynamic-equal` is absent or does not match the expected structure.
	 */
	public static function tryDefine(module:WasmModule, plan:WasmGcTypePlan, gc:WasmGcContext,
			programFn:Null<IrFunction>, functions:Map<String, Int>, exceptionTag:Null<Int>,
			lowerThunk:(IrFunction, WasmFunctionType) -> WasmFunction):Bool {
		if (programFn == null || plan.objectRootTypeIndex < 0)
			return false;
		var fnIndex = functions.get(FUNCTION);
		if (fnIndex == null)
			return false;
		var dynamicEqualIndex = functions.get("__dynamic_equal");
		if (dynamicEqualIndex == null)
			return false;
		var parsed = parse(programFn);
		if (parsed == null)
			return false;
		return emit(module, plan, gc, functions, fnIndex, dynamicEqualIndex, exceptionTag, parsed, lowerThunk);
	}

	static function unwrapOriginalEqualityName(name:String):String {
		var current = name, changed = true;
		while (changed) {
			changed = false;
			if (StringTools.startsWith(current, WASM_SCALAR_FN_PREFIX)) {
				var rest = current.removePrefix(WASM_SCALAR_FN_PREFIX);
				var colon = rest.find(":");
				if (colon != null && rest.startIndex().isBefore(colon)) {
					current = rest.slice(rest.indexAfter(colon));
					changed = true;
				}
			} else if (StringTools.startsWith(current, NULLABLE_SCALAR_SPLIT_PREFIX)) {
				current = current.removePrefix(NULLABLE_SCALAR_SPLIT_PREFIX);
				changed = true;
			} else if (StringTools.startsWith(current, SCALAR_ARGS_PREFIX)) {
				current = current.removePrefix(SCALAR_ARGS_PREFIX);
				changed = true;
			} else if (StringTools.startsWith(current, OPTIONAL_SCALAR_PREFIX)) {
				current = current.removePrefix(OPTIONAL_SCALAR_PREFIX);
				changed = true;
			}
		}
		return current;
	}

	static function parse(fn:IrFunction):Null<ParsedValueEqual> {
		var body = fn.encodedBody();
		if (body.argumentCount() != 2 || !compiler.ir.IrTypeIds.type(body.result).match(Bool))
			return null;
		var leftArg:Int = body.argument(0), rightArg:Int = body.argument(1);
		if (!body.valueType(body.argument(0)).match(Dyn) || !body.valueType(body.argument(1)).match(Dyn))
			return null;

		var typeValueOf:Map<Int, String> = [],
			stringConstOf:Map<Int, String> = [],
			boolConstOf:Map<Int, Bool> = [],
			toDynSourceOf:Map<Int, Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						switch body.typeOperand(row) {
							case Obj(sym): typeValueOf.set(body.output(row), sym.name());
							default: return null;
						}
					case IrOpcode.ConstString:
						stringConstOf.set(body.output(row), body.string(row));
					case IrOpcode.ConstBool:
						boolConstOf.set(body.output(row), body.aux(row) != 0);
					case IrOpcode.ToDyn:
						toDynSourceOf.set(body.output(row), body.operand(row, 0));
					default:
				}
				row = body.nextRow(row);
			}
		}

		function exactTestInBlock(block:Int, targetArg:Int):Null<{
			typeName:String,
			boxed:Bool,
			outputId:Int
		}> {
			var found:Null<{typeName:String, boxed:Bool, outputId:Int}> = null;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (name == "__std_is_exact_type" && body.operandCount(row) == 2
						&& (body.operand(row, 0):Int) == targetArg) {
						var typeName = typeValueOf.get(body.operand(row, 1));
						if (typeName == null || found != null)
							return null;
						found = {typeName: typeName, boxed: false, outputId: body.output(row)};
					} else if (StringTools.startsWith(name, EXACT_TEST_PREFIX) && body.operandCount(row) == 1
						&& (body.operand(row, 0):Int) == targetArg) {
						var typeName = name.removePrefix(EXACT_TEST_PREFIX);
						if (found != null)
							return null;
						found = {typeName: typeName, boxed: true, outputId: body.output(row)};
					}
				}
				row = body.nextRow(row);
			}
			return found;
		}

		function isReturnFalseBlock(block:Int):Bool {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Return || body.operandCount(term) != 1)
				return false;
			return boolConstOf.get(body.operand(term, 0)) == false;
		}

		function throwMessageInBlock(block:Int):Null<String> {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Throw || body.operandCount(term) != 1)
				return null;
			var thrown:Int = body.operand(term, 0);
			var strVal = toDynSourceOf.get(thrown);
			return strVal == null ? stringConstOf.get(thrown) : stringConstOf.get(strVal);
		}

		function validateSelfContainedReturnBlock(block:Int):Null<{retCallName:Null<String>}> {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Return || body.operandCount(term) != 1)
				return null;
			var retVal:Int = body.operand(term, 0),
				retCallName:Null<String> = null,
				defined:Map<Int, Bool> = [leftArg => true, rightArg => true];
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.Phi)
					return null;
				for (i in 0...body.operandCount(row))
					if (!defined.exists(body.operand(row, i)))
						return null;
				var out = body.output(row);
				if (out.exists()) {
					defined.set(out, true);
					if (op == IrOpcode.Call && (out:Int) == retVal)
						retCallName = body.symbol(row).name;
				}
				row = body.nextRow(row);
			}
			return {retCallName: retCallName};
		}

		var equatable:Array<EquatableEntry> = [],
			nonEquatable:Array<NonEquatableEntry> = [],
			seenTypes:Map<String, Bool> = [],
			throwMessage:Null<String> = null,
			trueBlocks:Map<Int, Bool> = [];

		for (block in 0...body.blockCount()) {
			var leftTest = exactTestInBlock(block, leftArg);
			if (leftTest == null)
				continue;
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Branch
				|| (body.operand(term, 0):Int) != leftTest.outputId)
				return null;
			var matchedBlock = body.blockIndex(body.auxInt(term, 0));
			var rightTest = exactTestInBlock(matchedBlock, rightArg);
			if (rightTest == null || rightTest.typeName != leftTest.typeName || rightTest.boxed != leftTest.boxed)
				return null;
			var matchedTerm = body.terminatorRow(matchedBlock);
			if (matchedTerm < 0 || body.opcode(matchedTerm) != IrOpcode.Branch
				|| (body.operand(matchedTerm, 0):Int) != rightTest.outputId)
				return null;
			var trueBlock = body.blockIndex(body.auxInt(matchedTerm, 0)),
				falseBlock = body.blockIndex(body.auxInt(matchedTerm, 1));
			if (!isReturnFalseBlock(falseBlock))
				return null;
			trueBlocks.set(trueBlock, true);

			var msg = throwMessageInBlock(trueBlock);
			if (msg != null) {
				if (throwMessage != null && throwMessage != msg)
					return null;
				throwMessage = msg;
				if (!seenTypes.exists(leftTest.typeName)) {
					seenTypes.set(leftTest.typeName, true);
					nonEquatable.push({typeName: leftTest.typeName, boxed: leftTest.boxed});
				}
				continue;
			}

			var checked = validateSelfContainedReturnBlock(trueBlock);
			if (checked == null)
				return null;
			if (!seenTypes.exists(leftTest.typeName)) {
				seenTypes.set(leftTest.typeName, true);
				equatable.push({
					typeName: leftTest.typeName,
					boxed: leftTest.boxed,
					trueBlock: trueBlock,
					directEqualityFn: checked.retCallName == null ? null
						: unwrapOriginalEqualityName(checked.retCallName)
				});
			}
		}

		// Sanity check: every Call outside a recognized `trueBlock` must be a dispatch/test/fallback call.
		var sawFallbackEqual = false;
		for (block in 0...body.blockCount()) {
			if (trueBlocks.exists(block))
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (name == "__dynamic_equal")
						sawFallbackEqual = true;
					else if (name != "__dynamic_object_type_id"
						&& name != TYPE_ID_HELPER
						&& name != "__std_is_exact_type"
						&& !StringTools.startsWith(name, EXACT_TEST_PREFIX))
						return null;
				}
				row = body.nextRow(row);
			}
		}
		if (!sawFallbackEqual)
			return null;
		return {
			sourceBody: body,
			leftArg: leftArg,
			rightArg: rightArg,
			equatable: equatable,
			nonEquatable: nonEquatable,
			throwMessage: throwMessage
		};
	}

	/** Clones one self-contained equality arm block into a 1-block `(Dyn, Dyn) -> Bool` IR function. */
	static function cloneTrueBlock(source:IrBody, trueBlock:Int, leftArg:Int, rightArg:Int,
			name:String):IrFunction {
		var builder = new IrBodyBuilder();
		builder.reset();
		builder.defineValue(IrValueId.of(0), "left", source.valueTypeId(IrValueId.of(leftArg)));
		builder.defineValue(IrValueId.of(1), "right", source.valueTypeId(IrValueId.of(rightArg)));
		builder.addArgument(IrValueId.of(0));
		builder.addArgument(IrValueId.of(1));
		var remap:Map<Int, Int> = [leftArg => 0, rightArg => 1],
			nextId = 2;
		builder.beginBlock(0);
		var row = source.firstRow(trueBlock);
		while (row >= 0) {
			var op = source.opcode(row);
			for (i in 0...source.operandCount(row)) {
				var mapped = remap.get(source.operand(row, i));
				builder.operandId(IrValueId.of(mapped == null ? 0 : mapped));
			}
			var out = source.output(row), mappedOut = -1;
			if (out.exists()) {
				mappedOut = nextId++;
				builder.defineValue(IrValueId.of(mappedOut), "", source.valueTypeId(out));
				remap.set(out, mappedOut);
			}
			builder.row(op, mappedOut, builder.copyAux(source, row), source.position(row));
			row = source.nextRow(row);
		}
		return IrFunction.ofOwnedBody(builder.finish(name, GeneratedHelper, Bool, false, Reachable));
	}

	static function emit(module:WasmModule, plan:WasmGcTypePlan, gc:WasmGcContext, functions:Map<String, Int>,
			fnIndex:Int, dynamicEqualIndex:Int, exceptionTag:Null<Int>, parsed:ParsedValueEqual,
			lowerThunk:(IrFunction, WasmFunctionType) -> WasmFunction):Bool {
		var anyType = plan.valueType(Dyn),
			thunkType:WasmFunctionType = {parameters: [anyType, anyType], results: [I32]};

		// Plan each equatable struct's thunk strategy (fast direct call vs lowered trueBlock) before mutating `module`.
		var resolvedEquatable:Array<{
			entry:EquatableEntry,
			objType:Int,
			fastEqIndex:Null<Int>,
			fastUnboxIndex:Null<Int>,
			castLeft:Bool,
			castRight:Bool
		}> = [];
		for (entry in parsed.equatable) {
			if (!plan.hasObjectType(entry.typeName))
				continue;
			var objType = plan.objectType(entry.typeName),
				fastEqIndex:Null<Int> = null,
				fastUnboxIndex:Null<Int> = null,
				castLeft = false,
				castRight = false;
			if (entry.directEqualityFn != null) {
				var candEq = functions.get(entry.directEqualityFn);
				if (candEq != null) {
					var eqSig = module.functionType(candEq);
					if (eqSig.parameters.length == 2 && eqSig.results.length == 1 && eqSig.results[0] == I32) {
						if (entry.boxed) {
							var candUnbox = functions.get(UNBOX_PREFIX + entry.typeName);
							if (candUnbox != null) {
								var unboxSig = module.functionType(candUnbox);
								if (unboxSig.parameters.length == 1 && unboxSig.results.length == 1
									&& Type.enumEq(unboxSig.parameters[0], anyType)
									&& Type.enumEq(unboxSig.results[0], eqSig.parameters[0])
									&& Type.enumEq(unboxSig.results[0], eqSig.parameters[1])) {
									fastEqIndex = candEq;
									fastUnboxIndex = candUnbox;
								}
							}
						} else {
							var leftOk = switch eqSig.parameters[0] {
								case Ref(r) if (Type.enumEq(r.heap, Type(objType))): castLeft = true;
									true;
								case Ref(r) if (r.heap == Any): castLeft = false;
									true;
								default: false;
							};
							var rightOk = switch eqSig.parameters[1] {
								case Ref(r) if (Type.enumEq(r.heap, Type(objType))): castRight = true;
									true;
								case Ref(r) if (r.heap == Any): castRight = false;
									true;
								default: false;
							};
							if (leftOk && rightOk)
								fastEqIndex = candEq;
						}
					}
				}
			}
			resolvedEquatable.push({
				entry: entry,
				objType: objType,
				fastEqIndex: fastEqIndex,
				fastUnboxIndex: fastUnboxIndex,
				castLeft: castLeft,
				castRight: castRight
			});
		}

		var entries:Array<{typeId:Int, tag:Int}> = [],
			seenTypeIds:Map<Int, Bool> = [],
			hasBoxed = false,
			hasNonEquatable = false;
		function addTableEntry(name:String, tag:Int):Bool {
			var id = plan.runtimeTypeIds.id(Obj(SymbolTable.intern(name)));
			if (seenTypeIds.exists(id))
				return false;
			seenTypeIds.set(id, true);
			entries.push({typeId: id, tag: tag});
			return true;
		}

		var nextTag = 1;
		for (item in resolvedEquatable) {
			var tag = nextTag++;
			if (!addTableEntry(item.entry.typeName, tag))
				return false;
			if (item.entry.boxed) {
				var boxName = BOX_PREFIX + item.entry.typeName;
				if (plan.hasObjectType(boxName)) {
					if (!addTableEntry(boxName, tag))
						return false;
					hasBoxed = true;
				}
			}
		}
		var nextNonEqTag = -1;
		for (entry in parsed.nonEquatable) {
			if (!plan.hasObjectType(entry.typeName))
				continue;
			var tag = nextNonEqTag--;
			hasNonEquatable = true;
			if (!addTableEntry(entry.typeName, tag))
				return false;
			if (entry.boxed) {
				var boxName = BOX_PREFIX + entry.typeName;
				if (plan.hasObjectType(boxName)) {
					if (!addTableEntry(boxName, tag))
						return false;
					hasBoxed = true;
				}
			}
		}

		if (entries.length == 0) {
			module.setFunction(fnIndex, new WasmFunction(FUNCTION, module.functionType(fnIndex), [], [
				LocalGet(0),
				LocalGet(1),
				Call(dynamicEqualIndex),
				Return
			]));
			return true;
		}

		// Emit contiguous equality thunks into `module.tableElements`.
		var tableBase = module.tableElements.length,
			thunkTypeIndex = resolvedEquatable.length > 0 ? module.typeIndex(thunkType) : -1;
		for (index in 0...resolvedEquatable.length) {
			var item = resolvedEquatable[index],
				thunkName = 'veq$index',
				thunkFn:WasmFunction;
			if (item.fastEqIndex != null) {
				var thunkBody:Array<WasmInstruction> = [LocalGet(0)];
				if (item.fastUnboxIndex != null) {
					thunkBody.push(Call(item.fastUnboxIndex));
					thunkBody.push(LocalGet(1));
					thunkBody.push(Call(item.fastUnboxIndex));
				} else {
					if (item.castLeft)
						thunkBody.push(RefCast({nullable: false, heap: Type(item.objType)}));
					thunkBody.push(LocalGet(1));
					if (item.castRight)
						thunkBody.push(RefCast({nullable: false, heap: Type(item.objType)}));
				}
				thunkBody.push(Call(item.fastEqIndex));
				thunkBody.push(Return);
				thunkFn = new WasmFunction(thunkName, thunkType, [], thunkBody);
			} else {
				var irThunk = cloneTrueBlock(parsed.sourceBody, item.entry.trueBlock, parsed.leftArg, parsed.rightArg,
					thunkName);
				thunkFn = lowerThunk(irThunk, thunkType);
			}
			var thunkFnIndex = module.addFunction(thunkFn);
			module.tableElements.push(thunkFnIndex);
		}
		if (resolvedEquatable.length > 0)
			module.tableMin = module.tableElements.length;

		// Pack sorted `(typeId, tag)` pairs into a passive immutable i32 array.
		entries.sort((left, right) -> left.typeId < right.typeId ? -1 : left.typeId > right.typeId ? 1 : 0);
		var count = entries.length,
			bytes = haxe.io.Bytes.alloc(count * 8);
		for (i in 0...count) {
			bytes.setInt32(i * 8, entries[i].typeId);
			bytes.setInt32(i * 8 + 4, entries[i].tag);
		}
		var arrayType = gc.immutableI32ArrayType(),
			tableGlobal = gc.addPassiveArrayTable(bytes, count * 2, arrayType, "value equality");

		// Shared binary search helper: `rawTypeId -> tag` (`>0` equatable, `<0` non-equatable, `0` not a value struct).
		var lookupBody:Array<WasmInstruction> = [
			I32Const(0),
			LocalSet(1), // low
			I32Const(count),
			LocalSet(2), // high
			Block(null),
			Loop(null),
			LocalGet(1),
			LocalGet(2),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(1),
			LocalGet(2),
			I32Add,
			I32Const(1),
			I32ShrU,
			LocalSet(3), // mid
			GlobalGet(tableGlobal),
			LocalGet(3),
			I32Const(1),
			I32Shl,
			ArrayGet(arrayType),
			LocalTee(4), // key
			LocalGet(0),
			I32Eq,
			If(null),
			GlobalGet(tableGlobal),
			LocalGet(3),
			I32Const(1),
			I32Shl,
			I32Const(1),
			I32Add,
			ArrayGet(arrayType),
			Return,
			End,
			LocalGet(4),
			LocalGet(0),
			I32LtS,
			If(null),
			LocalGet(3),
			I32Const(1),
			I32Add,
			LocalSet(1),
			Else,
			LocalGet(3),
			LocalSet(2),
			End,
			Br(0),
			End,
			End,
			I32Const(0),
			Return
		];
		var lookupIndex = module.addFunction(new WasmFunction(TAG_LOOKUP_FUNCTION,
			{parameters: [I32], results: [I32]}, [
				{type: I32},
				{type: I32},
				{type: I32},
				{type: I32}
			], lookupBody));

		var root = plan.objectRootTypeIndex,
			locals:Array<WasmLocal> = [{type: I32}, {type: I32}];
		if (hasBoxed)
			locals.push({type: I32});
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			RefTest({nullable: false, heap: Type(root)}),
			If(null),
			LocalGet(0),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0),
			LocalTee(2), // leftId
			Call(lookupIndex),
			LocalTee(3), // leftTag
			If(null),
			LocalGet(1),
			RefTest({nullable: false, heap: Type(root)}),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(1),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0)
		];
		if (hasBoxed) {
			body.push(LocalTee(4)); // rightId
			body.push(LocalGet(2));
			body.push(I32Eq);
			body.push(I32Eqz);
			body.push(If(null));
			body.push(LocalGet(4));
			body.push(Call(lookupIndex));
			body.push(LocalGet(3));
			body.push(I32Eq);
			body.push(I32Eqz);
			body.push(If(null));
			body.push(I32Const(0));
			body.push(Return);
			body.push(End);
			body.push(End);
		} else {
			body.push(LocalGet(2));
			body.push(I32Eq);
			body.push(I32Eqz);
			body.push(If(null));
			body.push(I32Const(0));
			body.push(Return);
			body.push(End);
		}
		if (hasNonEquatable) {
			body.push(LocalGet(3));
			body.push(I32Const(0));
			body.push(I32LtS);
			body.push(If(null));
			if (exceptionTag != null) {
				var msgId = gc.internStringPool(parsed.throwMessage ?? "Struct value does not conform to Equatable");
				body.push(I32Const(msgId));
				body.push(Call(gc.stringPoolFunction()));
				body.push(Throw(exceptionTag));
			} else {
				body.push(Unreachable);
			}
			body.push(End);
		}
		if (resolvedEquatable.length > 0) {
			body.push(LocalGet(0));
			body.push(LocalGet(1));
			body.push(LocalGet(3));
			if (tableBase == 0) {
				body.push(I32Const(1));
				body.push(I32Sub);
			} else if (tableBase > 1) {
				body.push(I32Const(tableBase - 1));
				body.push(I32Add);
			}
			body.push(CallIndirect(thunkTypeIndex));
			body.push(Return);
		} else {
			body.push(Unreachable);
		}
		body.push(End);
		body.push(End);
		body.push(LocalGet(0));
		body.push(LocalGet(1));
		body.push(Call(dynamicEqualIndex));
		body.push(Return);

		module.setFunction(fnIndex, new WasmFunction(FUNCTION, module.functionType(fnIndex), locals, body));
		return true;
	}
}
