package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrInstructions;
import compiler.ir.IrOpcode.IrFloatUnaryOp;
import compiler.ir.pipeline.ProgramFacts.IrNativeLowering;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedExprId;

/** Function, intrinsic, method, collection, super, closure, and constructor call lowering from `TypedBody`. */
@:allow(compiler.ir.gen)
class IrBodyCallLowering {
	/** A call's operands after its receiver. */
	static function withReceiver(receiver:IrValue, arguments:std.collections.ReadonlyArray<IrValue>):Array<IrValue> {
		var values = [receiver];
		for (argument in arguments)
			values.push(argument);
		return values;
	}

	static function lowerOperands(gen:IrGenerator, body:TypedBody, start:Int, count:Int, builder:IrBuilder,
			localTypes:IrLocalTypes, firstOwner:Bool = false):std.collections.ReadonlyArray<IrValue> {
		if (count == 0)
			return IrGenerator.EMPTY_VALUES;
		var values:Array<IrValue> = [];
		for (index in 0...count) {
			var exprId:TypedExprId = body.poolAt(start + index);
			var value = firstOwner && index == 0 ? IrBodyPlaceLowering.lowerOwnerReceiver(gen, body, exprId, builder,
				localTypes) : IrBodyLowering.lowerExpr(gen, body, exprId, builder, localTypes);
			if (builder.isTerminated())
				return IrGenerator.EMPTY_VALUES;
			values.push(value);
		}
		return values;
	}

	static function lowerLambda(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var name = body.strings[body.exprArg0At(id)];
		var envId = body.exprArg1At(id);
		if (envId < 0)
			return builder.staticClosure(name, gen.lowerType(exprType));
		return builder.instanceClosure(name, lowerEnvironment(gen, body, id, builder, localTypes),
			gen.lowerType(exprType));
	}

