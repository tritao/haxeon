package compiler.types;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst;
import compiler.types.TypedBody;
import std.collections.ReadonlyArray;

/**
 * A copy of typed code with every type in it passed through `map`: the types of expressions, declarations, captures, switch
 * patterns and catches, and the types inside the functions a body made (its lambdas). The typer uses it to replace the type
 * variables a body filled (`Monomorphs`) once the body is typed, so no type variable reaches what follows the typer.
 */
class TypedTypeMap {
	/** Identity map used to raw-copy a columnar expression subtree from one `TypedBody` into a `TypedBodyBuilder`. */
	static final IDENTITY = new TypedTypeMap(type -> type);

	final map:(CompilerType) -> CompilerType;

	/** The helper calls named provisionally while their type had an empty type variable, by their settled names. */
	final names:Null<Map<String, String>>;

	/** The values written as provisional locals before what they are made of was known, by the local. */
	final values:Null<Map<TypedLocal, TypedBodyBuilder -> TypedExprId>>;
	var activeSrcBody:Null<TypedBody> = null;
	var activeSrcExprSpans:Null<Map<Int, SourceSpan>> = null;
	var activeSrcStmtSpans:Null<Map<Int, SourceSpan>> = null;

	/** `settlement` is what settling a frame decided for code typed before it settled (`MonomorphFrames.settleUses`). */
	public function new(@:escaping map:(CompilerType) -> CompilerType,
			?settlement:compiler.types.typing.MonomorphFrames.FrameSettlement) {
		this.map = map;
		names = settlement == null || compiler.core.Maps.isEmpty(settlement.names) ? null : settlement.names;
		values = settlement == null || compiler.core.Maps.isEmpty(settlement.values) ? null : settlement.values;
	}

	/** Copies expression `id` from `src` into `dst` without modifying types, names, or structure. */
	public static function copyRawExpr(src:TypedBody, id:TypedExprId, dst:TypedBodyBuilder):TypedExprId
		return IDENTITY.rewriteExpr(src, id, dst);

	/** Copies statement `id` from `src` into `dst` without modifying types, names, or structure. */
	public static function copyRawStmt(src:TypedBody, id:TypedStmtId, dst:TypedBodyBuilder):TypedStmtId
		return IDENTITY.rewriteStmt(src, id, dst);

	public function type(value:CompilerType):CompilerType
		return map(value);

	/**
	 * The name `value` has in the copy, where it names a function, a lambda's environment, a cell or a generated class: itself,
	 * unless a subclass renames (`GenericElaboration`, which gives a generic body's names after the function it makes).
	 */
	public function name(value:String):String
		return value;

	/** The local `value` is in the copy: itself, unless a subclass renames it as `name` does. */
	public function local(value:TypedLocal):TypedLocal
		return value;

	/** The name in the copy of the environment field `name`, which a lambda within captures in turn. */
	function capturedField(name:String):String
		return name;

	function optionalLocal(value:Null<TypedLocal>):Null<TypedLocal>
		return value == null ? null : local(value);

	/** Whether `mapTypedBody` releases the body it rewrites: a subclass copying a body it must keep returns false. */
	function releasesSource():Bool
		return true;

	/** Subclasses that rewrite expression structure (e.g. `GenericElaboration`, `GenericBodyCopy`) override this to return true. */
	function isStructuralMap():Bool
		return false;

	function callTargetName(called:String):String {
		var renamed = names;
		return name(renamed == null ? called : renamed.get(called) ?? called);
	}

	function functionRefName(called:String):String
		return name(called);

	/**
	 * Maps all types inside `body` in-place when no structural rewrite is needed (monomorph settling),
	 * avoiding buffer reallocation. For structural subclasses (`GenericElaboration`, `GenericBodyCopy`),
	 * provisional value writes, or object literals gaining an optional `TNullableWrap`, rewrites directly
	 * from `body`'s columns into a `TypedBodyBuilder` with zero tree decode/encode.
	 */
	public function mapTypedBody(body:TypedBody, release:Bool = true):TypedBody {
		if (isStructuralMap() || writesValues(body) || needsNullableFieldWrap(body)) {
			var result = rewriteBody(body);
			if (release && releasesSource())
				body.release();
			return result;
		}
		// In-place map of the body's type pool.
		var types = body.types;
		for (i in 0...types.length)
			types[i] = map(types[i]);
		// Update object literal record names and provisional helper call names in-place.
		var renamed = names;
		var eCount = body.exprCount;
		for (id in 0...eCount) {
			var kind = body.exprKindAt(id);
			if (kind == KObjectLiteral && body.exprArg1At(id) == 0) {
				switch types[body.exprTypeAt(id)] {
					case TAnonymous(newName, _):
						var oldId = body.exprArg0At(id);
						if (body.strings[oldId] != newName)
							body.setExprArg0At(id, internBodyString(body, newName));
					default:
				}
			} else if (kind == KCall && renamed != null) {
				var oldId = body.exprArg0At(id);
				var replacement = renamed.get(body.strings[oldId]);
				if (replacement != null && replacement != body.strings[oldId])
					body.setExprArg0At(id, internBodyString(body, replacement));
			}
		}
		// Map cold side-tables if present.
		var cold = body.cold;
		if (cold != null) {
			var layouts = cold.copyLayouts;
			if (layouts != null)
				for (i in 0...layouts.length)
					layouts[i] = copyLayout(layouts[i]);
			var extras = cold.extras;
			if (extras != null)
				for (i in 0...extras.length) {
					var ex = extras[i];
					if (ex.parameterSource != null)
						extras[i] = new TypedBodyExtra(ex.stableFlowValue, ex.mapKeySource, ex.storageType,
							ex.semanticReference, parameterSource(ex.parameterSource));
				}
			var arms = cold.switchArms;
			if (arms != null)
				for (i in 0...arms.length) {
					var arm = arms[i];
					var newArr:Null<Array<TypedBodySwitchArrayElement>> = arm.arrayPattern == null ? null : [
						for (el in arm.arrayPattern)
							new TypedBodySwitchArrayElement(el.type, el.valueExpr, el.subjectBinding,
							el.isCatchAll, el.constructorIndex, bindings(el.bindings),
							bodyPredicates(el.predicates))
					];
					arms[i] = new TypedBodySwitchArm(arm.valueExpr, arm.subjectBinding, newArr,
						arm.isCatchAll, arm.guardExpr, arm.enumName, arm.constructorIndex, bindings(arm.bindings),
						bodyPredicates(arm.predicates), arm.spanFile, arm.spanStart, arm.spanEnd);
				}
		}
		return body;
	}

