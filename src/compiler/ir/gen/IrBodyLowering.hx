package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrReferenceIdentity;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.TypedBody.TypedStmtKind;

typedef BodyOptionalFieldPlace = {
	final ownerKind:Int; // 0=expr, 1=local, 2=localCell, 3=capturedCell
	final ownerExpr:TypedExprId;
	final ownerLocal:Null<TypedLocal>;
	final ownerIrType:Null<IrType>;
	final ownerCellClass:Null<String>;
	final ownerCaptureName:Null<String>;
	final field:String;
	final path:Array<String>;
	final checkedDepth:Int; // -1 if none
}

/**
 * Direct columnar lowering from `TypedBody` into `IrBuilder`, avoiding `TypedStatement` /
 * `TypedExpression` / `SourceSpan` re-allocation during IR generation.
 *
 * Every statement and expression kind lowers directly from `TypedBody`'s flat integer/byte columns
 * with zero AST reconstruction. Control flow, switches, value places, and calls delegate to
 * `IrBodyControlFlow`, `IrBodySwitchLowering`, `IrBodyPlaceLowering`, and `IrBodyCallLowering`.
 */
@:allow(compiler.ir.gen)
class IrBodyLowering {
	public static function lowerRoot(gen:IrGenerator, body:TypedBody, builder:IrBuilder,
			localTypes:IrLocalTypes, scopeEnd:Int):Void {
		lowerStmts(gen, body, body.rootStart, body.rootCount, builder, localTypes, scopeEnd);
	}

	static inline function stmtsScopeEnd(body:TypedBody, start:Int, count:Int, fallback:Int):Int
		return count == 0 ? fallback : body.stmtSpanEndAt(body.poolAt(start + count - 1));

