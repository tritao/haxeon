package compiler.types.analysis;

import compiler.core.StdlibNames;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.UnclosedDisposable;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.typing.MissingMember;
import compiler.types.typing.TypingSession;

/**
 * Finds local variables initialized from freshly constructed/owned `std.Disposable` values that are never disposed
 * (`dispose()` / `close()`, including inside `defer` or `scoped var`) and never escape (returned, stored in a field,
 * array, map, object, enum, aliased to another local, thrown, captured by a lambda, or passed as an argument to a call
 * or constructor).
 *
 * `haxeon lint --only unclosed-disposable` reports these conservatively so ownership transfer, returns, field storage,
 * borrowed locals (`var s = this.session;`), and deferred cleanup never produce false positives.
 */
class UnclosedDisposables {
	static final DISPOSABLE_ID = DeclarationId.of(StdlibNames.DISPOSABLE);

	/** Scans `body` (already monomorph-settled) and appends any unclosed disposable locals to `out`. */
	public static function inBody(session:TypingSession, body:TypedBody, unit:String,
			out:Array<UnclosedDisposable>):Void {
		if (!holdsFreshObject(body) || !session.declarations.interfaces.exists(StdlibNames.DISPOSABLE))
			return;
		var candidates:Array<{
			localText:String,
			sourceName:String,
			typeName:String,
			span:compiler.core.Source.SourceSpan
		}> = [];
		var safeLocal:Map<String, Bool> = [], safeCaptured:Map<String, Bool> = [];
		var markEscaped:TypedExprId->Void = _ -> {};
		var markEscapedExcept:(TypedExprId, Null<String>, Null<String>) -> Void = (_, _, _) -> {};

		function isDisposeOrClose(method:String):Bool
			return method == "dispose" || method == "close"
				|| StringTools.endsWith(method, ".dispose")
				|| StringTools.endsWith(method, ".close");

		function markReceiverDisposed(rawId:TypedExprId):Void {
			var id = unwrap(body, rawId);
			switch body.exprKindAt(id) {
				case KLocal:
					safeLocal.set(body.locals[body.exprArg0At(id)].text, true);
				case KCaptured:
					safeCaptured.set(body.strings[body.exprArg0At(id)], true);
				default:
			}
		}

		markEscapedExcept = (rawId:TypedExprId, ignoreLocal:Null<String>, ignoreCaptured:Null<String>) -> {
			if (rawId == TypedExprId.NONE)
				return;
			var id = unwrap(body, rawId, false);
			switch body.exprKindAt(id) {
				case KLocal:
					var text = body.locals[body.exprArg0At(id)].text;
					if (text != ignoreLocal)
						safeLocal.set(text, true);
				case KCaptured:
					var name = body.strings[body.exprArg0At(id)];
					if (name != ignoreCaptured)
						safeCaptured.set(name, true);
				case KConditional:
					markEscapedExcept(body.exprArg1At(id), ignoreLocal, ignoreCaptured);
					markEscapedExcept(body.exprAuxAt(id), ignoreLocal, ignoreCaptured);
				case KBlockExpression:
					markEscapedExcept(body.exprAuxAt(id), ignoreLocal, ignoreCaptured);
				case KSwitchExpression:
					var meta = body.exprAuxAt(id);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (meta >= 0 && caseTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (i in 0...cCount)
							markEscapedExcept(caseTable[cStart + i].resultExpr, ignoreLocal, ignoreCaptured);
					}
					var def = body.exprArg1At(id);
					if (def != TypedExprId.NONE)
						markEscapedExcept(def, ignoreLocal, ignoreCaptured);
				case KArrayLiteral | KTuple:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KObjectLiteral:
					var meta = body.exprAuxAt(id);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KMapLiteral:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count) {
						markEscaped(body.poolAt(start + i * 2));
						markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KEnumConstruct:
					var meta = body.exprAuxAt(id);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KThrowExpression | KNoReturn | KEnumDynamicBox | KEnumDynamicView:
					markEscaped(body.exprArg0At(id));
				case KParameterOperation:
					var start = body.exprArg1At(id), count = body.exprAuxAt(id);
					for (i in 0...count)
						markEscapedExcept(body.poolAt(start + i), ignoreLocal, ignoreCaptured);
				case KArrayPush | KArrayUnshift:
					markEscaped(body.exprArg1At(id));
				default:
			}
		};

		markEscaped = (id:TypedExprId) -> markEscapedExcept(id, null, null);

		var disposableType = TInstance(NominalKind.Interface, DISPOSABLE_ID, []);

		body.walk(stmtId -> {
			switch body.stmtKindAt(stmtId) {
				case SVar:
					var local = body.locals[body.stmtArg0At(stmtId)];
					var initId:TypedExprId = body.stmtArg1At(stmtId);
					markEscapedExcept(initId, local.text, null);
					var sourceName = local.sourceName;
					var span = body.decodeStmtSpan(stmtId);
					if (sourceName == null || sourceName == "_" || StringTools.startsWith(sourceName, "__")
						|| StringTools.startsWith(sourceName, "$") || span.generatedReason != null
						|| (span.start == 0 && span.end == 0))
						return;
					var elementType = disposableElement(session, body.types[body.exprTypeAt(initId)], disposableType);
					if (elementType != null && isFreshOwned(body, initId))
						candidates.push({
							localText: local.text,
							sourceName: sourceName,
							typeName: MissingMember.haxeType(elementType),
							span: span
						});
				case SAssign:
					var local = body.locals[body.stmtArg0At(stmtId)];
					markEscapedExcept(body.stmtArg1At(stmtId), local.text, null);
				case SCapturedAssign:
					var name = body.strings[body.stmtArg0At(stmtId)];
					markEscapedExcept(body.stmtArg1At(stmtId), null, name);
				case SFieldAssign | SStaticFieldAssign | SIndexAssign | SMapAssign:
					markEscaped(body.stmtArg2At(stmtId));
				case SReturn | SThrow:
					markEscaped(body.stmtArg0At(stmtId));
				default:
			}
		}, exprId -> {
			switch body.exprKindAt(exprId) {
				case KMethodCall:
					var method = body.strings[body.exprArg1At(exprId)];
					if (isDisposeOrClose(method))
						markReceiverDisposed(body.exprArg0At(exprId));
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KMethodRef:
					var method = body.strings[body.exprArg1At(exprId)];
					if (isDisposeOrClose(method))
						markReceiverDisposed(body.exprArg0At(exprId));
				case KCollectionCall:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KCall | KCNativeCall | KSuperCall | KClosureCall:
					var start = body.exprArg1At(exprId), count = body.exprAuxAt(exprId);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KNew | KEnumConstruct:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KArrayPush | KArrayUnshift:
					markEscaped(body.exprArg1At(exprId));
				case KArrayLiteral | KTuple:
					var start = body.exprArg0At(exprId), count = body.exprArg1At(exprId);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KObjectLiteral:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KMapLiteral:
					var start = body.exprArg0At(exprId), count = body.exprArg1At(exprId);
					for (i in 0...count) {
						markEscaped(body.poolAt(start + i * 2));
						markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KArrayComprehension:
					markEscaped(body.exprArg1At(exprId));
				case KMapComprehension:
					var meta = body.exprAuxAt(exprId);
					markEscaped(body.exprArg1At(exprId));
					markEscaped(body.poolAt(meta + 3));
				case KLambda:
					var meta = body.exprAuxAt(exprId);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (i in 0...cCount) {
							var cap = capTable[cStart + i];
							if (cap.sourceKind == TypedBodyCapture.SRC_LOCAL
								|| cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL)
								safeLocal.set(body.locals[cap.local].text, true);
						}
					}
				default:
			}
		});

		for (candidate in candidates) {
			if (safeLocal.exists(candidate.localText) || safeCaptured.exists(candidate.sourceName))
				continue;
			out.push({
				span: candidate.span,
				name: candidate.sourceName,
				typeName: candidate.typeName,
				unit: unit
			});
		}
	}