	/** Whether any non-dynamic `KObjectLiteral` in `body` requires wrapping a field value in `TNullableWrap`. */
	function needsNullableFieldWrap(body:TypedBody):Bool {
		var eCount = body.exprCount;
		for (id in 0...eCount) {
			if (body.exprKindAt(id) == KObjectLiteral && body.exprArg1At(id) == 0) {
				switch map(body.types[body.exprTypeAt(id)]) {
					case TAnonymous(_, recordFields):
						var meta = body.exprAuxAt(id);
						if (meta >= 0) {
							var start = body.poolAt(meta), count = body.poolAt(meta + 1);
							for (f in 0...count) {
								var fieldName = body.strings[body.poolAt(start + f * 2)];
								var valId = body.poolAt(start + f * 2 + 1);
								var valType = map(body.types[body.exprTypeAt(valId)]);
								for (record in recordFields)
									if (record.name == fieldName && record.optional
										&& !TypeRelations.equals(valType, record.type)
										&& TypeRelations.equals(CompilerTypes.nullable(valType), record.type))
										return true;
							}
						}
					default:
				}
			}
		}
		return false;
	}

	/** Rewrites `body` directly from its columnar buffers into a fresh `TypedBodyBuilder`. */
	function rewriteBody(body:TypedBody):TypedBody {
		var dst = new TypedBodyBuilder();
		dst.begin();
		dst.soleFile = body.files;
		beginSemanticSpans(body, dst);
		var rootStart = rewriteStmts(body, body.rootStart, body.rootCount, dst);
		endSemanticSpans();
		return dst.finishDirect(rootStart, body.rootCount);
	}

	function beginSemanticSpans(body:TypedBody, dst:TypedBodyBuilder):Void {
		var cold = body.cold;
		if (cold == null || cold.semanticSpans == null)
			return;
		var exprSpans:Null<Map<Int, SourceSpan>> = null;
		var stmtSpans:Null<Map<Int, SourceSpan>> = null;
		for (entry in cold.semanticSpans) {
			var span = new SourceSpan(body.files[entry.spanFile], entry.spanStart, entry.spanEnd);
			switch entry.kind {
				case SKNamedSymbol:
					var mappedType = entry.type < 0 ? null : map(body.types[entry.type]);
					dst.recordSemanticSpan(span, body.strings[entry.symbolName], mappedType);
				case SKEnumCase:
					dst.recordEnumCaseSpan(span, body.strings[entry.symbolName], entry.target);
				case SKExprName:
					if (exprSpans == null)
						exprSpans = [];
					exprSpans.set(entry.target, span);
				case SKStmtName:
					if (stmtSpans == null)
						stmtSpans = [];
					stmtSpans.set(entry.target, span);
			}
		}
		if (exprSpans != null || stmtSpans != null) {
			activeSrcBody = body;
			activeSrcExprSpans = exprSpans;
			activeSrcStmtSpans = stmtSpans;
		}
	}

	function endSemanticSpans():Void {
		activeSrcBody = null;
		activeSrcExprSpans = null;
		activeSrcStmtSpans = null;
	}

	function rewriteStmts(src:TypedBody, start:Int, count:Int, dst:TypedBodyBuilder):Int {
		if (count == 0)
			return 0;
		var mark = dst.markStmts();
		for (i in 0...count)
			dst.pushStmt(rewriteStmt(src, src.poolAt(start + i), dst));
		return dst.commitStmts(mark);
	}

	function rewriteExprList(src:TypedBody, start:Int, count:Int, dst:TypedBodyBuilder):Int {
		if (count == 0)
			return 0;
		var mark = dst.markExprs();
		for (i in 0...count)
			dst.pushExpr(rewriteExpr(src, src.poolAt(start + i), dst));
		return dst.commitExprs(mark);
	}

