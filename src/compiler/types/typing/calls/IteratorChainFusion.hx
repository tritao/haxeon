package compiler.types.typing.calls;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstExprList;
import compiler.types.CompilerTypes;
import compiler.types.IterationProtocol;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyMemberTyper;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.ConversionResolver;
import compiler.types.typing.LoopFlow;

/** One lazy adapter step collected from a chained call (`filter`, `map`, `take`, `skip`, `takeWhile`, `skipWhile`). */
private typedef ChainAdapter = {
	final name:String;
	final argStartSrc:Int;
	final argCount:Int;
	final span:SourceSpan;
}

/** How the root of a fused chain yields elements. */
private enum ChainSource {
	RangeSource(startId:TypedExprId, endId:TypedExprId);
	ArraySource(arrayId:TypedExprId, elementType:CompilerType);
	IteratorSource(iteratorId:TypedExprId, elementType:CompilerType);
}

/** Prepared callback for one adapter or terminal step: either an inline AST lambda or a pre-evaluated callable. */
private enum PreparedCallback {
	InlineLambda(lambdaExprId:AstExprId, arguments:Array<AstArgument>, stmtStart:Int, stmtCount:Int,
		span:SourceSpan, mode:LambdaInlineMode);
	DirectFunction(functionName:String, argTypes:Array<CompilerType>, returnType:CompilerType, span:SourceSpan);
	LocalClosure(local:TypedLocal, fnType:CompilerType, returnType:CompilerType, span:SourceSpan);
	CapturedClosure(fieldName:String, fnType:CompilerType, returnType:CompilerType, span:SourceSpan);
}

/** How an inline AST lambda body is spliced into the fused loop. */
private enum LambdaInlineMode {
	/** Single expression or `return expr` (or empty void block). */
	SingleExpr;

	/** Straight-line statements followed by a final expression or `return expr`, with no early `return`. */
	StraightBlock;

	/** Contains early `return` in branches (outside nested loops), lowered via a single-iteration `do-while(false)`. */
	EarlyReturnBlock;
}

/**
 * Lowers chained iterator pipelines (`filter`, `map`, `take`, `skip`, `takeWhile`, `skipWhile` + terminal `fold`,
 * `sum`, `any`, `all`, `count`, `find`, `findIndex`, `forEach`, `toArray`, or `for`-in) over arrays, flat struct
 * arrays, integer ranges (`a...b`), and iterators into a single allocation-free loop with inlined lambdas and no
 * iterator objects, closures, capture cells, or intermediate arrays.
 *
 * Non-iterator receivers (such as eager `Array.filter`/`Array.map`, `Seq`, `Result`, or classes declaring their own
 * methods of those names) fall through cleanly without double-evaluating the root expression.
 */
class IteratorChainFusion {
	/** Whether `name` is a terminal method eligible for single-loop fusion. */
	public static function isTerminalName(name:String):Bool
		return switch name {
			case "fold" | "sum" | "any" | "all" | "count" | "find" | "findIndex" | "forEach" | "toArray": true;
			default: false;
		};

	/** Whether `name` is a lazy iterator adapter eligible for single-loop fusion. */
	public static function isAdapterName(name:String):Bool
		return switch name {
			case "filter" | "map" | "take" | "skip" | "takeWhile" | "skipWhile": true;
			default: false;
		};

	static function isIteratorTerminal(name:String):Bool
		return switch name {
			case "fold" | "sum" | "any" | "all" | "count" | "find" | "forEach" | "toArray": true;
			default: false;
		};

	static function isArrayTerminal(name:String):Bool
		return switch name {
			case "fold" | "sum" | "any" | "all" | "count" | "find" | "findIndex": true;
			default: false;
		};

	static function validTerminalArity(name:String, argCount:Int):Bool
		return switch name {
			case "sum" | "toArray": argCount == 0;
			case "any" | "all" | "find" | "findIndex" | "forEach": argCount == 1;
			case "count": argCount == 0 || argCount == 1;
			case "fold": argCount == 2;
			default: false;
		};

	static inline function unwrapParens(body:AstBody, exprId:AstExprId):AstExprId
		return exprId;

	static function hasNamedOrSpread(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			switch body.exprKindAt(body.poolAt(start + i)) {
				case KNamedArgument | KSpread: return true;
				default:
			}
		return false;
	}

	/**
	 * Attempts to fuse a terminal method call on an already-typed receiver (`values.sum()`, `values.fold(...)`,
	 * `values.any(...)`, `chained.fold(...)`, etc.), including dotted calls parsed as `KCall("values.sum", ...)`.
	 */
	public static function tryTypedReceiverTerminalId(typer:BodyTyper, body:AstBody, objId:TypedExprId, name:String,
			argStartSrc:Int, argCount:Int, plainArgs:Bool, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		if (!plainArgs || !isTerminalName(name) || !validTerminalArity(name, argCount))
			return TypedExprId.NONE;
		if (name != "fold" && typer.callResolver.callArguments.hasWrittenTypeArguments(span))
			return TypedExprId.NONE;
		var b = typer.activeBuilder;
		var receiverId = BodyMemberTyper.methodReceiverId(typer, objId);
		var recvType = Monomorphs.follow(b.exprTypeAt(receiverId));
		var arrayElem = arrayElementIfPlain(typer, recvType);
		if (arrayElem != null && isArrayTerminal(name)) {
			typer.session.nullSafety.checkReceiverId(b, objId, name, span);
			return emitFusedTerminal(typer, body, ArraySource(receiverId, arrayElem), arrayElem, [], name,
				argStartSrc, argCount, span, scope, expectedType);
		}
		var iterElem = isIteratorTerminal(name) ? iteratorElementForAdapter(typer, recvType, name) : null;
		if (iterElem != null) {
			typer.session.nullSafety.checkReceiverId(b, objId, name, span);
			return emitFusedTerminal(typer, body, IteratorSource(receiverId, iterElem), iterElem, [], name,
				argStartSrc, argCount, span, scope, expectedType);
		}
		return TypedExprId.NONE;
	}

	/** Extracts `(argCount, dottedPrefix, memberName)` from a `KCall` if its callee is a dotted name, else null. */
	static function dottedCallInfo(body:AstBody, exprId:AstExprId):Null<{
		prefix:String,
		member:String,
		argStart:Int,
		argCount:Int,
		span:SourceSpan
	}> {
		if (body.exprKindAt(exprId) != KCall)
			return null;
		var name = body.strings[body.exprArg0At(exprId)];
		var prefix = compiler.core.QualifiedName.parent(name);
		if (prefix == null || prefix.isEmpty())
			return null;
		var aux = body.exprAuxAt(exprId);
		var argCount = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
		return {
			prefix: prefix,
			member: compiler.core.QualifiedName.last(name),
			argStart: body.exprArg1At(exprId),
			argCount: argCount,
			span: body.exprSpanAt(exprId)
		};
	}

	/**
	 * Resolves a dotted call's receiver prefix (e.g. `"values"`, `"this.points"`, `"obj.items"`) to a typed expression
	 * without failing on static class names (returns `TypedExprId.NONE` if it is not a value receiver).
	 */
	static function resolveDottedPrefixId(typer:BodyTyper, prefix:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		if (prefix == "super" || prefix.startsWith("super.") || prefix.startsWith("."))
			return TypedExprId.NONE;
		if (prefix == "this") {
			var recvType = scope.receiverType();
			return recvType == null ? TypedExprId.NONE : b.emitLocal(TypedLocal.RECEIVER, recvType, span);
		}
		if (prefix.contains("."))
			return compiler.types.typing.BodyCallTyper.resolveColumnarReceiverPathId(typer, prefix, span, scope);
		var binding = BodyMemberTyper.referenceBinding(typer, prefix, span, prefix, scope);
		if (binding != null && binding.localFunction == null) {
			return switch binding.declared {
				case TNullable(_) | TDynamic | TAbstract(_, _, _): TypedExprId.NONE;
				default: BodyMemberTyper.typeBoundVariableId(typer, binding, prefix, span, scope, null);
			};
		}
		var recvType = scope.receiverType();
		if (binding == null && recvType != null && !typer.context.name.endsWith(".new")) {
			switch recvType {
				case TInstance(NominalKind.Class, className, args) if (args.length == 0):
					var fieldType = BodyMemberTyper.findFieldType(typer, recvType, prefix);
					if (fieldType != null && Monomorphs.follow(fieldType).match(TArray(_) | TIterator(_))) {
						compiler.types.typing.MemberAccess.fieldById(typer.session, className, prefix, false, span);
						var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
						var isStable = BodyMemberTyper.isFinalInstanceField(typer, recvType, prefix);
						return b.emitField(recvId, prefix, fieldType, span, isStable);
					}
				default:
			}
		}
		return TypedExprId.NONE;
	}