	/**
	 * Whether `body` declares a local that holds a fresh class or interface value, the only kind reported. The body alone answers:
	 * asking the program for `Disposable` first would load and parse its module in every restarted build that types a function.
	 */
	static function holdsFreshObject(body:TypedBody):Bool {
		var found = false;
		body.walk(stmtId -> {
			if (found || body.stmtKindAt(stmtId) != SVar)
				return;
			var initId:TypedExprId = body.stmtArg1At(stmtId);
			found = objectType(body.types[body.exprTypeAt(initId)]) != null && isFreshOwned(body, initId);
		}, _ -> {});
		return found;
	}

	/** The class or interface type `rawType` is, or is nullable of, or null. */
	static function objectType(rawType:CompilerType):Null<CompilerType> {
		var type = compiler.types.Monomorphs.follow(rawType);
		type = switch type {
			case TNullable(element): compiler.types.Monomorphs.follow(element);
			default: type;
		};
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _): type;
			default: null;
		};
	}

	static function disposableElement(session:TypingSession, rawType:CompilerType,
			contract:CompilerType):Null<CompilerType> {
		var type = objectType(rawType);
		return type != null && session.relations.satisfiesConstraint(type, contract) ? type : null;
	}

	/** Unwraps non-escaping conversion (and optionally single-binding block) wrappers around an expression. */
	static function unwrap(body:TypedBody, rawId:TypedExprId, unwrapBlocks:Bool = true):TypedExprId {
		var id = rawId;
		while (id != TypedExprId.NONE) {
			switch body.exprKindAt(id) {
				case KCast | KAbiCast | KNullableWrap | KToInterface | KToDynamic | KCopy | KParameterConversion:
					id = body.exprArg0At(id);
				case KParameterOperation:
					var ops = body.cold == null ? null : body.cold.paramOps;
					if (ops != null && ops[body.exprArg0At(id)].match(Represented(_)) && body.exprAuxAt(id) == 1)
						id = body.poolAt(body.exprArg1At(id));
					else
						return id;
				case KBlockExpression:
					if (!unwrapBlocks || body.exprArg1At(id) != 1)
						return id;
					var stmtId:TypedStmtId = body.poolAt(body.exprArg0At(id));
					var resId:TypedExprId = body.exprAuxAt(id);
					if (body.stmtKindAt(stmtId) == SVar && body.exprKindAt(resId) == KLocal
						&& body.locals[body.exprArg0At(resId)].text == body.locals[body.stmtArg0At(stmtId)].text)
						id = body.stmtArg1At(stmtId);
					else
						return id;
				default:
					return id;
			}
		}
		return id;
	}

	/**
	 * Whether `rawId` creates/returns a fresh owned value (constructor or call) rather than borrowing an existing
	 * parameter, local, field, static field, or element.
	 */
	static function isFreshOwned(body:TypedBody, rawId:TypedExprId):Bool {
		var id = unwrap(body, rawId);
		if (id == TypedExprId.NONE)
			return false;
		return switch body.exprKindAt(id) {
			case KNew | KCall | KClosureCall | KCNativeCall | KCollectionCall: true;
			case KMethodCall:
				// Avoid flagging fluent calls on `this` returning the receiver's own type.
				var recvId = unwrap(body, body.exprArg0At(id));
				var isFluentSelf = body.exprKindAt(recvId) == KLocal
					&& body.locals[body.exprArg0At(recvId)].text == "this"
					&& compiler.types.TypeRelations.equals(body.types[body.exprTypeAt(recvId)],
						body.types[body.exprTypeAt(id)]);
				!isFluentSelf;
			default: false;
		};
	}
}