	static function isNullExpr(body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap | KToDynamic:
				body.exprKindAt(body.exprArg0At(id)) == KNullLiteral;
			default: false;
		};
	}

	static function isNullableEnumExpr(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		if (IrSwitchLowering.isNullableEnumType(gen, body.types[body.exprTypeAt(id)]))
			return true;
		return switch body.exprKindAt(id) {
			case KCast | KAbiCast: isNullableEnumExpr(gen, body, body.exprArg0At(id));
			default: false;
		};
	}

	static function nullableScalarEqualityInBody(gen:IrGenerator, body:TypedBody, a:TypedExprId, b:TypedExprId):Bool {
		if (isNullExpr(body, a) || isNullExpr(body, b))
			return false;
		var lt = gen.lowerType(body.types[body.exprTypeAt(a)]),
			rt = gen.lowerType(body.types[body.exprTypeAt(b)]);
		if (!compiler.ir.IrTypeIdentity.same(lt, rt))
			return false;
		return IrValueAndArrayLowering.isNullableScalar(lt);
	}

	/** Whether `id` is a boundary cast the typer proved (`TypedParameterSource.proven`). */
	static function provenBoundary(body:TypedBody, id:TypedExprId):Bool {
		var extraId = body.exprExtraAt(id);
		if (extraId < 0 || body.exprKindAt(id) != KAbiCast)
			return false;
		var cold = body.cold;
		if (cold == null || cold.extras == null)
			return false;
		var source = cold.extras[extraId].parameterSource;
		return source != null && source.proven == true;
	}

	/**
	 * Whether a `Dyn` proven to be of `target` is that value itself, so the cast to it can be proven (`IrBuilder.provenCast`): an
	 * object of a class with identity, a String or an interface value. An array's cast also gives a dynamic array's storage its
	 * element type, which a view of it relies on, so it is always checked.
	 */
	static function provenReference(gen:IrGenerator, target:IrType):Bool
		return switch target {
			case Obj(nameSym): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			case Bytes, Virtual(_): true;
			default: false;
		};

	/**
	 * Reference targets that `$receiver:check` can guard against `null` when a `Dyn`/`SharedRef` crosses into a
	 * non-nullable slot in strict code (ADR 0041 Stage 2). Value classes, scalars, `EnumTag` (`I32`), and `Nullable`
	 * boxes are excluded.
	 */
	static function isCheckableNonNullTarget(gen:IrGenerator, target:IrType):Bool
		return switch target {
			case Obj(nameSym): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			case Bytes, ManagedBytes, TypeRef, Array(_), Enum(_), Virtual(_), Structure(_), Iterator(_),
				Function(_, _): true;
			default: false;
		};

	static inline function storageTypeOf(body:TypedBody, id:TypedExprId):Null<CompilerType>
		return body.exprStorageTypeAt(id);

	static function hasMapKeySource(body:TypedBody, id:TypedExprId):Bool {
		var extraId = body.exprExtraAt(id);
		if (extraId < 0)
			return false;
		var cold = body.cold;
		return cold != null && cold.extras != null && cold.extras[extraId].mapKeySource != TypedExprId.NONE;
	}

	static inline function isStringAddType(gen:IrGenerator, type:CompilerType):Bool {
		return switch type {
			case TString: true;
			case TInt | TFloat | TInt64 | TNativeScalar(_): false;
			default: gen.lowerType(type).match(Bytes);
		};
	}

	static inline function isScalarNonNullType(type:CompilerType):Bool {
		return switch type {
			case TInt | TFloat | TBool | TInt64 | TNativeScalar(_): true;
			default: false;
		};
	}

	/** Integer literals carry the key itself, strings an index in the body's interned strings. */
	static function distinctLiteralKeys(body:TypedBody, start:Int, count:Int):Bool {
		var seen:Map<Int, Bool> = [];
		for (i in 0...count) {
			var key:TypedExprId = body.poolAt(start + 2 * i);
			switch body.exprKindAt(key) {
				case KIntLiteral | KStringLiteral:
					var value = body.exprArg0At(key);
					if (seen.exists(value)) return false;
					seen.set(value, true);
				default: return false;
			}
		}
		return true;
	}

	static function lowerStmts(gen:IrGenerator, body:TypedBody, start:Int, count:Int, builder:IrBuilder,
			localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var loops = gen.loopContexts;
		var ints = body.ints;
		var bytes = body.bytes;
		var files = body.files;
		var cold = body.cold;
		var spanFiles = cold == null ? null : cold.spanFiles;
		var singleFile = spanFiles == null && files.length > 0 ? files[0] : null;
		var exprCount = body.exprCount;
		var stmtTableBase = body.stmtBase;
		var poolBase = body.poolBase;
		for (statementIndex in 0...count) {
			if (builder.isTerminated())
				break;
			var stmtId:TypedStmtId = ints[poolBase + start + statementIndex];
			var sBase = stmtTableBase + (cast stmtId:Int) * TypedBody.STMT_STRIDE;
			var spanFile = singleFile;
			if (spanFile == null) {
				if (spanFiles == null)
					throw new InternalError("A body with statements names no source file");
				spanFile = files[spanFiles[exprCount + (cast stmtId:Int)]];
			}
			var packed = ints[sBase];
			var spanStart:Int, spanEnd:Int;
			if (packed >= 0) {
				spanStart = packed >>> 12;
				spanEnd = spanStart + (packed & 0xFFF);
			} else {
				var lp = (~packed) * 2;
				spanStart = body.longSpanAt(lp);
				spanEnd = body.longSpanAt(lp + 1);
			}
			builder.atCoords(spanFile, spanStart, spanEnd);
			var sArg0 = ints[sBase + 1];
			var sArg1 = ints[sBase + 2];
			var sArg2 = ints[sBase + 3];
			switch (cast bytes[exprCount + (cast stmtId:Int)]:TypedStmtKind) {
				case SDefer:
					var deferSpan = new SourceSpan(spanFile, spanStart, spanEnd);
					IrBodyControlFlow.lowerCleanupRegionInBody(gen, body, sArg0, sArg1, start + statementIndex + 1,
						count - statementIndex - 1, deferSpan, sArg2 != 0, builder, localTypes, scopeEnd);
					return;
				case SDeclare:
					var local = body.locals[sArg0];
					var type = body.types[sArg1];
					localTypes.set(local, gen.lowerType(type));
					builder.debugLocalCoords(local, spanFile, spanStart, spanEnd, scopeEnd);
					var cellClass = gen.scratch.cells.get(local);
					if (cellClass != null) {
						localTypes.set(gen.scratch.cellLocal(local), Obj(SymbolTable.intern(cellClass)));
						builder.store(gen.scratch.cellLocal(local), builder.newObject(cellClass));
					}
				case SVar:
					var local = body.locals[sArg0];
					var initId:TypedExprId = sArg1;
					builder.debugLocalCoords(local, spanFile, spanStart, spanEnd, scopeEnd);
					if (body.exprKindAt(initId) == KCall && body.strings[body.exprArg0At(initId)] == "$value.place"
						&& body.exprAuxAt(initId) == 1)
						IrBodyPlaceLowering.lowerValuePlaceVar(gen, body, local, initId, builder, localTypes);
					else if (local.asyncSlot != null && body.exprKindAt(initId) == KArrayLiteral
						&& body.exprArg1At(initId) == 0)
						// A slot of an `async` body is made empty, as its type may have no value yet, and has room for the one it holds.
						gen.initializeLocal(local,
							IrValueAndArrayLowering.lowerArrayAllocation(gen, builder,
							switch body.types[body.exprTypeAt(initId)] {
								case TArray(element): element;
								default: throw new InternalError("A slot of an async body is no array");
							}, builder.constInt(1)), builder, localTypes);
					else
						gen.initializeLocal(local, lowerExpr(gen, body, initId, builder, localTypes), builder,
							localTypes);
				case SAssign:
					var local = body.locals[sArg0];
					var loweredValue = lowerExpr(gen, body, sArg1, builder, localTypes),
						cellClass = gen.scratch.cells.get(local);
					if (!builder.isTerminated())
						if (cellClass == null)
							builder.store(local, loweredValue);
						else
							builder.fieldSet(builder.load(gen.scratch.cellLocal(local),
								Obj(SymbolTable.intern(cellClass))), "value",
								loweredValue);
				case SCapturedAssign:
					var name = body.strings[sArg0];
					var owner = gen.environmentType(localTypes, "Captured assignment", name),
						cellClass = gen.scratch.cellCaptures.get(name);
					var loweredValue = lowerExpr(gen, body, sArg1, builder, localTypes);
					if (!builder.isTerminated()) {
						var environment = builder.load(TypedLocal.RECEIVER, owner);
						// Without a cell the field is the closure's own (`CaptureUnset`).
						if (cellClass == null)
							builder.fieldSet(environment, name, loweredValue);
						else
							builder.fieldSet(builder.fieldGet(environment, name, Obj(SymbolTable.intern(cellClass))),
								"value", loweredValue);
					}
				case SFieldAssign:
					var zeroStores = gen.scratch.zeroStores;
					if (zeroStores != null && zeroStores.exists(cast stmtId))
						continue;
					var objId:TypedExprId = sArg0;
					var name = body.strings[sArg1];
					var valId:TypedExprId = sArg2;
					var objType = body.types[body.exprTypeAt(objId)];
					if (gen.observableFieldBit(objType, name) != null || gen.isErasedGenericOwner(objType)
						|| IrBodyPlaceLowering.hasSpecialPlace(gen, body, objId)
						|| IrValueAndArrayLowering.optionalStoredFieldOwner(gen, gen.lowerType(objType), name) != null)
						{
						IrBodyPlaceLowering.lowerFieldAssignSpecial(gen, body, objId, objType, name, valId, builder,
							localTypes);
					} else {
						var v0 = lowerExpr(gen, body, objId, builder, localTypes);
						if (!builder.isTerminated()) {
							var v1 = lowerExpr(gen, body, valId, builder, localTypes);
							if (!builder.isTerminated())
								builder.fieldSet(v0, name, v1);
						}
					}
				case SStaticFieldAssign:
					var name = body.strings[sArg0];
					var field = body.strings[sArg1];
					var loweredValue = lowerExpr(gen, body, sArg2, builder, localTypes);
					if (!builder.isTerminated())
						builder.globalSet(name + "." + field, loweredValue);
				case SIndexAssign:
					var v0 = lowerExpr(gen, body, sArg0, builder, localTypes);
					if (!builder.isTerminated()) {
						var v1 = lowerExpr(gen, body, sArg1, builder, localTypes);
						if (!builder.isTerminated()) {
							var v2 = lowerExpr(gen, body, sArg2, builder, localTypes);
							if (!builder.isTerminated())
								IrValueAndArrayLowering.elementSet(gen, builder, v0, v1, v2);
						}
					}
				case SMapAssign:
					var mapId:TypedExprId = sArg0;
					var mapType = switch body.types[body.exprTypeAt(mapId)] {
						case TMap(keyType, valueType): {key: keyType, value: valueType};
						default: throw new InternalError("Map assignment requires a map value");
					};
					var v0 = lowerExpr(gen, body, mapId, builder, localTypes);
					if (!builder.isTerminated()) {
						var v1 = lowerExpr(gen, body, sArg1, builder, localTypes);
						if (!builder.isTerminated()) {
							var v2 = lowerExpr(gen, body, sArg2, builder, localTypes);
							if (!builder.isTerminated())
								IrMapLowering.lowerMapSet(gen, builder, v0, v1, v2, mapType.key, mapType.value);
						}
					}
				case SReturn:
					var returnValue = lowerExpr(gen, body, sArg0, builder, localTypes);
					if (!builder.isTerminated()) {
						var savedReturn:Null<TypedLocal> = null;
						if (gen.scratch.cleanupRegions.length > 0) {
							savedReturn = new TypedLocal('$' + 'cleanup-return:${builder.currentBlock().id}');
							localTypes.set(savedReturn, returnValue.type);
							builder.store(savedReturn, returnValue);
						}
						IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, 0, 0);
						if (!builder.isTerminated())
							builder.returnValue(savedReturn == null ? returnValue : builder.load(savedReturn,
								returnValue.type));
					}
				case SReturnVoid:
					IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, 0, 0);
					if (!builder.isTerminated()) {
						if (gen.scratch.valueConstructor == null)
							builder.returnVoid();
						else
							builder.returnValue(builder.load(TypedLocal.RECEIVER,
								Obj(SymbolTable.intern(gen.scratch.valueConstructor))));
					}
				case SThrow:
					var thrown = builder.toDyn(lowerExpr(gen, body, sArg0, builder, localTypes));
					if (IrBodyControlFlow.isActiveCatchLocal(gen, body, sArg0))
						builder.rethrow(thrown);
					else
						builder.throwValue(thrown);
				case STry:
					IrBodyControlFlow.lowerTry(gen, body, stmtId, spanEnd, builder, localTypes);
				case SBreak:
					if (loops.length == 0)
						throw new InternalError("break outside loop");
					var loop = loops[loops.length - 1];
					IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				case SContinue:
					if (loops.length == 0)
						throw new InternalError("continue outside loop");
					var loop = loops[loops.length - 1];
					IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					builder.jump(loop.continueBlock);
				case SIncrement:
					var local = body.locals[sArg0];
					var valueType = body.types[sArg1];
					var delta = sArg2;
					if (gen.scratch.cells.exists(local)) {
						var cell = builder.load(gen.scratch.cellLocal(local),
							Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? ""))),
							value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
							one = (switch valueType {
								case TInt: true;
								default: false;
							}) ? builder.constInt(1) : builder.constFloat(1.0);
						builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
					} else {
						var type = gen.localType(localTypes, local, "Missing increment local");
						var one = (switch type {
							case I32: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
						builder.store(local, delta > 0 ? builder.add(builder.load(local, type),
							one) : builder.sub(builder.load(local, type), one));
					}
				case SCapturedIncrement:
					var name = body.strings[sArg0];
					var valueType = body.types[sArg1];
					var delta = sArg2;
					var owner = gen.environmentType(localTypes, "Captured increment", name);
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						Obj(SymbolTable.intern(gen.captureCell(name)))),
						value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
						one = (switch valueType {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case SIf:
					var condId:TypedExprId = sArg0;
					var meta = poolBase + sArg1;
					var thenStart = ints[meta], thenCount = ints[meta + 1];
					var elseStart = ints[meta + 2], elseCount = ints[meta + 3];
					if (body.exprKindAt(condId) == KBoolLiteral) {
						if (body.exprArg0At(condId) != 0)
							lowerStmts(gen, body, thenStart, thenCount, builder, localTypes,
								stmtsScopeEnd(body, thenStart, thenCount, spanEnd));
						else
							lowerStmts(gen, body, elseStart, elseCount, builder, localTypes,
								stmtsScopeEnd(body, elseStart, elseCount, spanEnd));
					} else {
						var thenBlock = builder.createBlock(),
							elseBlock = builder.createBlock();
						IrBodyControlFlow.lowerBranch(gen, body, condId, thenBlock, elseBlock, builder, localTypes);
						builder.select(thenBlock);
						lowerStmts(gen, body, thenStart, thenCount, builder, localTypes,
							stmtsScopeEnd(body, thenStart, thenCount, spanEnd));
						var thenActive = !builder.isTerminated(),
							thenExit = builder.currentBlock();
						builder.select(elseBlock);
						lowerStmts(gen, body, elseStart, elseCount, builder, localTypes,
							stmtsScopeEnd(body, elseStart, elseCount, spanEnd));
						var elseActive = !builder.isTerminated(),
							elseExit = builder.currentBlock(),
							joinBlock = builder.createBlock();
						if (thenActive)
							builder.jumpFrom(thenExit, joinBlock);
						if (elseActive)
							builder.jumpFrom(elseExit, joinBlock);
						if (thenActive || elseActive)
							builder.select(joinBlock);
					}
				case SWhile:
					IrBodyControlFlow.lowerWhile(gen, body, stmtId, sArg0, sArg1, sArg2, spanEnd, builder, localTypes);
				case SDoWhile:
					IrBodyControlFlow.lowerDoWhile(gen, body, stmtId, sArg0, sArg1, sArg2, spanEnd, builder,
						localTypes);
				case SForIn:
					IrBodyControlFlow.lowerForIn(gen, body, stmtId, spanEnd, builder, localTypes);
				case SSwitch:
					IrBodySwitchLowering.lowerSwitch(gen, body, stmtId, spanEnd, builder, localTypes);
				case SExpression:
					var exprId:TypedExprId = sArg0;
					lowerExpr(gen, body, exprId, builder, localTypes);
					if ((switch body.types[body.exprTypeAt(exprId)] {
						case TNever: true;
						default: false;
					}))
						builder.markUnreachable();
				default:
					throw new InternalError('Unhandled TypedStmtKind in IrBodyLowering');
			}
		}
	}

	static function lowerExpr(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var ints = body.ints;
		var base = (cast id:Int) * TypedBody.EXPR_STRIDE;
		var packed = ints[base + 1];
		var spanStart:Int, spanEnd:Int;
		if (packed >= 0) {
			spanStart = packed >>> 12;
			spanEnd = spanStart + (packed & 0xFFF);
		} else {
			var lp = (~packed) * 2;
			spanStart = body.longSpanAt(lp);
			spanEnd = body.longSpanAt(lp + 1);
		}
		var cold = body.cold;
		var spanFile = body.files[cold == null || cold.spanFiles == null ? 0 : cold.spanFiles[id]];
		var previous = builder.enterSourceCoords(spanFile, spanStart, spanEnd);
		var exprKind = body.exprKindAt(id);
		// Fast path for non-recursive leaf expressions: avoids try/catch trap setup and lowerExprAt call frame.
		switch exprKind {
			case KLocal:
				var local = body.locals[ints[base + 2]];
				if (!gen.scratch.cells.exists(local)) {
					var type = localTypes.get(local);
					if (type != null) {
						var exprType = body.types[ints[base]];
						var loaded = builder.load(local, type);
						var sameScalar = switch exprType {
							case TInt: type.match(I32);
							case TString: type.match(Bytes);
							case TBool: type.match(Bool);
							case TFloat: type.match(F64);
							case TInt64: type.match(I64);
							default: false;
						};
						var res = sameScalar ? loaded : gen.abiBoundaryCast(builder, loaded, gen.lowerType(exprType));
						builder.restoreSource(previous);
						return res;
					}
				}
			case KIntLiteral:
				var exprType = body.types[ints[base]];
				var res = builder.constInt(ints[base + 2], exprType == TInt ? I32 : gen.lowerType(exprType));
				builder.restoreSource(previous);
				return res;
			case KStringLiteral:
				var res = builder.constString(body.strings[ints[base + 2]]);
				builder.restoreSource(previous);
				return res;
			case KBoolLiteral:
				var res = builder.constBool(ints[base + 2] != 0);
				builder.restoreSource(previous);
				return res;
			case KFloatLiteral:
				var exprType = body.types[ints[base]];
				var res = builder.constFloat(body.floats[ints[base + 2]],
					exprType == TFloat ? F64 : gen.lowerType(exprType));
				builder.restoreSource(previous);
				return res;
			case KVoidLiteral:
				var res = builder.constVoid();
				builder.restoreSource(previous);
				return res;
			default:
		}
		// An error ends the function's lowering and its builder with it, so there is no source to restore then: a `try` here
		// would set up a trap for every expression.
		var result = lowerExprAt(gen, body, id, base, exprKind, builder, localTypes);
		builder.restoreSource(previous);
		return result;
	}

	static inline function isArithmeticKind(k:TypedExprKind):Bool {
		var v:Int = k;
		return v >= (cast KAdd:Int) && v <= (cast KUnsignedShiftRight:Int);
	}

	static inline function emitArithmeticOp(gen:IrGenerator, kind:TypedExprKind, value:IrValue, right:IrValue,
			nodeType:CompilerType, builder:IrBuilder):IrValue {
		return switch kind {
			case KAdd: IrTypeLowering.wrapNarrow(gen, builder.add(value, right), nodeType, builder);
			case KSub: IrTypeLowering.wrapNarrow(gen, builder.sub(value, right), nodeType, builder);
			case KMul: IrTypeLowering.wrapNarrow(gen, builder.mul(value, right), nodeType, builder);
			case KDiv: IrTypeLowering.wrapNarrow(gen,
				TypeRelations.isUnsignedInteger(nodeType) ? builder.unsignedDiv(value,
				right) : builder.div(value, right), nodeType, builder);
			case KMod: IrTypeLowering.wrapNarrow(gen,
				TypeRelations.isUnsignedInteger(nodeType) ? builder.unsignedMod(value,
				right) : builder.mod(value, right), nodeType, builder);
			case KBitAnd: IrTypeLowering.wrapNarrow(gen, builder.bitAnd(value, right), nodeType, builder);
			case KBitXor: IrTypeLowering.wrapNarrow(gen, builder.bitXor(value, right), nodeType, builder);
			case KBitOr: IrTypeLowering.wrapNarrow(gen, builder.bitOr(value, right), nodeType, builder);
			case KShiftLeft: IrTypeLowering.wrapNarrow(gen, builder.shiftLeft(value, right), nodeType, builder);
			case KShiftRight: IrTypeLowering.wrapNarrow(gen, TypeRelations.isUnsignedInteger(nodeType)
				? builder.unsignedShiftRight(value, right) : builder.shiftRight(value, right), nodeType, builder);
			case KUnsignedShiftRight: IrTypeLowering.wrapNarrow(gen, builder.unsignedShiftRight(value, right), nodeType,
				builder);
			default: throw new InternalError("Expected arithmetic operator in TypedBody chain");
		};
	}

	static function lowerArithmeticChain(gen:IrGenerator, body:TypedBody, rootId:TypedExprId, rootKind:TypedExprKind,
			rootType:CompilerType, leftId:TypedExprId, rightId:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		// Fast path for non-chained binary arithmetic (~80% of all arithmetic ops): zero Array allocation.
		var leftKind = body.exprKindAt(leftId);
		if (!isArithmeticKind(leftKind)
			|| (leftKind == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(leftId)]))) {
			var value = lowerExpr(gen, body, leftId, builder, localTypes);
			if (builder.isTerminated())
				return value;
			var right = lowerExpr(gen, body, rightId, builder, localTypes);
			if (builder.isTerminated())
				return right;
			return emitArithmeticOp(gen, rootKind, value, right, rootType, builder);
		}
		var chain:Array<TypedExprId> = [rootId], leftmost:TypedExprId = leftId;
		while (true) {
			var k = body.exprKindAt(leftmost);
			if (!isArithmeticKind(k))
				break;
			if (k == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(leftmost)]))
				break;
			chain.push(leftmost);
			leftmost = body.exprArg0At(leftmost);
		}
		var value = lowerExpr(gen, body, leftmost, builder, localTypes);
		var index = chain.length;
		while (index-- > 0) {
			if (builder.isTerminated())
				return value;
			var nodeId = chain[index];
			var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(nodeId)],
				body.exprSpanStartAt(nodeId), body.exprSpanEndAt(nodeId));
			var right = lowerExpr(gen, body, body.exprArg1At(nodeId), builder, localTypes);
			if (builder.isTerminated()) {
				builder.restoreSource(prev);
				return right;
			}
			value = emitArithmeticOp(gen, body.exprKindAt(nodeId), value, right,
				body.types[body.exprTypeAt(nodeId)], builder);
			builder.restoreSource(prev);
		}
		return value;
	}

	static function collectStringConcat(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			parts:Array<TypedExprId>, foldedTexts:Array<Null<String>>):Void {
		var k = body.exprKindAt(id);
		if (k == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(id)])) {
			collectStringConcat(gen, body, body.exprArg0At(id), parts, foldedTexts);
			collectStringConcat(gen, body, body.exprArg1At(id), parts, foldedTexts);
		} else if (k == KStringLiteral) {
			var text = body.strings[body.exprArg0At(id)];
			var len = parts.length, folded = len > 0 ? foldedTexts[len - 1] : null;
			if (folded != null) {
				foldedTexts[len - 1] = folded + text;
			} else {
				parts.push(id);
				foldedTexts.push(text);
			}
		} else {
			parts.push(id);
			foldedTexts.push(null);
		}
	}

	static function lowerStringConcat(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var parts:Array<TypedExprId> = [], foldedTexts:Array<Null<String>> = [];
		collectStringConcat(gen, body, id, parts, foldedTexts);
		if (parts.length == 1) {
			var txt = foldedTexts[0];
			if (txt != null) {
				var p = parts[0];
				var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(p)], body.exprSpanStartAt(p),
					body.exprSpanEndAt(p));
				var v = builder.constString(txt);
				builder.restoreSource(prev);
				return v;
			}
			return lowerExpr(gen, body, parts[0], builder, localTypes);
		}
		var values:Array<IrValue> = [];
		for (i in 0...parts.length) {
			var p = parts[i], txt = foldedTexts[i];
			var v = if (txt != null) {
				var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(p)], body.exprSpanStartAt(p),
					body.exprSpanEndAt(p));
				var lit = builder.constString(txt);
				builder.restoreSource(prev);
				lit;
			} else lowerExpr(gen, body, p, builder, localTypes);
			if (builder.isTerminated()) {
				values.truncate(0);
				break;
			}
			values.push(v);
		}
		if (values.length == 0)
			return builder.constString("");
		// One concatenation of every part, which a target splits into the concatenations its runtime has (`IrTargetLowering`).
		return values.length == 1 ? values[0] : builder.call("__string_concat", values, Bytes);
	}

	static function lowerExprAt(gen:IrGenerator, body:TypedBody, id:TypedExprId, base:Int, exprKind:TypedExprKind,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var ints = body.ints;
		var exprType = body.types[ints[base]];
		var a0 = ints[base + 2];
		var a1 = ints[base + 3];
		return switch exprKind {
			case KParameterConversion | KParameterOperation:
				throw new InternalError("A type parameter's conversion or operation reached IR generation without being elaborated");
			case KCopy:
				var cold = body.cold;
				var layouts = cold == null ? null : cold.copyLayouts;
				if (layouts == null)
					throw new InternalError("Missing copyLayouts table in TypedBody");
				var layout = layouts[body.exprArg1At(id)];
				switch exprType {
					case TNullable(_):
						builder.call(IrOptionalValueFlow.copyName(layout.name),
							[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], gen.lowerType(exprType));
					default: IrValueAndArrayLowering.copyValue(gen, builder,
						lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
						layout, localTypes);
				}
			case KIntLiteral: builder.constInt(a0, gen.lowerType(exprType));
			case KInt64Literal: builder.constInt64(a0, a1);
			case KFloatLiteral: builder.constFloat(body.floats[a0], gen.lowerType(exprType));
			case KStringLiteral: builder.constString(body.strings[a0]);
			case KBoolLiteral: builder.constBool(a0 != 0);
			case KEnumLiteral:
				builder.makeEnum(IrGenerator.enumRuntimeName(exprType), a1, []);
			case KEnumConstruct:
				var meta = ints[base + 4];
				var lowered = meta < 0 ? IrGenerator.EMPTY_VALUES : IrBodyCallLowering.lowerOperands(gen, body,
					body.poolAt(meta), body.poolAt(meta + 1), builder, localTypes);
				builder.makeEnum(IrGenerator.enumRuntimeName(exprType), a1, [
					for (operand in lowered)
						if (!operand.type.match(Void)) operand
				]);
			case KEnumIndex: builder.enumIndex(lowerExpr(gen, body, a0, builder, localTypes));
			case KEnumField:
				IrSwitchLowering.enumPayload(gen, builder, lowerExpr(gen, body, a0, builder, localTypes), a1,
					ints[base + 4],
					gen.lowerType(exprType));
			case KNullLiteral:
				throw new InternalError('Uncoerced null literal typed as $exprType at ${body.files[body.exprSpanFileAt(id)].path}:${body.exprSpanStartAt(id)}');
			case KVoidLiteral: builder.constVoid();
			case KUnreachable:
				var placeholder = IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				builder.markUnreachable();
				placeholder;
			case KNoReturn:
				var result = lowerExpr(gen, body, a0, builder, localTypes);
				switch exprType {
					case TNever: result;
					default:
						builder.markUnreachable();
						builder.select(builder.createBlock());
						IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				}
			case KClassRef: builder.typeDescriptor(body.strings[a0]);
			case KStaticField:
				builder.globalGet(body.strings[a0] + "." + body.strings[a1], gen.lowerType(exprType));
			case KNullableWrap:
				var innerId:TypedExprId = a0;
				var innerKind = body.exprKindAt(innerId);
				if (innerKind == KNullLiteral)
					builder.constNull(gen.lowerType(exprType));
				else if (innerKind == KCast
					&& TypeRelations.equals(body.types[body.exprTypeAt(body.exprArg0At(innerId))],
					exprType) && IrTypeTools.isDynamic(gen.lowerType(exprType)))
					lowerExpr(gen, body, body.exprArg0At(innerId), builder, localTypes);
				else {
					var lowered = lowerExpr(gen, body, innerId, builder, localTypes),
						target = gen.lowerType(exprType);
					gen.sameIrType(lowered.type, target) ? lowered : gen.abiBoundaryCast(builder, lowered, target);
				}
			case KIntToFloat:
				var innerId:TypedExprId = a0;
				if (body.exprKindAt(innerId) == KIntLiteral)
					builder.constFloat(body.exprArg0At(innerId));
				else
					builder.intToFloat(lowerExpr(gen, body, innerId, builder, localTypes));
			case KIntToInt64: builder.intToInt64(lowerExpr(gen, body, a0, builder, localTypes));
			case KFloatToInt: builder.floatToInt(lowerExpr(gen, body, a0, builder, localTypes));
			case KToDynamic:
				var innerId:TypedExprId = a0;
				if (body.exprKindAt(innerId) == KNullLiteral)
					builder.constNull(Dyn);
				else
					IrTypeLowering.boxTyped(gen, body.types[body.exprTypeAt(innerId)],
						lowerExpr(gen, body, innerId, builder,
						localTypes), builder, localTypes);
			// The helpers are named by the enum, which `IrEnumDynamicDispatch` reads back from the name and makes them for.
			case KEnumDynamicBox:
				builder.call(IrEnumDynamicDispatch.boxName(gen.lowerType(body.types[body.exprArg1At(id)])),
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], Dyn);
			case KEnumDynamicView:
				builder.call(IrEnumDynamicDispatch.viewName(gen.lowerType(body.types[body.exprArg1At(id)])),
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], gen.lowerType(exprType));
			case KLocal:
				var local = body.locals[a0];
				if (!gen.scratch.cells.exists(local)) {
					var type = gen.localType(localTypes, local, "Missing typed local");
					gen.abiBoundaryCast(builder, builder.load(local, type), gen.lowerType(exprType));
				} else {
					var cell = builder.load(gen.scratch.cellLocal(local),
						Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? "")));
					var st = storageTypeOf(body, id);
					gen.abiBoundaryCast(builder,
						builder.fieldGet(cell, "value", gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				}
			case KCaptured:
				var name = body.strings[body.exprArg0At(id)];
				var owner = gen.environmentType(localTypes, "Captured value", name);
				var st = storageTypeOf(body, id);
				if (!gen.scratch.cellCaptures.exists(name)) {
					gen.abiBoundaryCast(builder,
						builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				} else {
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						Obj(SymbolTable.intern(gen.captureCell(name))));
					gen.abiBoundaryCast(builder,
						builder.fieldGet(cell, "value", gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				}
			case KFunctionRef: builder.staticClosure(body.strings[body.exprArg0At(id)], gen.lowerType(exprType));
			case KLambda:
				IrBodyCallLowering.lowerLambda(gen, body, id, exprType, builder, localTypes);
			case KAdd if (isStringAddType(gen, exprType)): lowerStringConcat(gen, body, id, builder, localTypes);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight:
				lowerArithmeticChain(gen, body, id, exprKind, exprType, a0, a1, builder, localTypes);
			case KNegate:
				var innerId:TypedExprId = body.exprArg0At(id);
				var innerType = body.types[body.exprTypeAt(innerId)];
				var typed = lowerExpr(gen, body, innerId, builder, localTypes);
				switch innerType {
					case TInt, TInt64, TNativeScalar("u32" | "u64"):
						builder.sub(builder.constInt(0, gen.lowerType(innerType)), typed);
					case TFloat: builder.mul(typed, builder.constFloat(-1.0));
					case TNativeScalar("f32"): builder.mul(typed, builder.constFloat(-1.0, F32));
					case TNativeScalar("i8" | "u8" | "i16" | "u16"):
						IrTypeLowering.wrapNarrow(gen, builder.sub(builder.constInt(0), typed), innerType, builder);
					default: throw new InternalError('Cannot lower numeric negation for $innerType');
				}
			case KLess:
				var left = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(body.types[body.exprTypeAt(a0)]) ? builder.unsignedLess(left,
					right) : builder.less(left, right);
			case KLessEqual:
				var left = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(body.types[body.exprTypeAt(a0)]) ? builder.unsignedLessEqual(left,
					right) : builder.lessEqual(left, right);
			case KNot:
				builder.equal(lowerExpr(gen, body, a0, builder, localTypes), builder.constBool(false));
			case KAnd: IrBodyControlFlow.lowerLogical(gen, body, a0, a1, true, builder, localTypes);
			case KOr: IrBodyControlFlow.lowerLogical(gen, body, a0, a1, false, builder, localTypes);
			case KEqual:
				var a:TypedExprId = a0, b:TypedExprId = a1;
				var aType = body.types[body.exprTypeAt(a)], bType = body.types[body.exprTypeAt(b)];
				if (isScalarNonNullType(aType) && isScalarNonNullType(bType)) {
					var left = lowerExpr(gen, body, a, builder, localTypes);
					if (builder.isTerminated())
						return left;
					var right = lowerExpr(gen, body, b, builder, localTypes);
					if (builder.isTerminated())
						return right;
					builder.equal(left, right);
				} else if (aType == TString && bType == TString && !isNullExpr(body, a) && !isNullExpr(body, b)) {
					var left = lowerExpr(gen, body, a, builder, localTypes);
					if (builder.isTerminated())
						return left;
					var right = lowerExpr(gen, body, b, builder, localTypes);
					if (builder.isTerminated())
						return right;
					builder.call("__string_equal", [left, right], Bool);
				} else {
					var aIsNull = isNullExpr(body, a), bIsNull = isNullExpr(body, b);
					var nullableField = ((aIsNull && body.exprKindAt(b) == KField
						&& IrValueAndArrayLowering.isNullableValueType(gen, bType))
						|| (bIsNull && body.exprKindAt(a) == KField
						&& IrValueAndArrayLowering.isNullableValueType(gen, aType)))
						? IrBodyPlaceLowering.nullableFieldComparedWithNullInBody(gen, body, a, b) : null;
					if (nullableField != null) {
						var place = IrBodyPlaceLowering.optionalFieldPlaceInBody(gen, body, nullableField.owner),
							present:IrValue;
						if (place == null) {
							var owner = lowerExpr(gen, body, nullableField.owner, builder, localTypes);
							present = builder.fieldGet(owner, IrOptionalFieldPlaces.present(nullableField.field, []),
								Bool);
						} else {
							var owner = IrBodyPlaceLowering.prepareBodyOptionalFieldPlace(gen, body, place, builder,
								localTypes);
							present = builder.fieldGet(builder.load(owner.local, owner.type),
								IrOptionalFieldPlaces.present(place.field, place.path.concat([nullableField.field])),
								Bool);
						}
						builder.equal(present, builder.constBool(false));
					} else if (nullableScalarEqualityInBody(gen, body, a, b)) {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						IrValueAndArrayLowering.lowerNullableScalarEquality(gen, left, right, builder, localTypes);
					} else if ((aIsNull && isNullableEnumExpr(gen, body, b))
						|| (bIsNull && isNullableEnumExpr(gen, body, a))) {
						// A test for null, which reads no case: the other operand may be typed non-null by what was last
						// written there, and the literal has no case index to compare with.
						var value = lowerExpr(gen, body, aIsNull ? b : a, builder, localTypes);
						if (builder.isTerminated())
							return value;
						builder.equal(value, builder.constNull(value.type));
					} else if (isNullableEnumExpr(gen, body, a) || isNullableEnumExpr(gen, body, b)) {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						IrValueAndArrayLowering.lowerNullableEnumEqualityFlags(gen, isNullableEnumExpr(gen, body, a),
							isNullableEnumExpr(gen, body, b), left, right, builder, localTypes);
					} else {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						var isEnum = IrSwitchLowering.isDirectEnumType(gen, aType) && !aIsNull && !bIsNull;
						if (isEnum) {
							left = builder.enumIndex(left);
							right = builder.enumIndex(right);
						}
						if (!aIsNull && !bIsNull && IrTypeLowering.isIdentityReference(gen, aType)
							&& IrTypeLowering.isIdentityReference(gen, bType))
							builder.callSymbol(IrReferenceIdentity.symbol(), [left, right], Bool);
						else if (aIsNull || bIsNull)
							builder.equal(left, right);
						else {
							var aIr = gen.lowerType(aType);
							if (aIr.match(Bytes))
								builder.call("__string_equal", [left, right], Bool);
							else if (IrTypeTools.isDynamic(aIr) || IrTypeTools.isDynamic(gen.lowerType(bType)))
								builder.call("__dynamic_equal", [left, right], Bool);
							else
								builder.equal(left, right);
						}
					}
				}
			case KTypeTest:
				var testKind = body.exprAuxAt(id) == 0 ? TypeTestKind.Instance : TypeTestKind.Exact;
				gen.typeTest(builder, lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
					body.types[body.exprArg1At(id)], testKind);
			case KCall:
				IrBodyCallLowering.lowerCall(gen, body, base, a0, a1, exprType, builder, localTypes);
			case KCNativeCall:
				builder.cNativeCall(body.strings[body.exprArg0At(id)],
					IrBodyCallLowering.lowerOperands(gen, body, body.exprArg1At(id), body.exprAuxAt(id), builder,
					localTypes),
					gen.lowerType(exprType));
			case KCollectionCall:
				IrBodyCallLowering.lowerCollectionCall(gen, body, id, exprType, builder, localTypes);
			case KConditional:
				var yesBlock = builder.createBlock(),
					noBlock = builder.createBlock(),
					afterBlock = builder.createBlock(),
					conditionalLocal = builder.internalLocal('conditional'),
					resultType = gen.lowerType(exprType);
				localTypes.set(conditionalLocal, resultType);
				IrBodyControlFlow.lowerBranch(gen, body, body.exprArg0At(id), yesBlock, noBlock, builder, localTypes);
				builder.select(yesBlock);
				var yesValue = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, yesValue);
					builder.jump(afterBlock);
				}
				builder.select(noBlock);
				var noValue = lowerExpr(gen, body, body.exprAuxAt(id), builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, noValue);
					builder.jump(afterBlock);
				}
				builder.select(afterBlock);
				builder.load(conditionalLocal, resultType);
			case KBlockExpression:
				var placeholder = IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				lowerStmts(gen, body, body.exprArg0At(id), body.exprArg1At(id), builder, localTypes,
					body.exprSpanEndAt(id));
				if (builder.isTerminated()) placeholder;
				else lowerExpr(gen, body, body.exprAuxAt(id), builder, localTypes);
			case KThrowExpression:
				var thrown = builder.toDyn(lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes));
				if (IrBodyControlFlow.isActiveCatchLocal(gen, body, body.exprArg0At(id)))
					builder.rethrow(thrown);
				else
					builder.throwValue(thrown);
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KCast | KAbiCast:
				var valId:TypedExprId = a0;
				var valType = body.types[body.exprTypeAt(valId)];
				var emptyRoElement:Null<CompilerType> = null;
				if (body.exprKindAt(valId) == KArrayLiteral && body.exprArg1At(valId) == 0) {
					switch exprType {
						case TAbstract(absId, _, TArray(el)) if (absId.name == "haxe.ds.ReadOnlyArray"
							|| absId.name == StdlibNames.READONLY_ARRAY):
							emptyRoElement = el;
						default:
					}
				}
				if (emptyRoElement != null)
					IrValueAndArrayLowering.lowerEmptyReadOnlyArray(gen, builder, emptyRoElement);
				else
					lowerCastValue(gen, body, id, valId, valType, exprType, exprKind == KCast, builder, localTypes);
			case KSwitchExpression:
				IrBodySwitchLowering.lowerSwitchExpression(gen, body, id, exprType, builder, localTypes);
			case KClosureCall:
				IrBodyCallLowering.lowerClosureCall(gen, body, id, exprType, builder, localTypes);
			case KToInterface:
				builder.toVirtual(lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
					Virtual(SymbolTable.intern(body.strings[body.exprArg1At(id)])));
			case KNew:
				IrBodyCallLowering.lowerNew(gen, body, id, exprType, builder, localTypes);
			case KObjectLiteral:
				var typeName = body.strings[body.exprArg0At(id)];
				var isDynamic = body.exprArg1At(id) != 0;
				var meta = body.exprAuxAt(id);
				var fStart = meta < 0 ? 0 : body.poolAt(meta), fCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				// A Dynamic object literal is the standard library's object, which a target with dynamic objects of its own makes
				// one of those of (`IrTargetLowering`).
				if (isDynamic) {
					var objectType:IrType = Obj(SymbolTable.intern(StdlibNames.DYNAMIC_OBJECT)),
						object = builder.call(StdlibNames.DYNAMIC_OBJECT_CREATE, [], objectType),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (i in 0...fCount) {
						var fName = body.strings[body.poolAt(fStart + i * 2)];
						var fValId:TypedExprId = body.poolAt(fStart + i * 2 + 1);
						var fieldValue = lowerExpr(gen, body, fValId, builder, localTypes);
						builder.call(StdlibNames.DYNAMIC_OBJECT_INITIALIZE, [
							builder.load(objectLocal, objectType),
							builder.constString(fName),
							IrTypeLowering.boxTyped(gen, body.types[body.exprTypeAt(fValId)], fieldValue, builder,
								localTypes)
						], Void);
					}
					builder.toDyn(builder.load(objectLocal, objectType));
				} else {
					var physicalName = switch exprType {
						case TAnonymous(name, _): name;
						default: typeName;
					}, object = gen.facts.isValueClass(physicalName) ? builder.valueInit(physicalName)
						: builder.newObject(physicalName), objectType:IrType = Obj(SymbolTable.intern(physicalName)),
						objectLocal = builder.internalLocal('object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (i in 0...fCount) {
						var fName = body.strings[body.poolAt(fStart + i * 2)];
						var fValId:TypedExprId = body.poolAt(fStart + i * 2 + 1);
						var fieldValue = lowerExpr(gen, body, fValId, builder, localTypes);
						builder.fieldSet(builder.load(objectLocal, objectType), fName, fieldValue);
					}
					if (gen.facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					var record = builder.load(objectLocal, objectType);
					switch gen.lowerType(exprType) {
						case Structure(nameSym) if (nameSym.name() == physicalName): var name = nameSym.name();
							builder.toVirtual(record, Structure(SymbolTable.intern(name)));
						default: record;
					}
				}
			case KArrayLiteral:
				var element = switch exprType {
					case TArray(element): element;
					default: throw new InternalError("Array literal requires an array type");
				};
				var vStart = body.exprArg0At(id), vCount = body.exprArg1At(id);
				if (vCount == 0)
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element, builder.constInt(0));
				else {
					var arrayType:IrType = Array(gen.lowerArrayElement(element)),
						array = IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element,
							builder.constInt(vCount)),
						arrayLocal = builder.internalLocal('array-literal');
					localTypes.set(arrayLocal, arrayType);
					builder.store(arrayLocal, array);
					for (index in 0...vCount) {
						var elementValue = lowerExpr(gen, body, body.poolAt(vStart + index), builder, localTypes);
						builder.arraySet(builder.load(arrayLocal, arrayType), builder.constInt(index), elementValue,
							true);
					}
					builder.load(arrayLocal, arrayType);
				}
			case KMapLiteral:
				var types = switch exprType {
					case TMap(key, value): {key: key, value: value};
					default: throw new InternalError("Map literal requires a map type");
				}, resultType = gen.lowerType(exprType),
					map = IrMapLowering.lowerMapAllocation(gen, builder, types.key, types.value),
					mapLocal = builder.internalLocal('map-literal');
				localTypes.set(mapLocal, resultType);
				builder.store(mapLocal, map);
				var eStart = body.exprArg0At(id), eCount = body.exprArg1At(id);
				if (eCount > 4 && distinctLiteralKeys(body, eStart, eCount))
					IrMapLowering.reserve(gen, builder, map, types.key, types.value, builder.constInt(eCount));
				for (i in 0...eCount) {
					var kVal = lowerExpr(gen, body, body.poolAt(eStart + i * 2), builder, localTypes);
					if (builder.isTerminated())
						break;
					var vVal = lowerExpr(gen, body, body.poolAt(eStart + i * 2 + 1), builder, localTypes);
					if (builder.isTerminated())
						break;
					IrMapLowering.lowerMapSet(gen, builder, builder.load(mapLocal, resultType), kVal, vVal, types.key,
						types.value);
				}
				builder.load(mapLocal, resultType);
			case KNewArray:
				IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, body.types[body.exprArg0At(id)],
					lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes));
			case KNewMap:
				IrMapLowering.lowerMapAllocation(gen, builder, body.types[body.exprArg0At(id)],
					body.types[body.exprArg1At(id)]);
			case KField:
				var objId:TypedExprId = a0;
				var name = body.strings[a1];
				var objType = body.types[body.exprTypeAt(objId)];
				var observableBit = gen.observableFieldBit(objType, name);
				if (observableBit != null)
					IrValueAndArrayLowering.lowerObservableFieldReadValue(gen,
						IrBodyPlaceLowering.lowerOwnerReceiver(gen, body, objId, builder, localTypes),
						objType, name,
						observableBit, gen.lowerType(exprType), builder, localTypes);
				else {
					var receiver = IrBodyPlaceLowering.lowerOwnerReceiver(gen, body, objId, builder, localTypes);
					if (receiver.type.match(Dyn) && gen.isErasedGenericOwner(objType))
						builder.call(gen.erasedOwnerOperation(objType, "get", name), [receiver],
							gen.lowerType(exprType));
					else
						builder.fieldGet(receiver, name, gen.lowerType(exprType));
				}
			case KMethodCall:
				IrBodyCallLowering.lowerMethodCall(gen, body, base, a0, a1, exprType, builder, localTypes);
			case KSuperCall:
				IrBodyCallLowering.lowerSuperCall(gen, body, id, builder, localTypes);
			case KIndex:
				var v0 = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.elementGet(gen, builder, v0, v1, gen.lowerType(exprType), exprType);
			case KPostfixLocal:
				var local = body.locals[body.exprArg0At(id)], delta = body.exprArg1At(id);
				if (!gen.scratch.cells.exists(local)) {
					var type = gen.lowerType(exprType),
						oldValue = builder.load(local, type),
						one = IrTypeLowering.incrementOne(exprType, builder);
					builder.store(local, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
					oldValue;
				} else {
					var cell = builder.load(gen.scratch.cellLocal(local),
						Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? ""))),
						oldValue = builder.fieldGet(cell, "value", gen.lowerType(exprType)),
						one = IrTypeLowering.incrementOne(exprType, builder);
					builder.fieldSet(cell, "value",
						IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
					oldValue;
				}
			case KPostfixCaptured:
				var name = body.strings[body.exprArg0At(id)], delta = body.exprArg1At(id);
				var owner = gen.environmentType(localTypes, "Captured increment", name);
				var environment = builder.load(TypedLocal.RECEIVER, owner),
					own = !gen.scratch.cellCaptures.exists(name);
				var holder = own ? environment : builder.fieldGet(environment, name,
					Obj(SymbolTable.intern(gen.captureCell(name)))),
					field = own ? name : "value",
					oldValue = builder.fieldGet(holder, field, gen.lowerType(exprType)),
					one = IrTypeLowering.incrementOne(exprType, builder);
				builder.fieldSet(holder, field, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
				oldValue;
			case KPostfixStaticField:
				var key = body.strings[body.exprArg0At(id)] + "." + body.strings[body.exprArg1At(id)];
				var delta = body.exprAuxAt(id);
				var oldValue = builder.globalGet(key, gen.lowerType(exprType)),
					one = IrTypeLowering.incrementOne(exprType, builder);
				builder.globalSet(key, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
				oldValue;
			case KPostfixIndex:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				var oldValue = IrValueAndArrayLowering.elementGet(gen, builder, v0, v1, gen.lowerType(exprType),
					exprType),
					one = IrTypeLowering.incrementOne(exprType, builder);
				IrValueAndArrayLowering.elementSet(gen, builder, v0, v1,
					IrTypeLowering.stepped(gen, exprType, oldValue, one, body.exprAuxAt(id), builder));
				oldValue;
			case KMapGet:
				var mapId:TypedExprId = body.exprArg0At(id);
				var mapType = switch body.types[body.exprTypeAt(mapId)] {
					case TMap(keyType, valueType): {key: keyType, value: valueType};
					default: throw new InternalError("Map read requires a map value");
				};
				var v0 = lowerExpr(gen, body, mapId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrMapLowering.lowerMapGet(gen, builder, v0, v1, mapType.key, mapType.value, exprType);
			case KArrayLength:
				builder.arraySize(lowerExpr(gen, body, a0, builder, localTypes));
			case KStringLength:
				builder.call("__string_length", [lowerExpr(gen, body, a0, builder, localTypes)], I32);
			case KStringIndexOf:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_index_of", [v0, v1], I32);
			case KStringCharCodeAt:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_char_code_at", [v0, v1], I32);
			case KStringCharAt:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_char_at", [v0, v1], Bytes);
			case KStringFromCharCode:
				builder.call("__string_from_char_code",
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], Bytes);
			case KStringSubstring:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				var endId:TypedExprId = body.exprAuxAt(id);
				var v2 = endId == TypedExprId.NONE ? builder.call("__string_length", [v0],
					I32) : lowerExpr(gen, body, endId, builder, localTypes);
				if (builder.isTerminated())
					return v2;
				builder.call("__string_substring", [v0, v1, v2], Bytes);
			case KArrayPush:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.push requires an array value");
				};
				var v0 = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "push", [v0, v1], I32);
			case KArrayUnshift:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.unshift requires an array value");
				};
				var v0 = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "unshift", [v0, v1], I32);
			case KArrayPop:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.pop requires an array value");
				};
				var resultType = gen.lowerType(element),
					loweredArray = lowerExpr(gen, body, arrId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "pop", [loweredArray], resultType);
			case KRuntimeDataAddress:
				var raw:Array<Int> = [];
				for (i in 0...a1)
					raw.push(body.poolAt(a0 + i));
				builder.staticDataAddress(raw);
			case KMethodRef:
				IrBodyCallLowering.lowerMethodRef(gen, body, base, a0, a1, exprType, builder, localTypes);
			case KBreakExpression:
				var loops = gen.loopContexts;
				if (loops.length == 0)
					throw new InternalError("break outside loop");
				var loop = loops[loops.length - 1];
				IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
				if (!builder.isTerminated()) {
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				}
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KContinueExpression:
				var loops = gen.loopContexts;
				if (loops.length == 0)
					throw new InternalError("continue outside loop");
				var loop = loops[loops.length - 1];
				IrBodyControlFlow.emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
				if (!builder.isTerminated())
					builder.jump(loop.continueBlock);
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KTuple:
				var span = body.decodeExprSpan(id);
				throw new InternalError('A tuple is only a switch subject, at ${span.file.path}:${span.start}');
			case KArrayComprehension:
				IrBodyControlFlow.lowerArrayComprehensionInBody(gen, body, id, exprType, builder, localTypes);
			case KMapComprehension:
				IrBodyControlFlow.lowerMapComprehensionInBody(gen, body, id, exprType, builder, localTypes);
			case KRange:
				IrBodyControlFlow.lowerRange(gen, body, a0, a1, exprType, builder, localTypes);
			case KPostfixField:
				IrBodyPlaceLowering.lowerPostfixFieldInBody(gen, body, a0, body.strings[a1], ints[base + 4], exprType,
					builder, localTypes);
			case KArraySort:
				var arrId:TypedExprId = a0, cmpId:TypedExprId = a1;
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(value): value;
					default: throw new InternalError("Array.sort requires an array");
				};
				var arrVal = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return arrVal;
				var cmpVal = lowerExpr(gen, body, cmpId, builder, localTypes);
				if (builder.isTerminated())
					return cmpVal;
				IrValueAndArrayLowering.lowerArraySortValues(gen, element,
					gen.lowerType(body.types[body.exprTypeAt(cmpId)]),
					body.files[body.exprSpanFileAt(id)].placeName(body.exprSpanStartAt(id)), arrVal, cmpVal, builder,
					localTypes);
			default:
				throw new InternalError('Unhandled TypedExprKind in IrBodyLowering');
		};
	}

	static function lowerCastValue(gen:IrGenerator, body:TypedBody, id:TypedExprId, valId:TypedExprId,
			valType:CompilerType, targetType:CompilerType, isExplicitCast:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		if (isExplicitCast) {
			if (TypeRelations.narrowIntegerRange(targetType) != null
				&& !TypeRelations.equals(switch valType {
					case TNullable(element): element;
					default: valType;
				}, targetType))
					return IrTypeLowering.wrapNarrow(gen,
					lowerCastValue(gen, body, id, valId, valType, TInt, true, builder,
					localTypes),
					targetType, builder);
			if ((switch targetType {
				case TNativeScalar(name): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !TypeRelations.equals(valType, targetType))
				return IrTypeLowering.wrapNarrow(gen,
				lowerCastValue(gen, body, id, valId, valType, TInt64, true, builder, localTypes),
				targetType, builder);
			if ((switch targetType {
				case TNullable(TNativeScalar(name)): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !valType.match(TNullable(_))) {
				var element = switch targetType {
					case TNullable(inner): inner;
					default: targetType;
				};
				return gen.abiBoundaryCast(builder,
					lowerCastValue(gen, body, id, valId, valType, element, true, builder, localTypes),
					gen.lowerType(targetType));
			}
			var target = gen.lowerType(targetType);
			if (target.match(Dyn) && IrTypeLowering.boxesByWidth(gen, valType))
				return IrTypeLowering.boxTyped(gen, valType, lowerExpr(gen, body, valId, builder, localTypes), builder,
					localTypes);
		}
		var source = lowerExpr(gen, body, valId, builder, localTypes);
		return lowerCastFromSource(gen, body, id, source, valType, targetType, false, builder, localTypes);
	}

	static function lowerCastFromSource(gen:IrGenerator, body:TypedBody, id:TypedExprId, source:IrValue,
			valType:CompilerType, targetType:CompilerType, isExplicitCast:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var target = gen.lowerType(targetType);
		if (isExplicitCast) {
			if (TypeRelations.narrowIntegerRange(targetType) != null
				&& !TypeRelations.equals(switch valType {
					case TNullable(element): element;
					default: valType;
				}, targetType))
					return IrTypeLowering.wrapNarrow(gen,
					lowerCastFromSource(gen, body, id, source, valType, TInt, false, builder,
					localTypes), targetType, builder);
			if ((switch targetType {
				case TNativeScalar(name): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !TypeRelations.equals(valType, targetType))
				return IrTypeLowering.wrapNarrow(gen,
				lowerCastFromSource(gen, body, id, source, valType, TInt64, false, builder,
				localTypes), targetType, builder);
			if ((switch targetType {
				case TNullable(TNativeScalar(name)): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !valType.match(TNullable(_))) {
				var element = switch targetType {
					case TNullable(inner): inner;
					default: targetType;
				};
				return gen.abiBoundaryCast(builder,
					lowerCastFromSource(gen, body, id, source, valType, element, true, builder, localTypes), target);
			}
			if (target.match(Dyn) && IrTypeLowering.boxesByWidth(gen, valType))
				return IrTypeLowering.boxTyped(gen, valType, source, builder, localTypes);
		}
		var unwrapValue = switch valType {
			case TNullable(element):
				var name = IrValueAndArrayLowering.valueRepresentationName(gen, element);
				name != null && gen.sameIrType(target, Obj(SymbolTable.intern(name)));
			default: false;
		};
		if (unwrapValue) {
			var sourceLocal = new TypedLocal('$' + 'nullable-unwrapped:${source.id}'),
				sourceType = source.type,
				missing = builder.createBlock(),
				present = builder.createBlock();
			localTypes.set(sourceLocal, sourceType);
			builder.store(sourceLocal, source);
			builder.branch(builder.equal(source, builder.constNull(source.type)), missing, present);
			builder.select(missing);
			builder.throwValue(builder.toDyn(builder.constString("Null access")));
			builder.select(present);
			source = builder.load(sourceLocal, sourceType);
		}
		var needsNonNullCheck = body.exprKindAt(id) == KCast && body.exprArg1At(id) != 0
			&& isCheckableNonNullTarget(gen, target);
		if (gen.sameIrType(source.type, target)) {
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [source], Void);
			return source;
		}
		// A structure, class or interface instance seen as a structure is the same object, retyped (STRUCTURE_VALUES.md).
		if (target.match(Structure(_)) && source.type.match(Obj(_) | Structure(_) | Virtual(_)))
			return builder.toVirtual(source, target);
		if (IrTypeTools.nullableElement(source.type) != null || IrTypeTools.nullableElement(target) != null)
			return gen.abiBoundaryCast(builder, source, target);
		if (target.match(Dyn | SharedRef))
			return builder.toDyn(source, target);
		if (source.type.match(Dyn | SharedRef)) {
			var casted = provenReference(gen, target) && provenBoundary(body, id) ? builder.provenCast(source, target)
				: IrTypeLowering.checkedCast(builder, source, target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [casted], Void);
			return casted;
		}
		if (gen.isUpcast(source.type, target)) {
			var upcasted = builder.upcast(source, target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [upcasted], Void);
			return upcasted;
		}
		if (IrTypeLowering.referenceCastType(source.type) && IrTypeLowering.referenceCastType(target)) {
			var casted = IrTypeLowering.checkedCast(builder, builder.toDyn(source), target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [casted], Void);
			return casted;
		}
		if (source.type.match(I64) && target.match(I32))
			return builder.int64ToInt(source);
		if (source.type.match(I32) && target.match(I64)) {
			var extended = builder.intToInt64(source);
			return IrTypeLowering.isUnsigned32(valType) ? builder.bitAnd(extended,
				builder.unsignedShiftRight(builder.constInt(-1, I64), builder.constInt(32))) : extended;
		}
		if (source.type.match(F64) && target.match(I32))
			return builder.floatToInt(source);
		if (source.type.match(F32) && target.match(I32))
			return builder.floatToInt(builder.floatToFloat(source, F64));
		if (source.type.match(I32) && target.match(F64))
			return IrTypeLowering.isUnsigned32(valType) ? builder.unsignedToFloat(source) : builder.intToFloat(source);
		if (source.type.match(I32) && target.match(F32))
			return builder.floatToFloat(IrTypeLowering.isUnsigned32(valType) ? builder.unsignedToFloat(source)
				: builder.intToFloat(source), F32);
		if (source.type.match(I64) && (target.match(F64) || target.match(F32))) {
			var wide = TypeRelations.isUnsignedInteger(valType) ? builder.unsignedToFloat(source)
				: builder.int64ToFloat(source);
			return target.match(F32) ? builder.floatToFloat(wide, F32) : wide;
		}
		if ((source.type.match(F64) && target.match(F32)) || (source.type.match(F32) && target.match(F64)))
			return builder.floatToFloat(source, target);
		var span = body.decodeExprSpan(id), position = span.file.lineColumnAt(span.start);
		throw new InternalError('Unsupported cast from ${source.type} to $target at ${span.file.path}:${position.line}:${position.column}',
			span);
	}
}
