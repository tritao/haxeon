package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmLayout.WasmFieldLayout;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.linear.WasmLinearArrays;
import compiler.backend.wasm.linear.WasmLinearRuntime;
import compiler.backend.wasm.linear.WasmLinearWriteBarrier;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import runtime.ValueText;

/**
 * Per-opcode value, memory, cast, enum, conversion, object, array, iterator, and arithmetic lowering split from
 * `WasmFunctionLower`. Calls, closures, and native invocations delegate to `WasmCallLower`.
 */
@:allow(compiler.backend.wasm.lower)
class WasmInstructionLower {
	static function lowerInstruction(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			blockId:Int,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:SymbolMap<Int>,
			closureTypes:Map<Int, WasmClosureTypes>,
			knownNonNull:Bool = false):Void {
		var ir = lower.ir, context = lower.context;
		var scalar = context.representation.model.scalarLocal(ir, row, values);
		if (scalar != null) {
			WasmFunctionLower.emit(body, scalar);
			return;
		}
		var isNonNull = knownNonNull == true;
		var dereferenced = isNonNull ? null : lower.dereferencedValue(row);
		if (dereferenced != null)
			WasmFunctionLower.emit(body, lower.nullAccessCheck(dereferenced, values));
		var exceptionState = context.exceptionState;
		switch ir.opcode(row) {
			case IrOpcode.Phi:
			case IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch,
				IrOpcode.Switch:
				throw new InternalError('A terminator is lowered with its block, not as an instruction');
			case IrOpcode.ClassId:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					context.representation.values.classId(value, WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id)));
			case IrOpcode.ExactTypeTest:
				var output = ir.value(ir.output(row));
				WasmFunctionLower.emit(body, context.representation.model
					.exactTypeTest(WasmFunctionLower.requiredLocal(values, ir.operand(row, 0)),
					WasmFunctionLower.requiredLocal(values, ir.operand(row, 1)),
					WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.NullCheck:
				if (!isNonNull)
					WasmFunctionLower.emit(body, lower.nullAccessCheck(ir.value(ir.operand(row, 0)), values));
			case IrOpcode.ExactCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					context.representation.values.exactCast(output, WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id)));
			case IrOpcode.PointerOffset:
				var output = ir.value(ir.output(row)),
					pointer = ir.value(ir.operand(row, 0)),
					byteOffset = ir.value(ir.operand(row, 1));
				WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, pointer.id)),
						LocalGet(WasmFunctionLower.requiredLocal(values, byteOffset.id)),
						I32Add,
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
			case IrOpcode.MemoryLoad:
				var output = ir.value(ir.output(row)), pointer = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, pointer.id)),
					memoryLoad(output.type, ir.aux(row)),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.SpanGet:
				// HashLink's `vspan` read: one unsigned compare of the index with `length` (which also rejects a negative
				// index), then a load from `base` at the index times the element's size.
				var output = ir.value(ir.output(row)),
					span = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1)),
					spanLocal = WasmFunctionLower.requiredLocal(values, span.id),
					indexLocal = WasmFunctionLower.requiredLocal(values, index.id),
					base = context.placement.allocate(WasmValueType.I32),
					length = context.placement.allocate(WasmValueType.I32);
				var read = context.representation.aggregates.fieldGet(span, "base", base, spanLocal)
					.concat(context.representation.aggregates.fieldGet(span, "length", length, spanLocal))
					.concat([
						LocalGet(indexLocal),
						LocalGet(length),
						I32LtU,
						If(null),
						LocalGet(base),
						LocalGet(indexLocal),
						I32Const(ir.aux(row) >> 1),
						I32Mul,
						I32Add,
						memoryLoad(output.type, ir.aux(row)),
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id)),
						Else
					])
					.concat(lower.trapOrThrow(IndexOutOfBounds, 1));
				read.push(End);
				WasmFunctionLower.emit(body, read);
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				throw new InternalError("A structure access reached Wasm unexpanded (IrStructureAccess)");
			case IrOpcode.MemoryStore:
				var pointer = ir.value(ir.operand(row, 0)), value = ir.value(ir.operand(row, 1)), size = ir.aux(row);
				var store:Array<WasmInstruction> = switch value.type {
					case F32:
						[F32Store(0)];
					case F64:
						[F64Store(0)];
					case I64:
						[I64ScalarStore(0)];
					default:
						switch size {
							case 1:
								[I32Store8(0)];
							case 2:
								[I32Store16(0)];
							case 4:
								[WasmLinearWriteBarrier.store(value.type, 0)];
							default:
								throw new InternalError('Unsupported Wasm raw memory store size $size');
						};
				};
				WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, pointer.id)),
						LocalGet(WasmFunctionLower.requiredLocal(values, value.id))
					].concat(store));
			case IrOpcode.ConstInt:
				var output = ir.value(ir.output(row)), value = ir.aux(row);
				WasmFunctionLower.emit(body, [(switch (output.type) {
					case I64:
						true;
					default:
						false;
				}) ? I64Const(value) : I32Const(value), LocalSet(WasmFunctionLower.requiredLocal(values, output.id))]);
			case IrOpcode.ConstInt64:
				var output = ir.value(ir.output(row));
				WasmFunctionLower.emit(body, [
					I64Const(std.Int64.make(ir.auxInt(row, 0), ir.auxInt(row, 1))),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.ConstBool:
				var output = ir.value(ir.output(row)), value = ir.aux(row) != 0;
				WasmFunctionLower.emit(body, [
					I32Const(value ? 1 : 0),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.ConstFloat:
				var output = ir.value(ir.output(row)), value = ir.float(row);
				WasmFunctionLower.emit(body, [
					output.type.match(F32) ? F32Const(value) : F64Const(value),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.ConstNull if (ir.valueType(ir.output(row)).match(EnumTag(_))):
				WasmFunctionLower.emit(body, [
					I32Const(0),
					LocalSet(WasmFunctionLower.requiredLocal(values, ir.output(row)))
				]);
			case IrOpcode.ConstNull:
				var output = ir.value(ir.output(row));
				WasmFunctionLower.emit(body, context.representation.values.nullValue(output.type,
					WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.ConstVoid:
			case IrOpcode.TypeValue:
				var output = ir.value(ir.output(row)), type = ir.typeOperand(row);
				WasmFunctionLower.emit(body, [
					I32Const(lower.typeId(type)),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.ToDyn:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.values.toDynamic(value,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else WasmFunctionLower.emit(body,
					boxedValue(lower, value.type, WasmFunctionLower.requiredLocal(values, value.id),
					WasmFunctionLower.requiredLocal(values, output.id),
					allocator));
			case IrOpcode.SafeCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var provenExact = switch output.type {
					case Obj(nameSym): var name = nameSym.name();
						var obj = lower.objectNamed(name);
						(obj == null || !obj.isValue)
							&& (ir.aux(row) == compiler.ir.IrBuilder.PROVEN_CAST
							|| lower.exactTypes.exactType(blockId, value.id) == name
							|| lower.exactTypes.isInstance(blockId, value.id, name));
					default: false;
				};
				if (provenExact)
					WasmFunctionLower.emit(body, context.representation.values.exactCast(output,
						WasmFunctionLower.requiredLocal(values, output.id),
						WasmFunctionLower.requiredLocal(values, value.id)));
				else {
					var represented = context.representation.values.safeCast(output,
						value,
						WasmFunctionLower.requiredLocal(values, output.id),
						WasmFunctionLower.requiredLocal(values, value.id));
					var closureCastName = output.type.match(Function(_, _))
						? context.representation.model.closureCastName(output.type) : null;
					if (WasmFunctionLower.emitIfHandled(body, represented)) {} else if (closureCastName != null) {
						var castId = SymbolTable.known(closureCastName),
							castIndex = castId.isNone() ? null : functions.get(castId);
						if (castIndex == null)
							throw new InternalError('Missing reachable Wasm32 closure cast helper for ${compiler.ir.IrTypeIdentity.text(output.type)}');
						// A closure created with another representation is adapted (WasmLinearClosureAdapters).
						WasmFunctionLower.emit(body,
							[
								LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
								Call(castIndex),
								LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
							]);
					} else switch output.type {
						case I32, F64 if ((switch (value.type) {
							case Dyn:
								true;
							default:
								false;
						})):
						// Any boxed number converts to Int or Float, as on HashLink: JSON gives an Int box for a whole number.
						WasmFunctionLower.emit(body,
							dynamicNumber(lower, output.type, WasmFunctionLower.requiredLocal(values, value.id),
							WasmFunctionLower.requiredLocal(values, output.id)));
						case F32 if (value.type.match(Dyn)):
							// Any boxed number, rounded to Float32.
							WasmFunctionLower.emit(body,
								dynamicNumber(lower, F32, WasmFunctionLower.requiredLocal(values, value.id),
								WasmFunctionLower.requiredLocal(values, output.id)));
						case I64 if (value.type.match(Dyn)):
							// Any boxed integer, or a Float truncated, as on HashLink: a UInt32 box holds its Int64.
							WasmFunctionLower.emit(body,
								dynamicNumber(lower, I64, WasmFunctionLower.requiredLocal(values, value.id),
								WasmFunctionLower.requiredLocal(values, output.id)));
						case Bool if ((switch (value.type) {
							case Dyn:
								true;
							default:
								false;
						})): WasmFunctionLower.emit(
							body,
							// Null reads as false, as HashLink's hl_dyn_casti does; a box of another type fails the cast (ADR 0033).
							[
								LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
								I32Eqz,
								If(null),
								I32Const(0),
								LocalSet(WasmFunctionLower.requiredLocal(values, output.id)),
								Else,
								LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
								I32Load(0),
								I32Const(lower.typeId(output.type)),
								I32Eq,
								If(null),
								LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
								load(output.type, WasmLayout.DYN_PAYLOAD_OFFSET),
								LocalSet(WasmFunctionLower.requiredLocal(values, output.id)),
								Else
							].concat(lower.trapOrThrow(InvalidCast, 2)).concat([
								End,
								End
							])
						);
						case _ if (isHandleScalar(output.type) && (switch (value.type) {
							case Dyn:
								true;
							default:
								false;
						})): var source = WasmFunctionLower.requiredLocal(values, value.id),
							destination = WasmFunctionLower.requiredLocal(values, output.id);
						WasmFunctionLower.emit(body,
							[
								LocalGet(source),
								I32Eqz,
								If(null),
								I32Const(0),
								LocalSet(destination),
								Else,
								LocalGet(source),
								I32Const(1),
								I32And,
								If(null)
							].concat(lower.trapOrThrow(InvalidCast, 2)).concat([
								End,
								LocalGet(source),
								I32Load(0),
								I32Const(lower.typeId(output.type)),
								I32Eq,
								If(null),
								LocalGet(source),
								I32Load(WasmLayout.DYN_PAYLOAD_OFFSET),
								LocalSet(destination),
								Else
							]).concat(lower.trapOrThrow(InvalidCast, 2)).concat([
								End,
								End
							]));
						case Array(_) | Iterator(_) | ManagedBytes if (value.type.match(Dyn)):
							// The IR checked the other references before the cast (`IrCheckedDynamicCasts`), and leaves these to the target.
							WasmFunctionLower.emit(body,
								checkedReference(lower, output.type, WasmFunctionLower.requiredLocal(values, value.id),
								WasmFunctionLower.requiredLocal(values, output.id)));
						default:
							WasmFunctionLower.emit(body, [
								LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
								LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
							]);
					}
				}
			case IrOpcode.BeginTry, IrOpcode.EndTry:
				throw new InternalError('A try region is laid out by the structured lowering, not lowered as an instruction');
			case IrOpcode.Catch:
				var output = ir.value(ir.output(row));
				if (exceptionState == null)
					throw new InternalError('Wasm exception lowering has no active exception state');
				WasmFunctionLower.emit(body, [
					LocalGet(exceptionState.exception),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.GlobalGet:
				var output = ir.value(ir.output(row)), sym = ir.symbol(row);
				var global = globals.get(sym.symbolId());
				if (global == null) throw new InternalError('Wasm global "${sym.name}" is not declared');
				WasmFunctionLower.emit(body, [
					GlobalGet(global),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.TypeDescriptor:
				var output = ir.value(ir.output(row)), declaration = ir.symbol(row).name;
				var name = compiler.ir.passes.objects.IrTypeDescriptors.global(declaration),
					globalId = SymbolTable.known(name),
					global = globalId.isNone() ? null : globals.get(globalId);
				if (global == null) throw new InternalError('Wasm global "$name" is not declared');
				WasmFunctionLower.emit(body, [
					GlobalGet(global),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.GlobalSet:
				var sym = ir.symbol(row), value = ir.value(ir.operand(row, 0));
				var global = globals.get(sym.symbolId());
				if (global == null) throw new InternalError('Wasm global "${sym.name}" is not declared');
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					GlobalSet(global)
				]);
			case IrOpcode.StaticClosure:
				WasmCallLower.lowerStaticClosure(lower, body, row, values, functions);
			case IrOpcode.CallClosure:
				WasmCallLower.lowerCallClosure(lower, body, row, values, closureTypes);
			case IrOpcode.InstanceClosure:
				WasmCallLower.lowerInstanceClosure(lower, body, row, values, functions, allocator);
			case IrOpcode.Upcast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				// Object types declare their base class as their supertype.
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.ToVirtual:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.values.toVirtual(value,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.MethodCall:
				WasmCallLower.lowerMethodCall(lower, body, row, values, functions, isNonNull);
			case IrOpcode.ConstString:
				var output = ir.value(ir.output(row)), value = ir.string(row);
				var represented = context.representation.values.constantString(value,
					WasmFunctionLower.requiredLocal(values, output.id), context.strings);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var pointer = context.strings.get(value);
					if (pointer == null)
						throw new InternalError('Wasm string literal was not placed in a data segment');
					WasmFunctionLower.emit(body, [
						I32Const(pointer),
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
				}
			case IrOpcode.StaticDataAddress:
				var output = ir.value(ir.output(row)),
					bytes = [for (index in 1...ir.runLength(row)) ir.auxInt(row, index)];
				var address = context.staticDataAddresses.get(WasmModuleSupport.staticDataKey(bytes));
				if (address == null)
					throw new InternalError("Wasm static data address was not placed in the data section");
				WasmFunctionLower.emit(body, [
					I32Const(address),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.MakeEnum if (ir.valueType(ir.output(row)).match(EnumTag(_))):
				WasmFunctionLower.emit(body, [
					I32Const(ir.auxInt(row, 1) + 1),
					LocalSet(WasmFunctionLower.requiredLocal(values, ir.output(row)))
				]);
			case IrOpcode.MakeEnum:
				var output = ir.value(ir.output(row)),
					typeName = IrSymbol.at(ir.auxInt(row, 0)).name,
					constructor = ir.auxInt(row, 1),
					arguments = ir.operandValues(row, 0);
				var represented = context.representation.aggregates.makeEnum(typeName,
					constructor,
					arguments,
					WasmFunctionLower.requiredLocal(values, output.id),
					[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var enumLayout = layout.enumType(typeName);
					var cache:Null<Int> = null;
					if (arguments.length == 0) {
						var cacheKey = WasmModuleSupport.enumCaseKey(typeName, constructor),
							cacheId = SymbolTable.known(cacheKey);
						cache = cacheId.isNone() ? null : globals.get(cacheId);
						if (cache == null)
							throw new InternalError('Missing Wasm global "$cacheKey"');
					}
					if (cache != null) {
						WasmFunctionLower.emit(body, [
							GlobalGet(cache),
							LocalTee(WasmFunctionLower.requiredLocal(values, output.id)),
							I32Eqz,
							If(null)
						]);
					}
					WasmFunctionLower.emit(body,
						[
							I32Const(enumLayout.size),
							Call(allocator),
							LocalTee(WasmFunctionLower.requiredLocal(values, output.id)),
							I32Const(lower.typeId(Enum(SymbolTable.intern(typeName)))),
							I32Store(0),
							LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
							I32Const(constructor),
							I32Store(WasmLayout.HEADER_SIZE)
						]);
					var offset = WasmLayout.HEADER_SIZE + 4;
					for (argument in arguments) {
						offset = WasmFunctionLower.align(offset, WasmLayout.alignmentOf(argument.type));
						WasmFunctionLower.emit(body,
							[
								LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
								I32Const(offset),
								I32Add,
								LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)),
								WasmLinearWriteBarrier.store(argument.type, 0)
							]);
						offset += WasmLayout.sizeOf(argument.type);
					}
					if (cache != null) WasmFunctionLower.emit(body, [
						LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
						GlobalSet(cache),
						End
					]);
				}
			case IrOpcode.EnumIndex if (ir.valueType(ir.operand(row, 0)).match(EnumTag(_))):
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					[LocalGet(WasmFunctionLower.requiredLocal(values, value.id)), I32Eqz,
					If(null)].concat(lower.trapOrThrow(NullAccess, 1)).concat([
						End,
						LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
						I32Const(1),
						I32Sub,
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]));
			case IrOpcode.EnumIndex:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.aggregates.enumIndex(value,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
						I32Load(WasmLayout.HEADER_SIZE),
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
			case IrOpcode.EnumField:
				var output = ir.value(ir.output(row)),
					value = ir.value(ir.operand(row, 0)),
					constructor = ir.auxInt(row, 0),
					field = ir.auxInt(row, 1);
				var represented = context.representation.aggregates.enumField(value,
					constructor,
					field,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, value.id));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var enumType = switch value.type {
						case Enum(nameSym): var name = nameSym.name();
							name;
						default:
							throw new InternalError('Wasm enum field access requires an enum value, got ${compiler.ir.IrTypeIdentity.text(value.type)}');
					};
					var fieldLayout = layout.enumField(enumType, constructor, field);
					WasmFunctionLower.emit(body,
						[
							LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
							I32Const(fieldLayout.offset),
							I32Add,
							load(IrTypeTools.valueType(fieldLayout.type), 0),
							LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
						]);
				}
			case IrOpcode.IntToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					[LocalGet(WasmFunctionLower.requiredLocal(values, value.id)), (switch (value.type) {
						case I64:
							true;
						default:
							false;
					}) ? F64ConvertI64S : F64ConvertI32S,
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))]);
			case IrOpcode.IntToInt64:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
						I64ExtendI32S,
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
			case IrOpcode.Int64ToInt:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					I32WrapI64,
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.Int64ToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
						F64ConvertI64S,
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
			case IrOpcode.UnsignedToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					value.type.match(I64) ? F64ConvertI64U : F64ConvertI32U,
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.FloatToInt:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					[LocalGet(WasmFunctionLower.requiredLocal(values, value.id))].concat(value.type.match(F32)
					? [F64PromoteF32] : [])
					.concat([I32FromF64, LocalSet(WasmFunctionLower.requiredLocal(values, output.id))]));
			case IrOpcode.FloatToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var conversion:Array<WasmInstruction> = switch [value.type, output.type] {
					case [F64, F32]: [F32DemoteF64];
					case [F32, F64]: [F64PromoteF32];
					default: [];
				};
				WasmFunctionLower.emit(body,
					[LocalGet(WasmFunctionLower.requiredLocal(values, value.id))].concat(conversion)
					.concat([LocalSet(WasmFunctionLower.requiredLocal(values,
					output.id))]));
			case IrOpcode.Select:
				var output = ir.value(ir.output(row));
				var cond = ir.operand(row, 0);
				var whenTrue = ir.operand(row, 1);
				var whenFalse = ir.operand(row, 2);
				var wasmType = context.representation.values.valueType(output.type);
				var selectOp:WasmInstruction = switch wasmType {
					case I32 | I64 | F32 | F64: Select;
					default: SelectTyped(wasmType);
				};
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, whenTrue)),
					LocalGet(WasmFunctionLower.requiredLocal(values, whenFalse)),
					LocalGet(WasmFunctionLower.requiredLocal(values, cond)),
					selectOp,
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.FloatUnary:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var op:IrOpcode.IrFloatUnaryOp = ir.aux(row);
				var instr:WasmInstruction = if (output.type.match(F32)) {
					switch op {
						case Sqrt: F32Sqrt;
						case Abs: F32Abs;
						case Floor: F32Floor;
						case Ceil: F32Ceil;
						case Trunc: F32Trunc;
						case Nearest: F32Nearest;
						default: throw new InternalError('Unsupported FloatUnary op ${ir.aux(row)}');
					}
				} else {
					switch op {
						case Sqrt: F64Sqrt;
						case Abs: F64Abs;
						case Floor: F64Floor;
						case Ceil: F64Ceil;
						case Trunc: F64Trunc;
						case Nearest: F64Nearest;
						default: throw new InternalError('Unsupported FloatUnary op ${ir.aux(row)}');
					}
				};
				WasmFunctionLower.emit(body, [
					LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
					instr,
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
			case IrOpcode.RefEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				WasmFunctionLower.emit(body,
					context.representation.model.referenceIdentity([
						WasmFunctionLower.requiredLocal(values, left.id),
						WasmFunctionLower.requiredLocal(values, right.id)
					], WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.BitCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				if (!compiler.ir.IrVerifier.isValidBitCast(value.type, output.type))
					throw new InternalError('Invalid BitCast from ${value.type} to ${output.type}');
				body.push(LocalGet(WasmFunctionLower.requiredLocal(values, value.id)));
				switch [value.type, output.type] {
					case [EnumTag(_), I32] | [I32, EnumTag(_)]:
					case [F32, I32]: body.push(I32ReinterpretF32);
					case [I32, F32]: body.push(F32ReinterpretI32);
					case [F64, I64]: body.push(I64ReinterpretF64);
					case [I64, F64]: body.push(F64ReinterpretI64);
					default:
						body.push(output.type.match(I64) ? I64ExtendI32U : I32WrapI64);
				}
				body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.StringLength:
				var output = ir.value(ir.output(row)), source = ir.value(ir.operand(row, 0));
				WasmFunctionLower.emit(body,
					context.representation.model.stringLength(WasmFunctionLower.requiredLocal(values, source.id),
					WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.StringByteAt:
				var output = ir.value(ir.output(row)),
					source = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1));
				WasmFunctionLower.emit(body,
					context.representation.model.stringByteAt(WasmFunctionLower.requiredLocal(values, source.id),
					WasmFunctionLower.requiredLocal(values, index.id),
					WasmFunctionLower.requiredLocal(values, output.id),
					compiler.ir.passes.arrays.IrBoundsCheckElimination.unchecked(ir.aux(row))));
			case IrOpcode.NewObject:
				var output = ir.value(ir.output(row)), typeName = ir.symbol(row).name;
				WasmFunctionLower.emit(body, context.representation.aggregates.newObject(typeName,
					WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.NewArray:
				var output = ir.value(ir.output(row)),
					length = ir.value(ir.operand(row, 0)),
					element = switch output.type {
						case Array(e): e;
						default: throw new InternalError("NewArray requires an array type");
					},
						destLocal = WasmFunctionLower.requiredLocal(values, output.id),
						lenLocal = WasmFunctionLower.requiredLocal(values, length.id);
				var represented = context.representation.aggregates.newArray(element, lenLocal, destLocal);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var kind = compiler.ir.IrArrayNatives.kindOf(element);
					var allocName = "__array_alloc_" + kind;
					var allocFn = functions.get(IrSymbol.of(allocName).symbolId());
					if (allocFn == null)
						throw new InternalError('Missing linear array allocator $allocName');
					var instrs:Array<WasmInstruction> = [LocalGet(lenLocal), Call(allocFn), LocalSet(destLocal)];
					if (kind == "ref" && !IrTypeTools.isDynamic(element) && !element.match(Structure(_))) {
						instrs.push(LocalGet(destLocal));
						instrs.push(I32Const(lower.typeId(element)));
						instrs.push(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
					}
					WasmFunctionLower.emit(body, instrs);
				}
			case IrOpcode.ValueInit:
				var output = ir.value(ir.output(row));
				WasmFunctionLower.emit(body,
					context.representation.aggregates
					.newObject(compiler.ir.IrTypeTools.valueObjectName(output.type),
					WasmFunctionLower.requiredLocal(values, output.id)));
			case IrOpcode.FieldGet if (ir.symbol(row).name == compiler.ir.IrSymbol.CHECK_FIELD):
				var output = ir.value(ir.output(row)), object = ir.value(ir.operand(row, 0));
				var check:Array<WasmInstruction> = [
					LocalGet(WasmFunctionLower.requiredLocal(values, object.id)),
					context.representation.model.nullTest(object.type),
					If(null)
				];
				check = check.concat(lower.trapOrThrow(NullAccess, 1)).concat([
					End,
					I32Const(0),
					LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
				]);
				WasmFunctionLower.emit(body, check);
			case IrOpcode.FieldGet:
				var output = ir.value(ir.output(row)),
					object = ir.value(ir.operand(row, 0)),
					fieldName = ir.symbol(row).name;
				WasmFunctionLower.emit(body,
					context.representation.aggregates.fieldGet(object,
					fieldName,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, object.id)));
			case IrOpcode.FieldSet:
				var object = ir.value(ir.operand(row, 0)),
					fieldName = ir.symbol(row).name,
					value = ir.value(ir.operand(row, 1));
				WasmFunctionLower.emit(body,
					context.representation.aggregates.fieldSet(object,
					fieldName,
					WasmFunctionLower.requiredLocal(values, object.id),
					WasmFunctionLower.requiredLocal(values, value.id)));
			case IrOpcode.ArrayGet:
				var output = ir.value(ir.output(row)),
					array = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1));
				var represented = context.representation.aggregates.arrayGet(array,
					index,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, array.id),
					WasmFunctionLower.requiredLocal(values, index.id), IrBoundsCheckElimination.unchecked(ir.aux(row)));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					if (IrBoundsCheckElimination.unchecked(ir.aux(row))) {
						WasmFunctionLower.emit(body, [
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							WasmLinearArrays.arrayLoad(element, 0),
							LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
						]);
					} else {
						// A length is never negative, so one unsigned compare also rejects a negative index.
						var arrayBody:Array<WasmInstruction> = [
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
							I32LtU,
							If(null),
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							WasmLinearArrays.arrayLoad(element, 0),
							LocalSet(WasmFunctionLower.requiredLocal(values, output.id)),
							Else
						];
						arrayBody = arrayBody.concat(lower.trapOrThrow(IndexOutOfBounds, 1));
						arrayBody.push(End);
						WasmFunctionLower.emit(body, arrayBody);
					}
				}
			case IrOpcode.ArraySet:
				var array = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1)),
					value = ir.value(ir.operand(row, 2));
				var represented = context.representation.aggregates.arraySet(array,
					index,
					value,
					WasmFunctionLower.requiredLocal(values, array.id),
					WasmFunctionLower.requiredLocal(values, index.id),
					WasmFunctionLower.requiredLocal(values, value.id), IrBoundsCheckElimination.unchecked(ir.aux(row)));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					if (IrBoundsCheckElimination.unchecked(ir.aux(row))) {
						WasmFunctionLower.emit(body, [
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
							WasmLinearArrays.arrayStore(element, 0)
						]);
					} else {
						// As a read: one unsigned compare also rejects a negative index, and a write never lengthens the array (ADR 0031).
						var arrayBody:Array<WasmInstruction> = [
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
							I32LtU,
							If(null),
							LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(WasmFunctionLower.requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							LocalGet(WasmFunctionLower.requiredLocal(values, value.id)),
							WasmLinearArrays.arrayStore(element, 0),
							Else
						];
						arrayBody = arrayBody.concat(lower.trapOrThrow(IndexOutOfBounds, 1));
						arrayBody.push(End);
						WasmFunctionLower.emit(body, arrayBody);
					}
				}
			case IrOpcode.ArraySize:
				var output = ir.value(ir.output(row)), array = ir.value(ir.operand(row, 0));
				var represented = context.representation.aggregates.arraySize(array,
					WasmFunctionLower.requiredLocal(values, output.id),
					WasmFunctionLower.requiredLocal(values, array.id));
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else WasmFunctionLower.emit(body,
					[
						LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
					]);
			case IrOpcode.IteratorNew:
				WasmCallLower.lowerIteratorNew(lower, body, ir.value(ir.output(row)), ir.value(ir.operand(row, 0)),
					values, allocator);
			case IrOpcode.IteratorHasNext:
				var output = ir.value(ir.output(row)), iterator = ir.value(ir.operand(row, 0));
				var iteratorLocal = WasmFunctionLower.requiredLocal(values,
					iterator.id),
					represented = context.representation.aggregates.iteratorHasNext(iterator,
						WasmFunctionLower.requiredLocal(values, output.id),
						iteratorLocal);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var arrayOffset = WasmLayout.ITERATOR_ARRAY_OFFSET,
						positionOffset = WasmLayout.ITERATOR_POSITION_OFFSET;
					WasmFunctionLower.emit(body,
						[
							LocalGet(iteratorLocal),
							I32Eqz,
							If(I32),
							I32Const(0),
							Else,
							LocalGet(iteratorLocal),
							I32Load(arrayOffset),
							I32Eqz,
							If(I32),
							I32Const(0),
							Else,
							LocalGet(iteratorLocal),
							I32Load(positionOffset),
							LocalGet(iteratorLocal),
							I32Load(arrayOffset),
							I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
							I32LtS,
							End,
							End,
							LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
						]);
				}
			case IrOpcode.IteratorNext:
				var output = ir.value(ir.output(row)), iterator = ir.value(ir.operand(row, 0));
				var iteratorLocal = WasmFunctionLower.requiredLocal(values,
					iterator.id),
					represented = context.representation.aggregates.iteratorNext(iterator,
						output,
						WasmFunctionLower.requiredLocal(values, output.id),
						iteratorLocal);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
					var arrayOffset = WasmLayout.ITERATOR_ARRAY_OFFSET,
						positionOffset = WasmLayout.ITERATOR_POSITION_OFFSET,
						// An iterator walks its array's storage, which a sized integer keeps at its own width.
						element = switch iterator.type {
							case Iterator(stored): stored;
							default: output.type;
						},
							stride = WasmLayout.arrayStride(element),
							outputLocal = WasmFunctionLower.requiredLocal(values,
							output.id);
					var iteratorBody:Array<WasmInstruction> = [LocalGet(iteratorLocal), I32Eqz, If(null)];
					iteratorBody = iteratorBody.concat(lower.trapOrThrow(NullAccess, 1));
					iteratorBody = iteratorBody.concat([
						Else,
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Eqz,
						If(null)
					]);
					iteratorBody = iteratorBody.concat(lower.trapOrThrow(NullAccess, 2));
					iteratorBody = iteratorBody.concat([
						Else,
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						I32LtS,
						If(null)
					]);
					// Dynamic iterators may walk storage of any element type; read it like Array<Dynamic>. Without
					// dynamic array views every array an iterator walks as Dynamic stores references.
					var readAny = ((switch (output.type) {
						case Dyn, Structure(_):
							true;
						default:
							false;
					}) && WasmModuleSupport.declaresNative(context.program, "__array_get_any"))
						? context.representation.model.runtimeFunction("__array_get_any") : null;
					iteratorBody = iteratorBody.concat(readAny != null ? [
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						Call(readAny)
					] : [
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						I32Const(stride),
						I32Mul,
						I32Add,
						WasmLinearArrays.arrayLoad(element, 0)
					]);
					iteratorBody = iteratorBody.concat([
						LocalSet(outputLocal),
						LocalGet(iteratorLocal),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						I32Const(1),
						I32Add,
						I32Store(positionOffset),
						Else
					]);
					iteratorBody = iteratorBody.concat(lower.trapOrThrow(IteratorExhausted, 3));
					iteratorBody = iteratorBody.concat([End, End, End]);
					WasmFunctionLower.emit(body, iteratorBody);
				}
			case IrOpcode.Add:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Add, I64Add, I32Add));
			case IrOpcode.Sub:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Sub, I64Sub, I32Sub));
			case IrOpcode.Mul:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Mul, I64Mul, I32Mul));
			case IrOpcode.Div:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Div, I64DivS, I32DivS));
			case IrOpcode.Mod:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32RemS, I64RemS, I32RemS));
			case IrOpcode.BitAnd:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32And, I64And, I32And));
			case IrOpcode.BitXor:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32Xor, I64Xor, I32Xor));
			case IrOpcode.BitOr:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32Or, I64Or, I32Or));
			case IrOpcode.ShiftLeft:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32Shl, I64Shl, I32Shl));
			case IrOpcode.ShiftRight:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32ShrS, I64ShrS, I32ShrS));
			case IrOpcode.UnsignedShiftRight:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32ShrU, I64ShrU, I32ShrU));
			case IrOpcode.Less:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values,
					comparisonInstruction(left.type, F32Lt, F64Lt, I64LtS, I32LtS));
			case IrOpcode.LessEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values,
					comparisonInstruction(left.type, F32Le, F64Le, I64LeS, I32LeS));
			case IrOpcode.UnsignedLess:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64LtU : I32LtU);
			case IrOpcode.UnsignedLessEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64LeU : I32LeU);
			case IrOpcode.UnsignedDiv:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64DivU : I32DivU);
			case IrOpcode.UnsignedMod:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64RemU : I32RemU);
			case IrOpcode.Equal:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				var nullEquality = ((switch left.type {
					case Dyn:
						true;
					default:
						false;
				}) && (lower.nullValues.exists(left.id) || lower.nullValues.exists(right.id)))
					? context.representation.model.nullEquality(WasmFunctionLower.requiredLocal(values,
					(lower.nullValues.exists(left.id) ? right : left).id),
					WasmFunctionLower.requiredLocal(values, output.id)) : null;
				if (nullEquality != null) WasmFunctionLower.emit(body, nullEquality);
				else WasmFunctionLower.emit(body,
					context.representation.values.equal(WasmFunctionLower.requiredLocal(values, output.id),
					left,
					right,
					WasmFunctionLower.requiredLocal(values, left.id),
					WasmFunctionLower.requiredLocal(values, right.id)));
			case IrOpcode.Call:
				WasmCallLower.lowerCall(lower, body, row, values, functions, allocator);
			case IrOpcode.CNativeCall:
				WasmCallLower.lowerCNativeCall(lower, body, ir.value(ir.output(row)), ir.symbol(row).name,
					ir.operandValues(row, 0), values, functions);
		}
	}

	/**
	 * The load of a `MemoryLoad` or `SpanGet` element of type `type`, whose size and signedness are packed in `aux`
	 * (size << 1 | signed), from the address on the stack.
	 */
	static function memoryLoad(type:IrType, aux:Int):WasmInstruction {
		var size = aux >> 1, signed = aux & 1 != 0;
		return switch type {
			case F32: F32Load(0);
			case F64: F64Load(0);
			case I64: I64Load(0);
			default: switch size {
					case 1: signed ? I32Load8S(0) : I32Load8U(0);
					case 2: signed ? I32Load16S(0) : I32Load16U(0);
					case 4: I32Load(0);
					default: throw new InternalError('Unsupported Wasm raw memory load size $size');
				};
		};
	}

	static function objectField(layout:WasmLayout,
			object:IrValue, fieldName:String):WasmFieldLayout return switch object.type {
				case Obj(nameSym): var name = nameSym.name();
					layout.field(name, fieldName);
				default:
					throw new InternalError('Wasm field access requires an object reference, got ${compiler.ir.IrTypeIdentity.text(object.type)}');
			};

	static function arrayElement(array:IrValue):IrType return switch array.type {
		case Array(element):
			element;
		default:
			throw new InternalError('Wasm array access requires an Array reference, got ${compiler.ir.IrTypeIdentity.text(array.type)}');
	};

	static function load(type:IrType, offset:Int):WasmInstruction return switch type {
		case I64:
			I64Load(offset);
		case F32:
			F32Load(offset);
		case F64:
			F64Load(offset);
		default:
			I32Load(offset);
	};

	/** Linear Dynamic representation of a value: primitives are boxed with their runtime type id. */
	static function boxedValue(lower:WasmFunctionLower, type:IrType, source:Int, destination:Int,
			allocator:Int):Array<WasmInstruction> {
		var size = compiler.backend.wasm.WasmTarget.linearBoxSize(type);
		if (size == 0)
			return [LocalGet(source), LocalSet(destination)];
		// A Float32 boxes at its width, its value widened into a Float box's layout (WasmNumberBoxes).
		var widen = type.match(F32), id = lower.typeId(type);
		if (widen)
			type = F64;
		var box:Array<WasmInstruction> = [
			I32Const(size),
			Call(allocator),
			LocalTee(destination),
			I32Const(id),
			I32Store(0),
			LocalGet(destination),
			LocalGet(source)
		].concat(widen ? [F64PromoteF32] : []).concat([
			WasmLinearWriteBarrier.store(type, WasmLayout.DYN_PAYLOAD_OFFSET)
		]);
		return isHandleScalar(type)
			? [LocalGet(source), I32Eqz, If(null), I32Const(0), LocalSet(destination), Else].concat(box).concat([End])
			: box;
	}

	/**
	 * Copies the Dynamic in `source` to `destination` as an array, an iterator or bytes. Every such value has one header whatever
	 * its element type is, and a value with another throws, as on HashLink and Wasm GC, instead of being read as one; null passes.
	 */
	static function checkedReference(lower:WasmFunctionLower, type:IrType, source:Int,
			destination:Int):Array<WasmInstruction> {
		var header:IrType = switch type {
			case Array(_): Array(Dyn);
			case Iterator(_): Abstract(compiler.ir.IrTypeTools.HX_ITERATOR);
			default: type;
		};
		return [
			LocalGet(source),
			If(null),
			// A static closure is a tagged address, with no header to read.
			LocalGet(source),
			I32Const(1),
			I32And,
			If(null)
		].concat(lower.trapOrThrow(InvalidCast, 2)).concat([
			End,
			LocalGet(source),
			I32Load(0),
			I32Const(lower.typeId(header)),
			I32Eq,
			I32Eqz,
			If(null)
		]).concat(lower.trapOrThrow(InvalidCast, 2)).concat([
			End,
			End,
			LocalGet(source),
			LocalSet(destination)
		]);
	}

	static inline function isHandleScalar(type:IrType):Bool
		return switch type {
			case RawPtr, TypeRef: true;
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): true;
			default: false;
		};

	static function isBoxedPrimitive(type:IrType):Bool return switch type {
		case I32, Bool, I64, F64, RawPtr, TypeRef:
			true;
		case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
			true;
		default:
			false;
	};

	static function binary(body:Array<WasmInstruction>,
			output:IrValue,
			left:IrValue,
			right:IrValue,
			values:Map<Int, Int>,
			op:WasmInstruction):Void {
		WasmFunctionLower.emit(body,
			[
				LocalGet(WasmFunctionLower.requiredLocal(values, left.id)),
				LocalGet(WasmFunctionLower.requiredLocal(values, right.id)),
				op,
				LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
			]);
	}

	static function shift(body:Array<WasmInstruction>,
			output:IrValue,
			left:IrValue,
			right:IrValue,
			values:Map<Int, Int>,
			op:WasmInstruction):Void {
		body.push(LocalGet(WasmFunctionLower.requiredLocal(values, left.id)));
		body.push(LocalGet(WasmFunctionLower.requiredLocal(values, right.id)));
		if ((switch (left.type) {
			case I64:
				true;
			default:
				false;
		}) && (switch (right.type) {
			case I32:
				true;
			default:
				false;
		})) body.push(I64ExtendI32U);
		body.push(op);
		body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
	}

	static function arithmeticInstruction(type:IrType,
			f64:WasmInstruction, i64:WasmInstruction, i32:WasmInstruction):WasmInstruction return switch type {
				case F32:
					switch f64 {
						case F64Add: F32Add;
						case F64Sub: F32Sub;
						case F64Mul: F32Mul;
						case F64Div: F32Div;
						default: throw new InternalError('No Float32 form of ${ValueText.of(f64)}');
					};
				case F64:
					f64;
				case I64:
					i64;
				default:
					i32;
			};

	static function comparisonInstruction(type:IrType, f32:WasmInstruction,
			f64:WasmInstruction, i64:WasmInstruction, i32:WasmInstruction):WasmInstruction return switch type {
				case F32:
					f32;
				case F64:
					f64;
				case I64:
					i64;
				default:
					i32;
			};

	/**
	 * The number a box holds, as `target` (I32, I64, F64 or F32), through the box reader (`WasmNumberBoxes`): an integer
	 * past the Int64 range converts to a Float as unsigned; a Bool box converts as its Int, a null box reads as zero, and
	 * anything else fails the cast (ADR 0033), as on HashLink.
	 */
	static function dynamicNumber(lower:WasmFunctionLower, target:IrType, value:Int,
			output:Int):Array<WasmInstruction> {
		var placement = lower.context.placement,
			kind = placement.allocate(WasmValueType.I32),
			integer = placement.allocate(WasmValueType.I64),
			number = placement.allocate(WasmValueType.F64);
		// A Float32 reads the number as a Float does, rounded to 32 bits.
		var round:Array<WasmInstruction> = target.match(F32) ? [F32DemoteF64] : [];
		var numeric:Array<WasmInstruction> = switch target {
			case F32 | F64: WasmNumberBoxes.asFloat(kind, integer, number).concat(round);
			case I64: [
				LocalGet(kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(WasmValueType.I64), LocalGet(number),
				I64FromF64,
				Else, LocalGet(integer), End
			];
			default: [
				LocalGet(kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(WasmValueType.I32), LocalGet(number),
				I32FromF64,
				Else, LocalGet(integer), I32WrapI64, End
			];
		};
		var fromBool:Array<WasmInstruction> = switch target {
			case F32 | F64: [F64ConvertI32S].concat(round);
			case I64: [I64ExtendI32S];
			default: [];
		};
		var zero:WasmInstruction = switch target {
			case F32: F32Const(0);
			case F64: F64Const(0);
			case I64: I64Const(0);
			default: I32Const(0);
		};
		return WasmLinearRuntime.readNumberBox(lower.context.module, value, kind, integer, number)
			.concat([LocalGet(kind), If(null)])
			.concat(numeric)
			.concat([
				LocalSet(output), Else, LocalGet(value), I32Eqz, If(null), zero, LocalSet(output), Else,
				LocalGet(value),
				I32Load(0), I32Const(lower.typeId(Bool)), I32Eq, If(null), LocalGet(value),
				load(Bool, WasmLayout.DYN_PAYLOAD_OFFSET)
			])
			.concat(fromBool)
			.concat([LocalSet(output), Else])
			.concat(lower.trapOrThrow(InvalidCast, 3))
			.concat([End, End, End]);
	}
}