	function rewriteStmt(src:TypedBody, id:TypedStmtId, dst:TypedBodyBuilder):TypedStmtId {
		var span = src.decodeStmtSpan(id);
		var a0 = src.stmtArg0At(id), a1 = src.stmtArg1At(id), a2 = src.stmtArg2At(id);
		var newStmtId = switch src.stmtKindAt(id) {
			case SDeclare: dst.emitDeclare(local(src.locals[a0]), map(src.types[a1]), span);
			case SVar: dst.emitVarId(local(src.locals[a0]), rewriteExpr(src, a1, dst), span);
			case SAssign: dst.emitAssignId(local(src.locals[a0]), rewriteExpr(src, a1, dst), span);
			case SCapturedAssign: dst.emitCapturedAssignId(src.strings[a0], rewriteExpr(src, a1, dst), span);
			case SFieldAssign:
				var objId = rewriteExpr(src, a0, dst);
				dst.emitFieldAssignId(objId, src.strings[a1], rewriteExpr(src, a2, dst), span);
			case SStaticFieldAssign:
				dst.emitStaticFieldAssignId(src.strings[a0], src.strings[a1], rewriteExpr(src, a2, dst), span);
			case SIndexAssign:
				var arrId = rewriteExpr(src, a0, dst);
				var idxId = rewriteExpr(src, a1, dst);
				dst.emitIndexAssignId(arrId, idxId, rewriteExpr(src, a2, dst), span);
			case SMapAssign:
				var mapId = rewriteExpr(src, a0, dst);
				var keyId = rewriteExpr(src, a1, dst);
				dst.emitMapAssignId(mapId, keyId, rewriteExpr(src, a2, dst), span);
			case SReturn: dst.emitReturnId(rewriteExpr(src, a0, dst), span);
			case SReturnVoid: dst.emitReturnVoid(span);
			case SThrow: dst.emitThrowId(rewriteExpr(src, a0, dst), span);
			case SDefer:
				var bodyStart = rewriteStmts(src, a0, a1, dst);
				dst.emitDefer(bodyStart, a1, span, a2 != 0);
			case STry:
				var tryStart = rewriteStmts(src, a0, a1, dst);
				var cStart = src.poolAt(a2), cCount = src.poolAt(a2 + 1);
				var built:Array<TypedBodyCatch> = [];
				var coldData = src.cold;
				var catchTable = coldData == null ? null : coldData.catches;
				if (catchTable != null)
					for (i in 0...cCount) {
						var c = catchTable[cStart + i];
						var cStmtsStart = rewriteStmts(src, c.stmtsStart, c.stmtsCount, dst);
						built.push(dst.makeCatch(local(src.locals[c.local]), map(src.types[c.type]), c.subject,
							cStmtsStart, c.stmtsCount, new SourceSpan(src.files[c.spanFile], c.spanStart, c.spanEnd)));
					}
				dst.emitTry(tryStart, a1, built, span);
			case SIf:
				var condId = rewriteExpr(src, a0, dst);
				var thenCount = src.poolAt(a1 + 1), elseCount = src.poolAt(a1 + 3);
				var thenStart = rewriteStmts(src, src.poolAt(a1), thenCount, dst);
				var elseStart = rewriteStmts(src, src.poolAt(a1 + 2), elseCount, dst);
				dst.emitIfId(condId, thenStart, thenCount, elseStart, elseCount, span);
			case SWhile:
				var condId = rewriteExpr(src, a0, dst);
				var bodyStart = rewriteStmts(src, a1, a2, dst);
				dst.emitWhileId(condId, bodyStart, a2, span);
			case SDoWhile:
				var bodyStart = rewriteStmts(src, a1, a2, dst);
				var condId = rewriteExpr(src, a0, dst);
				dst.emitDoWhileId(bodyStart, a2, condId, span);
			case SForIn:
				var kIdx = src.poolAt(a1), vIdx = src.poolAt(a1 + 1);
				var kLoc = kIdx < 0 ? null : local(src.locals[kIdx]);
				var vLoc = vIdx < 0 ? null : local(src.locals[vIdx]);
				var iterId = rewriteExpr(src, a0, dst);
				var bodyCount = src.poolAt(a1 + 3);
				var bodyStart = rewriteStmts(src, src.poolAt(a1 + 2), bodyCount, dst);
				dst.emitForInId(kLoc, vLoc, iterId, bodyStart, bodyCount, span);
			case SBreak: dst.emitBreak(span);
			case SContinue: dst.emitContinue(span);
			case SSwitch:
				var subjId = rewriteExpr(src, a0, dst);
				var cStart = src.poolAt(a1), cCount = src.poolAt(a1 + 1);
				var builtCases:Array<TypedBodySwitchCase> = [];
				var coldData = src.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						var armsStart = rewriteSwitchArms(src, sc.armsStart, sc.armsCount, dst);
						var stmtsStart = rewriteStmts(src, sc.stmtsStart, sc.stmtsCount, dst);
						builtCases.push(new TypedBodySwitchCase(armsStart, sc.armsCount, stmtsStart, sc.stmtsCount));
					}
				var defCount = src.poolAt(a1 + 3);
				var defStart = rewriteStmts(src, src.poolAt(a1 + 2), defCount, dst);
				dst.emitSwitchId(subjId, builtCases, defStart, defCount, a2 != 0, span);
			case SIncrement: dst.emitIncrement(local(src.locals[a0]), map(src.types[a1]), a2, span);
			case SCapturedIncrement: dst.emitCapturedIncrement(src.strings[a0], map(src.types[a1]), a2, span);
			case SExpression: dst.emitExpressionStmtId(rewriteExpr(src, a0, dst), span);
			default:
				throw new InternalError('Unknown TypedBody statement kind ${src.stmtKindAt(id)}');
		};
		if (activeSrcStmtSpans != null && src == activeSrcBody) {
			var recordedSpan = activeSrcStmtSpans.get(id);
			if (recordedSpan != null)
				dst.recordStmtNameSpan(newStmtId, recordedSpan);
		}
		return newStmtId;
	}

	function rewriteSwitchArms(src:TypedBody, start:Int, count:Int, dst:TypedBodyBuilder):Int {
		if (count == 0)
			return 0;
		var coldData = src.cold;
		var armTable = coldData == null ? null : coldData.switchArms;
		if (armTable == null)
			return 0;
		var built:Array<TypedBodySwitchArm> = [];
		for (i in 0...count) {
			var arm = armTable[start + i];
			var valueId = rewriteExpr(src, arm.valueExpr, dst);
			var subjBinding = arm.subjectBinding < 0 ? -1 : dst.internLocalId(local(src.locals[arm.subjectBinding]));
			var newArr:Null<Array<TypedBodySwitchArrayElement>> = null;
			if (arm.arrayPattern != null) {
				newArr = [];
				for (el in arm.arrayPattern) {
					newArr.push(new TypedBodySwitchArrayElement(dst.internTypeId(map(src.types[el.type])),
						el.valueExpr == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, el.valueExpr, dst),
						el.subjectBinding < 0 ? -1 : dst.internLocalId(local(src.locals[el.subjectBinding])),
						el.isCatchAll, el.constructorIndex, bindings(el.bindings),
						rewriteSwitchPredicates(src, el.predicates, dst)));
				}
			}
			var guardId = arm.guardExpr == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, arm.guardExpr, dst);
			var enumNameId = arm.enumName < 0 ? -1 : dst.internStringId(src.strings[arm.enumName]);
			built.push(new TypedBodySwitchArm(valueId, subjBinding, newArr, arm.isCatchAll, guardId, enumNameId,
				arm.constructorIndex, bindings(arm.bindings), rewriteSwitchPredicates(src, arm.predicates, dst),
				dst.internFileId(src.files[arm.spanFile]), arm.spanStart, arm.spanEnd));
		}
		return dst.appendSwitchArms(built);
	}

	function rewriteSwitchPredicates(src:TypedBody, list:ReadonlyArray<TypedBodySwitchPredicate>,
			dst:TypedBodyBuilder):ReadonlyArray<TypedBodySwitchPredicate> {
		if (list.length == 0)
			return list;
		var out:Array<TypedBodySwitchPredicate> = [];
		for (p in list) {
			out.push(new TypedBodySwitchPredicate(p.valueExpr == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src,
				p.valueExpr, dst),
				p.arrayLength, dst.internTypeId(map(src.types[p.type])),
				dst.internTypeId(map(src.types[p.fieldStorageType])), p.index, steps(p.path),
				p.nestedConstructorIndex));
		}
		return out;
	}

	function rewriteExpr(src:TypedBody, id:TypedExprId, dst:TypedBodyBuilder):TypedExprId {
		var kind = src.exprKindAt(id);
		var written = values;
		if (written != null && kind == KLocal) {
			var valueFn = written.get(src.locals[src.exprArg0At(id)]);
			if (valueFn != null) {
				var temp = new TypedBodyBuilder();
				temp.begin();
				var builtId = valueFn(temp);
				var tempBody = temp.finishDirect(0, 0);
				var mappedId = rewriteExpr(tempBody, builtId, dst);
				tempBody.release();
				return mappedId;
			}
		}
		var mappedType = map(src.types[src.exprTypeAt(id)]);
		var span = src.decodeExprSpan(id);
		var stable = src.exprStableFlowAt(id);
		var a0 = src.exprArg0At(id), a1 = src.exprArg1At(id), aux = src.exprAuxAt(id);
		var newId:TypedExprId = switch kind {
			case KIntLiteral: dst.emitExprDirect(KIntLiteral, mappedType, span, a0, 0, 0, stable);
			case KInt64Literal: dst.emitExprDirect(KInt64Literal, mappedType, span, a0, a1, 0, stable);
			case KFloatLiteral:
				dst.emitExprDirect(KFloatLiteral, mappedType, span, dst.internFloatId(src.floats[a0]), 0, 0, stable);
			case KStringLiteral:
				dst.emitExprDirect(KStringLiteral, mappedType, span, dst.internStringId(src.strings[a0]), 0, 0, stable);
			case KRuntimeDataAddress:
				var raw:Array<Int> = [];
				for (i in 0...a1)
					raw.push(src.poolAt(a0 + i));
				var emitted = dst.emitRuntimeDataAddress(raw, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KBoolLiteral: dst.emitExprDirect(KBoolLiteral, mappedType, span, a0, 0, 0, stable);
			case KEnumLiteral:
				dst.emitExprDirect(KEnumLiteral, mappedType, span, dst.internStringId(src.strings[a0]), a1, 0, stable);
			case KEnumConstruct:
				var meta = -1;
				if (aux >= 0) {
					var argsCount = src.poolAt(aux + 1);
					if (argsCount > 0)
						meta = dst.pushPool2(rewriteExprList(src, src.poolAt(aux), argsCount, dst), argsCount);
				}
				dst.emitExprDirect(KEnumConstruct, mappedType, span, dst.internStringId(src.strings[a0]), a1, meta,
					stable);
			case KEnumIndex:
				dst.emitExprDirect(KEnumIndex, mappedType, span, rewriteExpr(src, a0, dst), 0, 0, stable);
			case KEnumField:
				dst.emitExprDirect(KEnumField, mappedType, span, rewriteExpr(src, a0, dst), a1, aux, stable);
			case KNullLiteral | KUnreachable | KVoidLiteral | KBreakExpression | KContinueExpression:
				dst.emitExprDirect(kind, mappedType, span, 0, 0, 0, stable);
			case KNullableWrap | KIntToFloat | KIntToInt64 | KFloatToInt | KToDynamic | KNegate | KNot
				| KThrowExpression | KNoReturn | KAbiCast | KArrayLength | KStringLength | KStringFromCharCode
				| KArrayPop:
				dst.emitExprDirect(kind, mappedType, span, rewriteExpr(src, a0, dst), 0, 0, stable);
			case KCast:
				dst.emitExprDirect(KCast, mappedType, span, rewriteExpr(src, a0, dst), a1, 0, stable);
			case KCopy:
				var coldData = src.cold;
				var layouts = coldData == null ? null : coldData.copyLayouts;
				if (layouts == null)
					throw new InternalError("Missing copyLayouts table in TypedBody");
				var emitted = dst.emitCopyId(rewriteExpr(src, a0, dst), copyLayout(layouts[a1]), mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KTypeTest:
				dst.emitExprDirect(KTypeTest, mappedType, span, rewriteExpr(src, a0, dst),
					dst.internTypeId(map(src.types[a1])), aux, stable);
			case KLocal:
				dst.emitExprDirect(KLocal, mappedType, span, dst.internLocalId(local(src.locals[a0])), 0, 0, stable);
			case KCaptured:
				dst.emitExprDirect(KCaptured, mappedType, span, dst.internStringId(src.strings[a0]), 0, 0, stable);
			case KClassRef:
				dst.emitExprDirect(KClassRef, mappedType, span, dst.internStringId(name(src.strings[a0])), 0, 0,
					stable);
			case KStaticField:
				dst.emitExprDirect(KStaticField, mappedType, span, dst.internStringId(src.strings[a0]),
					dst.internStringId(src.strings[a1]), 0, stable);
			case KFunctionRef:
				dst.emitExprDirect(KFunctionRef, mappedType, span,
					dst.internStringId(functionRefName(src.strings[a0])), 0, 0, stable);
			case KMethodRef:
				dst.emitExprDirect(KMethodRef, mappedType, span, rewriteExpr(src, a0, dst),
					dst.internStringId(src.strings[a1]), aux, stable);
			case KLambda:
				var builtCaps:Array<TypedBodyCapture> = [];
				var coldData = src.cold;
				var capTable = coldData == null ? null : coldData.captures;
				if (aux >= 0 && capTable != null) {
					var cStart = src.poolAt(aux), cCount = src.poolAt(aux + 1);
					for (i in 0...cCount) {
						var cap = capTable[cStart + i];
						var srcArg0 = 0, srcArg1 = 0;
						switch cap.sourceKind {
							case TypedBodyCapture.SRC_LOCAL:
								srcArg0 = dst.internLocalId(local(src.locals[cap.sourceArg0]));
							case TypedBodyCapture.SRC_RECEIVER:
							case TypedBodyCapture.SRC_CELL_LOCAL:
								srcArg0 = dst.internLocalId(local(src.locals[cap.sourceArg0]));
								srcArg1 = dst.internStringId(name(src.strings[cap.sourceArg1]));
							case TypedBodyCapture.SRC_ENV_FIELD:
								srcArg0 = dst.internStringId(capturedField(src.strings[cap.sourceArg0]));
							case TypedBodyCapture.SRC_UNSET:
							case TypedBodyCapture.SRC_CELL_ENV_FIELD:
								srcArg0 = dst.internStringId(capturedField(src.strings[cap.sourceArg0]));
								srcArg1 = dst.internStringId(name(src.strings[cap.sourceArg1]));
							default:
								srcArg0 = rewriteExpr(src, cap.sourceArg0, dst);
						}
						builtCaps.push(new TypedBodyCapture(dst.internStringId(src.strings[cap.field]),
							dst.internLocalId(local(src.locals[cap.local])), dst.internTypeId(map(src.types[cap.type])),
							dst.internTypeId(map(src.types[cap.storageType])), cap.sourceKind, srcArg0, srcArg1));
					}
				}
				dst.emitLambdaCaptureIds(name(src.strings[a0]), a1 < 0 ? null : name(src.strings[a1]), builtCaps,
					mappedType, span, stable);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KRange | KIndex | KMapGet
				| KStringIndexOf | KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift | KArraySort:
				var leftId = rewriteExpr(src, a0, dst);
				var rightId = rewriteExpr(src, a1, dst);
				dst.emitExprDirect(kind, mappedType, span, leftId, rightId, 0, stable);
			case KConditional:
				var condId = rewriteExpr(src, a0, dst);
				var thenId = rewriteExpr(src, a1, dst);
				var elseId = rewriteExpr(src, aux, dst);
				dst.emitExprDirect(KConditional, mappedType, span, condId, thenId, elseId, stable);
			case KBlockExpression:
				var stmtsStart = rewriteStmts(src, a0, a1, dst);
				var resId = rewriteExpr(src, aux, dst);
				dst.emitExprDirect(KBlockExpression, mappedType, span, stmtsStart, a1, resId, stable);
			case KParameterConversion:
				dst.emitExprDirect(KParameterConversion, mappedType, span, rewriteExpr(src, a0, dst), a1, 0, stable);
			case KParameterOperation:
				var coldData = src.cold;
				var ops = coldData == null ? null : coldData.paramOps;
				if (ops == null)
					throw new InternalError("Missing paramOps table in TypedBody");
				var argsStart = rewriteExprList(src, a1, aux, dst);
				var emitted = dst.emitParameterOperationIds(ops[a0], argsStart, aux, mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KSwitchExpression:
				var subjId = rewriteExpr(src, a0, dst);
				var builtCases:Array<TypedBodySwitchExprCase> = [];
				var coldData = src.cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				if (aux >= 0 && caseTable != null) {
					var cStart = src.poolAt(aux), cCount = src.poolAt(aux + 1);
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						var armsStart = rewriteSwitchArms(src, sc.armsStart, sc.armsCount, dst);
						var resId = rewriteExpr(src, sc.resultExpr, dst);
						builtCases.push(new TypedBodySwitchExprCase(armsStart, sc.armsCount, resId));
					}
				}
				var defId = a1 == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, a1, dst);
				var emitted = dst.emitSwitchExprId(subjId, builtCases, defId, mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KObjectLiteral:
				var isDynamic = a1 != 0;
				var recordName = src.strings[a0];
				var recordFields:Null<Array<compiler.types.Type.AnonymousField>> = null;
				if (!isDynamic)
					switch mappedType {
						case TAnonymous(newName, fields):
							recordName = newName;
							recordFields = fields;
						default:
					}
				var fieldNames:Array<String> = [];
				var valsMark = dst.markExprs();
				if (aux >= 0) {
					var fStart = src.poolAt(aux), fCount = src.poolAt(aux + 1);
					for (i in 0...fCount) {
						var fName = src.strings[src.poolAt(fStart + i * 2)];
						var valId = rewriteExpr(src, src.poolAt(fStart + i * 2 + 1), dst);
						if (recordFields != null) {
							var valType = dst.exprTypeAt(valId);
							for (record in recordFields)
								if (record.name == fName && record.optional
									&& !TypeRelations.equals(valType, record.type)
									&& TypeRelations.equals(CompilerTypes.nullable(valType), record.type)) {
									valId = dst.emitNullableWrapId(valId, record.type, dst.exprSpanAt(valId));
									break;
								}
						}
						fieldNames.push(fName);
						dst.pushExpr(valId);
					}
				}
				var valsStart = dst.commitExprs(valsMark);
				var emitted = dst.emitObjectLiteralIds(recordName, fieldNames, valsStart, isDynamic, mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KArrayLiteral | KTuple:
				var start = rewriteExprList(src, a0, a1, dst);
				dst.emitExprDirect(kind, mappedType, span, start, a1, 0, stable);
			case KMapLiteral:
				var start = 0;
				if (a1 > 0) {
					var mark = dst.markExprs();
					for (i in 0...a1) {
						dst.pushExpr(rewriteExpr(src, src.poolAt(a0 + i * 2), dst));
						dst.pushExpr(rewriteExpr(src, src.poolAt(a0 + i * 2 + 1), dst));
					}
					start = dst.commitExprs(mark);
				}
				dst.emitExprDirect(KMapLiteral, mappedType, span, start, a1, 0, stable);
			case KArrayComprehension:
				var kIdx = src.poolAt(aux), vIdx = src.poolAt(aux + 1), condSrc:TypedExprId = src.poolAt(aux + 2);
				var kLoc = kIdx < 0 ? null : local(src.locals[kIdx]);
				var vLoc = vIdx < 0 ? null : local(src.locals[vIdx]);
				var iterId = rewriteExpr(src, a0, dst);
				var condId = condSrc == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, condSrc, dst);
				var valId = rewriteExpr(src, a1, dst);
				var emitted = dst.emitArrayComprehensionId(kLoc, vLoc, iterId, condId, valId, src.poolAt(aux + 3) != 0,
					mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KMapComprehension:
				var kIdx = src.poolAt(aux), vIdx = src.poolAt(aux + 1), condSrc:TypedExprId = src.poolAt(aux + 2);
				var kLoc = kIdx < 0 ? null : local(src.locals[kIdx]);
				var vLoc = vIdx < 0 ? null : local(src.locals[vIdx]);
				var iterId = rewriteExpr(src, a0, dst);
				var condId = condSrc == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, condSrc, dst);
				var keyId = rewriteExpr(src, a1, dst);
				var valId = rewriteExpr(src, src.poolAt(aux + 3), dst);
				var emitted = dst.emitMapComprehensionId(kLoc, vLoc, iterId, condId, keyId, valId, mappedType, span);
				if (stable)
					dst.setExprStableFlowAt(emitted);
				emitted;
			case KCall:
				var target = callTargetName(src.strings[a0]);
				var argsStart = rewriteExprList(src, a1, aux, dst);
				dst.emitExprDirect(KCall, mappedType, span, dst.internStringId(target), argsStart, aux, stable);
			case KCNativeCall | KSuperCall:
				var argsStart = rewriteExprList(src, a1, aux, dst);
				dst.emitExprDirect(kind, mappedType, span, dst.internStringId(src.strings[a0]), argsStart, aux, stable);
			case KCollectionCall | KMethodCall:
				var recvId = rewriteExpr(src, a0, dst);
				var meta = -1;
				if (aux >= 0) {
					var argsCount = src.poolAt(aux + 1);
					if (argsCount > 0)
						meta = dst.pushPool2(rewriteExprList(src, src.poolAt(aux), argsCount, dst), argsCount);
				}
				dst.emitExprDirect(kind, mappedType, span, recvId, dst.internStringId(src.strings[a1]), meta, stable);
			case KClosureCall:
				var calleeId = rewriteExpr(src, a0, dst);
				var argsStart = rewriteExprList(src, a1, aux, dst);
				dst.emitExprDirect(KClosureCall, mappedType, span, calleeId, argsStart, aux, stable);
			case KToInterface | KField:
				dst.emitExprDirect(kind, mappedType, span, rewriteExpr(src, a0, dst),
					dst.internStringId(src.strings[a1]), 0, stable);
			case KNew:
				var meta = -1;
				if (aux >= 0) {
					var argsCount = src.poolAt(aux + 1);
					if (argsCount > 0)
						meta = dst.pushPool2(rewriteExprList(src, src.poolAt(aux), argsCount, dst), argsCount);
				}
				dst.emitExprDirect(KNew, mappedType, span, dst.internStringId(name(src.strings[a0])), a1, meta, stable);
			case KNewArray:
				dst.emitExprDirect(KNewArray, mappedType, span, dst.internTypeId(map(src.types[a0])),
					rewriteExpr(src, a1, dst), 0, stable);
			case KNewMap:
				dst.emitExprDirect(KNewMap, mappedType, span, dst.internTypeId(map(src.types[a0])),
					dst.internTypeId(map(src.types[a1])), 0, stable);
			case KPostfixLocal:
				dst.emitExprDirect(KPostfixLocal, mappedType, span, dst.internLocalId(local(src.locals[a0])), a1, 0,
					stable);
			case KPostfixCaptured:
				dst.emitExprDirect(KPostfixCaptured, mappedType, span, dst.internStringId(src.strings[a0]), a1, 0,
					stable);
			case KPostfixStaticField:
				dst.emitExprDirect(KPostfixStaticField, mappedType, span, dst.internStringId(src.strings[a0]),
					dst.internStringId(src.strings[a1]), aux, stable);
			case KPostfixField:
				dst.emitExprDirect(KPostfixField, mappedType, span, rewriteExpr(src, a0, dst),
					dst.internStringId(src.strings[a1]), aux, stable);
			case KPostfixIndex:
				var arrId = rewriteExpr(src, a0, dst);
				var idxId = rewriteExpr(src, a1, dst);
				dst.emitExprDirect(KPostfixIndex, mappedType, span, arrId, idxId, aux, stable);
			case KStringSubstring:
				var valId = rewriteExpr(src, a0, dst);
				var sId = rewriteExpr(src, a1, dst);
				var eId = aux == TypedExprId.NONE ? TypedExprId.NONE : rewriteExpr(src, aux, dst);
				dst.emitExprDirect(KStringSubstring, mappedType, span, valId, sId, eId, stable);
			case KEnumDynamicBox | KEnumDynamicView:
				dst.emitExprDirect(kind, mappedType, span, rewriteExpr(src, a0, dst),
					dst.internTypeId(map(src.types[a1])), 0, stable);
			default:
				throw new InternalError('Unknown TypedBody expression kind $kind');
		};
		var extraId = src.exprExtraAt(id);
		if (extraId >= 0) {
			var coldData = src.cold;
			var extraTable = coldData == null ? null : coldData.extras;
			if (extraTable != null) {
				var ex = extraTable[extraId];
				var newMapKey = ex.mapKeySource == TypedExprId.NONE ? TypedExprId.NONE
					: rewriteExpr(src, ex.mapKeySource, dst);
				var newStorage = ex.storageType < 0 ? null : map(src.types[ex.storageType]);
				var newSemRef = ex.semanticReference < 0 ? null : src.strings[ex.semanticReference];
				var newParamSrc = parameterSource(ex.parameterSource);
				dst.attachExprExtra(newId, newMapKey, newStorage, newSemRef, newParamSrc);
			}
		}
		if (activeSrcExprSpans != null && src == activeSrcBody) {
			var recordedSpan = activeSrcExprSpans.get(id);
			if (recordedSpan != null)
				dst.recordExprNameSpan(newId, recordedSpan);
		}
		return newId;
	}

	/** Whether `body` reads a provisional local whose value this map writes. */
	function writesValues(body:TypedBody):Bool {
		var written = values;
		if (written == null)
			return false;
		for (id in 0...body.exprCount)
			if (body.exprKindAt(id) == KLocal && written.exists(body.locals[body.exprArg0At(id)]))
				return true;
		return false;
	}

	static function internBodyString(body:TypedBody, value:String):Int {
		var list = body.strings;
		for (i in 0...list.length)
			if (list[i] == value)
				return i;
		if (list.length == 0) {
			body.strings = [value];
			return 0;
		}
		var id = list.length;
		list.push(value);
		return id;
	}

	function bodyPredicates(list:ReadonlyArray<TypedBodySwitchPredicate>):ReadonlyArray<TypedBodySwitchPredicate>
		return list.length == 0 ? list : [
			for (p in list)
				new TypedBodySwitchPredicate(p.valueExpr, p.arrayLength, p.type, p.fieldStorageType,
				p.index, steps(p.path), p.nestedConstructorIndex)
		];

	public function typedFunction(fn:TypedFunction):TypedFunction {
		var existingBody = fn.body;
		var compactBody:Null<TypedBody> = existingBody != null ? mapTypedBody(existingBody) : null;
		var origin = fn.origin, owner = fn.owner, dispatchEntry = fn.dispatchEntry;
		return {name: name(fn.name),
			role: switch fn.role {
				case ProviderFunction(subject, operation): ProviderFunction(map(subject), cast name(operation));
				default: fn.role;
			},
				origin: origin == null ? null : name(origin),
				originKind: fn.originKind,
				typeArguments: fn.typeArguments == null ? null : [for (argument in fn.typeArguments) map(argument)],
				owner: owner == null ? null : name(owner),
				physicalOwner: fn.physicalOwner,
				isStatic: fn.isStatic,
				isConstructor: fn.isConstructor,
				isInline: fn.isInline,
				isKept: fn.isKept,
				isExposed: fn.isExposed,
				isNullSafe: fn.isNullSafe,
				isNoGc: fn.isNoGc,
				arguments: [for (argument in fn.arguments) {
					local: local(argument.local), type: map(argument.type), filledByCallee: argument.filledByCallee
				}],
				result: map(fn.result),
				dispatchEntry: dispatchEntry == null ? null : name(dispatchEntry),
				body: compactBody,
				cells: cells(fn.cells),
				cellCaptures: cellCaptures(fn.cellCaptures),
				span: fn.span,
				warnings: fn.warnings};
	}

	/** The cells of a function (`TypedFunction.cells`) in the copy: the same map where nothing in it is renamed. */
	public function cells(cells:Map<TypedLocal, String>):Map<TypedLocal, String> {
		var renamed:Null<Map<TypedLocal, String>> = null;
		for (cellLocal => cellClass in cells)
			if (local(cellLocal) != cellLocal || name(cellClass) != cellClass) {
				renamed = [];
				break;
			}
		if (renamed == null)
			return cells;
		for (cellLocal => cellClass in cells)
			renamed.set(local(cellLocal), name(cellClass));
		return renamed;
	}

	function cellCaptures(captures:Map<String, String>):Map<String, String> {
		var renamed:Null<Map<String, String>> = null;
		for (cellClass in captures)
			if (name(cellClass) != cellClass) {
				renamed = [];
				break;
			}
		if (renamed == null)
			return captures;
		for (field => cellClass in captures)
			renamed.set(field, name(cellClass));
		return renamed;
	}

	public function mapLambdaParts(parts:compiler.types.typing.LocalGenericFunction.LocalLambdaParts):compiler.types
		.typing.LocalGenericFunction.LocalLambdaParts {
		var env = parts.environment;
		return {
			name: name(parts.name),
			environment: env == null ? null : name(env),
			captures: [for (item in parts.captures) capture(item)],
			type: map(parts.type),
			span: parts.span
		};
	}

	public function capture(item:TypedCapture):TypedCapture
		return {field: item.field,
			local: local(item.local),
			type: map(item.type),
			storageType: map(item.storageType),
			source: switch item.source {
				case CaptureExpression(value): CaptureExpression(expression(value));
				case CaptureLocal(captured): CaptureLocal(local(captured));
				case CaptureCellLocal(captured, cellClass): CaptureCellLocal(local(captured), name(cellClass));
				case CaptureCellEnvironmentField(field, cellClass): CaptureCellEnvironmentField(field, name(cellClass));
				case CaptureReceiver, CaptureEnvironmentField(_), CaptureUnset: item.source;
			}
		};

	/** Maps a standalone `TypedExpression` (e.g. a field initializer or capture expression) via columnar rewriting. */
	public function expression(item:TypedExpression):TypedExpression {
		var src = TypedBody.encode([TExpression(item, item.span)]);
		var mapped = mapTypedBody(src);
		var decoded = mapped.decode();
		mapped.release();
		return switch decoded[0] {
			case TExpression(value, _): value;
			default: throw new InternalError("Expected expression statement from TypedTypeMap.expression");
		};
	}

	function parameterSource(source:Null<TypedParameterSource>):Null<TypedParameterSource>
		return source == null ? null : {
			source: map(source.source),
			target: map(source.target),
			substitutions: source.substitutions,
			proven: source.proven
		};

	function copyLayout(layout:ValueCopyLayout):ValueCopyLayout
		return {
			name: layout.name,
			fields: [for (field in layout.fields)
				{
					name: field.name, type: map(field.type),
					nested: field.nested == null ? null : copyLayout(field.nested)
				}]
		};

	function bindings(list:Array<TypedSwitchBinding>):Array<TypedSwitchBinding>
		return [for (binding in list)
			{
				local: local(binding.local),
				type: map(binding.type),
				fieldStorageType: map(binding.fieldStorageType),
				index: binding.index,
				path: steps(binding.path)
			}];

	function steps(path:Array<TypedSwitchStep>):Array<TypedSwitchStep>
		return [for (step in path)
			switch step {
				case EnumField(enumType, constructorIndex, fieldIndex, storageType):
					EnumField(map(enumType), constructorIndex, fieldIndex, map(storageType));
				case ObjectField(objectType, name, storageType): ObjectField(map(objectType), name, map(storageType));
				case ArrayElement(arrayType, index, storageType): ArrayElement(map(arrayType), index, map(storageType));
			}];
}
