package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;

private enum EnumEqualityArmKind {
	NonEquatable;
	TagEqual;
	DirectCall(eqFnName:String, sameBlock:Int);
	SubCfg(blocks:Array<Int>, externalConstRows:Array<Int>);
}

private typedef EnumEqualityArm = {
	final enumName:String;
	final kind:EnumEqualityArmKind;
}

private typedef ParsedEnumEqual = {
	final sourceBody:IrBody;
	final leftArg:Int;
	final rightArg:Int;
	final fallbackFn:String;
	final arms:Array<EnumEqualityArm>;
	final throwMessage:Null<String>;
}

/**
 * O(1) table-driven Wasm GC lowering for `$enum-dynamic-equal` and `$enum-dynamic-reflect`.
 *
 * `IrEnumDynamicDispatch` emits a linear per-enum exact-type chain in IR, which grows linearly with
 * the number of Dynamic-escaped enums. On Wasm GC, every enum struct inherits `enumRootTypeIndex`
 * with its constructor tag at `ENUM_TAG_FIELD` (0) and `(enumId << 1) | isNullary` at
 * `ENUM_META_FIELD` (1), where `enumId` is a dense 0-based index (`0 .. activeEnums.length - 1`).
 *
 * This emitter extracts the exact dispatch set and fallback from the lowered IR function and defines
 * the dispatcher as a constant-size dense passive table lookup indexed by `enumId`:
 * - `0`: unregistered enum (falls through to `__dynamic_equal` or `$value-dynamic-equal`)
 * - `-1`: non-Equatable enum (throws the declared conformance error)
 * - `1`: pure tag/nullary equality (`left.tag == right.tag`, zero thunk or indirect call)
 * - `>= 2`: `call_indirect` into a contiguous run of `(anyref, anyref) -> i32` equality thunks
 */
class WasmGcEnumEquality {
	static inline final SCALAR_ARGS_PREFIX = "$scalar-arguments:";
	static inline final OPTIONAL_SCALAR_PREFIX = "$optional-scalar:";
	static inline final NULLABLE_SCALAR_SPLIT_PREFIX = "$nullable-scalar:split:";
	static inline final WASM_SCALAR_FN_PREFIX = "$wasm:scalar-function:";

	public static function isTargetFunction(name:String):Bool
		return name == IrEnumDynamicDispatch.EQUAL || name == IrEnumDynamicDispatch.REFLECT;