	/** A new environment of the lambda `id`, which has one, holding what it captures. */
	static function lowerEnvironment(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var object = builder.newObject(body.strings[body.exprArg1At(id)]);
		var meta = body.exprAuxAt(id);
		var cold = body.cold;
		var capTable = cold == null ? null : cold.captures;
		if (meta >= 0 && capTable != null) {
			var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
			for (i in 0...cCount) {
				var cap = capTable[cStart + i];
				if (cap.sourceKind == TypedBodyCapture.SRC_UNSET)
					continue;
				var capStorageType = gen.lowerType(body.types[cap.storageType]);
				var fieldType = switch cap.sourceKind {
					case TypedBodyCapture.SRC_CELL_LOCAL | TypedBodyCapture.SRC_CELL_ENV_FIELD:
						Obj(SymbolTable.intern(body.strings[cap.sourceArg1]));
					default: capStorageType;
				};
				var value = switch cap.sourceKind {
					case TypedBodyCapture.SRC_EXPRESSION:
						gen.abiBoundaryCast(builder,
							IrBodyLowering.lowerExpr(gen, body, cap.sourceArg0, builder, localTypes), capStorageType);
					case TypedBodyCapture.SRC_LOCAL:
						var loc = body.locals[cap.sourceArg0];
						gen.abiBoundaryCast(builder,
							builder.load(loc, gen.localType(localTypes, loc, "Missing captured binding")),
							capStorageType);
					case TypedBodyCapture.SRC_RECEIVER:
						gen.abiBoundaryCast(builder, builder.load(TypedLocal.RECEIVER,
							gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
							"Captured receiver has no ABI local")), capStorageType);
					case TypedBodyCapture.SRC_CELL_LOCAL:
						builder.load(gen.scratch.cellLocal(body.locals[cap.sourceArg0]),
							Obj(SymbolTable.intern(body.strings[cap.sourceArg1])));
					case TypedBodyCapture.SRC_ENV_FIELD:
						gen.abiBoundaryCast(builder,
							builder.fieldGet(builder.load(TypedLocal.RECEIVER,
							gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
							"Capture has no environment")), body.strings[cap.sourceArg0], capStorageType),
							gen.lowerType(body.types[cap.type]));
					default:
						builder.fieldGet(builder.load(TypedLocal.RECEIVER,
							gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
							"Capture has no environment")), body.strings[cap.sourceArg0],
							Obj(SymbolTable.intern(body.strings[cap.sourceArg1])));
				};
				builder.fieldSet(object, body.strings[cap.field],
					gen.sameIrType(fieldType, value.type) ? value : gen.abiBoundaryCast(builder, value,
					fieldType));
			}
		}
		return object;
	}

	static function lowerCall(gen:IrGenerator, body:TypedBody, base:Int, a0:Int, a1:Int, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var name = body.strings[a0];
		var firstChar = !name.isEmpty() ? name.utf8Bytes().get(0) : 0;
		var argsStart = a1, argsCount = body.ints[base + 4];
		var handledCall:Null<IrValue> = null;
		if (firstChar == "$".code) {
			if (name == compiler.syntax.AsyncPlan.MAKE) {
				var made = lowerEnvironment(gen, body, body.poolAt(argsStart), builder, localTypes),
					taskType = gen.lowerType(exprType);
				// A task whose result type is erased is held as any object of an erased generic class is (`lowerNew`).
				handledCall = taskType.match(Dyn) ? builder.toDyn(made) : builder.upcast(made, taskType);
			} else if (name == "$value.place" && argsCount == 1) {
				handledCall = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
			} else if (name == "$receiver.checked" && argsCount == 1) {
				var checked = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (!builder.isTerminated())
					builder.nullCheck(checked);
				handledCall = checked;
			} else if (name == "$rawptr.isNull" && argsCount == 1) {
				handledCall = builder.equal(IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder,
					localTypes), builder.constNull(RawPtr));
			} else if (name == "$rawptr.load" && argsCount == 3) {
				var ptrId:TypedExprId = body.poolAt(argsStart),
					sizeId:TypedExprId = body.poolAt(argsStart + 1),
					signedId:TypedExprId = body.poolAt(argsStart + 2);
				if (body.exprKindAt(sizeId) != KIntLiteral)
					throw new InternalError("RawPtr.load width must be constant");
				if (body.exprKindAt(signedId) != KBoolLiteral)
					throw new InternalError("RawPtr.load signedness must be constant");
				handledCall = builder.memoryLoad(IrBodyLowering.lowerExpr(gen, body, ptrId, builder, localTypes),
					gen.lowerType(exprType), body.exprArg0At(sizeId), body.exprArg0At(signedId) != 0);
			} else if (name == compiler.types.typing.calls.RawMemoryCalls.SPAN_ELEMENT && argsCount == 4) {
				var spanId:TypedExprId = body.poolAt(argsStart),
					idxId:TypedExprId = body.poolAt(argsStart + 1),
					sizeId:TypedExprId = body.poolAt(argsStart + 2),
					signedId:TypedExprId = body.poolAt(argsStart + 3);
				if (body.exprKindAt(sizeId) != KIntLiteral)
					throw new InternalError("Span element width must be constant");
				if (body.exprKindAt(signedId) != KBoolLiteral)
					throw new InternalError("Span element signedness must be constant");
				var v0 = IrBodyLowering.lowerExpr(gen, body, spanId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, idxId, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				handledCall = builder.spanGet(v0, v1, gen.lowerType(exprType), body.exprArg0At(sizeId),
					body.exprArg0At(signedId) != 0);
			} else if (name == "$rawptr.offset" && argsCount == 3) {
				var ptrId:TypedExprId = body.poolAt(argsStart),
					cntId:TypedExprId = body.poolAt(argsStart + 1),
					strideId:TypedExprId = body.poolAt(argsStart + 2);
				if (body.exprKindAt(strideId) != KIntLiteral)
					throw new InternalError("RawPtr.offset stride must be constant");
				var v0 = IrBodyLowering.lowerExpr(gen, body, ptrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, cntId, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				handledCall = builder.elementOffset(v0, v1, body.exprArg0At(strideId));
			} else if (name == "$rawptr.byteOffset" && argsCount == 2) {
				var v0 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				handledCall = builder.pointerOffset(v0, v1);
			} else if (name == "$reactive.changeEquals" && argsCount == 2) {
				var leftId:TypedExprId = body.poolAt(argsStart),
					rightId:TypedExprId = body.poolAt(argsStart + 1);
				var v0 = IrBodyLowering.lowerExpr(gen, body, leftId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, rightId, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				handledCall = IrTypeTools.isDynamic(v0.type)
					? IrValueAndArrayLowering.lowerDynamicChangeEquality(gen, v0, v1, builder,
					localTypes) : builder.equal(IrValueAndArrayLowering.observableFieldChanged(gen,
					body.types[body.exprTypeAt(leftId)],
					v0, v1, builder, localTypes), builder.constBool(false));
			} else if (name == "$optional-cell-local" && argsCount == 1) {
				var markerId:TypedExprId = body.poolAt(argsStart);
				if (body.exprKindAt(markerId) != KLocal)
					throw new InternalError("Invalid local cell place");
				handledCall = builder.load(gen.scratch.cellLocal(body.locals[body.exprArg0At(markerId)]),
					gen.lowerType(exprType));
			} else if (name == "$optional-cell-captured" && argsCount == 1) {
				var markerId:TypedExprId = body.poolAt(argsStart);
				if (body.exprKindAt(markerId) != KLocal)
					throw new InternalError("Invalid captured cell place");
				var capName = body.locals[body.exprArg0At(markerId)].text;
				var owner = gen.environmentType(localTypes, "Captured cell", capName);
				handledCall = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), capName,
					gen.lowerType(exprType));
			} else if (name == "$rawptr.ref.flat" && argsCount == 2) {
				var recordName = IrValueAndArrayLowering.valueRepresentationName(gen, exprType);
				if (recordName == null)
					throw new InternalError('RawPtr.ref lost its concrete value record type: $exprType');
				handledCall = IrValueAndArrayLowering.lowerFlatValueLoad(gen, recordName,
					IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes), builder, [],
					IrBodyPlaceLowering.flatPlacesOf(body, body.poolAt(argsStart + 1)));
			} else if ((name == "$rawptr.load.flat" || name == "$rawptr.ref.flat") && argsCount == 1) {
				var flatName = IrValueAndArrayLowering.flatValueObjectName(gen, exprType);
				if (flatName == null)
					throw new InternalError('RawPtr flat load lost its concrete value record type: $exprType');
				handledCall = IrValueAndArrayLowering.lowerFlatValueLoad(gen, flatName,
					IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes), builder, []);
			} else if (name == "$rawptr.store" && argsCount == 3) {
				var ptrId:TypedExprId = body.poolAt(argsStart),
					valId:TypedExprId = body.poolAt(argsStart + 1),
					sizeId:TypedExprId = body.poolAt(argsStart + 2);
				if (body.exprKindAt(sizeId) != KIntLiteral)
					throw new InternalError("RawPtr.store width must be constant");
				var v0 = IrBodyLowering.lowerExpr(gen, body, ptrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.memoryStore(v0, v1, body.exprArg0At(sizeId));
				handledCall = builder.constVoid();
			} else if (name == "$rawptr.store.flat" && argsCount == 2) {
				var ptrId:TypedExprId = body.poolAt(argsStart),
					valId:TypedExprId = body.poolAt(argsStart + 1);
				var valType = body.types[body.exprTypeAt(valId)];
				var flatName = IrValueAndArrayLowering.flatValueObjectName(gen, valType);
				if (flatName == null)
					throw new InternalError('RawPtr flat store lost its concrete value record type: $valType');
				var v0 = IrBodyLowering.lowerExpr(gen, body, ptrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.lowerFlatValueStore(gen, flatName, v0, v1, builder, []);
				handledCall = builder.constVoid();
			} else if (name == "$rawptr.frameBytes" && argsCount == 1) {
				handledCall = builder.call(compiler.ir.passes.IrTargetLowering.FRAME_BYTES,
					[IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)], RawPtr);
			} else if (name == "$map.floatKeyEquals" && argsCount == 2) {
				var v0 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				handledCall = IrValueAndArrayLowering.lowerFloatMapKeyEquality(gen, v0, v1, builder,
					localTypes);
			}
		} else if (firstChar == "_".code) {
			if (name == "__iterator_new" && argsCount == 1) {
				var srcId:TypedExprId = body.poolAt(argsStart);
				var arrId:TypedExprId = body.exprKindAt(srcId) == KToDynamic ? body.exprArg0At(srcId) : srcId;
				var targetId:TypedExprId = body.types[body.exprTypeAt(arrId)].match(TArray(_)) ? arrId : srcId;
				handledCall = builder.iteratorNew(IrBodyLowering.lowerExpr(gen, body, targetId, builder, localTypes));
			} else if ((name == "__iterator_has_next" || name == "__iterator_next") && argsCount == 1) {
				var iterator:TypedExprId = body.poolAt(argsStart);
				var nextType:Null<IrType> = name == "__iterator_next" ? gen.lowerType(exprType) : null;
				var source = IrBodyControlFlow.immediateIteratorArray(gen, body, iterator, nextType);
				// Lower the entire source once, including effects of elements after the first.
				var value = IrBodyLowering.lowerExpr(gen, body, source, builder, localTypes);
				if (builder.isTerminated())
					return value;
				if (source == iterator)
					handledCall = nextType == null
						? builder.iteratorHasNext(value) : builder.iteratorNext(value, nextType);
				else
					handledCall = nextType == null ? builder.less(builder.constInt(0), builder.arraySize(value))
						: IrValueAndArrayLowering.elementGet(gen, builder, value, builder.constInt(0), nextType,
						exprType);
			} else if (name == "__std_string" && argsCount == 1) {
				// A target with natives that print an Int or a Float without boxing it calls them (`IrTargetLowering`).
				handledCall = builder.call(name,
					[IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)],
					gen.lowerType(exprType));
			} else if (name == "__array_clear_slot" && argsCount == 2) {
				var v0 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				var element = IrValueAndArrayLowering.arrayElementType(gen, v0);
				if (element == null)
					throw new InternalError("An array slot clear lost its array operand");
				// A value object has no default to store: the element is made empty, by its array's storage
				// (`IrValueArrayElementRewrite`).
				if (IrValueAndArrayLowering.arrayValueElement(gen, element))
					builder.call(IrValueArrayElementRewrite.CLEAR_SLOT, [v0, v1], Void);
				else
					IrValueAndArrayLowering.elementSet(gen, builder, v0, v1,
						IrInstructions.zero(builder, element));
				handledCall = builder.constVoid();
			} else if (name == "__reference_equal" && argsCount == 2) {
				var args = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
				handledCall = builder.refEqual(args[0], args[1]);
			}
		} else if (argsCount == 1 && (firstChar == "s".code || firstChar == "r".code)
			&& (name == StdlibNames.INT64_TO_INT || name == StdlibNames.INT64_TO_FLOAT
			|| name == StdlibNames.VALUE_TEXT_OF)) {
			if (name == StdlibNames.INT64_TO_INT) {
				handledCall = builder.int64ToInt(IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder,
					localTypes));
			} else if (name == StdlibNames.INT64_TO_FLOAT) {
				handledCall = builder.int64ToFloat(IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder,
					localTypes));
			} else {
				handledCall = builder.call(name,
					[IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)],
					gen.lowerType(exprType));
			}
		}
		if (handledCall != null)
			return handledCall;
		var lowering = gen.facts.nativeLowering(name);
		if (lowering == IrNativeLowering.None && firstChar == "_".code)
			lowering = IrNativeLowering.byIntrinsic(name, argsCount);
		if (lowering != IrNativeLowering.None) {
			var lowered = lowerNativeOpcode(gen, body, lowering, name, argsStart, argsCount, exprType, builder,
				localTypes);
			if (lowered != null)
				return lowered;
		}
		var specPlace = (argsCount > 0 && compiler.semantic.GeneratedNames.isSpecialization(name)
			&& IrBodyPlaceLowering.hasSpecialPlace(gen, body, body.poolAt(argsStart)))
			? IrBodyPlaceLowering.optionalFieldPlaceInBody(gen, body, body.poolAt(argsStart)) : null;
		if (specPlace != null) {
			var owner = IrBodyPlaceLowering.prepareBodyOptionalFieldPlace(gen, body, specPlace, builder, localTypes),
				arguments = lowerOperands(gen, body, argsStart + 1, argsCount - 1, builder, localTypes),
				declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, specPlace.field),
				receiver = builder.load(owner.local, owner.type);
			if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
				receiver = builder.upcast(receiver, Obj(SymbolTable.intern(declaring)));
			return builder.call(IrOptionalFieldPlaces.callName(specPlace.field, name, specPlace.path),
				withReceiver(receiver, arguments), gen.lowerType(exprType));
		}
		var directBase = argsCount > 0 && IrBodyPlaceLowering.isCurrentObjectInBody(body, body.poolAt(argsStart))
			&& IrTypeLowering.directBaseMethod(gen, name, localTypes);
		return builder.call(name, lowerOperands(gen, body, argsStart, argsCount, builder, localTypes, directBase),
			gen.lowerType(exprType));
	}

	static function lowerNativeOpcode(gen:IrGenerator, body:TypedBody, lowering:IrNativeLowering, name:String,
			argsStart:Int, argsCount:Int, exprType:CompilerType, builder:IrBuilder,
			localTypes:IrLocalTypes):Null<IrValue> {
		return switch lowering {
			case None: null;
			case StringLength if (argsCount == 1):
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				builder.isTerminated() ? arg : builder.stringLength(arg);
			case StringByteAt if (argsCount == 2):
				var args = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
				builder.isTerminated() ? builder.constVoid() : builder.stringByteAt(args[0], args[1]);
			case FloatSqrt | FloatAbs | FloatFloor | FloatCeil | FloatTrunc | FloatNearest if (argsCount == 1):
				var outType = gen.lowerType(exprType);
				if (!outType.match(F64) && !outType.match(F32))
					return null;
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return arg;
				var floatOp:IrFloatUnaryOp = switch lowering {
					case FloatSqrt: Sqrt;
					case FloatAbs: Abs;
					case FloatFloor: Floor;
					case FloatCeil: Ceil;
					case FloatTrunc: Trunc;
					default: Nearest;
				};
				gen.sameIrType(arg.type, outType) ? builder.floatUnary(floatOp, arg)
					: builder.call(name, [arg], outType);
			case FloatFloorInt | FloatCeilInt | FloatRoundInt if (argsCount == 1):
				var outType = gen.lowerType(exprType);
				if (!outType.match(I32))
					return null;
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return arg;
				if (!arg.type.match(F64))
					return builder.call(name, [arg], outType);
				switch lowering {
					case FloatFloorInt: builder.floatToInt(builder.floatUnary(Floor, arg));
					case FloatCeilInt: builder.floatToInt(builder.floatUnary(Ceil, arg));
					default: builder.floatToInt(builder.floatUnary(Floor, builder.add(arg, builder.constFloat(0.5))));
				}
			case FloatIsNaN if (argsCount == 1):
				var outType = gen.lowerType(exprType);
				if (!outType.match(Bool))
					return null;
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return arg;
				arg.type.match(F64) || arg.type.match(F32)
					? builder.equal(builder.equal(arg, arg), builder.constBool(false))
					: builder.call(name, [arg], outType);
			case FloatIsFinite if (argsCount == 1):
				var outType = gen.lowerType(exprType);
				if (!outType.match(Bool))
					return null;
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return arg;
				arg.type.match(F64)
					? builder.lessEqual(builder.floatUnary(Abs, arg), builder.constFloat(1.7976931348623157e308))
					: builder.call(name, [arg], outType);
			case BitCastF64ToI64 | BitCastI64ToF64 | BitCastF32ToI32 | BitCastI32ToF32 if (argsCount == 1):
				var outType = gen.lowerType(exprType);
				var arg = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
				if (builder.isTerminated())
					return arg;
				compiler.ir.IrVerifier.isValidBitCast(arg.type, outType) ? builder.bitCast(arg, outType)
					: builder.call(name, [arg], outType);
			default: null;
		};
	}

	static function lowerCollectionCall(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var recId:TypedExprId = body.exprArg0At(id);
		var written = body.strings[body.exprArg1At(id)];
		var operation = switch written {
			case "keyArray": "keys";
			case "valueArray": "values";
			default: written;
		};
		var recType = body.types[body.exprTypeAt(recId)];
		var meta = body.exprAuxAt(id);
		var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var lowered:Array<IrValue> = [];
		var recVal = IrBodyLowering.lowerExpr(gen, body, recId, builder, localTypes);
		if (!builder.isTerminated()) {
			lowered.push(recVal);
			for (i in 0...argsCount) {
				var v = IrBodyLowering.lowerExpr(gen, body, body.poolAt(argsStart + i), builder, localTypes);
				if (builder.isTerminated()) {
					lowered.truncate(0);
					break;
				}
				lowered.push(v);
			}
		}
		if (lowered.length == 0)
			return recVal;
		return switch recType {
			case TArray(element) if ((operation == "value_index_of" || operation == "index_of")
				&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
				IrValueAndArrayLowering.lowerValueArrayIndexOf(gen, builder, localTypes, element, lowered);
			case TArray(element) if (operation == "remove"
				&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
				IrValueAndArrayLowering.lowerValueArrayRemove(gen, builder, localTypes, element, lowered);
			case TArray(element):
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, operation, lowered,
					gen.lowerType(exprType));
			case TMap(key, value) if (operation == "set"):
				IrMapLowering.lowerMapSet(gen, builder, lowered[0], lowered[1], lowered[2], key, value);
			case TMap(key, value) if (operation == "keys"):
				IrMapLowering.lowerMapKeys(gen, builder, localTypes, lowered[0], key, value);
			case TMap(key, value):
				var arguments = lowered.slice(1);
				if ((operation == "exists" || operation == "remove") && arguments.length > 0)
					arguments[0] = IrMapLowering.lowerMapKey(gen, builder, arguments[0], key);
				IrMapLowering.lowerSpecializedMapCall(gen, builder, lowered[0], operation, arguments, key,
					value,
					gen.lowerType(exprType));
			default: throw new InternalError("Collection operation requires an Array or Map receiver");
		};
	}

	static function lowerClosureCall(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var calleeId:TypedExprId = body.exprArg0At(id);
		var argsStart = body.exprArg1At(id), argsCount = body.exprAuxAt(id);
		var calleeVal = IrBodyLowering.lowerExpr(gen, body, calleeId, builder, localTypes);
		if (builder.isTerminated())
			return calleeVal;
		var loweredArgs = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
		if (builder.isTerminated())
			return calleeVal;
		return builder.callClosure(calleeVal, loweredArgs, gen.lowerType(exprType));
	}

	static function lowerNew(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var typeName = body.strings[body.exprArg0At(id)];
		var hasConstructor = body.exprArg1At(id) != 0;
		var meta = body.exprAuxAt(id);
		var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var resultType = gen.lowerType(exprType),
			physicalName = switch resultType {
				case Obj(nameSym): var name = nameSym.name();
					name;
				default: typeName;
			};
		if (gen.facts.isValueClass(physicalName)) {
			var constructed = hasConstructor ? builder.call('$physicalName.new',
				lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
				Obj(SymbolTable.intern(physicalName))) : builder.valueInit(physicalName);
			return switch resultType {
				case Dyn: builder.toDyn(constructed);
				default: constructed;
			};
		}
		var object = builder.newObject(physicalName),
			objectType:IrType = Obj(SymbolTable.intern(physicalName)),
			objectLocal = builder.internalLocal('new-object');
		localTypes.set(objectLocal, objectType);
		builder.store(objectLocal, object);
		for (array in gen.erasedArrayElements(exprType, physicalName))
			builder.fieldSet(builder.load(objectLocal, objectType), array.field,
				builder.typeValue(array.element));
		if (gen.facts.observableStateOwner(physicalName) != null)
			builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
				[builder.toDyn(builder.load(objectLocal, objectType))], Void);
		if (hasConstructor) {
			var loweredArguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
				constructorArgs:Array<IrValue> = [builder.load(objectLocal, objectType)];
			for (argument in loweredArguments)
				constructorArgs.push(argument);
			builder.call('$physicalName.new', constructorArgs, Void);
		}
		var constructed = builder.load(objectLocal, objectType);
		return resultType.match(Dyn) ? builder.toDyn(constructed) : constructed;
	}

	static function lowerMethodCall(gen:IrGenerator, body:TypedBody, base:Int, a0:Int, a1:Int, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var objId:TypedExprId = a0;
		var name = body.strings[a1];
		var meta = body.ints[base + 4];
		var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var place = IrBodyPlaceLowering.hasSpecialPlace(gen, body, objId)
			? IrBodyPlaceLowering.optionalFieldPlaceInBody(gen, body, objId) : null;
		var arrayPlace = (place == null && IrBodyPlaceLowering.hasSpecialPlace(gen, body, objId))
			? IrBodyPlaceLowering.arrayValuePlaceInBody(gen, body, objId) : null;
		if (place != null) {
			var owner = IrBodyPlaceLowering.prepareBodyOptionalFieldPlace(gen, body, place, builder, localTypes),
				arguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
				declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
				receiver = builder.load(owner.local, owner.type);
			if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
				receiver = builder.upcast(receiver, Obj(SymbolTable.intern(declaring)));
			return builder.call(IrOptionalFieldPlaces.callName(place.field, name, place.path),
				withReceiver(receiver, arguments), gen.lowerType(exprType));
		}
		if (arrayPlace != null && IrBodyPlaceLowering.simpleBodyArrayValuePath(gen, arrayPlace)) {
			var arrVal = IrBodyLowering.lowerExpr(gen, body, arrayPlace.array, builder, localTypes);
			if (builder.isTerminated())
				return arrVal;
			var idxVal = IrBodyLowering.lowerExpr(gen, body, arrayPlace.index, builder, localTypes);
			if (builder.isTerminated())
				return idxVal;
			var rootCompilerType = body.types[body.exprTypeAt(arrayPlace.root)],
				rootType = gen.lowerType(rootCompilerType),
				rootLocal = new TypedLocal('$'
					+ 'array-method-place-root:${gen.scratch.arrayValuePlaceSerial++}'),
				receiverLocal = new TypedLocal('$'
					+ 'array-method-place-receiver:${gen.scratch.arrayValuePlaceSerial - 1}');
			var previous = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
			var root = IrValueAndArrayLowering.elementGet(gen, builder, arrVal, idxVal, rootType,
				rootCompilerType);
			builder.restoreSource(previous);
			localTypes.set(rootLocal, rootType);
			builder.store(rootLocal, root);
			var receiver = IrBodyPlaceLowering.lowerWithArrayValueRoot(gen, body, objId, arrayPlace, rootLocal,
				rootCompilerType, builder, localTypes);
			localTypes.set(receiverLocal, receiver.type);
			builder.store(receiverLocal, receiver);
			var arguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
			return builder.methodCall(builder.load(receiverLocal, receiver.type),
				IrGenerator.lastSegment(name), arguments, gen.lowerType(exprType));
		}
		var receiver = IrBodyPlaceLowering.lowerOwnerReceiver(gen, body, objId, builder, localTypes);
		if (builder.isTerminated())
			return receiver;
		var callArgs = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
		if (builder.isTerminated())
			return receiver;
		var method = IrGenerator.lastSegment(name);
		var objType = body.types[body.exprTypeAt(objId)];
		var retIr = gen.lowerType(exprType);
		if (receiver.type.match(Dyn) && gen.isErasedGenericOwner(objType))
			return builder.call(gen.erasedOwnerOperation(objType, "call", method),
				withReceiver(receiver, callArgs),
				retIr);
		var typedInterface:Null<String> = null;
		var argIrTypes:Null<Array<IrType>> = null;
		switch objType {
			case TInstance(NominalKind.Class, _, _):
			default:
				argIrTypes = [for (argument in callArgs) argument.type];
				typedInterface = IrTypeLowering.typedInterfaceForCall(gen, objType, method, retIr, argIrTypes);
		}
		if (typedInterface == null || argIrTypes == null)
			return builder.methodCall(receiver, method, callArgs, retIr,
				gen.scratch.loweringScopedDisposal || IrBodyPlaceLowering.temporaryValueCopyInBody(body, objId));
		return builder.call(IrTypedDispatch.callName(typedInterface, method, argIrTypes, retIr),
			withReceiver(receiver, callArgs), retIr);
	}

	static function lowerSuperCall(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var owner = body.strings[body.exprArg0At(id)];
		var loweredArguments = lowerOperands(gen, body, body.exprArg1At(id), body.exprAuxAt(id), builder, localTypes);
		var receiverType = gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
			"A super call outside a method"),
			physicalBase = switch receiverType {
				case Obj(nameSym): var name = nameSym.name();
					gen.facts.classBase(name);
				default: owner;
			};
		return builder.call(physicalBase + ".new",
			withReceiver(builder.load(TypedLocal.RECEIVER, receiverType), loweredArguments), Void);
	}

	static function lowerMethodRef(gen:IrGenerator, body:TypedBody, base:Int, a0:Int, a1:Int, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var objId:TypedExprId = a0;
		var name = body.strings[a1];
		var dynCode = body.ints[base + 4];
		var objType = body.types[body.exprTypeAt(objId)];
		var dispatched = compiler.types.typing.calls.DefaultArguments.dispatchTarget(name),
			method = dispatched == null ? name : dispatched,
			separator = method.findLast("."),
			owner = separator == null ? "" : method.slice(method.startIndex(), separator),
			member = IrGenerator.lastSegment(method),
			closureType = gen.lowerType(exprType);
		var typedDispatch:Null<String> = null;
		switch closureType {
			case Function(arguments, result):
				var interfaceName = IrTypeLowering.typedInterfaceForCall(gen, objType, member, result, arguments);
				if (interfaceName != null)
					typedDispatch = IrTypedDispatch.callName(interfaceName, member, arguments, result);
			default:
		}
		var target = typedDispatch != null ? typedDispatch : IrTypeLowering.dispatchesVirtually(gen, objType)
			? IrMethodReferences.name(owner,
			dynCode == 2 ? IrMethodReferences.dynamicSlot(member) : member,
			compiler.semantic.SemanticSignature.type(objType),
			compiler.semantic.SemanticSignature.type(exprType)) : name;
		return builder.instanceClosure(target, IrBodyLowering.lowerExpr(gen, body, objId, builder, localTypes),
			closureType);
	}
}
