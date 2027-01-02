package compiler.types.typing.calls;

import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstExprList;
import compiler.types.TypedBody.TypedExprId;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.LambdaName;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstReference;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.Scope;
import compiler.types.analysis.ClosureEffects;
import compiler.types.TypeRelations;
import compiler.core.StdlibNames;
import compiler.runtime.BuiltinMethods;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.LocalGenericFunction;
import compiler.types.typing.TypingSession;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DynamicMethods;
import compiler.types.typing.MemberAccess;

/**
 * Calls of function values (`CallResolver`): closures and locals that hold functions, local generic and inline functions,
 * fields and dynamic methods that hold functions, and methods taken as values (`value.method` bound to its receiver). It
 * also tells closure effects which local a name refers to (`ClosureEffects.ClosureNames`).
 */
class FunctionValueCalls implements compiler.types.analysis.ClosureEffects.ClosureNames {
	final calls:CallResolver;
	final session:TypingSession;
	final genericInstantiation:GenericInstantiation;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, genericInstantiation:GenericInstantiation,
			bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.genericInstantiation = genericInstantiation;
		this.bodyTyper = bodyTyper;
	}

	/**
	 * `receiver.name` read as a value where the receiver's type has no member `name`: the static extension `Owner.name` with the
	 * receiver bound as its first argument, as Haxe makes it (`var trim = text.trim;`), or null when no extension applies. The
	 * receiver is evaluated once, where it is read; the value is a function of the extension's other arguments. A generic
	 * extension takes its type arguments from the receiver.
	 */
	public function boundStaticExtensionId(receiverId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprKindAt(receiverId) == KClassRef)
			return TypedExprId.NONE;
		var valueId = BodyTyper.unwrapNullableId(b, receiverId, session.relations),
			extension = calls.staticExtensions.find(b.exprTypeAt(receiverId), name, span);
		if (extension == null && valueId != receiverId)
			extension = calls.staticExtensions.find(b.exprTypeAt(valueId), name, span);
		if (extension == null)
			return TypedExprId.NONE;
		var fn = extension.fn;
		if (fn.isUnsafe == true)
			throw new CompileError(new Diagnostic(DiagnosticCode.UNSAFE_REQUIRED,
				'"${extension.key}" is an unsafe function and cannot be used as a function value; wrap the call in a closure with an unsafe block',
				span));
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		var key = extension.key;
		return boundFunctionId(valueId, fn, key, name, span, scope,
			passed -> BodyTyper.functionTypeParameters(fn).length == 0 ? ClosureCall(Variable(key, span), passed,
			span) : Call(key, passed, span));
	}

	/**
	 * `value.name` read as a value where the built-in type of `value` declares the method `name` (ADR 0020): the declaration
	 * bound to the value, which it calls as `value.name(...)`. It comes before a static extension of the name, as for a call
	 * (`BuiltinMethodCalls.typeBuiltinMethodId`). `TypedExprId.NONE` when the type declares no such method.
	 */
	public function boundBuiltinMethodId(receiverId:TypedExprId, name:String, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var valueId = BodyTyper.unwrapNullableId(b, receiverId, session.relations),
			library = builtinMethodModule(b.exprTypeAt(valueId), name);
		if (library == null)
			return TypedExprId.NONE;
		var fn = session.signatureOf(library + "." + name);
		if (fn == null)
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		return boundFunctionId(valueId, fn, library + "." + name, name, span, scope,
			passed -> MethodCall(passed[0], name, passed.slice(1), span));
	}

	/** The module declaring the method `name` of the built-in type `type`, or null for any other type. */
	public static function builtinMethodModule(type:CompilerType, name:String):Null<String>
		return switch compiler.types.Monomorphs.resolve(type) {
			case TArray(_): StdlibNames.ARRAY_METHODS;
			case TString: BuiltinMethods.moduleGiving("String", name) ?? StdlibNames.STRING_METHODS;
			case TMap(_, _): StdlibNames.MAP_METHODS;
			case TIterator(_): StdlibNames.ITERATOR_METHODS;
			case TInt: StdlibNames.INT_METHODS;
			case TFloat: StdlibNames.FLOAT_METHODS;
			case TNativeScalar("f32"): StdlibNames.FLOAT32_METHODS;
			default: null;
		};

	/**
	 * The function `fn`, declared `key`, with its first argument bound to `value`: a lambda of the rest that holds the value,
	 * evaluated once, and calls `makeCall` of the held value and its own arguments.
	 */
	function boundFunctionId(valueId:TypedExprId, fn:AstFunction, key:String, name:String, span:SourceSpan,
			scope:Scope, makeCall:(Array<AstExpression>) -> AstExpression):TypedExprId {
		var b = bodyTyper.activeBuilder, valueType = b.exprTypeAt(valueId);
		var parameters = BodyTyper.functionTypeParameters(fn), substitutions:Map<String, CompilerType> = [];
		if (parameters.length > 0) {
			genericInstantiation.inferArgumentTypeParameters(fn, 0, fn.arguments[0], valueType, parameters,
				substitutions, span);
			for (parameter in parameters)
				if (!substitutions.exists(parameter))
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Cannot infer the type parameter "$parameter" of "$key" from the value it is read on; call it instead',
						span);
		}
		var types = bodyTyper.argumentTypesOf(fn, substitutions),
			result = parameters.length == 0 ? bodyTyper.functionResultType(fn,
				fn.span) : session.declarations.types.resultType(fn,
				substitutions),
			held = session.numberedTemporary("__haxeon_bound"),
			inner = Scope.open(scope),
			arguments:Array<AstArgument> = [],
			passed:Array<AstExpression> = [TemporaryVariable(held, span)];
		var heldBinding = inner.define(held.name, valueType, span, true, null, false, null, held);
		bodyTyper.bindCell(heldBinding, valueType);
		for (index in 1...fn.arguments.length) {
			var argument = session.temporary("__haxeon_argument" + index);
			arguments.push({
				name: argument.name,
				type: InferredType,
				span: span,
				optional: AstPredicates.isOptionalArgument(fn.arguments[index]),
				local: argument
			});
			passed.push(RestArguments.isRest(fn.arguments[index].type) ? Spread(TemporaryVariable(argument, span),
				span) : TemporaryVariable(argument, span));
		}
		// A plain extension is called through its value, whose dispatch entry gives an omitted argument its default.
		var expected = TFunction([
			for (index in 1...types.length)
				DefaultArguments.dispatchType(fn.arguments[index], types[index], session.relations)
		], result, ArgumentFlags.ofArguments(arguments)),
			call = makeCall(passed),
			boundId = bodyTyper.typeExpressionId(Lambda(arguments, [switch result {
				case TVoid: Expression(call, span);
				default: Return(call, span);
			}], LambdaName.declared(DeclaredLambda.Bound, name, span.file.placeName(span.start)), span), inner,
				expected);
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(heldBinding.local, valueId, span));
		return b.emitBlockSince(stmtMark, boundId, b.exprTypeAt(boundId), span);
	}

	public function typeFunctionFieldCallId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var callableFieldType = bodyTyper.findFieldType(b.exprTypeAt(receiverId), name);
		if (callableFieldType == null)
			return TypedExprId.NONE;
		var calleeId = bodyTyper.typedMemberId(receiverId, name, span, scope),
			refined = scope.resolveAccessId(b, calleeId);
		if (refined != null)
			calleeId = b.emitCastId(calleeId, refined, span);
		if (session.nullSafety.active() && b.exprTypeAt(calleeId).match(TNullable(TFunction(_, _, _)))) {
			session.nullSafety.checkCalleeId(b, calleeId);
			calleeId = BodyTyper.unwrapNullableId(b, calleeId, session.relations);
		} else
			session.nullSafety.checkCalleeId(b, calleeId);
		return switch b.exprTypeAt(calleeId) {
			case TFunction(argumentTypes, result, flags):
				var typed = calls.callArguments.functionValueArgumentsId(arguments, argumentTypes, flags, null, scope,
					span, 'Function field "$name"', name);
				session.invalidateUnknownCall(scope);
				b.emitClosureCallIds(calleeId, b.commitExprIds(typed), typed.length, result, span);
			default:
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call non-function field "$name"', span);
				TypedExprId.NONE;
		};
	}

	public function typeImplicitFunctionFieldCallId(name:String, arguments:AstExprList, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var thisType = scope.receiverType(),
			callableFieldType = thisType == null ? null : bodyTyper.findFieldType(thisType, name);
		if (callableFieldType == null) {
			var owner = session.currentContext.lexicalOwner,
				staticField = owner == null ? null : bodyTyper.findStaticFieldNullable(owner, name);
			if (staticField == null)
				return TypedExprId.NONE;
			var qualified = staticField.owner + "." + name;
			return typeClosureCallExprId(Variable(qualified, span, reference), arguments, span, scope, qualified);
		}
		var fieldCallableId = calls.callArguments.typeExpressionValueId(Variable(name, span, reference), scope);
		return switch b.exprTypeAt(fieldCallableId) {
			case TFunction(argumentTypes, result, flags):
				var typed = calls.callArguments.functionValueArgumentsId(arguments, argumentTypes, flags, null, scope,
					span, 'Function field "$name"', name);
				session.invalidateUnknownCall(scope);
				b.emitClosureCallIds(fieldCallableId, b.commitExprIds(typed), typed.length, result, span);
			default:
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call non-function field "$name"', span);
				TypedExprId.NONE;
		};
	}

	public function typeClosureCallExprId(callee:AstExpression, arguments:AstExprList, span:SourceSpan, scope:Scope,
			callableName:Null<String> = null, invalidateAllExpressions:Bool = true,
			?expectedType:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var discarded = (switch (expectedType) {
			case TVoid: true;
			default: false;
		}) && arguments.length == 0 && switch callee {
			case Lambda(lambdaArguments, _, _, _): lambdaArguments.length == 0;
			default: false;
		}, typedCalleeId = bodyTyper.typeExpressionId(callee, scope,
			discarded ? CompilerTypes.VOID_VOID_FUNCTION : null);
		if (session.nullSafety.active() && b.exprTypeAt(typedCalleeId).match(TNullable(TFunction(_, _, _)))) {
			session.nullSafety.checkCalleeId(b, typedCalleeId);
			typedCalleeId = BodyTyper.unwrapNullableId(b, typedCalleeId, session.relations);
		} else
			session.nullSafety.checkCalleeId(b, typedCalleeId);
		var calleeType = b.exprTypeAt(typedCalleeId);
		var functionType = switch calleeType {
			case TFunction(parameters, result, flags): {arguments: parameters, result: result, flags: flags};
			default: null;
		};
		if (calleeType.match(TDynamic)) {
			var mark = b.markExprs();
			for (index in 0...arguments.length)
				b.pushExpr(bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, index, scope, TDynamic), TDynamic,
					"argument to dynamic function"));
			var argsStart = b.commitExprs(mark);
			session.invalidateUnknownCall(scope);
			return b.emitClosureCallIds(typedCalleeId, argsStart, arguments.length, TDynamic, span);
		}
		if (functionType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER, callableName == null
				? "Cannot call non-function expression" : 'Cannot call non-function "$callableName"', span));
		var calleeLocal = callableName == null ? null : bodyTyper.localAt(callee, scope),
			calleeFunction = calleeLocal == null ? null : calleeLocal.localFunction,
			typed = calls.callArguments.functionValueArgumentsId(arguments, functionType.arguments, functionType.flags,
				calleeFunction == null ? null : calleeFunction.arguments, scope, span,
				callableName == null ? "Function expression" : 'Function value "$callableName"',
				callableName == null ? "function expression" : callableName);
		invalidateClosureWrites(callee, callableName, scope);
		if (invalidateAllExpressions)
			scope.invalidateAllExpressions();
		return b.emitClosureCallIds(typedCalleeId, b.commitExprIds(typed), typed.length, functionType.result, span);
	}

	public function typeClosureCallId(body:AstBody, calleeId:AstExprId, arguments:AstExprList, span:SourceSpan,
			scope:Scope, callableName:Null<String> = null, invalidateAllExpressions:Bool = true,
			?expectedType:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var calleeKind = body.exprKindAt(calleeId);
		// A `try` expression is an immediately called lambda; where its value is discarded, its branches may differ in type.
		var discarded = (switch (expectedType) {
			case TVoid: true;
			default: false;
		}) && arguments.length == 0 && calleeKind == KLambda && body.lambdaAt(calleeId).arguments.length == 0;
		var typedCalleeId = bodyTyper.typeColumnarExpressionId(body, calleeId, scope,
			discarded ? CompilerTypes.VOID_VOID_FUNCTION : null);
		// Where null safety checks, calling a nullable function value is its finding, as in Haxe; elsewhere it is no function.
		if (session.nullSafety.active() && b.exprTypeAt(typedCalleeId).match(TNullable(TFunction(_, _, _)))) {
			session.nullSafety.checkCalleeId(b, typedCalleeId);
			typedCalleeId = BodyTyper.unwrapNullableId(b, typedCalleeId, session.relations);
		} else
			session.nullSafety.checkCalleeId(b, typedCalleeId);
		var calleeType = b.exprTypeAt(typedCalleeId);
		var functionType = switch calleeType {
			case TFunction(parameters, result, flags): {arguments: parameters, result: result, flags: flags};
			default: null;
		};
		if (calleeType.match(TDynamic)) {
			var rawIds:Array<TypedExprId> = [
				for (index in 0...arguments.length)
					bodyTyper.typeArgumentId(arguments, index, scope, TDynamic)
			];
			var mark = b.markExprs();
			for (rawId in rawIds)
				b.pushExpr(bodyTyper.coerceId(rawId, TDynamic, "argument to dynamic function"));
			var argsStart = b.commitExprs(mark);
			session.invalidateUnknownCall(scope);
			return b.emitClosureCallIds(typedCalleeId, argsStart, rawIds.length, TDynamic, span);
		}
		if (functionType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER, callableName == null
				? "Cannot call non-function expression" : 'Cannot call non-function "$callableName"', span));
		var calleeLocal = callableName == null ? null : localAtColumnar(body, calleeId, scope),
			calleeFunction = calleeLocal == null ? null : calleeLocal.localFunction;
		var packed = functionValueArgumentsIds(arguments, functionType.arguments, functionType.flags,
			calleeFunction == null ? null : calleeFunction.arguments, scope, span,
			callableName == null ? "Function expression" : 'Function value "$callableName"',
			callableName == null ? "function expression" : callableName);
		invalidateClosureWritesColumnar(body, calleeId, callableName, scope);
		if (invalidateAllExpressions)
			scope.invalidateAllExpressions();
		return b.emitClosureCallIds(typedCalleeId, packed.start, packed.count, functionType.result, span);
	}

	function functionValueArgumentsIds(arguments:AstExprList, parameters:Array<CompilerType>, flags:Array<Int>,
			localParameters:Null<Array<AstArgument>>, scope:Scope, span:SourceSpan, callee:String,
			coercionName:String):{
				start:Int,
				count:Int
			} {
		var b = bodyTyper.activeBuilder;
		var restIndex = parameters.length - 1;
		arguments = (restIndex >= 0
			&& RestArguments.isRestValue(parameters[restIndex])) ? RestArguments.packAt(restIndex, arguments,
			span) : RestArguments.packAt(-1, arguments, span);
		if (localParameters != null && localParameters.length != parameters.length)
			localParameters = null;
		var required = ArgumentFlags.requiredCount(flags, parameters.length);
		if (localParameters != null)
			while (required > 0 && AstPredicates.isOptionalArgument(localParameters[required - 1]))
				required--;
		if (arguments.length < required || arguments.length > parameters.length)
			fail(DiagnosticCode.CALL_FORM, '$callee expects ${parameters.length} arguments, got ${arguments.length}',
				CallArguments.aritySpan(arguments, parameters.length, span));
		var rawIds:Array<TypedExprId> = [
			for (index in 0...arguments.length)
				bodyTyper.typeArgumentId(arguments, index, scope, parameters[index])
		];
		for (index in arguments.length...parameters.length) {
			var parameter = localParameters == null ? null : localParameters[index];
			rawIds.push((parameter != null
				&& DefaultArguments.valueDefault(parameter, parameters[index], session.relations))
				? bodyTyper.typeDefaultExpressionId(parameter, parameters[index], coercionName)
				: b.emitNullLiteral(TNull, span));
		}
		var mark = b.markExprs();
		for (index in 0...rawIds.length) {
			var coercedId = bodyTyper.coerceArgumentId(rawIds[index], parameters[index], coercionName, index + 1);
			bodyTyper.recordBorrowedArgumentId(coercedId, parameters[index], ArgumentFlags.flag(flags, index));
			b.pushExpr(coercedId);
		}
		return {start: b.commitExprs(mark), count: rawIds.length};
	}

	function localAtColumnar(body:AstBody, id:AstExprId,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return switch body.exprKindAt(id) {
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				bodyTyper.referenceBinding(name, body.exprSpanAt(id), name, scope);
			case KTemporaryVariable:
				scope.bindingOfTemporary(body.decodeTemporaryAt(body.exprArg0At(id)));
			case KDeclaredVariable:
				scope.bindingOf(body.exprArg1At(id));
			default: null;
		};

	function invalidateClosureWritesColumnar(body:AstBody, calleeId:AstExprId, callableName:Null<String>,
			scope:Scope):Void {
		if (callableName == null && body.exprKindAt(calleeId) == KVariable)
			callableName = body.strings[body.exprArg0At(calleeId)];
		var effects = calledClosureEffectsColumnar(body, calleeId, callableName, scope);
		for (captured in session.closureWritableBindings(scope))
			if (effects == null || effects.unknown || effects.writes.exists(captured.source))
				scope.invalidateBinding(captured);
	}

	function calledClosureEffectsColumnar(body:AstBody, calleeId:AstExprId, callableName:Null<String>,
			scope:Scope):Null<ClosureEffects> {
		if (body.exprKindAt(calleeId) == KLambda)
			return ClosureEffects.of(body.decodeLambdaArguments(calleeId),
				body.decodeBlock(body.exprArg1At(calleeId), body.exprAuxAt(calleeId)), scope, this);
		var calleeLocal = callableName == null ? null : localAtColumnar(body, calleeId, scope),
			known = calleeLocal == null ? null : calleeLocal.localFunction;
		if (known == null)
			return null;
		return ClosureEffects.of(known.arguments, known.body, known.declaredIn == null ? scope : known.declaredIn,
			this, [known]);
	}

	public function instantiateLocalValueId(local:LocalGenericFunction, valueId:TypedExprId,
			expected:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder, span = b.exprSpanAt(valueId);
		if (local.signature.isInline == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot create closure on inline closure", span);
		var substitutions = local.enclosing.copy();
		if (expected != null)
			genericInstantiation.inferFromType(local.semantic, expected, local.parameters, substitutions, span);
		var type = localInstantiation(local, substitutions, span);
		return local.valueId(session, b, valueId, substitutions, type);
	}

	function localInstantiation(local:LocalGenericFunction, substitutions:Map<String, CompilerType>,
			span:SourceSpan):CompilerType {
		genericInstantiation.settleNullArguments(substitutions);
		for (parameter in local.parameters)
			if (!substitutions.exists(parameter))
				substitutions.set(parameter,
					LocalGenericFunction.variable(session, 'type parameter "$parameter"', span));
		for (constraint in local.signature.typeConstraints ?? []) {
			var actual = CallArguments.requiredMapValue(substitutions, constraint.parameter),
				bound = session.declarations.resolve(constraint.type, constraint.span, substitutions);
			session.monomorphs.whenKnown(TFunction([actual], bound, []),
				() -> genericInstantiation.checkConstraint(constraint, substitutions, span));
		}
		return local.instantiate(substitutions, session.relations);
	}

	public function typeLocalGenericCallId(local:LocalGenericFunction, calleeId:TypedExprId,
			arguments:AstExprList, span:SourceSpan, scope:Scope, expected:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var name = local.signature.name, preset = local.enclosing.copy(), declaration = local.signature.span;
		if (local.signature.isInline == true && span.file.origin == declaration.file.origin
			&& span.start >= declaration.start && span.end <= declaration.end)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Inline function cannot be recursive", declaration);
		var written = calls.callArguments.bindTypeArguments(name, local.parameters, preset, span);
		if (!written)
			switch local.semantic {
				case TFunction(_, result, _) if (expected != null && !expected.match(TVoid)):
					genericInstantiation.inferFromType(result, expected, local.parameters, preset, span);
				default:
			}
		var declared = local.signature.arguments,
			count = declared.length,
			rest = count > 0 && RestArguments.isRest(declared[count - 1].type),
			required = ArgumentFlags.requiredCount(ArgumentFlags.ofArguments(declared), rest ? count - 1 : count);
		if (arguments.length < required || arguments.length > count && !rest)
			fail(DiagnosticCode.CALL_FORM, 'Incorrect number of arguments to "$name"',
				CallArguments.aritySpan(arguments, count, span));
		var prepared = calls.callArguments.typeGenericCallArgumentsId(local.signature, arguments, scope, span, null,
			preset, written),
			type = localInstantiation(local, prepared.substitutions, span);
		return switch type {
			case TFunction(parameters, result, _):
				var typed = calls.callArguments.coerceArgumentsId(prepared.argumentIds, parameters, name),
					variantId = local.valueId(session, b, calleeId, prepared.substitutions, type);
				for (index in typed.length...parameters.length)
					typed.push(bodyTyper.coerceArgumentId(b.emitNullLiteral(TNull, span), parameters[index], name,
						index + 1));
				invalidateClosureWrites(Variable(name, span), name, scope);
				scope.invalidateAllExpressions();
				b.emitClosureCallIds(variantId, b.commitExprIds(typed), typed.length, result, span);
			default:
				throw new InternalError("Generic local without a function type");
		};
	}

	/** A call of the local inline function `local`: its body, where the call is (`LocalInlineFunctions.call`). */
	public function typeInlineCallId(name:String, local:compiler.types.analysis.Scope.LocalFunction,
			arguments:AstExprList, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var declared = local.span;
		if (declared != null && declared.file.origin == span.file.origin && span.start >= declared.start
			&& span.end <= declared.end)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Inline function cannot be recursive", declared);
		if (arguments.length != local.arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Function value "$name" expects ${local.arguments.length} arguments, got ${arguments.length}',
				CallArguments.aritySpan(arguments, local.arguments.length, span));
		return bodyTyper.typeExpressionId(compiler.types.analysis.LocalInlineFunctions.call(local.arguments, local.body,
			local.result, arguments.toSyntax(), span), scope, expectedType);
	}

	public function invalidateClosureWrites(callee:AstExpression, callableName:Null<String>, scope:Scope):Void {
		if (callableName == null)
			switch callee {
				case Variable(name, _):
					callableName = name;
				default:
			}
		var effects = calledClosureEffects(callee, callableName, scope);
		for (captured in session.closureWritableBindings(scope))
			if (effects == null || effects.unknown || effects.writes.exists(captured.source))
				scope.invalidateBinding(captured);
	}

	/**
	 * What the closure being called can assign, when it is known: a lambda called where it is written, or a local
	 * function that is never reassigned. Null for any other function value, which may assign anything captured.
	 */
	/** The local `name` at `span` refers to, in `scope` (`ClosureEffects.ClosureNames`). */
	public function outerLocal(name:String, span:SourceSpan,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>
		return bodyTyper.localAt(Variable(name, span), scope);

	/** Whether a call of `name` is known to assign nothing (`ClosureEffects.ClosureNames`). */
	public function isPureCall(name:String):Bool
		return session.isPureCall(name);

	function calledClosureEffects(callee:AstExpression, callableName:Null<String>, scope:Scope):Null<ClosureEffects> {
		switch callee {
			case Lambda(arguments, body, _, _):
				return ClosureEffects.of(arguments, body, scope, this);
			default:
		}
		var calleeLocal = callableName == null ? null : bodyTyper.localAt(callee, scope),
			known = calleeLocal == null ? null : calleeLocal.localFunction;
		if (known == null)
			return null;
		return ClosureEffects.of(known.arguments, known.body, known.declaredIn == null ? scope : known.declaredIn,
			this, [known]);
	}

	public function callDynamicMethodId(calleeId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope, ?method:AstFunction, ?expectedType:CompilerType,
			?ownerSubstitutions:Map<String, CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder, calleeType = b.exprTypeAt(calleeId);
		if (method != null && BodyTyper.functionTypeParameters(method).length > 0) {
			var preset:Map<String, CompilerType> = ownerSubstitutions == null
				? [] : CallArguments.copyMap(ownerSubstitutions),
				parameters = BodyTyper.functionTypeParameters(method),
				arity = method.arguments.length,
				rest = arity > 0 && RestArguments.isRest(method.arguments[arity - 1].type),
				required = ArgumentFlags.requiredCount(ArgumentFlags.ofArguments(method.arguments),
					rest ? arity - 1 : arity);
			if (arguments.length < required || (arguments.length > arity && !rest))
				fail(DiagnosticCode.CALL_FORM, 'Wrong number of arguments to "$name"', span);
			for (parameter in parameters)
				preset.remove(parameter);
			var written = calls.callArguments.bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = calls.callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, null, preset,
				written);
			for (parameter in parameters)
				if (!prepared.substitutions.exists(parameter))
					prepared.substitutions.set(parameter, TDynamic);
			genericInstantiation.validateConstraints(method, prepared.substitutions, span);
			var semantic = DynamicMethods.functionType(session, method, prepared.substitutions);
			return switch [calleeType, semantic] {
				case [TFunction(physicalArguments, physicalResult, _), TFunction(semanticArguments, semanticResult, _)]:
					var supplied = prepared.argumentIds;
					for (_ in supplied.length...semanticArguments.length)
						supplied.push(b.emitNullLiteral(TNull, span));
					var typed = calls.callArguments.coerceArgumentsId(supplied, semanticArguments, name);
					session.invalidateUnknownCall(scope);
					var adapted = [
						for (index in 0...typed.length) session.representation.boundaryCastId(b, typed[index],
							physicalArguments[index])
					];
					var callId = b.emitClosureCallIds(calleeId, b.commitExprIds(adapted), adapted.length,
						physicalResult, span);
					return session.representation.boundaryCastId(b, callId, semanticResult);
				default: throw new InternalError("Dynamic method without a function type");
			};
		}
		return switch calleeType {
			case TFunction(parameters, result, flags):
				var typed = calls.callArguments.functionValueArgumentsId(arguments, parameters, flags, null, scope,
					span,
					'Function field "$name"', name);
				session.invalidateUnknownCall(scope);
				b.emitClosureCallIds(calleeId, b.commitExprIds(typed), typed.length, result, span);
			default: throw new InternalError("Dynamic method without a function type");
		};
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
