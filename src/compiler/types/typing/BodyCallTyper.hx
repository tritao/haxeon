package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.TypeStatics;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstArgument;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;

import compiler.syntax.Ast;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.runtime.PlatformAbi;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.core.Source.SourceSpan;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.types.typing.calls.DefaultArguments;
import compiler.types.typing.calls.RestArguments;

/** Types function and expression bodies using the current compilation session. */

/** Columnar call dispatch, fast-path call typing, default arguments, and constant type lookup for `BodyTyper`. */
@:allow(compiler.types.typing)
class BodyCallTyper {
	static function hasColumnarNamedOrSpread(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			switch body.exprKindAt(body.poolAt(start + i)) {
				case KNamedArgument | KSpread: return true;
				default:
			}
		return false;
	}

	static inline function typeFastArgId(typer:BodyTyper, body:AstBody, argStartSrc:Int, index:Int, scope:Scope,
			expected:CompilerType):compiler.types.TypedBody.TypedExprId
		return typer.typeColumnarExpressionId(body, body.poolAt(argStartSrc + index), scope, expected);

	static function tryFastEnumConstructId(typer:BodyTyper, className:String, caseName:String, callLabel:String,
			body:AstBody,
			argStartSrc:Int, argCount:Int, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		if (!typer.session.hasEnum(className))
			return compiler.types.TypedBody.TypedExprId.NONE;
		var enumDecl = typer.session.enumDecls.required(className);
		if (enumDecl.typeParameters != null && enumDecl.typeParameters.length > 0)
			return compiler.types.TypedBody.TypedExprId.NONE;
		var b = typer.activeBuilder,
			enumType:CompilerType = CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(className));
		for (cIdx in 0...enumDecl.cases.length) {
			var c = enumDecl.cases[cIdx];
			if (c.name == caseName && c.params.length == argCount) {
				// The types `EnumCalls.typeEnumConstructor` gives the arguments: an optional parameter's is nullable, as its
				// payload is stored (a non-generic enum stores each payload as its parameter's type).
				var paramTypes:Array<CompilerType> = [];
				for (arg in c.params) {
					var pt = typer.enumParameterType([], arg, enumType);
					if (pt.match(TFunction(_, _, _)))
						return compiler.types.TypedBody.TypedExprId.NONE;
					paramTypes.push(pt);
				}
				var checked = typer.session.nullSafety.active(), mark = b.markExprs();
				for (i in 0...argCount) {
					var expected = paramTypes[i], parameter = c.params[i];
					b.pushExpr(typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, i, scope, expected),
						expected, callLabel, i + 1,
						checked && !parameter.optional ? NullSafetyUse.ParameterOf(callLabel,
						parameter.name ?? "") : NullSafetyUse.Unchecked));
				}
				var argStart = b.commitExprs(mark);
				return b.emitEnumConstructIds(className, cIdx, argStart, argCount, enumType, span);
			}
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	static function emitFastDirectCallId(typer:BodyTyper, objId:compiler.types.TypedBody.TypedExprId, methodKey:String,
			argTypes:Array<CompilerType>, resType:CompilerType, body:AstBody, argStartSrc:Int,
			argCount:Int, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var mark = b.markExprs();
		for (i in 0...argCount) {
			var expected = argTypes[i];
			b.pushExpr(typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, i, scope, expected), expected,
				methodKey, i + 1));
		}
		var argStart = b.commitExprs(mark);
		var callId = objId == compiler.types.TypedBody.TypedExprId.NONE ? b.emitCallIds(methodKey, argStart, argCount,
			resType, span) : b.emitMethodCallIds(objId, methodKey, argStart, argCount, resType, span);
		typer.session.invalidateCallEffects(methodKey, scope);
		if (!typer.session.isPureCall(methodKey))
			scope.invalidateAllExpressions();
		return typer.session.isNoReturnCall(methodKey) ? b.emitNoReturnId(callId, span) : callId;
	}

	static function typeColumnarMethodCallId(typer:BodyTyper, body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var objExprId:AstExprId = body.exprArg0At(id);
		var name = body.strings[body.exprArg1At(id)];
		var span = body.exprSpanAt(id);
		var meta = body.exprAuxAt(id);
		var argStartSrc = meta < 0 ? 0 : body.poolAt(meta);
		var argCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var objId = BodyMemberTyper.typeColumnarReceiverId(typer, body, objExprId, scope);
		var plainArgs = !hasColumnarNamedOrSpread(body, argStartSrc, argCount);
		var fast = tryFastMethodCallOnId(typer, objId, name, body, argStartSrc, argCount, plainArgs, span, scope);
		if (fast != compiler.types.TypedBody.TypedExprId.NONE)
			return fast;
		var arguments = new compiler.syntax.AstExprList(body, argStartSrc, argCount);
		var receiverId = BodyMemberTyper.methodReceiverId(typer, objId);
		if (name == "match" && arguments.length == 1
			&& b.exprTypeAt(receiverId).match(TInstance(NominalKind.Enum, _, _)))
			return typer.callResolver.enums.typeEnumMatchId(body.decodeExpression(objExprId), arguments.syntax(0), span,
				scope);
		var callId = typer.callResolver.typeMethodCallId(receiverId, name, arguments, span, scope, expectedType, true,
			true,
			objId == receiverId ? TypedExprId.NONE : objId);
		if (!isPureCallId(typer, b, callId))
			scope.invalidateAllExpressions();
		return callId;
	}

	static function isPureCallId(typer:BodyTyper, b:TypedBodyBuilder, id:TypedExprId):Bool {
		while (true) {
			switch b.exprKindAt(id) {
				case KCall | KCNativeCall:
					return typer.session.isPureCall(b.stringAt(b.exprArg0At(id)));
				case KMethodCall:
					return typer.session.isPureCall(b.stringAt(b.exprArg1At(id)));
				case KCast | KAbiCast | KParameterConversion | KNoReturn:
					id = b.exprArg0At(id);
				case KParameterOperation:
					var op = b.exprParamOpAt(id);
					if (op != null && op.match(Represented(_)) && b.exprAuxAt(id) == 1)
						id = b.poolAt(b.exprArg1At(id));
					else
						return false;
				default:
					return false;
			}
		}
	}

	static function tryFastMethodCallOnId(typer:BodyTyper, objId:compiler.types.TypedBody.TypedExprId, name:String,
			body:AstBody,
			argStartSrc:Int, argCount:Int, plainArgs:Bool, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var objType = b.exprTypeAt(objId);
		switch objType {
			case TArray(elem) if (name == "push" && argCount == 1 && plainArgs && typer.isFastIdentityType(elem)):
				var valueId = typeFastArgId(typer, body, argStartSrc, 0, scope, elem),
					argId = typer.coerceArgumentId(valueId, elem, "push", 1);
				FlowAnalysis.elementsStoredId(scope, b, objId, b.exprTypeAt(valueId));
				return b.emitExprDirect(KArrayPush, TInt, span, objId, argId, 0);
			case TArray(_) if (name == "copy" && argCount == 0):
				return b.emitCollectionCallIds(objId, "copy", 0, 0, objType, span);
			case TMap(keyType, valType) if (plainArgs):
				switch name {
					case "get" if (argCount == 1):
						DeclaredConformance.requireMapRuntime(typer.session, keyType, valType, span);
						var keyId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, keyType),
							keyType, "get", 1);
						return FlowAnalysis.mapReadId(b, scope, objId, keyId, valType, span);
					case "set" if (argCount == 2):
						DeclaredConformance.requireMapRuntime(typer.session, keyType, valType, span);
						var keyId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, keyType),
							keyType, "set", 1);
						var valId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 1, scope, valType),
							valType, "set", 2);
						FlowAnalysis.entryStoredId(scope, b, objId, keyId, valType);
						var mark = b.markExprs();
						b.pushExpr(keyId);
						b.pushExpr(valId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "set", argStart, 2, TVoid, span);
					case "exists" if (argCount == 1):
						DeclaredConformance.requireMapRuntime(typer.session, keyType, valType, span);
						var keyId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, keyType),
							keyType, "exists", 1);
						var mark = b.markExprs();
						b.pushExpr(keyId);
						var argStart = b.commitExprs(mark);
						return b.emitCollectionCallIds(objId, "exists", argStart, 1, TBool, span);
					default:
				}
			case TString if (plainArgs && HaxeStringApi.allows(typer.session, name, span)):
				switch name {
					case "charAt" if (argCount == 1):
						var idxId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, TInt),
							TInt,
							"charAt", 1);
						return typer.callResolver.builtinMethods.emitStringCharAtId(objId, idxId, span);
					case "charCodeAt" if (argCount == 1):
						var idxId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, TInt),
							TInt,
							"charCodeAt", 1);
						return b.emitExprDirect(KStringCharCodeAt, TInt, span, objId, idxId, 0);
					case "indexOf" if (argCount == 1):
						var needleId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope,
							TString),
							TString, "indexOf", 1);
						return typer.callResolver.builtinMethods.emitStringIndexOfId(objId, needleId,
							compiler.types.TypedBody.TypedExprId.NONE, span);
					case "substring" if (argCount == 1 || argCount == 2):
						var startId = typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, 0, scope, TInt),
							TInt, "substring", 1);
						var endId = argCount == 2 ? typeFastArgId(typer, body, argStartSrc, 1, scope, TInt)
							: compiler.types.TypedBody.TypedExprId.NONE;
						// An end that is not an Int, as one null at run time, converts as the declaration's optional one does.
						if (argCount == 2 && !b.exprTypeAt(endId).match(TInt))
							return typer.callResolver.builtinMethods.stringSubstringId(objId, startId, endId, span,
								scope);
						return typer.callResolver.builtinMethods.emitStringSubstringId(objId, startId, endId, span);
					default:
				}
			default:
		}
		if (b.exprKindAt(objId) == KClassRef && plainArgs) {
			var className = b.stringAt(b.exprArg0At(objId));
			var enumId = tryFastEnumConstructId(typer, className, name, className + "." + name, body, argStartSrc,
				argCount, span, scope);
			if (enumId != compiler.types.TypedBody.TypedExprId.NONE)
				return enumId;
			var methodInfo = MemberAccess.ownMethodInfo(typer.session, className, name);
			if (methodInfo != null && methodInfo.isStatic) {
				var methodKey = methodInfo.qualifiedName;
				var method = methodInfo.signature;
				if (method.isExtern != true
					&& (method.typeParameters == null || method.typeParameters.length == 0)
					&& method.arguments.length == argCount
					&& DynamicMethods.declarationBySymbol(typer.session, methodInfo.owner, methodInfo.ownerSymbol, name,
					true) == null
					&& !hasRestParam(method)) {
					var argTypes = argumentTypesOf(typer, method, TypingContext.EMPTY_SUBSTITUTIONS);
					var resType = typer.session.declarations.types.resultType(method,
						TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length == argCount && areSimpleCallTypes(typer, method, argTypes, resType)) {
						MemberAccess.methodDeclared(typer.session, methodInfo.owner, name, method, span);
						return emitFastDirectCallId(typer, compiler.types.TypedBody.TypedExprId.NONE, methodKey,
							argTypes,
							resType, body, argStartSrc, argCount, span, scope);
					}
				}
			}
		}
		switch objType {
			case TInstance(NominalKind.Class | NominalKind.Interface, className, args)
				if (plainArgs && args.length == 0 && b.exprKindAt(objId) != KClassRef && name != "with"
				&& PlatformAbi.method(objType, name) == null):
				var methodInfo = MemberAccess.methodInfoById(typer.session, className, name);
				if (methodInfo != null && !methodInfo.isStatic) {
					var methodKey = methodInfo.qualifiedName;
					var method = methodInfo.signature;
					if (method.isExtern != true
						&& (method.typeParameters == null || method.typeParameters.length == 0)
						&& method.arguments.length == argCount
						&& DynamicMethods.declarationBySymbol(typer.session, methodInfo.owner, methodInfo.ownerSymbol,
						name,
						false) == null
						&& !hasRestParam(method)) {
						var argTypes = argumentTypesOf(typer, method, TypingContext.EMPTY_SUBSTITUTIONS);
						var resType = typer.session.declarations.types.resultType(method,
							TypingContext.EMPTY_SUBSTITUTIONS);
						if (argTypes.length == argCount && areSimpleCallTypes(typer, method, argTypes, resType)) {
							MemberAccess.methodDeclared(typer.session, methodInfo.owner, name, method, span);
							return emitFastDirectCallId(typer, objId, methodKey, argTypes, resType, body, argStartSrc,
								argCount, span, scope);
						}
					}
				}
			default:
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	static function tryFastDirectNamedCallId(typer:BodyTyper, name:String, body:AstBody, argStartSrc:Int,
			argCount:Int, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var ownerPath = compiler.core.QualifiedName.parent(name);
		if (ownerPath != null && !ownerPath.isEmpty()) {
			var method = typer.session.signatureOf(name);
			if (method != null && method.isExtern != true
				&& (method.typeParameters == null || method.typeParameters.length == 0)
				&& method.arguments.length == argCount && !hasRestParam(method)
				&& typer.session.enumAbstractDecls.get(ownerPath) == null) {
				var info = typer.session.methodInfoOf(name);
				if (info == null || (info.isStatic
					&& DynamicMethods.declaration(typer.session, info.owner, compiler.core.QualifiedName.last(name),
					true) == null)) {
					var argTypes = argumentTypesOf(typer, method, TypingContext.EMPTY_SUBSTITUTIONS);
					var resType = typer.session.declarations.types.resultType(method,
						TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length == argCount && areSimpleCallTypes(typer, method, argTypes, resType)) {
						if (info != null)
							MemberAccess.method(typer.session, info.owner, compiler.core.QualifiedName.last(name),
								span);
						else if (method.visibility.isInternal())
							compiler.types.InternalAccess.require(typer.session.declarations.sourcePackages, name,
								method.span,
								span);
						return emitFastDirectCallId(typer, compiler.types.TypedBody.TypedExprId.NONE, name, argTypes,
							resType,
							body, argStartSrc, argCount, span, scope);
					}
				}
			}
		} else {
			var owner = typer.context.lexicalOwner;
			if (owner != null && !typer.session.declarations.abstracts.exists(owner)) {
				var ownerDecl = typer.session.classDecls.header(owner);
				if (ownerDecl != null && (ownerDecl.typeParameters == null || ownerDecl.typeParameters.length == 0)) {
					var receiverType = scope.receiverType();
					var methodInfo = receiverType == null
						? MemberAccess.ownMethodInfo(typer.session, owner, name)
						: MemberAccess.methodInfo(typer.session, owner, name);
					if (methodInfo != null && (methodInfo.isStatic || receiverType != null)) {
						var methodKey = methodInfo.qualifiedName;
						var method = methodInfo.signature;
						if (method.isExtern != true
							&& (method.typeParameters == null || method.typeParameters.length == 0)
							&& method.arguments.length == argCount && !hasRestParam(method)
							&& DynamicMethods.declarationBySymbol(typer.session, methodInfo.owner,
							methodInfo.ownerSymbol,
							name,
							methodInfo.isStatic) == null) {
							var argTypes = argumentTypesOf(typer, method, TypingContext.EMPTY_SUBSTITUTIONS);
							var resType = typer.session.declarations.types.resultType(method,
								TypingContext.EMPTY_SUBSTITUTIONS);
							if (argTypes.length == argCount && areSimpleCallTypes(typer, method, argTypes, resType)) {
								var recvId = methodInfo.isStatic || receiverType == null
									? compiler.types.TypedBody.TypedExprId.NONE : b.emitLocal(TypedLocal.RECEIVER,
									receiverType, span);
								return emitFastDirectCallId(typer, recvId, methodKey, argTypes, resType, body,
									argStartSrc,
									argCount, span, scope);
							}
						}
					}
				}
			}
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	static function tryFastSuperCallId(typer:BodyTyper, body:AstBody, argStartSrc:Int,
			argCount:Int, plainArgs:Bool, span:SourceSpan, scope:Scope):compiler.types.TypedBody.TypedExprId {
		if (!plainArgs)
			return compiler.types.TypedBody.TypedExprId.NONE;
		var owner = typer.context.lexicalOwner;
		var baseAst = (owner != null && typer.session.hasClass(owner))
			? typer.session.classDecls.required(owner).base : null;
		if (baseAst == null)
			return compiler.types.TypedBody.TypedExprId.NONE;
		var baseInstance = typer.session.declarations.resolve(baseAst, span, typer.context.typeSubstitutions);
		if (typer.session.declarations.isToleratedSupertype(baseAst, baseInstance))
			return compiler.types.TypedBody.TypedExprId.NONE;
		switch baseInstance {
			case TInstance(NominalKind.Class, baseName, args) if (args.length == 0):
				var ctorKey = baseName.name + ".new";
				var ctor = typer.session.signatureOf(ctorKey);
				if (ctor != null && ctor.isExtern != true
					&& (ctor.typeParameters == null || ctor.typeParameters.length == 0)
					&& ctor.arguments.length == argCount && !hasRestParam(ctor)) {
					var argTypes = argumentTypesOf(typer, ctor, TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length == argCount && areSimpleCallTypes(typer, ctor, argTypes, TVoid)) {
						MemberAccess.method(typer.session, baseName.name, "new", span);
						var b = typer.activeBuilder;
						var mark = b.markExprs();
						for (i in 0...argCount) {
							var expected = argTypes[i];
							b.pushExpr(typer.coerceArgumentId(typeFastArgId(typer, body, argStartSrc, i, scope,
								expected),
								expected, ctorKey, i + 1));
						}
						var argStart = b.commitExprs(mark);
						return b.emitSuperCallIds(baseName.name, argStart, argCount, span);
					}
				}
			default:
		}
		return compiler.types.TypedBody.TypedExprId.NONE;
	}

	static function typeColumnarCallId(typer:BodyTyper, body:AstBody, id:AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		var name = body.strings[body.exprArg0At(id)];
		var span = body.exprSpanAt(id);
		var argStartSrc = body.exprArg1At(id);
		var aux = body.exprAuxAt(id);
		var argCount:Int;
		var refCode:Int;
		if (aux >= 0) {
			argCount = aux >>> 1;
			refCode = aux & 1;
		} else {
			var meta = ~aux;
			argCount = body.poolAt(meta);
			refCode = body.poolAt(meta + 1);
		}
		// A call written bare that names a member is that member's call, whatever name module expansion gave it.
		var member = typer.writtenMemberName(body.bareWrittenName(refCode), scope);
		if (member != null) {
			name = member;
			refCode = AstBody.BARE_REFERENCE;
		}
		var plainArgs = !hasColumnarNamedOrSpread(body, argStartSrc, argCount);
		var directBinding = (plainArgs && name != "super" && !StringTools.startsWith(name, "super.")
			&& !StringTools.startsWith(name, "$") && name != "trace" && name != "cast")
			? BodyMemberTyper.referenceBinding(typer, name, span, name, scope) : null;
		if (directBinding != null && directBinding.localFunction == null) {
			var calleeType = scope.typeOf(directBinding);
			if (calleeType != null && typer.session.monomorphs.active())
				calleeType = compiler.types.Monomorphs.resolve(calleeType);
			switch calleeType {
				case TFunction(paramTypes, resType, flags) if (paramTypes.length == argCount):
					var ok = true;
					for (i in 0...paramTypes.length) {
						var pt = paramTypes[i];
						if (pt.match(TFunction(_, _, _))
							|| (flags != null && i < flags.length && flags[i] != 0)
							|| (typer.session.monomorphs.active() && compiler.types.Monomorphs.contains(pt))) {
							ok = false;
							break;
						}
					}
					if (ok && (!typer.session.monomorphs.active() || !compiler.types.Monomorphs.contains(resType))) {
						var calleeId = BodyMemberTyper.typeBoundVariableId(typer, directBinding, name, span, scope,
							null);
						typer.session.nullSafety.checkCalleeId(b, calleeId);
						var mark = b.markExprs();
						for (i in 0...argCount) {
							var expected = paramTypes[i];
							var argId = typer.coerceArgumentId(typer.typeColumnarExpressionId(body,
								body.poolAt(argStartSrc + i),
								scope, expected), expected, name, i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						typer.session.invalidateUnknownCall(scope);
						scope.invalidateAllExpressions();
						return b.emitClosureCallIds(calleeId, argStart, argCount, resType, span);
					}
				default:
			}
		}
		if (name != "super" && !StringTools.startsWith(name, "super.") && !StringTools.startsWith(name, "$")
			&& name != "trace" && name != "cast" && plainArgs && directBinding == null) {
			var direct = tryFastDirectNamedCallId(typer, name, body, argStartSrc, argCount, span, scope);
			if (direct != compiler.types.TypedBody.TypedExprId.NONE)
				return direct;
			var prefix = compiler.core.QualifiedName.parent(name);
			if (prefix != null && !prefix.isEmpty()) {
				var memberName = compiler.core.QualifiedName.last(name);
				// Import expansion may have qualified a bare constructor with another enum than the one expected here, whose
				// constructor of that name wins (`typeNamedCall`); only a constructor of the expected enum, or one where no enum
				// is expected, is built directly.
				var expectedEnum = BodyTyper.enumName(expectedType);
				var enumId = (expectedEnum == null
					|| expectedEnum == prefix) ? tryFastEnumConstructId(typer, prefix, memberName,
					name, body, argStartSrc, argCount, span, scope) : compiler.types.TypedBody.TypedExprId.NONE;
				if (enumId != compiler.types.TypedBody.TypedExprId.NONE)
					return enumId;
				if (!typer.session.hasEnum(prefix) && memberName != "match") {
					var receiverType = scope.receiverType();
					if (prefix == "this" && receiverType != null) {
						var recvId = b.emitLocal(TypedLocal.RECEIVER, receiverType, span);
						var fast = tryFastMethodCallOnId(typer, recvId, memberName, body, argStartSrc, argCount,
							plainArgs, span, scope);
						if (fast != compiler.types.TypedBody.TypedExprId.NONE)
							return fast;
					} else if (prefix != "this" && prefix != "super") {
						if (prefix.contains(".") && !prefix.startsWith(".")) {
							var pathId = resolveColumnarReceiverPathId(typer, prefix, span, scope);
							if (pathId != compiler.types.TypedBody.TypedExprId.NONE) {
								var fast = tryFastMethodCallOnId(typer, pathId, memberName, body, argStartSrc, argCount,
									plainArgs, span, scope);
								if (fast != compiler.types.TypedBody.TypedExprId.NONE)
									return fast;
							}
						} else {
							var binding = BodyMemberTyper.referenceBinding(typer, prefix, span, prefix, scope);
							if (binding != null && binding.localFunction == null) {
								var fastReceiver = switch binding.declared {
									case TNullable(_) | TDynamic | TAbstract(_, _, _): false;
									default: true;
								};
								if (fastReceiver) {
									var objId = BodyMemberTyper.typeBoundVariableId(typer, binding, prefix, span, scope,
										null);
									var fast = tryFastMethodCallOnId(typer, objId, memberName, body, argStartSrc,
										argCount, plainArgs, span, scope);
									if (fast != compiler.types.TypedBody.TypedExprId.NONE)
										return fast;
								}
							} else if (binding == null && !StringTools.endsWith(typer.context.name, ".new")) {
								var recvType = scope.receiverType();
								if (recvType != null)
									switch recvType {
										case TInstance(NominalKind.Class, className, args)
											if (args.length == 0 && prefix != "rawValue" && prefix != "ref"
											&& PlatformAbi.field(recvType, prefix) == null
											&& DynamicMethods.declarationById(typer.session, className, prefix, false)
											== null
											&& ClassProperties.instanceField(typer.session, recvType, prefix) == null):
											var fieldType = BodyMemberTyper.findFieldType(typer, recvType, prefix);
											if (fieldType != null && typer.isFastIdentityType(fieldType)) {
												MemberAccess.fieldById(typer.session, className, prefix, false, span);
												var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
												var isStable = BodyMemberTyper.isFinalInstanceField(typer, recvType,
													prefix);
												var fieldId = b.emitField(recvId, prefix, fieldType, span, isStable);
												var fast = tryFastMethodCallOnId(typer, fieldId, memberName, body,
													argStartSrc,
													argCount, plainArgs, span, scope);
												if (fast != compiler.types.TypedBody.TypedExprId.NONE)
													return fast;
											}
										default:
									}
							}
						}
					}
				}
			}
		}
		if (name == "super") {
			var superId = tryFastSuperCallId(typer, body, argStartSrc, argCount, plainArgs, span, scope);
			if (superId != compiler.types.TypedBody.TypedExprId.NONE)
				return superId;
		}
		return typeResolvedCallId(typer, name, new compiler.syntax.AstExprList(body, argStartSrc, argCount), span,
			body.decodeReference(refCode),
			scope, expectedType);
	}

	static function resolveColumnarReceiverPathId(typer:BodyTyper, path:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId {
		var b = typer.activeBuilder;
		if (!path.contains(".") || path.startsWith("."))
			return compiler.types.TypedBody.TypedExprId.NONE;
		var segments = path.split("."), seg0 = segments[0];
		var curId = compiler.types.TypedBody.TypedExprId.NONE;
		if (seg0 == "this") {
			if (typer.context.memberInitializer)
				return compiler.types.TypedBody.TypedExprId.NONE;
			var recvType = scope.receiverType();
			if (recvType == null)
				return compiler.types.TypedBody.TypedExprId.NONE;
			curId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
		} else if (seg0 == "super") {
			return compiler.types.TypedBody.TypedExprId.NONE;
		} else {
			var binding = BodyMemberTyper.referenceBinding(typer, seg0, span, seg0, scope);
			if (binding != null && binding.localFunction == null) {
				var fastReceiver = switch binding.declared {
					case TNullable(_) | TDynamic | TAbstract(_, _, _): false;
					default: true;
				};
				if (!fastReceiver)
					return compiler.types.TypedBody.TypedExprId.NONE;
				curId = BodyMemberTyper.typeBoundVariableId(typer, binding, seg0, span, scope, null);
			} else if (binding == null && !StringTools.endsWith(typer.context.name, ".new")) {
				var recvType = scope.receiverType();
				if (recvType == null)
					return compiler.types.TypedBody.TypedExprId.NONE;
				switch recvType {
					case TInstance(NominalKind.Class, className, args)
						if (args.length == 0 && seg0 != "rawValue" && seg0 != "ref"
						&& PlatformAbi.field(recvType, seg0) == null
						&& DynamicMethods.declarationById(typer.session, className, seg0, false) == null
						&& ClassProperties.instanceField(typer.session, recvType, seg0) == null):
						var fieldType = BodyMemberTyper.findFieldType(typer, recvType, seg0);
						if (fieldType == null || !typer.isFastIdentityType(fieldType))
							return compiler.types.TypedBody.TypedExprId.NONE;
						MemberAccess.fieldById(typer.session, className, seg0, false, span);
						var recvId = b.emitLocal(TypedLocal.RECEIVER, recvType, span);
						curId = b.emitField(recvId, seg0, fieldType, span,
							BodyMemberTyper.isFinalInstanceField(typer, recvType, seg0));
					default:
						return compiler.types.TypedBody.TypedExprId.NONE;
				}
			} else {
				return compiler.types.TypedBody.TypedExprId.NONE;
			}
		}
		for (index in 1...segments.length) {
			var seg = segments[index];
			// A dot at the very end starts no segment.
			if (index == segments.length - 1 && seg.isEmpty())
				break;
			var curType = b.exprTypeAt(curId);
			switch curType {
				case TInstance(NominalKind.Class, className, args)
					if (args.length == 0 && seg != "rawValue" && seg != "ref"
					&& PlatformAbi.field(curType, seg) == null
					&& DynamicMethods.declarationById(typer.session, className, seg, false) == null
					&& ClassProperties.instanceField(typer.session, curType, seg) == null):
					var fieldType = BodyMemberTyper.findFieldType(typer, curType, seg);
					if (fieldType == null || !typer.isFastIdentityType(fieldType))
						return compiler.types.TypedBody.TypedExprId.NONE;
					MemberAccess.fieldById(typer.session, className, seg, false, span);
					curId = b.emitField(curId, seg, fieldType, span,
						BodyMemberTyper.isFinalInstanceField(typer, curType, seg));
				default:
					return compiler.types.TypedBody.TypedExprId.NONE;
			}
		}
		return curId;
	}

	/**
	 * The call `name(arguments)` that `typeColumnarCallId` found no direct form of: a raw pointer's null, a bytes layout query
	 * (`Bytes.sizeOf`/`alignOf`), `super`, a runtime data or builtin function, or a named call (`CallResolver.typeNamedCall`).
	 */
	static function typeResolvedCallId(typer:BodyTyper, name:String, arguments:compiler.syntax.AstExprList,
			span:SourceSpan,
			reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId {
		var rawPointerCallId = typer.callResolver.rawMemory.typeRawPointerNullCallId(name, arguments, span,
			expectedType);
		if (rawPointerCallId != compiler.types.TypedBody.TypedExprId.NONE)
			return rawPointerCallId;
		var bytesLayoutId = typer.callResolver.bytesStructs.typeStaticCallId(name, arguments, span);
		if (bytesLayoutId != compiler.types.TypedBody.TypedExprId.NONE)
			return bytesLayoutId;
		if (name == "super")
			return typer.callResolver.typeSuperCallId(arguments, span, scope);
		var runtimeDataCallId = typer.callResolver.builtinFunctions.typeRuntimeDataCallId(name, arguments, span, scope);
		if (runtimeDataCallId != compiler.types.TypedBody.TypedExprId.NONE)
			return runtimeDataCallId;
		var builtinCallId = typer.callResolver.builtinFunctions.typeBuiltinCallId(name, arguments, span, scope,
			expectedType);
		if (builtinCallId != compiler.types.TypedBody.TypedExprId.NONE)
			return builtinCallId;
		return typer.callResolver.typeNamedCallId(name, arguments, span, reference, scope, expectedType);
	}

	static function hasRestParam(fn:AstFunction):Bool {
		for (param in fn.arguments)
			if (RestArguments.isRest(param.type))
				return true;
		return false;
	}

	/**
	 * Whether a call of `callee`, whose arguments have `argTypes` and whose result has `resType`, takes the fast path, which types
	 * the arguments by id: arguments and result of simple types, none a closure or a span the callee borrows (`@:scoped`). A
	 * borrowed argument takes the full path, which records it for the escape analyses (`recordBorrowedArguments`).
	 */
	static function areSimpleCallTypes(typer:BodyTyper, callee:AstFunction, argTypes:Array<CompilerType>,
			resType:CompilerType):Bool {
		for (argument in callee.arguments)
			if (compiler.syntax.AstPredicates.isScopedArgument(argument))
				return false;
		for (t in argTypes) {
			if (!typer.isFastIdentityType(t) || t.match(TFunction(_, _, _)))
				return false;
		}
		return typer.isFastIdentityType(resType) || resType.match(TVoid);
	}

	/** The type of a value of `fn`, whose arguments have `types`: the signature of its dispatch entry (`DefaultArguments`). */
	static function dispatchFunctionType(typer:BodyTyper, fn:AstFunction, types:Array<CompilerType>,
			result:CompilerType):CompilerType
		return CompilerTypes.fn([
			for (index in 0...fn.arguments.length)
				DefaultArguments.dispatchType(fn.arguments[index], types[index], typer.session.relations)
		], result, ArgumentFlags.ofArguments(fn.arguments));

	/**
	 * `fn`'s argument types through the declaration query, in `substitutions` or, when none are given, the current body's: the
	 * callee-facing view, where `?x:T` and `x:T = null` are `Null<T>`.
	 */
	static function argumentTypesOf(typer:BodyTyper, fn:AstFunction,
			?substitutions:Map<String, CompilerType>):Array<CompilerType>
		return typer.session.declarations.types.argumentTypes(fn,
			substitutions == null ? typer.context.typeSubstitutions : substitutions);

	/**
	 * The type an unannotated argument's default value gives it, as the declaration query asks it: a literal's, a constructed
	 * class's, a negated number's, or that of the constant the value names (`constantReferenceType`), with `owner` the declaration
	 * whose statics it names bare. Null for any other value, which leaves the argument Dynamic.
	 */
	static function defaultValueType(typer:BodyTyper, value:AstExpression, owner:Null<String>):Null<CompilerType> {
		var known = typer.knownExpressionType(value);
		if (known != null)
			return known;
		var unannotated = AstPredicates.unannotatedExpression(value);
		return switch unannotated {
			case Negate(operand, _):
				var type = defaultValueType(typer, operand, owner);
				type != null && (type.match(TInt) || type.match(TFloat)) ? type : null;
			case Variable(_, span, _), Member(_, _, span):
				var path = referencePath(unannotated);
				path == null ? null : constantReferenceType(typer, path, owner, span);
			default: null;
		};
	}

	/** The dotted name a variable, or a chain of members of one, writes (`Fill.None`); null for any other expression. */
	static function referencePath(expression:AstExpression):Null<String>
		return switch expression {
			case Variable(name, _, _): name;
			case Member(object, name, _):
				var prefix = referencePath(object);
				prefix == null ? null : prefix + "." + name;
			default: null;
		};

	/**
	 * The type of the constant `name` names, as typing it with no expected type gives it, without typing it: a static of `owner` or
	 * of a named class, a case without arguments of an enum that has no type parameters, or a value of an enum abstract. Each lookup
	 * records what it reads, so whatever reads the signature is typed again when the constant's type changes. A static whose type
	 * is still being inferred (the default is read from its own initializer) gives a type variable, and that is no answer: null.
	 */
	static function constantReferenceType(typer:BodyTyper, name:String, owner:Null<String>,
			span:SourceSpan):Null<CompilerType> {
		name = typer.session.staticReference(name);
		var type = !name.contains(".") ? bareConstantType(typer, name, owner, span) : qualifiedConstantType(typer,
			name, span);
		return type == null || compiler.types.Monomorphs.contains(type) ? null : type;
	}

	static function bareConstantType(typer:BodyTyper, name:String, owner:Null<String>,
			span:SourceSpan):Null<CompilerType> {
		var own = owner == null ? null : staticConstantType(typer, owner, name);
		if (own != null)
			return own;
		// A bare case is unique among the enums the file sees, as `uniqueEnumLiteral` resolves it.
		var enumName:Null<String> = null;
		for (entry in typer.session.enumsInFile(span.file.path))
			for (constructor in entry.declaration.cases)
				if (constructor.name == name && constructor.params.length == 0) {
					if (enumName != null)
						return null;
					enumName = entry.name;
				}
		if (enumName != null)
			return enumCaseType(typer, enumName, name, span);
		if (typer.session.hasSignature(name) || typer.session.hasClass(name) || typer.session.hasEnum(name))
			return null;
		var found:Null<compiler.syntax.Ast.AstAbstract> = null,
			ownAbstract = owner == null ? null : typer.session.enumAbstractDecls.get(TypeStatics.displayOwner(owner));
		var candidates = ownAbstract == null ? typer.session.enumAbstractsInFile(span.file.path) : [ownAbstract];
		for (candidate in candidates)
			if (hasEnumAbstractValue(candidate, name)) {
				if (found != null)
					return null;
				found = candidate;
			}
		if (found == null && ownAbstract != null)
			for (candidate in typer.session.enumAbstractsInFile(span.file.path))
				if (hasEnumAbstractValue(candidate, name)) {
					if (found != null)
						return null;
					found = candidate;
				}
		return found == null ? null : typer.session.declarations.resolve(NamedType(found.name), span);
	}

	static function qualifiedConstantType(typer:BodyTyper, name:String, span:SourceSpan):Null<CompilerType> {
		var qualifier = BodyTyper.requiredString(BodyTyper.parentPath(name)), member = BodyTyper.lastPathSegment(name);
		var abstractName = typer.session.enumAbstractName(qualifier);
		if (abstractName != null) {
			var declaration = typer.session.enumAbstractDecls.required(abstractName);
			if (hasEnumAbstractValue(declaration, member))
				return typer.session.declarations.resolve(NamedType(abstractName), span);
		}
		var enumName = BodyTyper.enumName(typer.session.declarations.enumQualifierType(qualifier));
		if (enumName != null && BodyMemberTyper.enumDeclaresCase(typer, enumName, member))
			return enumCaseType(typer, enumName, member, span);
		return (typer.session.hasClass(qualifier) || typer.session.hasEnum(qualifier)
			|| typer.session.declarations.abstracts.exists(qualifier))
			? staticConstantType(typer, qualifier, member) : null;
	}

	/** The type of the static variable `name` of `className`, inferred from its initializer when it has no annotation. */
	static function staticConstantType(typer:BodyTyper, className:String, name:String):Null<CompilerType> {
		var found = MemberAccess.classField(typer.session, className, name, true);
		return found == null ? null : typer.session.declarations.types.fieldType(found.declaration.name, found.field,
			null);
	}

	/** The type of `enumName`'s case `caseName` without arguments; null when the case takes some, or the enum has type parameters. */
	static function enumCaseType(typer:BodyTyper, enumName:String, caseName:String,
			span:SourceSpan):Null<CompilerType> {
		var declaration = typer.session.enumConstructorDeclaration(enumName, caseName);
		if (declaration.typeParameters.length > 0)
			return null;
		for (constructor in declaration.cases)
			if (constructor.name == caseName)
				return constructor.params.length == 0 ? BodyMemberTyper.enumLiteralType(typer, declaration, null,
					span) : null;
		return null;
	}

	static function hasEnumAbstractValue(declaration:compiler.syntax.Ast.AstAbstract, name:String):Bool {
		var values = declaration.values;
		if (values != null)
			for (value in values)
				if (value.name == name)
					return true;
		return false;
	}

	static function typeDefaultExpressionId(typer:BodyTyper, argument:AstArgument, expected:CompilerType,
			declarationName:String):TypedExprId {
		var expression = argument.defaultValue;
		if (expression == null)
			throw new InternalError('Argument "${argument.name}" of "$declarationName" has no default value');
		var previousCaller = typer.defaultArgumentCaller;
		if (typer.defaultArgumentCaller == null)
			typer.defaultArgumentCaller = typer.context.name;
		var body =
			typer.enterBody(TypingSession.defaultArgumentBody(BodyTyper.requiredString(typer.defaultArgumentCaller),
			declarationName),
			null, BodyTyper.parentPath(declarationName));
		body.resolution = typer.session.syntaxResolutions.ofDefault(argument);
		try {
			var typedId = typer.typeExpressionId(expression, new Scope(), expected);
			var recorder = typer.session.declarations.reads;
			if (recorder != null) {
				recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Signature, declarationName);
				var span = typer.activeBuilder.exprSpanAt(typedId);
				if (span.generatedReason == null)
					recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Location, span.file.path);
			}
			typer.leaveBody(body);
			typer.defaultArgumentCaller = previousCaller;
			return typedId;
		} catch (error:haxe.Exception) {
			typer.leaveBody(body);
			typer.defaultArgumentCaller = previousCaller;
			throw error;
		}
	}

	static function posInfosExpression(typer:BodyTyper, span:SourceSpan):AstExpression {
		var owner = BodyTyper.parentPath(typer.context.name),
			method = compiler.core.QualifiedName.last(typer.context.name);
		return ObjectLiteral([
			{name: "fileName", value: StringLiteral(span.file.path, span), span: span},
			{name: "lineNumber", value: IntegerLiteral(span.file.lineAt(span.start), span), span: span},
			{name: "className", value: StringLiteral(owner == null ? "" : owner, span), span: span},
			{name: "methodName", value: StringLiteral(method, span), span: span}
		], span);
	}

}