	/**
	 * Attempts to fuse a terminal method call `objExpr.name(args...)` into a single loop.
	 * Returns `TypedExprId.NONE` only when no sub-expression has been typed yet; once the root is typed,
	 * always completes typing (either fused or via the standard `CallResolver` chain) so nothing is typed twice.
	 */
	public static function tryMethodCallId(typer:BodyTyper, body:AstBody, objExprId:AstExprId, name:String,
			argStartSrc:Int, argCount:Int, plainArgs:Bool, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		if (!plainArgs || !isTerminalName(name) || !validTerminalArity(name, argCount))
			return TypedExprId.NONE;
		if (name != "fold" && typer.callResolver.callArguments.hasWrittenTypeArguments(span))
			return TypedExprId.NONE;
		var adapters:Array<ChainAdapter> = [];
		var rootExprId = unwindAdapters(body, objExprId, adapters);
		var unwrappedRoot = unwrapParens(body, rootExprId);
		var rootKind = body.exprKindAt(unwrappedRoot);

		// Check whether the root is a range `a...b`, a `KMethodCall(target, "iterator", [])`,
		// a dotted `KCall("target.iterator", [])`, or a dotted `KCall("iter.adapter", [arg])`.
		var isRange = rootKind == KRange;
		var isIteratorMethodCall = false;
		var iterTargetExprId:AstExprId = AstExprId.NONE;
		var iterDottedPrefix:Null<String> = null;
		var iterCallSpan:Null<SourceSpan> = null;
		if (rootKind == KMethodCall && body.strings[body.exprArg1At(unwrappedRoot)] == "iterator") {
			var meta = body.exprAuxAt(unwrappedRoot);
			var count = meta < 0 ? 0 : body.poolAt(meta + 1);
			if (count == 0) {
				isIteratorMethodCall = true;
				iterTargetExprId = body.exprArg0At(unwrappedRoot);
				iterCallSpan = body.exprSpanAt(unwrappedRoot);
			}
		} else {
			var dotted = dottedCallInfo(body, unwrappedRoot);
			if (dotted != null && dotted.member == "iterator" && dotted.argCount == 0) {
				iterDottedPrefix = dotted.prefix;
				iterCallSpan = dotted.span;
			} else if (dotted != null && isAdapterName(dotted.member) && dotted.argCount == 1
				&& !hasNamedOrSpread(body, dotted.argStart, 1)) {
				// Root is e.g. `myIter.filter(p)` parsed as `KCall("myIter.filter", [p])`.
				var prefixObjId = resolveDottedPrefixId(typer, dotted.prefix, dotted.span, scope);
				if (prefixObjId != TypedExprId.NONE) {
					adapters.unshift({
						name: dotted.member,
						argStartSrc: dotted.argStart,
						argCount: 1,
						span: dotted.span
					});
					var prefixReceiverId = BodyMemberTyper.methodReceiverId(typer, prefixObjId);
					return fuseOrFinishFromTypedRoot(typer, body, prefixObjId, prefixReceiverId, adapters, name,
						argStartSrc, argCount, span, scope, expectedType, false);
				}
			}
		}

		if (isRange) {
			if (!isIteratorTerminal(name))
				return TypedExprId.NONE;
			var rangeSpan = body.exprSpanAt(unwrappedRoot);
			var rawStart = typer.typeColumnarExpressionId(body, body.exprArg0At(unwrappedRoot), scope, TInt);
			var rawEnd = typer.typeColumnarExpressionId(body, body.exprArg1At(unwrappedRoot), scope, TInt);
			var startId = ConversionResolver.plainValueId(rawStart, typer, Operand(rangeSpan));
			var endId = ConversionResolver.plainValueId(rawEnd, typer, Operand(rangeSpan));
			var b = typer.activeBuilder;
			if (!b.exprTypeAt(startId).match(TInt) || !b.exprTypeAt(endId).match(TInt))
				throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION,
					"Range bounds must be Int values", rangeSpan));
			return emitFusedTerminal(typer, body, RangeSource(startId, endId), TInt, adapters, name, argStartSrc,
				argCount, span, scope, expectedType);
		}

		if (isIteratorMethodCall || iterDottedPrefix != null) {
			var callSpan = iterCallSpan ?? span;
			var targetObjId = isIteratorMethodCall
				? BodyMemberTyper.typeColumnarReceiverId(typer, body, iterTargetExprId, scope)
				: resolveDottedPrefixId(typer, iterDottedPrefix ?? "", callSpan, scope);
			if (targetObjId != TypedExprId.NONE) {
				var targetReceiverId = BodyMemberTyper.methodReceiverId(typer, targetObjId);
				var targetType = Monomorphs.follow(typer.activeBuilder.exprTypeAt(targetReceiverId));
				var unwrappedArrayElem = arrayElementIfPlain(typer, targetType);
				if (unwrappedArrayElem != null && isIteratorTerminal(name)) {
					typer.session.nullSafety.checkReceiverId(typer.activeBuilder, targetObjId, "iterator", callSpan);
					return emitFusedTerminal(typer, body, ArraySource(targetReceiverId, unwrappedArrayElem),
						unwrappedArrayElem, adapters, name, argStartSrc, argCount, span, scope, expectedType);
				}
				// Not a plain Array: finish typing `.iterator()` normally, then decide whether to fuse or continue.
				var iterId = typer.callResolver.typeMethodCallId(targetReceiverId, "iterator", AstExprList.empty(),
					callSpan, scope, null, true, true,
					targetObjId == targetReceiverId ? TypedExprId.NONE : targetObjId);
				return fuseOrFinishFromTypedRoot(typer, body, iterId, iterId, adapters, name, argStartSrc, argCount,
					span, scope, expectedType, true);
			}
		}

		// General root expression: type once, then either fuse or continue typing the chain from it.
		var rootObjId = BodyMemberTyper.typeColumnarReceiverId(typer, body, rootExprId, scope);
		var rootReceiverId = BodyMemberTyper.methodReceiverId(typer, rootObjId);
		return fuseOrFinishFromTypedRoot(typer, body, rootObjId, rootReceiverId, adapters, name, argStartSrc, argCount,
			span, scope, expectedType, false);
	}

	/**
	 * Attempts to fuse `for (name in iterExpr) { body }` when `iterExpr` is a chain of 1+ lazy iterator adapters.
	 * Returns `TypedStmtId.NONE` when `iterExpr` is not an adapter chain.
	 */
	public static function tryForInId(typer:BodyTyper, body:AstBody, iterExprId:AstExprId, name:String,
			keySpan:SourceSpan, bodyStartSrc:Int, bodyCountSrc:Int, span:SourceSpan, scope:Scope,
			result:Null<CompilerType>,
			fallback:(TypedExprId) -> TypedStmtId):TypedStmtId {
		var adapters:Array<ChainAdapter> = [];
		var rootExprId = unwindAdapters(body, iterExprId, adapters);
		var unwrappedRoot = unwrapParens(body, rootExprId);
		var rootKind = body.exprKindAt(unwrappedRoot);

		// Also unwind a leading dotted adapter call like `myIter.filter(p)` when `for (x in myIter.filter(p))`.
		var leadingDotted = dottedCallInfo(body, unwrappedRoot);
		if (leadingDotted != null && isAdapterName(leadingDotted.member) && leadingDotted.argCount == 1
			&& !hasNamedOrSpread(body, leadingDotted.argStart, 1)) {
			var prefixObjId = resolveDottedPrefixId(typer, leadingDotted.prefix, leadingDotted.span, scope);
			if (prefixObjId != TypedExprId.NONE) {
				adapters.unshift({
					name: leadingDotted.member,
					argStartSrc: leadingDotted.argStart,
					argCount: 1,
					span: leadingDotted.span
				});
				var prefixReceiverId = BodyMemberTyper.methodReceiverId(typer, prefixObjId);
				var iterElem = iteratorElementForAdapter(typer, typer.activeBuilder.exprTypeAt(prefixReceiverId),
					adapters[0].name);
				if (iterElem != null) {
					typer.session.nullSafety.checkReceiverId(typer.activeBuilder, prefixObjId, adapters[0].name,
						adapters[0].span);
					return emitFusedForIn(typer, body, IteratorSource(prefixReceiverId, iterElem), iterElem, adapters,
						name, keySpan, bodyStartSrc, bodyCountSrc, span, scope, result);
				}
				var typedIterable = finishAdapterChain(typer, body, prefixObjId, prefixReceiverId, adapters, scope);
				return fallback(typedIterable);
			}
		}

		if (adapters.length == 0)
			return TypedStmtId.NONE;

		if (rootKind == KRange) {
			var rangeSpan = body.exprSpanAt(unwrappedRoot);
			var rawStart = typer.typeColumnarExpressionId(body, body.exprArg0At(unwrappedRoot), scope, TInt);
			var rawEnd = typer.typeColumnarExpressionId(body, body.exprArg1At(unwrappedRoot), scope, TInt);
			var startId = ConversionResolver.plainValueId(rawStart, typer, Operand(rangeSpan));
			var endId = ConversionResolver.plainValueId(rawEnd, typer, Operand(rangeSpan));
			var b = typer.activeBuilder;
			if (!b.exprTypeAt(startId).match(TInt) || !b.exprTypeAt(endId).match(TInt))
				throw new CompileError(new Diagnostic(DiagnosticCode.INDEX_OR_ITERATION,
					"Range bounds must be Int values", rangeSpan));
			return emitFusedForIn(typer, body, RangeSource(startId, endId), TInt, adapters, name, keySpan,
				bodyStartSrc, bodyCountSrc, span, scope, result);
		}

		var isIteratorMethodCall = false;
		var iterTargetExprId:AstExprId = AstExprId.NONE;
		var iterDottedPrefix:Null<String> = null;
		var iterCallSpan:Null<SourceSpan> = null;
		if (rootKind == KMethodCall && body.strings[body.exprArg1At(unwrappedRoot)] == "iterator") {
			var meta = body.exprAuxAt(unwrappedRoot);
			var count = meta < 0 ? 0 : body.poolAt(meta + 1);
			if (count == 0) {
				isIteratorMethodCall = true;
				iterTargetExprId = body.exprArg0At(unwrappedRoot);
				iterCallSpan = body.exprSpanAt(unwrappedRoot);
			}
		} else if (leadingDotted != null && leadingDotted.member == "iterator" && leadingDotted.argCount == 0) {
			iterDottedPrefix = leadingDotted.prefix;
			iterCallSpan = leadingDotted.span;
		}

		if (isIteratorMethodCall || iterDottedPrefix != null) {
			var callSpan = iterCallSpan ?? span;
			var targetObjId = isIteratorMethodCall
				? BodyMemberTyper.typeColumnarReceiverId(typer, body, iterTargetExprId, scope)
				: resolveDottedPrefixId(typer, iterDottedPrefix ?? "", callSpan, scope);
			if (targetObjId != TypedExprId.NONE) {
				var targetReceiverId = BodyMemberTyper.methodReceiverId(typer, targetObjId);
				var targetType = Monomorphs.follow(typer.activeBuilder.exprTypeAt(targetReceiverId));
				var arrayElem = arrayElementIfPlain(typer, targetType);
				if (arrayElem != null) {
					typer.session.nullSafety.checkReceiverId(typer.activeBuilder, targetObjId, "iterator", callSpan);
					return emitFusedForIn(typer, body, ArraySource(targetReceiverId, arrayElem), arrayElem, adapters,
						name, keySpan, bodyStartSrc, bodyCountSrc, span, scope, result);
				}
				var iterId = typer.callResolver.typeMethodCallId(targetReceiverId, "iterator", AstExprList.empty(),
					callSpan, scope, null, true, true,
					targetObjId == targetReceiverId ? TypedExprId.NONE : targetObjId);
				var iterElem = iteratorElementForAdapter(typer, typer.activeBuilder.exprTypeAt(iterId),
					adapters[0].name);
				if (iterElem != null) {
					typer.session.nullSafety.checkReceiverId(typer.activeBuilder, iterId, adapters[0].name,
						adapters[0].span);
					return emitFusedForIn(typer, body, IteratorSource(iterId, iterElem), iterElem, adapters, name,
						keySpan, bodyStartSrc, bodyCountSrc, span, scope, result);
				}
				var typedIterable = finishAdapterChain(typer, body, iterId, iterId, adapters, scope);
				return fallback(typedIterable);
			}
		}

		var rootObjId = BodyMemberTyper.typeColumnarReceiverId(typer, body, rootExprId, scope);
		var rootReceiverId = BodyMemberTyper.methodReceiverId(typer, rootObjId);
		var iterElem = iteratorElementForAdapter(typer, typer.activeBuilder.exprTypeAt(rootReceiverId),
			adapters[0].name);
		if (iterElem != null) {
			typer.session.nullSafety.checkReceiverId(typer.activeBuilder, rootObjId, adapters[0].name,
				adapters[0].span);
			return emitFusedForIn(typer, body, IteratorSource(rootReceiverId, iterElem), iterElem, adapters, name,
				keySpan, bodyStartSrc, bodyCountSrc, span, scope, result);
		}
		var typedIterable = finishAdapterChain(typer, body, rootObjId, rootReceiverId, adapters, scope);
		return fallback(typedIterable);
	}

	static function unwindAdapters(body:AstBody, exprId:AstExprId, out:Array<ChainAdapter>):AstExprId {
		var reversed:Array<ChainAdapter> = [];
		var cur = exprId;
		while (true) {
			var unwrapped = unwrapParens(body, cur);
			if (body.exprKindAt(unwrapped) != KMethodCall)
				break;
			var methodName = body.strings[body.exprArg1At(unwrapped)];
			if (!isAdapterName(methodName))
				break;
			var meta = body.exprAuxAt(unwrapped);
			var argStart = meta < 0 ? 0 : body.poolAt(meta);
			var argCount = meta < 0 ? 0 : body.poolAt(meta + 1);
			if (argCount != 1 || hasNamedOrSpread(body, argStart, argCount))
				break;
			reversed.push({
				name: methodName,
				argStartSrc: argStart,
				argCount: argCount,
				span: body.exprSpanAt(unwrapped)
			});
			cur = body.exprArg0At(unwrapped);
		}
		var i = reversed.length - 1;
		while (i >= 0) {
			out.push(reversed[i]);
			i--;
		}
		return cur;
	}

	static function arrayElementIfPlain(typer:BodyTyper, type:CompilerType):Null<CompilerType> {
		var followed = Monomorphs.follow(type);
		return switch followed {
			case TArray(elem) if (!Monomorphs.isUnbound(elem)): elem;
			default: null;
		};
	}

	static function iteratorElementForAdapter(typer:BodyTyper, type:CompilerType,
			firstMethod:String):Null<CompilerType> {
		var followed = Monomorphs.follow(type);
		return switch followed {
			case TIterator(elem) if (!Monomorphs.isUnbound(elem)): elem;
			default:
				if (!typer.callResolver.hasIteratorMethods(followed, firstMethod))
					return null;
				// Never intercept if the receiver has a field or abstract method of that name.
				if (typer.findFieldType(followed, firstMethod) != null)
					return null;
				var elem = IterationProtocol.element(typer.session.declarations, followed, false);
				elem != null && !Monomorphs.isUnbound(elem) ? elem : null;
		};
	}

	static function fuseOrFinishFromTypedRoot(typer:BodyTyper, body:AstBody, rootObjId:TypedExprId,
			rootReceiverId:TypedExprId, adapters:Array<ChainAdapter>, terminalName:String, argStartSrc:Int,
			argCount:Int, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			fromIteratorCall:Bool):TypedExprId {
		var b = typer.activeBuilder;
		var rootType = Monomorphs.follow(b.exprTypeAt(rootReceiverId));

		if (adapters.length == 0) {
			// Direct Array terminal (`arr.fold`, `arr.sum`, `arr.any`, `arr.all`, `arr.count`, `arr.find`, `arr.findIndex`)
			var arrayElem = arrayElementIfPlain(typer, rootType);
			if (arrayElem != null && isArrayTerminal(terminalName)) {
				typer.session.nullSafety.checkReceiverId(b, rootObjId, terminalName, span);
				return emitFusedTerminal(typer, body, ArraySource(rootReceiverId, arrayElem), arrayElem, adapters,
					terminalName, argStartSrc, argCount, span, scope, expectedType);
			}
			// Direct Iterator terminal (`iter.fold`, `iter.sum`, `iter.any`, `iter.all`, `iter.count`, `iter.find`, `iter.forEach`, `iter.toArray`)
			var iterElem = isIteratorTerminal(terminalName) ? iteratorElementForAdapter(typer, rootType,
				terminalName) : null;
			if (iterElem != null) {
				typer.session.nullSafety.checkReceiverId(b, rootObjId, terminalName, span);
				return emitFusedTerminal(typer, body, IteratorSource(rootReceiverId, iterElem), iterElem, adapters,
					terminalName, argStartSrc, argCount, span, scope, expectedType);
			}
		} else if (isIteratorTerminal(terminalName)) {
			// Chained lazy adapters on an iterator (NEVER on bare `Array` without `.iterator()`, which stays eager!).
			var iterElem = iteratorElementForAdapter(typer, rootType, adapters[0].name);
			if (iterElem != null) {
				typer.session.nullSafety.checkReceiverId(b, rootObjId, adapters[0].name, adapters[0].span);
				return emitFusedTerminal(typer, body, IteratorSource(rootReceiverId, iterElem), iterElem, adapters,
					terminalName, argStartSrc, argCount, span, scope, expectedType);
			}
		}

		// Not fusible: finish typing adapters + terminal from the already-typed root without re-evaluating it.
		var curObjId = finishAdapterChain(typer, body, rootObjId, rootReceiverId, adapters, scope);
		var curReceiverId = BodyMemberTyper.methodReceiverId(typer, curObjId);
		var arguments = new AstExprList(body, argStartSrc, argCount);
		var callId = typer.callResolver.typeMethodCallId(curReceiverId, terminalName, arguments, span, scope,
			expectedType, true, true, curObjId == curReceiverId ? TypedExprId.NONE : curObjId);
		scope.invalidateAllExpressions();
		return callId;
	}

	static function finishAdapterChain(typer:BodyTyper, body:AstBody, rootObjId:TypedExprId,
			rootReceiverId:TypedExprId, adapters:Array<ChainAdapter>, scope:Scope):TypedExprId {
		var curObjId = rootObjId;
		var curReceiverId = rootReceiverId;
		for (adapter in adapters) {
			var args = new AstExprList(body, adapter.argStartSrc, adapter.argCount);
			curObjId = typer.callResolver.typeMethodCallId(curReceiverId, adapter.name, args, adapter.span, scope,
				null, true, true, curObjId == curReceiverId ? TypedExprId.NONE : curObjId);
			curReceiverId = BodyMemberTyper.methodReceiverId(typer, curObjId);
		}
		return curObjId;
	}

	// -------------------------------------------------------------------------
	// Core single-loop emission
	// -------------------------------------------------------------------------

	static function emitFusedTerminal(typer:BodyTyper, body:AstBody, source:ChainSource,
			sourceElemType:CompilerType, adapters:Array<ChainAdapter>, terminalName:String, argStartSrc:Int,
			argCount:Int, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var extension = null, kind = "";
		if (adapters.length == 0)
			switch source {
				case ArraySource(arrayId, _):
					kind = "Array";
					extension = typer.callResolver.staticExtensions.find(typer.activeBuilder.exprTypeAt(arrayId),
						terminalName, span);
				case IteratorSource(iterId, _):
					kind = "Iterator";
					extension = typer.callResolver.staticExtensions.find(typer.activeBuilder.exprTypeAt(iterId),
						terminalName, span);
				case RangeSource(_, _):
			}
		if (extension == null)
			return emitFusedTerminalBody(typer, body, source, sourceElemType, adapters, terminalName, argStartSrc,
				argCount, span, scope, expectedType);
		try {
			return emitFusedTerminalBody(typer, body, source, sourceElemType, adapters, terminalName, argStartSrc,
				argCount, span, scope, expectedType);
		} catch (error:compiler.core.Diagnostic.CompileError) {
			error.diagnostic.notes
				.push('$kind\'s own $terminalName comes before the static extension ${extension.key}; '
				+ 'to call the extension, write ${extension.key}(value, ...)');
			throw error;
		}
	}

	static function emitFusedTerminalBody(typer:BodyTyper, body:AstBody, source:ChainSource,
			sourceElemType:CompilerType, adapters:Array<ChainAdapter>, terminalName:String, argStartSrc:Int,
			argCount:Int, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = typer.activeBuilder;
		var context = typer.session.currentContext;
		var chainId = typer.session.counters.nextBuiltinTemporary(context.name);
		var prefix = "$" + "iter-chain:" + context.name + ":" + chainId;

		var stmtMark = b.markStmts();

		// 1. Bind source state before the loop (exact left-to-right evaluation order).
		var srcLocal:Null<TypedLocal> = null;
		var srcType:CompilerType = sourceElemType;
		var idxLocal:Null<TypedLocal> = null;
		var endLocal:Null<TypedLocal> = null;
		var hasCustomIter = false;
		switch source {
			case RangeSource(startId, endId):
				idxLocal = new TypedLocal(prefix + ":idx");
				endLocal = new TypedLocal(prefix + ":end");
				b.pushStmt(b.emitVarId(idxLocal, startId, span));
				b.pushStmt(b.emitVarId(endLocal, endId, span));
			case ArraySource(arrayId, _):
				srcLocal = new TypedLocal(prefix + ":arr");
				srcType = b.exprTypeAt(arrayId);
				idxLocal = new TypedLocal(prefix + ":idx");
				b.pushStmt(b.emitVarId(srcLocal, arrayId, span));
				b.pushStmt(b.emitVarId(idxLocal, b.emitIntLiteral(0, TInt, span), span));
			case IteratorSource(iterId, _):
				srcLocal = new TypedLocal(prefix + ":it");
				srcType = b.exprTypeAt(iterId);
				b.pushStmt(b.emitVarId(srcLocal, iterId, span));
				hasCustomIter = true;
		}

		// 2. Prepare eager adapter state (take/skip counts, skipWhile flags, non-inline callbacks) left-to-right.
		var takeLocals:Array<TypedLocal> = [];
		var skipLocals:Array<Null<TypedLocal>> = [];
		var skipWhileLocals:Array<Null<TypedLocal>> = [];
		var adapterCallbacks:Array<Null<PreparedCallback>> = [];
		var curElemType = sourceElemType;
		var hasUnknownCall = hasCustomIter;

		// Pre-evaluate take/skip counts & prepare adapter callbacks.
		// Note: `map` transforms `curElemType`, so we need `map`'s output type when preparing subsequent non-inline
		// callbacks. Inline lambdas don't allocate before the loop and have their output type inferred as we type the
		// loop body; non-inline callbacks are typed eagerly here using `curElemType`!
		//Wait: if an earlier `map` is an inline lambda, we still know `curElemType` after typing the `map` body — so
		// we prepare `take`/`skip` counts and `skipWhile` flags eagerly here, AND for any non-inline callback after an
		// inline `map`, we handle it cleanly too!
		for (i in 0...adapters.length) {
			var adapter = adapters[i];
			var argExprId:AstExprId = body.poolAt(adapter.argStartSrc);
			skipLocals.push(null);
			skipWhileLocals.push(null);
			adapterCallbacks.push(null);
			switch adapter.name {
				case "take":
					var remLocal = new TypedLocal(prefix + ":take" + i);
					var countId = typer.coerceArgumentId(typer.typeColumnarExpressionId(body, argExprId, scope, TInt),
						TInt, "Iterator.take", 1);
					b.pushStmt(b.emitVarId(remLocal, countId, adapter.span));
					takeLocals.push(remLocal);
				case "skip":
					var skLocal = new TypedLocal(prefix + ":skip" + i);
					var countId = typer.coerceArgumentId(typer.typeColumnarExpressionId(body, argExprId, scope, TInt),
						TInt, "Iterator.skip", 1);
					b.pushStmt(b.emitVarId(skLocal, countId, adapter.span));
					skipLocals[i] = skLocal;
				case "skipWhile":
					var flagLocal = new TypedLocal(prefix + ":skipping" + i);
					b.pushStmt(b.emitVarId(flagLocal, b.emitBoolLiteral(true, TBool, adapter.span), adapter.span));
					skipWhileLocals[i] = flagLocal;
				default:
			}
		}

		// For `fold`, evaluate `initial` eagerly before the loop!
		var foldInitId:TypedExprId = TypedExprId.NONE;
		var foldAccType:Null<CompilerType> = null;
		var foldAccLocal:Null<TypedLocal> = null;
		if (terminalName == "fold") {
			var writtenSubs:Map<String, CompilerType> = [];
			var explicitAccType:Null<CompilerType> = typer.callResolver.callArguments.bindTypeArguments("fold", ["R"],
				writtenSubs, span) ? writtenSubs.get("R") : null;
			var initExprId:AstExprId = body.poolAt(argStartSrc);
			var combineExprId:AstExprId = body.poolAt(argStartSrc + 1);
			var initExpected = explicitAccType != null ? explicitAccType : inferFoldInitialExpected(typer, body,
				combineExprId, expectedType);
			foldInitId = typer.typeColumnarExpressionId(body, initExprId, scope, initExpected);
			var rawInitType = Monomorphs.follow(b.exprTypeAt(foldInitId));
			if (explicitAccType != null) {
				foldInitId = typer.coerceId(foldInitId, explicitAccType, "fold initial value");
				foldAccType = explicitAccType;
			} else if (initExpected != null && rawInitType.match(TNull)) {
				foldInitId = typer.coerceId(foldInitId, initExpected, "fold initial value");
				foldAccType = initExpected;
			} else if (expectedType != null && !expectedType.match(TDynamic) && !Monomorphs.isUnbound(expectedType)
				&& typer.session.relations.isAssignable(rawInitType, expectedType)) {
				foldInitId = typer.coerceId(foldInitId, expectedType, "fold initial value");
				foldAccType = expectedType;
			} else {
				foldAccType = rawInitType;
			}
			foldAccLocal = new TypedLocal(prefix + ":acc");
			b.pushStmt(b.emitVarId(foldAccLocal, foldInitId, span));
		}

		// Invalidate loop-mutated locals in `scope` for every inline lambda in adapters + terminal.
		for (adapter in adapters)
			if (adapter.name == "filter" || adapter.name == "map" || adapter.name == "takeWhile"
				|| adapter.name == "skipWhile")
				invalidateLambdaLoopFlow(typer, body, body.poolAt(adapter.argStartSrc), scope);
		if (terminalName == "fold")
			invalidateLambdaLoopFlow(typer, body, body.poolAt(argStartSrc + 1), scope);
		else if ((terminalName == "any" || terminalName == "all" || terminalName == "find"
			|| terminalName == "findIndex" || terminalName == "forEach")
			|| (terminalName == "count" && argCount == 1))
			invalidateLambdaLoopFlow(typer, body, body.poolAt(argStartSrc), scope);

		// Reserve slot for any pre-loop statements needed by non-inline callbacks whose input types depend on earlier
		// `map` stages, plus result locals that depend on the final element type (`sum`, `find`, `toArray`).
		// We emit pre-loop callback/result bindings right before the `while` statement by recording them in a small
		// pre-loop list, then splicing `[preLoop..., whileStmt]` cleanly!
		var preLoopStmts:Array<TypedStmtId> = [];

		// Build loop body!
		var loopScope = Scope.open(scope);
		context.loopDepth++;
		var loopBodyMark = b.markStmts();

		// Extract element from source.
		var curElemLocal = new TypedLocal(prefix + ":elem");
		var curIdxLocal:Null<TypedLocal> = null;
		switch source {
			case RangeSource(_, _):
				var idx = requiredLocal(idxLocal);
				b.pushStmt(b.emitVarId(curElemLocal, b.emitLocal(idx, TInt, span), span));
				b.pushStmt(b.emitIncrement(idx, TInt, 1, span));
			case ArraySource(_, elemType):
				var arr = requiredLocal(srcLocal);
				var idx = requiredLocal(idxLocal);
				if (terminalName == "findIndex") {
					curIdxLocal = new TypedLocal(prefix + ":curIdx");
					b.pushStmt(b.emitVarId(curIdxLocal, b.emitLocal(idx, TInt, span), span));
				}
				b.pushStmt(b.emitVarId(curElemLocal,
					b.emitIndexIds(b.emitLocal(arr, srcType, span), b.emitLocal(idx, TInt, span), elemType, span),
					span));
				b.pushStmt(b.emitIncrement(idx, TInt, 1, span));
			case IteratorSource(_, _):
				var it = requiredLocal(srcLocal);
				var nextId = IterationProtocol.callId(typer.session, b, b.emitLocal(it, srcType, span), "next");
				b.pushStmt(b.emitVarId(curElemLocal, nextId, span));
		}

		// Emit each adapter step inside the loop body.
		var takeIndex = 0;
		for (i in 0...adapters.length) {
			var adapter = adapters[i];
			var argExprId:AstExprId = body.poolAt(adapter.argStartSrc);
			switch adapter.name {
				case "filter":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitContinue(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitUnary(KNot, predId, TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "map":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], null, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var mappedId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], null, adapter.span,
						loopScope);
					curElemType = Monomorphs.follow(b.exprTypeAt(mappedId));
					curElemLocal = new TypedLocal(prefix + ':map$i');
					b.pushStmt(b.emitVarId(curElemLocal, mappedId, adapter.span));
				case "take":
					var remLocal = takeLocals[takeIndex++];
					b.pushStmt(b.emitIncrement(remLocal, TInt, -1, adapter.span));
				case "skip":
					var skLocal = requiredLocal(skipLocals[i]);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitIncrement(skLocal, TInt, -1, adapter.span));
					b.pushStmt(b.emitContinue(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitBinary(KLess, b.emitIntLiteral(0, TInt, adapter.span),
						b.emitLocal(skLocal, TInt, adapter.span), TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "takeWhile":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitBreak(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitUnary(KNot, predId, TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "skipWhile":
					var flagLocal = requiredLocal(skipWhileLocals[i]);
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var outerThenMark = b.markStmts();
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var innerThenMark = b.markStmts();
					b.pushStmt(b.emitContinue(adapter.span));
					var innerThenCount = b.stmtStack.length - innerThenMark;
					var innerThenStart = b.commitStmts(innerThenMark);
					b.pushStmt(b.emitIfId(predId, innerThenStart, innerThenCount, 0, 0, adapter.span));
					b.pushStmt(b.emitAssignId(flagLocal, b.emitBoolLiteral(false, TBool, adapter.span), adapter.span));
					var outerThenCount = b.stmtStack.length - outerThenMark;
					var outerThenStart = b.commitStmts(outerThenMark);
					b.pushStmt(b.emitIfId(b.emitLocal(flagLocal, TBool, adapter.span), outerThenStart, outerThenCount,
						0, 0, adapter.span));
				default:
					throw new InternalError('Unexpected iterator adapter "${adapter.name}"');
			}
		}

		// Emit terminal body and prepare result local/expression.
		var resultType:CompilerType = TVoid;
		var resultExprId:TypedExprId = TypedExprId.NONE;
		switch terminalName {
			case "fold":
				var accLocal = requiredLocal(foldAccLocal);
				var accType = foldAccType ?? TDynamic;
				var combineExprId:AstExprId = body.poolAt(argStartSrc + 1);
				var cb = prepareCallback(typer, body, combineExprId, [accType, curElemType], accType,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var nextAccId = emitCallbackCall(typer, body, cb, [
					b.emitLocal(accLocal, accType, span),
					b.emitLocal(curElemLocal, curElemType, span)
				], [
					accType,
					curElemType
				], accType, span, loopScope);
				b.pushStmt(b.emitAssignId(accLocal, nextAccId, span));
				resultType = accType;
				resultExprId = b.emitLocal(accLocal, accType, span);

			case "sum":
				var numType = Monomorphs.follow(curElemType);
				if (!typer.session.relations.satisfiesConstraint(numType, CompilerTypes.NUMERIC_INTERFACE))
					throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
						'sum() requires a Numeric element type, got ${SemanticSignature.display(numType)}', span));
				var sumLocal = new TypedLocal(prefix + ":sum");
				var zeroId = typer.expressionTyper.elaborateNumericIntLiteralId(0, numType, span);
				preLoopStmts.push(b.emitVarId(sumLocal, zeroId, span));
				var addedId = typer.expressionTyper.elaborateNumericBinaryId(0, b.emitLocal(sumLocal, numType, span),
					b.emitLocal(curElemLocal, numType, span), span);
				b.pushStmt(b.emitAssignId(sumLocal, addedId, span));
				resultType = numType;
				resultExprId = b.emitLocal(sumLocal, numType, span);

			case "any":
				var resLocal = new TypedLocal(prefix + ":any");
				preLoopStmts.push(b.emitVarId(resLocal, b.emitBoolLiteral(false, TBool, span), span));
				var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TBool,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var predId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
					[curElemType], TBool, span, loopScope);
				var thenMark = b.markStmts();
				b.pushStmt(b.emitAssignId(resLocal, b.emitBoolLiteral(true, TBool, span), span));
				b.pushStmt(b.emitBreak(span));
				var thenCount = b.stmtStack.length - thenMark;
				var thenStart = b.commitStmts(thenMark);
				b.pushStmt(b.emitIfId(predId, thenStart, thenCount, 0, 0, span));
				resultType = TBool;
				resultExprId = b.emitLocal(resLocal, TBool, span);

			case "all":
				var resLocal = new TypedLocal(prefix + ":all");
				preLoopStmts.push(b.emitVarId(resLocal, b.emitBoolLiteral(true, TBool, span), span));
				var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TBool,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var predId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
					[curElemType], TBool, span, loopScope);
				var thenMark = b.markStmts();
				b.pushStmt(b.emitAssignId(resLocal, b.emitBoolLiteral(false, TBool, span), span));
				b.pushStmt(b.emitBreak(span));
				var thenCount = b.stmtStack.length - thenMark;
				var thenStart = b.commitStmts(thenMark);
				b.pushStmt(b.emitIfId(b.emitUnary(KNot, predId, TBool, span), thenStart, thenCount, 0, 0, span));
				resultType = TBool;
				resultExprId = b.emitLocal(resLocal, TBool, span);

			case "count":
				var resLocal = new TypedLocal(prefix + ":count");
				preLoopStmts.push(b.emitVarId(resLocal, b.emitIntLiteral(0, TInt, span), span));
				if (argCount == 0) {
					b.pushStmt(b.emitIncrement(resLocal, TInt, 1, span));
				} else {
					var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TBool,
						prefix + ":term", span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var predId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
						[curElemType], TBool, span, loopScope);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitIncrement(resLocal, TInt, 1, span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(predId, thenStart, thenCount, 0, 0, span));
				}
				resultType = TInt;
				resultExprId = b.emitLocal(resLocal, TInt, span);

			case "find":
				var optType:CompilerType = switch curElemType {
					case TNullable(_): curElemType;
					default: CompilerTypes.nullable(curElemType);
				};
				var resLocal = new TypedLocal(prefix + ":find");
				preLoopStmts.push(b.emitVarId(resLocal,
					b.emitNullableWrapId(b.emitNullLiteral(TNull, span), optType, span), span));
				var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TBool,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var predId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
					[curElemType], TBool, span, loopScope);
				var elemValId = b.emitLocal(curElemLocal, curElemType, span);
				var wrappedId = curElemType.match(TNullable(_)) ? elemValId : b.emitNullableWrapId(elemValId, optType,
					span);
				var thenMark = b.markStmts();
				b.pushStmt(b.emitAssignId(resLocal, wrappedId, span));
				b.pushStmt(b.emitBreak(span));
				var thenCount = b.stmtStack.length - thenMark;
				var thenStart = b.commitStmts(thenMark);
				b.pushStmt(b.emitIfId(predId, thenStart, thenCount, 0, 0, span));
				resultType = optType;
				resultExprId = b.emitLocal(resLocal, optType, span);

			case "findIndex":
				var resLocal = new TypedLocal(prefix + ":findIdx");
				preLoopStmts.push(b.emitVarId(resLocal, b.emitIntLiteral(-1, TInt, span), span));
				var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TBool,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var predId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
					[curElemType], TBool, span, loopScope);
				var thenMark = b.markStmts();
				b.pushStmt(b.emitAssignId(resLocal, b.emitLocal(requiredLocal(curIdxLocal), TInt, span), span));
				b.pushStmt(b.emitBreak(span));
				var thenCount = b.stmtStack.length - thenMark;
				var thenStart = b.commitStmts(thenMark);
				b.pushStmt(b.emitIfId(predId, thenStart, thenCount, 0, 0, span));
				resultType = TInt;
				resultExprId = b.emitLocal(resLocal, TInt, span);

			case "forEach":
				var cb = prepareCallback(typer, body, body.poolAt(argStartSrc), [curElemType], TVoid,
					prefix + ":term", span, scope, preLoopStmts);
				if (!cb.match(InlineLambda(_, _, _, _, _, _)))
					hasUnknownCall = true;
				var callId = emitCallbackCall(typer, body, cb, [b.emitLocal(curElemLocal, curElemType, span)],
					[curElemType], TVoid, span, loopScope);
				if (callId != TypedExprId.NONE && b.exprKindAt(callId) != KVoidLiteral)
					b.pushStmt(b.emitExpressionStmtId(callId, span));
				resultType = TVoid;
				resultExprId = b.emitVoidLiteral(TVoid, span);

			case "toArray":
				var arrType = CompilerTypes.array(curElemType);
				var resLocal = new TypedLocal(prefix + ":out");
				preLoopStmts.push(b.emitVarId(resLocal, b.emitArrayLiteralIds(0, 0, arrType, span), span));
				b.pushStmt(b.emitExpressionStmtId(b.emitBinary(KArrayPush, b.emitLocal(resLocal, arrType, span),
					b.emitLocal(curElemLocal, curElemType, span), TInt, span), span));
				resultType = arrType;
				resultExprId = b.emitLocal(resLocal, arrType, span);

			default:
				throw new InternalError('Unexpected iterator terminal "$terminalName"');
		}

		var loopBodyCount = b.stmtStack.length - loopBodyMark;
		var loopBodyStart = b.commitStmts(loopBodyMark);
		context.loopDepth--;

		// Emit any pre-loop bindings gathered during loop construction, then the single `while` loop.
		for (stmt in preLoopStmts)
			b.pushStmt(stmt);
		var condId = buildLoopCondition(typer, b, source, srcLocal, srcType, idxLocal, endLocal, takeLocals, span);
		b.pushStmt(b.emitWhileId(condId, loopBodyStart, loopBodyCount, span));

		if (hasUnknownCall)
			typer.session.invalidateUnknownCall(scope);
		scope.invalidateAllExpressions();

		return b.emitBlockSince(stmtMark, resultExprId, resultType, span);
	}

	static function emitFusedForIn(typer:BodyTyper, body:AstBody, source:ChainSource, sourceElemType:CompilerType,
			adapters:Array<ChainAdapter>, itemName:String, keySpan:SourceSpan, bodyStartSrc:Int, bodyCountSrc:Int,
			span:SourceSpan, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var b = typer.activeBuilder;
		var context = typer.session.currentContext;
		var chainId = typer.session.counters.nextBuiltinTemporary(context.name);
		var prefix = "$" + "iter-for:" + context.name + ":" + chainId;

		var blockMark = b.markStmts();

		var srcLocal:Null<TypedLocal> = null;
		var srcType:CompilerType = sourceElemType;
		var idxLocal:Null<TypedLocal> = null;
		var endLocal:Null<TypedLocal> = null;
		var hasCustomIter = false;
		switch source {
			case RangeSource(startId, endId):
				idxLocal = new TypedLocal(prefix + ":idx");
				endLocal = new TypedLocal(prefix + ":end");
				b.pushStmt(b.emitVarId(idxLocal, startId, span));
				b.pushStmt(b.emitVarId(endLocal, endId, span));
			case ArraySource(arrayId, _):
				srcLocal = new TypedLocal(prefix + ":arr");
				srcType = b.exprTypeAt(arrayId);
				idxLocal = new TypedLocal(prefix + ":idx");
				b.pushStmt(b.emitVarId(srcLocal, arrayId, span));
				b.pushStmt(b.emitVarId(idxLocal, b.emitIntLiteral(0, TInt, span), span));
			case IteratorSource(iterId, _):
				srcLocal = new TypedLocal(prefix + ":it");
				srcType = b.exprTypeAt(iterId);
				b.pushStmt(b.emitVarId(srcLocal, iterId, span));
				hasCustomIter = true;
		}

		var takeLocals:Array<TypedLocal> = [];
		var skipLocals:Array<Null<TypedLocal>> = [];
		var skipWhileLocals:Array<Null<TypedLocal>> = [];
		for (i in 0...adapters.length) {
			var adapter = adapters[i];
			var argExprId:AstExprId = body.poolAt(adapter.argStartSrc);
			skipLocals.push(null);
			skipWhileLocals.push(null);
			switch adapter.name {
				case "take":
					var remLocal = new TypedLocal(prefix + ":take" + i);
					var countId = typer.coerceArgumentId(typer.typeColumnarExpressionId(body, argExprId, scope, TInt),
						TInt, "Iterator.take", 1);
					b.pushStmt(b.emitVarId(remLocal, countId, adapter.span));
					takeLocals.push(remLocal);
				case "skip":
					var skLocal = new TypedLocal(prefix + ":skip" + i);
					var countId = typer.coerceArgumentId(typer.typeColumnarExpressionId(body, argExprId, scope, TInt),
						TInt, "Iterator.skip", 1);
					b.pushStmt(b.emitVarId(skLocal, countId, adapter.span));
					skipLocals[i] = skLocal;
				case "skipWhile":
					var flagLocal = new TypedLocal(prefix + ":skipping" + i);
					b.pushStmt(b.emitVarId(flagLocal, b.emitBoolLiteral(true, TBool, adapter.span), adapter.span));
					skipWhileLocals[i] = flagLocal;
				default:
			}
		}

		for (adapter in adapters)
			if (adapter.name == "filter" || adapter.name == "map" || adapter.name == "takeWhile"
				|| adapter.name == "skipWhile")
				invalidateLambdaLoopFlow(typer, body, body.poolAt(adapter.argStartSrc), scope);
		LoopFlow.enterColumnar(typer.session, scope, body, bodyStartSrc, bodyCountSrc, AstExprId.NONE, [itemName],
			span);

		var preLoopStmts:Array<TypedStmtId> = [];
		var curElemType = sourceElemType;
		var hasUnknownCall = hasCustomIter;

		var loopScope = Scope.open(scope);
		context.loopDepth++;
		var loopBodyMark = b.markStmts();

		var curElemLocal = new TypedLocal(prefix + ":elem");
		switch source {
			case RangeSource(_, _):
				var idx = requiredLocal(idxLocal);
				b.pushStmt(b.emitVarId(curElemLocal, b.emitLocal(idx, TInt, span), span));
				b.pushStmt(b.emitIncrement(idx, TInt, 1, span));
			case ArraySource(_, elemType):
				var arr = requiredLocal(srcLocal);
				var idx = requiredLocal(idxLocal);
				b.pushStmt(b.emitVarId(curElemLocal,
					b.emitIndexIds(b.emitLocal(arr, srcType, span), b.emitLocal(idx, TInt, span), elemType, span),
					span));
				b.pushStmt(b.emitIncrement(idx, TInt, 1, span));
			case IteratorSource(_, _):
				var it = requiredLocal(srcLocal);
				var nextId = IterationProtocol.callId(typer.session, b, b.emitLocal(it, srcType, span), "next");
				b.pushStmt(b.emitVarId(curElemLocal, nextId, span));
		}

		var takeIndex = 0;
		for (i in 0...adapters.length) {
			var adapter = adapters[i];
			var argExprId:AstExprId = body.poolAt(adapter.argStartSrc);
			switch adapter.name {
				case "filter":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitContinue(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitUnary(KNot, predId, TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "map":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], null, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var mappedId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], null, adapter.span,
						loopScope);
					curElemType = Monomorphs.follow(b.exprTypeAt(mappedId));
					curElemLocal = new TypedLocal(prefix + ':map$i');
					b.pushStmt(b.emitVarId(curElemLocal, mappedId, adapter.span));
				case "take":
					var remLocal = takeLocals[takeIndex++];
					b.pushStmt(b.emitIncrement(remLocal, TInt, -1, adapter.span));
				case "skip":
					var skLocal = requiredLocal(skipLocals[i]);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitIncrement(skLocal, TInt, -1, adapter.span));
					b.pushStmt(b.emitContinue(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitBinary(KLess, b.emitIntLiteral(0, TInt, adapter.span),
						b.emitLocal(skLocal, TInt, adapter.span), TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "takeWhile":
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var thenMark = b.markStmts();
					b.pushStmt(b.emitBreak(adapter.span));
					var thenCount = b.stmtStack.length - thenMark;
					var thenStart = b.commitStmts(thenMark);
					b.pushStmt(b.emitIfId(b.emitUnary(KNot, predId, TBool, adapter.span), thenStart, thenCount, 0, 0,
						adapter.span));
				case "skipWhile":
					var flagLocal = requiredLocal(skipWhileLocals[i]);
					var cb = prepareCallback(typer, body, argExprId, [curElemType], TBool, prefix + ':fn$i',
						adapter.span, scope, preLoopStmts);
					if (!cb.match(InlineLambda(_, _, _, _, _, _)))
						hasUnknownCall = true;
					var outerThenMark = b.markStmts();
					var predId = emitCallbackCall(typer, body, cb,
						[b.emitLocal(curElemLocal, curElemType, adapter.span)], [curElemType], TBool, adapter.span,
						loopScope);
					var innerThenMark = b.markStmts();
					b.pushStmt(b.emitContinue(adapter.span));
					var innerThenCount = b.stmtStack.length - innerThenMark;
					var innerThenStart = b.commitStmts(innerThenMark);
					b.pushStmt(b.emitIfId(predId, innerThenStart, innerThenCount, 0, 0, adapter.span));
					b.pushStmt(b.emitAssignId(flagLocal, b.emitBoolLiteral(false, TBool, adapter.span), adapter.span));
					var outerThenCount = b.stmtStack.length - outerThenMark;
					var outerThenStart = b.commitStmts(outerThenMark);
					b.pushStmt(b.emitIfId(b.emitLocal(flagLocal, TBool, adapter.span), outerThenStart, outerThenCount,
						0, 0, adapter.span));
				default:
					throw new InternalError('Unexpected iterator adapter "${adapter.name}"');
			}
		}

		// Bind the user's `for` loop variable and type the `for` body.
		var userScope = Scope.open(loopScope);
		var itemBinding = userScope.define(itemName, curElemType, keySpan);
		typer.bindCell(itemBinding, curElemType);
		b.pushStmt(b.emitVarId(itemBinding.local, b.emitLocal(curElemLocal, curElemType, keySpan), keySpan));
		typer.typeColumnarBlock(body, bodyStartSrc, bodyCountSrc, userScope, result);

		var loopBodyCount = b.stmtStack.length - loopBodyMark;
		var loopBodyStart = b.commitStmts(loopBodyMark);
		context.loopDepth--;

		for (stmt in preLoopStmts)
			b.pushStmt(stmt);
		var condId = buildLoopCondition(typer, b, source, srcLocal, srcType, idxLocal, endLocal, takeLocals, span);
		b.pushStmt(b.emitWhileId(condId, loopBodyStart, loopBodyCount, span));

		if (hasUnknownCall)
			typer.session.invalidateUnknownCall(scope);
		scope.invalidateAllExpressions();

		var blockCount = b.stmtStack.length - blockMark;
		var blockStart = b.commitStmts(blockMark);
		return b.emitIfId(b.emitBoolLiteral(true, TBool, span), blockStart, blockCount, 0, 0, span);
	}

	static function buildLoopCondition(typer:BodyTyper, b:TypedBodyBuilder, source:ChainSource,
			srcLocal:Null<TypedLocal>, srcType:CompilerType, idxLocal:Null<TypedLocal>, endLocal:Null<TypedLocal>,
			takeLocals:Array<TypedLocal>, span:SourceSpan):TypedExprId {
		var sourceCond:TypedExprId = switch source {
			case RangeSource(_, _):
				b.emitBinary(KLess, b.emitLocal(requiredLocal(idxLocal), TInt, span),
					b.emitLocal(requiredLocal(endLocal), TInt, span), TBool, span);
			case ArraySource(_, _):
				b.emitBinary(KLess, b.emitLocal(requiredLocal(idxLocal), TInt, span),
					b.emitArrayLength(b.emitLocal(requiredLocal(srcLocal), srcType, span), span), TBool, span);
			case IteratorSource(_, _):
				IterationProtocol.callId(typer.session, b, b.emitLocal(requiredLocal(srcLocal), srcType, span),
					"hasNext");
		};
		var cond = sourceCond;
		// Check `take` counters FIRST (`0 < rem && sourceHasNext`) so `take(0)` pulls zero elements and
		// exhausting a `take(n)` exits before pulling element `n + 1` from upstream.
		var i = takeLocals.length - 1;
		while (i >= 0) {
			var remPositive = b.emitBinary(KLess, b.emitIntLiteral(0, TInt, span),
				b.emitLocal(takeLocals[i], TInt, span), TBool, span);
			cond = b.emitBinary(KAnd, remPositive, cond, TBool, span);
			i--;
		}
		return cond;
	}

	// -------------------------------------------------------------------------
	// Callback preparation & inline lambda splicing
	// -------------------------------------------------------------------------

	static function inferFoldInitialExpected(typer:BodyTyper, body:AstBody, combineExprId:AstExprId,
			expectedType:Null<CompilerType>):Null<CompilerType> {
		var unwrapped = unwrapParens(body, combineExprId);
		if (body.exprKindAt(unwrapped) == KLambda) {
			var args = body.decodeLambdaArguments(unwrapped);
			if (args.length == 2 && !args[0].type.match(InferredType))
				return typer.lowerType(args[0].type, args[0].span);
		}
		return expectedType != null && !expectedType.match(TDynamic) && !Monomorphs.isUnbound(expectedType)
			? expectedType : null;
	}

	static function invalidateLambdaLoopFlow(typer:BodyTyper, body:AstBody, exprId:AstExprId, scope:Scope):Void {
		var unwrapped = unwrapParens(body, exprId);
		if (body.exprKindAt(unwrapped) != KLambda)
			return;
		var args = body.decodeLambdaArguments(unwrapped);
		var paramNames = [for (arg in args) arg.name];
		LoopFlow.enterColumnar(typer.session, scope, body, body.exprArg1At(unwrapped), body.exprAuxAt(unwrapped),
			AstExprId.NONE, paramNames, body.exprSpanAt(unwrapped));
	}

	static function prepareCallback(typer:BodyTyper, body:AstBody, exprId:AstExprId, paramTypes:Array<CompilerType>,
			expectedReturn:Null<CompilerType>, tempPrefix:String, span:SourceSpan, scope:Scope,
			preLoopStmts:Array<TypedStmtId>):PreparedCallback {
		var unwrapped = unwrapParens(body, exprId);
		if (body.exprKindAt(unwrapped) == KLambda) {
			var meta = body.lambdaAt(unwrapped);
			var args = body.decodeLambdaArguments(unwrapped);
			var stmtStart = body.exprArg1At(unwrapped);
			var stmtCount = body.exprAuxAt(unwrapped);
			if (meta.isAsync != 1 && meta.generic == null && args.length == paramTypes.length
				&& noDefaultArgs(args)) {
				var mode = classifyLambdaInlineMode(body, stmtStart, stmtCount, expectedReturn);
				if (mode != null)
					return InlineLambda(unwrapped, args, stmtStart, stmtCount, body.exprSpanAt(unwrapped), mode);
			}
		}

		// Non-inlined callback (function ref, local var, method ref, or complex lambda): evaluate once before loop.
		var b = typer.activeBuilder;
		var retExpected:CompilerType = expectedReturn != null ? expectedReturn
			: typer.session.monomorphs.create("iterator map result", span) ?? TDynamic;
		var expectedFnType = CompilerTypes.fn(paramTypes, retExpected, CompilerTypes.EMPTY_FLAGS);
		var typedFnId = typer.typeColumnarExpressionId(body, exprId, scope, expectedFnType);
		var actualFnType = Monomorphs.follow(b.exprTypeAt(typedFnId));
		var fnSig = switch actualFnType {
			case TFunction(fnArgs, fnRet, _) if (fnArgs.length == paramTypes.length):
				{args: fnArgs, ret: Monomorphs.follow(fnRet)};
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'Expected function of ${paramTypes.length} argument(s), got ${SemanticSignature.display(actualFnType)}',
					span));
		};
		// Direct static/module function reference -> emit a direct `KCall` inside the loop with ZERO closure!
		if (b.exprKindAt(typedFnId) == KFunctionRef) {
			var exactMatch = true;
			for (i in 0...paramTypes.length)
				if (!TypeRelations.equals(paramTypes[i], fnSig.args[i])
					&& !typer.session.relations.isAssignable(paramTypes[i], fnSig.args[i]))
					exactMatch = false;
			if (exactMatch)
				return DirectFunction(b.stringAt(b.exprArg0At(typedFnId)), fnSig.args, fnSig.ret, span);
		}
		// Borrowed closure parameters (`KLocal` / `KCaptured`) must not be rebound to a fresh temp local
		// (`ClosureEscapes` treats `var $fn = param` as an escape); call them in place instead.
		if (b.exprKindAt(typedFnId) == KLocal)
			return LocalClosure(b.localAt(b.exprArg0At(typedFnId)), actualFnType, fnSig.ret, span);
		if (b.exprKindAt(typedFnId) == KCaptured)
			return CapturedClosure(b.stringAt(b.exprArg0At(typedFnId)), actualFnType, fnSig.ret, span);
		var fnLocal = new TypedLocal(tempPrefix);
		preLoopStmts.push(b.emitVarId(fnLocal, typedFnId, span));
		return LocalClosure(fnLocal, actualFnType, fnSig.ret, span);
	}

	static function noDefaultArgs(args:Array<AstArgument>):Bool {
		for (arg in args)
			if (arg.optional || arg.defaultValue != null)
				return false;
		return true;
	}

	static function classifyLambdaInlineMode(body:AstBody, stmtStart:Int, stmtCount:Int,
			expectedReturn:Null<CompilerType>):Null<LambdaInlineMode> {
		if (stmtCount == 0)
			return expectedReturn != null && expectedReturn.match(TVoid) ? SingleExpr : null;
		if (stmtCount == 1) {
			var s0:AstStmtId = body.poolAt(stmtStart);
			var kind = body.stmtKindAt(s0);
			if (kind == SReturn || kind == SExpression || (kind == SReturnVoid && expectedReturn != null
				&& expectedReturn.match(TVoid)))
				return SingleExpr;
		}
		// Check whether statements `0..stmtCount-2` have any `return` at all.
		var hasEarlyReturn = false;
		for (i in 0...stmtCount - 1)
			if (stmtContainsReturn(body, body.poolAt(stmtStart + i), false)) {
				hasEarlyReturn = true;
				break;
			}
		var lastStmt:AstStmtId = body.poolAt(stmtStart + stmtCount - 1);
		var lastKind = body.stmtKindAt(lastStmt);
		if (!hasEarlyReturn && (lastKind == SReturn || lastKind == SExpression
			|| (lastKind == SReturnVoid && expectedReturn != null && expectedReturn.match(TVoid))))
			return StraightBlock;
		// Early return in branches (outside nested loops): allowed whenever result type is known.
		if (expectedReturn != null) {
			for (i in 0...stmtCount)
				if (stmtHasReturnInsideLoop(body, body.poolAt(stmtStart + i), false))
					return null;
			return EarlyReturnBlock;
		}
		return null;
	}

	static function stmtContainsReturn(body:AstBody, stmtId:AstStmtId, unused:Bool):Bool {
		var kind = body.stmtKindAt(stmtId);
		if (kind == SReturn || kind == SReturnVoid)
			return true;
		var found = false;
		body.forEachStmtChild(stmtId, _ -> {}, (start, count) -> {
			if (!found && blockContainsReturn(body, start, count))
				found = true;
		});
		return found;
	}

	static function blockContainsReturn(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			if (stmtContainsReturn(body, body.poolAt(start + i), false))
				return true;
		return false;
	}

	static function stmtHasReturnInsideLoop(body:AstBody, stmtId:AstStmtId, inLoop:Bool):Bool {
		var kind = body.stmtKindAt(stmtId);
		if (kind == SReturn || kind == SReturnVoid)
			return inLoop;
		var childInLoop = inLoop || kind == SWhile || kind == SDoWhile || kind == SForIn;
		var found = false;
		body.forEachStmtChild(stmtId, _ -> {}, (start, count) -> {
			if (!found && blockHasReturnInsideLoop(body, start, count, childInLoop))
				found = true;
		});
		return found;
	}

	static function blockHasReturnInsideLoop(body:AstBody, start:Int, count:Int, inLoop:Bool):Bool {
		for (i in 0...count)
			if (stmtHasReturnInsideLoop(body, body.poolAt(start + i), inLoop))
				return true;
		return false;
	}

	static function emitCallbackCall(typer:BodyTyper, body:AstBody, cb:PreparedCallback, argIds:Array<TypedExprId>,
			argTypes:Array<CompilerType>, expectedReturn:Null<CompilerType>, span:SourceSpan,
			loopScope:Scope):TypedExprId {
		var b = typer.activeBuilder;
		return switch cb {
			case InlineLambda(_, args, stmtStart, stmtCount, lambdaSpan, mode):
				typer.context.fusedIteratorLambda = true;
				var lambdaScope = Scope.open(loopScope);
				for (i in 0...args.length) {
					var arg = args[i];
					var paramType = argTypes[i];
					if (!arg.type.match(InferredType)) {
						var annotated = typer.lowerType(arg.type, arg.span);
						if (!TypeRelations.equals(paramType, annotated)
							&& !typer.session.relations.isAssignable(paramType, annotated))
							throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
								"Lambda argument type does not match its context", arg.span));
						paramType = annotated;
					}
					var coercedArgId = TypeRelations.equals(b.exprTypeAt(argIds[i]), paramType) ? argIds[i]
						: typer.coerceArgumentId(argIds[i], paramType, "iterator callback", i + 1);
					var localName = arg.name == "_" ? "$" + "discard:" + i : arg.name;
					var binding = lambdaScope.define(localName, paramType, arg.span, true, null, false, null,
						arg.local);
					b.pushStmt(b.emitVarId(binding.local, coercedArgId, arg.span));
				}
				var valueId:TypedExprId = switch mode {
					case SingleExpr:
						if (stmtCount == 0)
							b.emitVoidLiteral(TVoid, lambdaSpan);
						else {
							var s0:AstStmtId = body.poolAt(stmtStart);
							switch body.stmtKindAt(s0) {
								case SReturn | SExpression:
									typer.typeColumnarExpressionId(body, body.stmtArg0At(s0), lambdaScope,
										expectedReturn);
								case SReturnVoid:
									b.emitVoidLiteral(TVoid, lambdaSpan);
								default:
									throw new InternalError("Expected single-expression lambda statement");
							}
						}
					case StraightBlock:
						if (stmtCount > 1)
							typer.typeColumnarBlock(body, stmtStart, stmtCount - 1, lambdaScope, expectedReturn);
						var lastStmt:AstStmtId = body.poolAt(stmtStart + stmtCount - 1);
						switch body.stmtKindAt(lastStmt) {
							case SReturn | SExpression:
								typer.typeColumnarExpressionId(body, body.stmtArg0At(lastStmt), lambdaScope,
									expectedReturn);
							case SReturnVoid:
								b.emitVoidLiteral(TVoid, lambdaSpan);
							default:
								throw new InternalError("Expected trailing lambda expression or return");
						}
					case EarlyReturnBlock:
						var retType = expectedReturn ?? TVoid;
						var decoded = body.decodeBlock(stmtStart, stmtCount);
						if (retType.match(TVoid)) {
							var rewritten = rewriteReturnsToBreak(decoded, null, lambdaSpan, true);
							b.pushStmt(typer.typeBuiltStatement(DoWhile(rewritten, BoolLiteral(false, lambdaSpan),
								lambdaSpan), lambdaScope, null));
							b.emitVoidLiteral(TVoid, lambdaSpan);
						} else {
							var retTemp = typer.session.numberedTemporary("__haxeon_iter_ret");
							var retBinding = lambdaScope.define(retTemp.name, retType, lambdaSpan, false, null, false,
								null, retTemp);
							b.pushStmt(b.emitDeclare(retBinding.local, retType, lambdaSpan));
							var rewritten = rewriteReturnsToBreak(decoded, retTemp, lambdaSpan, true);
							b.pushStmt(typer.typeBuiltStatement(DoWhile(rewritten, BoolLiteral(false, lambdaSpan),
								lambdaSpan), lambdaScope, null));
							b.emitLocal(retBinding.local, retType, lambdaSpan);
						}
				};
				finishCallbackResult(typer, valueId, expectedReturn, lambdaSpan);

			case DirectFunction(functionName, fnArgTypes, fnRet, fnSpan):
				var coercedArgs = [
					for (i in 0...argIds.length)
						TypeRelations.equals(b.exprTypeAt(argIds[i]), fnArgTypes[i]) ? argIds[i]
						: typer.coerceArgumentId(argIds[i], fnArgTypes[i], functionName, i + 1)
				];
				var callId = b.emitCallIds(functionName, b.commitExprIds(coercedArgs), coercedArgs.length, fnRet,
					fnSpan);
				typer.session.invalidateCallEffects(functionName, loopScope);
				finishCallbackResult(typer, callId, expectedReturn, fnSpan);

			case LocalClosure(fnLocal, fnType, fnRet, fnSpan):
				var fnArgTypes = switch fnType {
					case TFunction(fa, _, _): fa;
					default: argTypes;
				};
				var coercedArgs = [
					for (i in 0...argIds.length)
						TypeRelations.equals(b.exprTypeAt(argIds[i]), fnArgTypes[i]) ? argIds[i]
						: typer.coerceArgumentId(argIds[i], fnArgTypes[i], "iterator callback", i + 1)
				];
				var callId = b.emitClosureCallIds(b.emitLocal(fnLocal, fnType, fnSpan), b.commitExprIds(coercedArgs),
					coercedArgs.length, fnRet, fnSpan);
				finishCallbackResult(typer, callId, expectedReturn, fnSpan);

			case CapturedClosure(fieldName, fnType, fnRet, fnSpan):
				var fnArgTypes = switch fnType {
					case TFunction(fa, _, _): fa;
					default: argTypes;
				};
				var coercedArgs = [
					for (i in 0...argIds.length)
						TypeRelations.equals(b.exprTypeAt(argIds[i]), fnArgTypes[i]) ? argIds[i]
						: typer.coerceArgumentId(argIds[i], fnArgTypes[i], "iterator callback", i + 1)
				];
				var callId = b.emitClosureCallIds(b.emitCaptured(fieldName, fnType, fnSpan),
					b.commitExprIds(coercedArgs), coercedArgs.length, fnRet, fnSpan);
				finishCallbackResult(typer, callId, expectedReturn, fnSpan);
		};
	}

	static function finishCallbackResult(typer:BodyTyper, valueId:TypedExprId, expectedReturn:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		if (expectedReturn == null || expectedReturn.match(TVoid))
			return valueId;
		if (expectedReturn.match(TBool)) {
			var condId = ConversionResolver.boolValueId(valueId, typer, Condition("iterator predicate"));
			if (!TypeRelations.equals(typer.activeBuilder.exprTypeAt(condId), TBool))
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'Iterator predicate must return Bool, got ${SemanticSignature.display(typer.activeBuilder.exprTypeAt(condId))}',
					span));
			return condId;
		}
		return TypeRelations.equals(typer.activeBuilder.exprTypeAt(valueId), expectedReturn) ? valueId
			: typer.coerceId(valueId, expectedReturn, "iterator callback result");
	}

	static function rewriteReturnsToBreak(stmts:Array<AstStatement>, retTemp:Null<compiler.syntax.Ast.TemporaryLocal>,
			span:SourceSpan, isTail:Bool):Array<AstStatement> {
		var out:Array<AstStatement> = [];
		for (i in 0...stmts.length) {
			var stmt = stmts[i];
			var tailHere = isTail && i == stmts.length - 1;
			pushRewrittenStmt(stmt, retTemp, span, tailHere, out);
		}
		return out;
	}

	static function pushRewrittenStmt(stmt:AstStatement, retTemp:Null<compiler.syntax.Ast.TemporaryLocal>,
			span:SourceSpan, isTail:Bool, out:Array<AstStatement>):Void {
		switch stmt {
			case Return(expr, s):
				if (retTemp == null) {
					out.push(Expression(expr, s));
					out.push(Break(s));
				} else {
					out.push(TemporaryAssignment(retTemp, expr, s));
					out.push(Break(s));
				}
			case ReturnVoid(s):
				out.push(Break(s));
			case Expression(expr, s) if (isTail && retTemp != null):
				out.push(TemporaryAssignment(retTemp, expr, s));
			case AnnotatedStatement(meta, inner, s):
				var innerOut:Array<AstStatement> = [];
				pushRewrittenStmt(inner, retTemp, span, isTail, innerOut);
				for (item in innerOut)
					out.push(AnnotatedStatement(meta, item, s));
			case If(cond, thenStmts, elseStmts, s):
				out.push(If(cond, rewriteReturnsToBreak(thenStmts, retTemp, span, isTail),
					rewriteReturnsToBreak(elseStmts, retTemp, span, isTail), s));
			case Switch(subject, cases, defaultStmts, hasDefault, s):
				var newCases = [
					for (c in cases)
						{
							patterns: c.patterns,
							guard: c.guard,
							statements: rewriteReturnsToBreak(c.statements, retTemp, span, isTail),
							span: c.span
						}
				];
				out.push(Switch(subject, newCases, rewriteReturnsToBreak(defaultStmts, retTemp, span, isTail),
					hasDefault, s));
			default:
				out.push(stmt);
		}
	}

	static function requiredLocal(local:Null<TypedLocal>):TypedLocal {
		if (local == null)
			throw new InternalError("Missing iterator chain temporary local");
		return local;
	}
}