	/**
	 * Attempts to define `$enum-dynamic-equal` or `$enum-dynamic-reflect` directly in `module` as an
	 * O(1) dense table-driven dispatcher. Returns `true` when defined (so generic IR lowering skips
	 * it), or `false` if absent or if the IR shape does not match the expected structure.
	 */
	public static function tryDefine(module:WasmModule, plan:WasmGcTypePlan, gc:WasmGcContext,
			programFn:Null<IrFunction>, functions:Map<String, Int>, exceptionTag:Null<Int>,
			lowerThunk:(IrFunction, WasmFunctionType) -> WasmFunction):Bool {
		if (programFn == null || plan.enumRootTypeIndex < 0)
			return false;
		var fnIndex = functions.get(programFn.name);
		if (fnIndex == null)
			return false;
		var parsed = parse(programFn);
		if (parsed == null)
			return false;
		var fallbackIndex = functions.get(parsed.fallbackFn);
		if (fallbackIndex == null)
			return false;
		return emit(module, plan, gc, functions, programFn.name, fnIndex, fallbackIndex, exceptionTag, parsed,
			lowerThunk);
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

	static function isPureDispatchSetupOpcode(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.TypeValue | IrOpcode.TypeDescriptor | IrOpcode.ConstVoid | IrOpcode.ConstInt
				| IrOpcode.ConstInt64 | IrOpcode.ConstFloat | IrOpcode.ConstBool | IrOpcode.ConstNull
				| IrOpcode.ConstString | IrOpcode.StaticClosure:
				true;
			default:
				false;
		};

	static function parse(fn:IrFunction):Null<ParsedEnumEqual> {
		var body = fn.encodedBody();
		if (body.argumentCount() != 2 || !compiler.ir.IrTypeIds.type(body.result).match(Bool))
			return null;
		var leftArg:Int = body.argument(0), rightArg:Int = body.argument(1);
		if (!body.valueType(body.argument(0)).match(Dyn) || !body.valueType(body.argument(1)).match(Dyn))
			return null;
		if (body.blockCount() == 0)
			return null;

		var enumTypeValueOf:Map<Int, String> = [],
			boolConstOf:Map<Int, Bool> = [],
			stringConstOf:Map<Int, String> = [],
			toDynSourceOf:Map<Int, Int> = [],
			definingRowOf:Map<Int, Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists())
					definingRowOf.set(out, row);
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						switch body.typeOperand(row) {
							case Enum(sym): enumTypeValueOf.set(body.output(row), sym.name());
							default:
						}
					case IrOpcode.ConstBool:
						boolConstOf.set(body.output(row), body.aux(row) != 0);
					case IrOpcode.ConstString:
						stringConstOf.set(body.output(row), body.string(row));
					case IrOpcode.ToDyn:
						toDynSourceOf.set(body.output(row), body.operand(row, 0));
					default:
				}
				row = body.nextRow(row);
			}
		}

		function exactEnumTestInBlock(block:Int, targetArg:Int):Null<{enumName:String, outputId:Int}> {
			var found:Null<{enumName:String, outputId:Int}> = null;
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Branch)
				return null;
			var row = body.firstRow(block);
			while (row >= 0 && row != term) {
				var op = body.opcode(row);
				if (op == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (name == "__std_is_exact_type" && body.operandCount(row) == 2
						&& (body.operand(row, 0):Int) == targetArg) {
						var enumName = enumTypeValueOf.get(body.operand(row, 1));
						if (enumName == null || found != null)
							return null;
						found = {enumName: enumName, outputId: body.output(row)};
					} else
						return null;
				} else if (!isPureDispatchSetupOpcode(op) && op != IrOpcode.ToDyn) {
					return null;
				}
				row = body.nextRow(row);
			}
			if (found == null || (body.operand(term, 0):Int) != found.outputId)
				return null;
			return found;
		}

		function isReturnFalseBlock(block:Int):Bool {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Return || body.operandCount(term) != 1)
				return false;
			var row = body.firstRow(block);
			while (row >= 0 && row != term) {
				if (!isPureDispatchSetupOpcode(body.opcode(row)))
					return false;
				row = body.nextRow(row);
			}
			return boolConstOf.get(body.operand(term, 0)) == false;
		}

		function throwMessageInBlock(block:Int):Null<String> {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Throw || body.operandCount(term) != 1)
				return null;
			var row = body.firstRow(block);
			while (row >= 0 && row != term) {
				var op = body.opcode(row);
				if (!isPureDispatchSetupOpcode(op) && op != IrOpcode.ToDyn)
					return null;
				row = body.nextRow(row);
			}
			var thrown:Int = body.operand(term, 0);
			var strVal = toDynSourceOf.get(thrown);
			return strVal == null ? stringConstOf.get(thrown) : stringConstOf.get(strVal);
		}

		function fallbackInBlock(block:Int):Null<String> {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Return || body.operandCount(term) != 1)
				return null;
			var retVal:Int = body.operand(term, 0), fallbackName:Null<String> = null;
			var row = body.firstRow(block);
			while (row >= 0 && row != term) {
				var op = body.opcode(row);
				if (op == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if ((name == "__dynamic_equal" || name == WasmGcValueEquality.FUNCTION)
						&& body.operandCount(row) == 2
						&& (body.operand(row, 0):Int) == leftArg
						&& (body.operand(row, 1):Int) == rightArg
						&& (body.output(row):Int) == retVal
						&& fallbackName == null)
						fallbackName = name;
					else
						return null;
				} else if (!isPureDispatchSetupOpcode(op)) {
					return null;
				}
				row = body.nextRow(row);
			}
			return fallbackName;
		}

		// Walk the linear dispatch chain starting from entry block 0.
		var dispatchBlocks:Map<Int, Bool> = [],
			rawArms:Array<{enumName:String, sameBlock:Int}> = [],
			currentBlock = 0,
			fallbackFn:Null<String> = null;
		while (true) {
			if (dispatchBlocks.exists(currentBlock))
				return null;
			var leftTest = exactEnumTestInBlock(currentBlock, leftArg);
			if (leftTest == null) {
				fallbackFn = fallbackInBlock(currentBlock);
				if (fallbackFn == null)
					return null;
				dispatchBlocks.set(currentBlock, true);
				break;
			}
			dispatchBlocks.set(currentBlock, true);
			var term = body.terminatorRow(currentBlock),
				matchedBlock = body.blockIndex(body.auxInt(term, 0)),
				nextBlock = body.blockIndex(body.auxInt(term, 1));
			if (dispatchBlocks.exists(matchedBlock))
				return null;
			var rightTest = exactEnumTestInBlock(matchedBlock, rightArg);
			if (rightTest == null || rightTest.enumName != leftTest.enumName)
				return null;
			dispatchBlocks.set(matchedBlock, true);
			var matchedTerm = body.terminatorRow(matchedBlock),
				sameBlock = body.blockIndex(body.auxInt(matchedTerm, 0)),
				diffBlock = body.blockIndex(body.auxInt(matchedTerm, 1));
			if (!isReturnFalseBlock(diffBlock))
				return null;
			rawArms.push({enumName: leftTest.enumName, sameBlock: sameBlock});
			currentBlock = nextBlock;
		}
		if (fallbackFn == null)
			return null;

		// Classify a single-block pure tag equality or direct call; otherwise collect its self-contained sub-CFG.
		function classifySingleBlockFast(block:Int, enumName:String):Null<EnumEqualityArmKind> {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Return || body.operandCount(term) != 1)
				return null;
			var retVal:Int = body.operand(term, 0),
				castEnumOf:Map<Int, Int> = [],
				castTagOf:Map<Int, Int> = [],
				enumIndexOf:Map<Int, Int> = [],
				row = body.firstRow(block);
			while (row >= 0 && row != term) {
				var op = body.opcode(row), out:Int = body.output(row);
				switch op {
					case IrOpcode.SafeCast | IrOpcode.ExactCast:
						var src:Int = body.operand(row, 0);
						if (src != leftArg && src != rightArg)
							return null;
						switch body.valueType(body.output(row)) {
							case Enum(sym) if (sym.name() == enumName):
								castEnumOf.set(out, src);
							case EnumTag(sym) if (sym.name() == enumName):
								castTagOf.set(out, src);
							default:
								return null;
						}
					case IrOpcode.EnumIndex:
						var src = castEnumOf.get(body.operand(row, 0));
						if (src == null)
							return null;
						enumIndexOf.set(out, src);
					case IrOpcode.Equal:
						if (out != retVal)
							return null;
						var a:Int = body.operand(row, 0), b:Int = body.operand(row, 1);
						var aTag = castTagOf.get(a), bTag = castTagOf.get(b);
						if ((aTag == leftArg && bTag == rightArg) || (aTag == rightArg && bTag == leftArg))
							return TagEqual;
						var aIdx = enumIndexOf.get(a), bIdx = enumIndexOf.get(b);
						if ((aIdx == leftArg && bIdx == rightArg) || (aIdx == rightArg && bIdx == leftArg))
							return TagEqual;
						return null;
					case IrOpcode.Call:
						if (out != retVal || body.operandCount(row) != 2)
							return null;
						var a = castEnumOf.get(body.operand(row, 0)),
							b = castEnumOf.get(body.operand(row, 1));
						if (a == leftArg && b == rightArg)
							return DirectCall(unwrapOriginalEqualityName(body.symbol(row).name), block);
						return null;
					default:
						if (!isPureDispatchSetupOpcode(op))
							return null;
				}
				row = body.nextRow(row);
			}
			return null;
		}

		function collectSubCfg(entryBlock:Int):Null<EnumEqualityArmKind> {
			var blocks:Array<Int> = [],
				seenBlocks:Map<Int, Bool> = [],
				seenBlockIds:Map<Int, Bool> = [],
				queue:Array<Int> = [entryBlock];
			seenBlocks.set(entryBlock, true);
			seenBlockIds.set(body.blockId(entryBlock), true);
			var cursor = 0;
			while (cursor < queue.length) {
				var b = queue[cursor++];
				if (dispatchBlocks.exists(b))
					return null;
				blocks.push(b);
				inline function enqueueId(targetId:Int):Void {
					var targetBlock = body.blockIndex(targetId);
					if (targetBlock >= 0 && !seenBlocks.exists(targetBlock)) {
						seenBlocks.set(targetBlock, true);
						seenBlockIds.set(targetId, true);
						queue.push(targetBlock);
					}
				}
				var row = body.firstRow(b);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.BeginTry:
							enqueueId(body.auxInt(row, 0));
							enqueueId(body.auxInt(row, 1));
						case IrOpcode.Jump:
							enqueueId(body.aux(row));
						case IrOpcode.Branch:
							enqueueId(body.auxInt(row, 0));
							enqueueId(body.auxInt(row, 1));
						case IrOpcode.Switch:
							enqueueId(body.auxInt(row, 0));
							var count = body.auxInt(row, 1);
							for (i in 0...count)
								enqueueId(body.auxInt(row, 2 + i));
						default:
					}
					row = body.nextRow(row);
				}
			}
			var definedInside:Map<Int, Bool> = [leftArg => true, rightArg => true];
			for (b in blocks) {
				var row = body.firstRow(b);
				while (row >= 0) {
					var out = body.output(row);
					if (out.exists())
						definedInside.set(out, true);
					row = body.nextRow(row);
				}
			}
			var externalConstRows:Array<Int> = [],
				seenExternal:Map<Int, Bool> = [];
			for (b in blocks) {
				var row = body.firstRow(b);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Phi) {
						for (i in 0...body.operandCount(row))
							if (!seenBlockIds.exists(body.auxInt(row, i)))
								return null;
					}
					for (i in 0...body.operandCount(row)) {
						var opId:Int = body.operand(row, i);
						if (definedInside.exists(opId) || seenExternal.exists(opId))
							continue;
						var defRow = definingRowOf.get(opId);
						if (defRow == null || !isPureDispatchSetupOpcode(body.opcode(defRow))
							|| body.operandCount(defRow) != 0)
							return null;
						seenExternal.set(opId, true);
						externalConstRows.push(defRow);
					}
					row = body.nextRow(row);
				}
			}
			return SubCfg(blocks, externalConstRows);
		}

		var arms:Array<EnumEqualityArm> = [],
			seenEnums:Map<String, Bool> = [],
			throwMessage:Null<String> = null;
		for (raw in rawArms) {
			if (seenEnums.exists(raw.enumName))
				continue;
			seenEnums.set(raw.enumName, true);
			var msg = throwMessageInBlock(raw.sameBlock);
			if (msg != null) {
				if (throwMessage != null && throwMessage != msg)
					return null;
				throwMessage = msg;
				arms.push({enumName: raw.enumName, kind: NonEquatable});
				continue;
			}
			var fast = classifySingleBlockFast(raw.sameBlock, raw.enumName);
			if (fast != null) {
				arms.push({enumName: raw.enumName, kind: fast});
				continue;
			}
			var sub = collectSubCfg(raw.sameBlock);
			if (sub == null)
				return null;
			arms.push({enumName: raw.enumName, kind: sub});
		}

		return {
			sourceBody: body,
			leftArg: leftArg,
			rightArg: rightArg,
			fallbackFn: fallbackFn,
			arms: arms,
			throwMessage: throwMessage
		};
	}

	/** Clones one self-contained enum equality sub-CFG into a standalone `(Dyn, Dyn) -> Bool` IR function. */
	static function cloneSubCfg(source:IrBody, blocks:Array<Int>, externalConstRows:Array<Int>, leftArg:Int,
			rightArg:Int, name:String):IrFunction {
		var builder = new IrBodyBuilder();
		builder.reset();
		builder.defineValue(IrValueId.of(0), "left", source.valueTypeId(IrValueId.of(leftArg)));
		builder.defineValue(IrValueId.of(1), "right", source.valueTypeId(IrValueId.of(rightArg)));
		builder.addArgument(IrValueId.of(0));
		builder.addArgument(IrValueId.of(1));

		var remap:Map<Int, Int> = [leftArg => 0, rightArg => 1],
			nextId = 2;
		for (constRow in externalConstRows) {
			var out = source.output(constRow);
			if (out.exists() && !remap.exists(out)) {
				var mapped = nextId++;
				builder.defineValue(IrValueId.of(mapped), "", source.valueTypeId(out));
				remap.set(out, mapped);
			}
		}
		for (b in blocks) {
			var row = source.firstRow(b);
			while (row >= 0) {
				var out = source.output(row);
				if (out.exists() && !remap.exists(out)) {
					var mapped = nextId++;
					builder.defineValue(IrValueId.of(mapped), "", source.valueTypeId(out));
					remap.set(out, mapped);
				}
				row = bodyNext(source, row);
			}
		}
		for (blockPos in 0...blocks.length) {
			var b = blocks[blockPos];
			builder.beginBlock(source.blockId(b));
			if (blockPos == 0) {
				for (constRow in externalConstRows) {
					var out = source.output(constRow),
						mappedOut = out.exists() ? (remap.get(out) ?? -1) : -1;
					builder.row(source.opcode(constRow), mappedOut, builder.copyAux(source, constRow),
						source.position(constRow));
				}
			}
			var row = source.firstRow(b);
			while (row >= 0) {
				for (i in 0...source.operandCount(row)) {
					var mapped = remap.get(source.operand(row, i));
					builder.operandId(IrValueId.of(mapped == null ? 0 : mapped));
				}
				var out = source.output(row),
					mappedOut = out.exists() ? (remap.get(out) ?? -1) : -1;
				builder.row(source.opcode(row), mappedOut, builder.copyAux(source, row), source.position(row));
				row = source.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(builder.finish(name, GeneratedHelper, Bool, false, Reachable));
	}

	static inline function bodyNext(source:IrBody, row:Int):Int
		return source.nextRow(row);

	static function emit(module:WasmModule, plan:WasmGcTypePlan, gc:WasmGcContext, functions:Map<String, Int>,
			fnName:String, fnIndex:Int, fallbackIndex:Int, exceptionTag:Null<Int>, parsed:ParsedEnumEqual,
			lowerThunk:(IrFunction, WasmFunctionType) -> WasmFunction):Bool {
		var anyType = plan.valueType(Dyn),
			thunkType:WasmFunctionType = {parameters: [anyType, anyType], results: [I32]};

		var activeCount = plan.activeEnums.length;
		var tagsByEnumId:Map<Int, Int> = [],
			minEnumId = activeCount,
			maxEnumId = -1,
			hasNonEquatable = false,
			hasTagEqual = false;
		var thunks:Array<{
			enumName:String,
			enumWasmType:Int,
			fastEqIndex:Null<Int>,
			castLeft:Bool,
			castRight:Bool,
			subBlocks:Null<Array<Int>>,
			subConsts:Null<Array<Int>>
		}> = [];

		for (arm in parsed.arms) {
			if (!plan.hasEnumType(arm.enumName))
				continue;
			var enumId = plan.enumId(arm.enumName);
			if (enumId < minEnumId)
				minEnumId = enumId;
			if (enumId > maxEnumId)
				maxEnumId = enumId;
			switch arm.kind {
				case NonEquatable:
					hasNonEquatable = true;
					tagsByEnumId.set(enumId, -1);
				case TagEqual:
					hasTagEqual = true;
					tagsByEnumId.set(enumId, 1);
				case DirectCall(eqFnName, sameBlock):
					var enumWasmType = plan.enumType(arm.enumName),
						fastEqIndex:Null<Int> = null,
						castLeft = false,
						castRight = false;
					var candEq = functions.get(eqFnName);
					if (candEq != null) {
						var eqSig = module.functionType(candEq);
						if (eqSig.parameters.length == 2 && eqSig.results.length == 1 && eqSig.results[0] == I32) {
							var leftOk = switch eqSig.parameters[0] {
								case Ref(r) if (Type.enumEq(r.heap, Type(enumWasmType))): castLeft = true;
									true;
								case Ref(r) if (r.heap == Any): castLeft = false;
									true;
								default: false;
							};
							var rightOk = switch eqSig.parameters[1] {
								case Ref(r) if (Type.enumEq(r.heap, Type(enumWasmType))): castRight = true;
									true;
								case Ref(r) if (r.heap == Any): castRight = false;
									true;
								default: false;
							};
							if (leftOk && rightOk)
								fastEqIndex = candEq;
						}
					}
					var tag = 2 + thunks.length;
					tagsByEnumId.set(enumId, tag);
					thunks.push({
						enumName: arm.enumName,
						enumWasmType: enumWasmType,
						fastEqIndex: fastEqIndex,
						castLeft: castLeft,
						castRight: castRight,
						subBlocks: fastEqIndex == null ? [sameBlock] : null,
						subConsts: fastEqIndex == null ? [] : null
					});
				case SubCfg(blocks, externalConstRows):
					var tag = 2 + thunks.length;
					tagsByEnumId.set(enumId, tag);
					thunks.push({
						enumName: arm.enumName,
						enumWasmType: plan.enumType(arm.enumName),
						fastEqIndex: null,
						castLeft: false,
						castRight: false,
						subBlocks: blocks,
						subConsts: externalConstRows
					});
			}
		}

		if (maxEnumId < minEnumId) {
			module.setFunction(fnIndex, new WasmFunction(fnName, module.functionType(fnIndex), [], [
				LocalGet(0),
				LocalGet(1),
				Call(fallbackIndex),
				Return
			]));
			return true;
		}

		// Emit contiguous equality thunks into `module.tableElements`.
		var tableBase = module.tableElements.length,
			thunkTypeIndex = thunks.length > 0 ? module.typeIndex(thunkType) : -1,
			thunkPrefix = fnName == IrEnumDynamicDispatch.REFLECT ? "ereq" : "eeq";
		for (index in 0...thunks.length) {
			var item = thunks[index],
				thunkName = '$thunkPrefix$index',
				thunkFn:WasmFunction;
			var fastEq = item.fastEqIndex;
			if (fastEq != null) {
				var thunkBody:Array<WasmInstruction> = [LocalGet(0)];
				if (item.castLeft)
					thunkBody.push(RefCast({nullable: false, heap: Type(item.enumWasmType)}));
				thunkBody.push(LocalGet(1));
				if (item.castRight)
					thunkBody.push(RefCast({nullable: false, heap: Type(item.enumWasmType)}));
				thunkBody.push(Call(fastEq));
				thunkBody.push(Return);
				thunkFn = new WasmFunction(thunkName, thunkType, [], thunkBody);
			} else {
				var subBlocks = item.subBlocks, subConsts = item.subConsts;
				if (subBlocks == null || subConsts == null)
					return false;
				var irThunk = cloneSubCfg(parsed.sourceBody, subBlocks, subConsts, parsed.leftArg, parsed.rightArg,
					thunkName);
				thunkFn = lowerThunk(irThunk, thunkType);
			}
			var thunkFnIndex = module.addFunction(thunkFn);
			module.tableElements.push(thunkFnIndex);
		}
		if (thunks.length > 0)
			module.tableMin = module.tableElements.length;

		// Pack dense signed tag table over `minEnumId .. maxEnumId` into a narrow passive GC array.
		var span = maxEnumId - minEnumId + 1,
			maxTag = 1 + thunks.length,
			tableArrayType:Int,
			readTable:WasmInstruction,
			tableBytes:haxe.io.Bytes;
		if (maxTag <= 0x7F) {
			tableBytes = haxe.io.Bytes.alloc(span);
			for (i in 0...span) {
				var tag = tagsByEnumId.get(minEnumId + i) ?? 0;
				tableBytes.set(i, tag & 0xFF);
			}
			tableArrayType = gc.immutableI8ArrayType();
			readTable = ArrayGetSigned(tableArrayType);
		} else if (maxTag <= 0x7FFF) {
			tableBytes = haxe.io.Bytes.alloc(span * 2);
			for (i in 0...span) {
				var tag = tagsByEnumId.get(minEnumId + i) ?? 0;
				tableBytes.setUInt16(i * 2, tag & 0xFFFF);
			}
			tableArrayType = gc.immutableI16ArrayType();
			readTable = ArrayGetSigned(tableArrayType);
		} else {
			tableBytes = haxe.io.Bytes.alloc(span * 4);
			for (i in 0...span) {
				var tag = tagsByEnumId.get(minEnumId + i) ?? 0;
				tableBytes.setInt32(i * 4, tag);
			}
			tableArrayType = gc.immutableI32ArrayType();
			readTable = ArrayGet(tableArrayType);
		}
		var tableGlobal = gc.addPassiveArrayTable(tableBytes, span, tableArrayType, "enum equality");

		// Locals: 0=left, 1=right, 2=leftEnumId, 3=tag, 4=leftEnum (if hasTagEqual), 5=rightEnum (if hasTagEqual)
		var root = plan.enumRootTypeIndex,
			locals:Array<WasmLocal> = [{type: I32}, {type: I32}];
		if (hasTagEqual) {
			locals.push({type: Ref({nullable: true, heap: Type(root)})});
			locals.push({type: Ref({nullable: true, heap: Type(root)})});
		}
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			RefTest({nullable: false, heap: Type(root)}),
			If(null),
			LocalGet(0),
			RefCast({nullable: false, heap: Type(root)})
		];
		if (hasTagEqual)
			body.push(LocalTee(4));
		body.push(StructGet(root, WasmGcTypePlan.ENUM_META_FIELD));
		body.push(I32Const(1));
		body.push(I32ShrU);
		body.push(LocalTee(2)); // leftEnumId
		if (minEnumId != 0) {
			body.push(I32Const(minEnumId));
			body.push(I32Sub);
		}
		body.push(LocalTee(3)); // tableOffset
		body.push(I32Const(span));
		body.push(I32LtU);
		body.push(If(null));
		body.push(GlobalGet(tableGlobal));
		body.push(LocalGet(3));
		body.push(readTable);
		body.push(LocalTee(3)); // tag
		body.push(If(null));
		body.push(LocalGet(1));
		body.push(RefTest({nullable: false, heap: Type(root)}));
		body.push(I32Eqz);
		body.push(If(null));
		body.push(I32Const(0));
		body.push(Return);
		body.push(End);
		body.push(LocalGet(1));
		body.push(RefCast({nullable: false, heap: Type(root)}));
		if (hasTagEqual)
			body.push(LocalTee(5));
		body.push(StructGet(root, WasmGcTypePlan.ENUM_META_FIELD));
		body.push(I32Const(1));
		body.push(I32ShrU);
		body.push(LocalGet(2));
		body.push(I32Eq);
		body.push(I32Eqz);
		body.push(If(null));
		body.push(I32Const(0));
		body.push(Return);
		body.push(End);
		if (hasNonEquatable) {
			body.push(LocalGet(3));
			body.push(I32Const(0));
			body.push(I32LtS);
			body.push(If(null));
			if (exceptionTag != null) {
				var msgId = gc.internStringPool(parsed.throwMessage ?? "Enum value does not conform to Equatable");
				body.push(I32Const(msgId));
				body.push(Call(gc.stringPoolFunction()));
				body.push(Throw(exceptionTag));
			} else {
				body.push(Unreachable);
			}
			body.push(End);
		}
		if (hasTagEqual) {
			body.push(LocalGet(3));
			body.push(I32Const(1));
			body.push(I32Eq);
			body.push(If(null));
			body.push(LocalGet(4));
			body.push(StructGet(root, WasmGcTypePlan.ENUM_TAG_FIELD));
			body.push(LocalGet(5));
			body.push(StructGet(root, WasmGcTypePlan.ENUM_TAG_FIELD));
			body.push(I32Eq);
			body.push(Return);
			body.push(End);
		}
		if (thunks.length > 0) {
			body.push(LocalGet(0));
			body.push(LocalGet(1));
			body.push(LocalGet(3));
			if (tableBase < 2) {
				body.push(I32Const(2 - tableBase));
				body.push(I32Sub);
			} else if (tableBase > 2) {
				body.push(I32Const(tableBase - 2));
				body.push(I32Add);
			}
			body.push(CallIndirect(thunkTypeIndex));
			body.push(Return);
		} else {
			body.push(Unreachable);
		}
		body.push(End);
		body.push(End);
		body.push(End);
		body.push(LocalGet(0));
		body.push(LocalGet(1));
		body.push(Call(fallbackIndex));
		body.push(Return);

		module.setFunction(fnIndex, new WasmFunction(fnName, module.functionType(fnIndex), locals, body));
		return true;
	}
}
