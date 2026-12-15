package compiler.types.typing.calls;

import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstExprList;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedBody.TypedExprId;
import compiler.semantic.SemanticSignature;
import compiler.core.StdlibNames;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.LambdaSyntax;
import compiler.types.typing.TypingSession;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.ConversionResolver;

/**
 * A call's arguments typed against its callee's parameters (`CallResolver`): converted to the declared types, omitted
 * optional ones and source locations filled in, and a generic callee's type parameters inferred from them, written type
 * arguments (`decode<User>(bytes)`) included, with callbacks typed once what they take is known.
 */
@:nullSafety(Strict)
class CallArguments {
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
	 * The type arguments written for the calls being typed (`GenericCall`), by the call's span. The resolution of each
	 * call's callee takes them (`bindTypeArguments`), however many paths lead there, and a call whose type arguments no
	 * resolution took is an error.
	 */
	final writtenTypeArguments:Array<{span:SourceSpan, types:Array<CompilerType>, taken:Bool}> = [];

	/**
	 * `call` with type arguments `written` for its callee (`decode<User>(bytes)`), typed as it is without them while its
	 * callee's resolution binds them to its type parameters.
	 */
	public function typeGenericCallId(call:AstExpression, written:Array<AstType>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var entry = {span: span, types: ([]: Array<CompilerType>), taken: false};
		writtenTypeArguments.push(entry);
		var typedId = try {
			for (type in written)
				entry.types.push(session.declarations.resolve(type, span, session.currentContext.typeSubstitutions));
			bodyTyper.typeExpressionId(call, scope, expectedType);
		} catch (error:CompileError) {
			writtenTypeArguments.remove(entry);
			// Haxe reads `f(a < b, c > (d))` as two comparisons, which fail to type as a call (CALL_TYPE_ARGUMENTS.md).
			if (!entry.taken)
				error.diagnostic.notes.push("if \"<\" and \">\" compare here, put each comparison in parentheses");
			throw error;
		}
		writtenTypeArguments.remove(entry);
		if (!entry.taken)
			fail(DiagnosticCode.CALL_FORM, '"${calleeName(call)}" takes no type arguments of its own', span);
		return typedId;
	}

	static function calleeName(call:AstExpression):String
		return switch call {
			case Call(name, _, _), MethodCall(_, name, _, _): compiler.core.QualifiedName.last(name);
			default: "";
		};

	/**
	 * Binds the type arguments written for the call at `span` to its callee `name`'s type `parameters` in `substitutions`,
	 * which must take one for each. False when the call has none written, so the arguments and the expected type infer them.
	 */
	public function bindTypeArguments(name:String, parameters:Array<String>, substitutions:Map<String, CompilerType>,
			span:SourceSpan):Bool {
		if (writtenTypeArguments.length == 0)
			return false;
		var entry = null;
		for (candidate in writtenTypeArguments)
			if (candidate.span.start == span.start && candidate.span.end == span.end
				&& candidate.span.file.origin == span.file.origin)
				entry = candidate;
		if (entry == null || entry.taken)
			return false;
		entry.taken = true;
		var shown = compiler.core.QualifiedName.last(name);
		if (entry.types.length != parameters.length)
			fail(DiagnosticCode.CALL_FORM,
				'"$shown" takes ${parameters.length} type argument${parameters.length == 1 ? "" : "s"} (${parameters.join(", ")}), got ${entry.types.length}',
				span);
		for (index in 0...parameters.length)
			substitutions.set(parameters[index], entry.types[index]);
		return true;
	}

	/**
	 * `bindTypeArguments` for a callee whose first argument is the receiver (a static extension, an array or map library
	 * method): the type parameters the receiver's declared type mentions come from it, so only the others are written.
	 */
	public function bindReceiverCallTypeArguments(fn:AstFunction, parameters:Array<String>,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Bool {
		if (writtenTypeArguments.length == 0)
			return false;
		var receiver = fn.arguments.length == 0 ? null : fn.arguments[0].type, none:Map<String, CompilerType> = [];
		var own = parameters.filter(parameter -> receiver == null || !mentionsUnbound(receiver, [parameter], none));
		return bindTypeArguments(fn.name, own, substitutions, span);
	}

	public function coerceArguments(arguments:Array<TypedExpression>, expected:Array<CompilerType>,
			name:String):Array<TypedExpression> {
		var output:Array<TypedExpression> = [];
		for (i in 0...arguments.length)
			output.push(bodyTyper.coerceArgument(arguments[i], expected[i], name, i + 1));
		return output;
	}

	public function typeCallArguments(arguments:AstExprList, expected:Array<CompilerType>, scope:Scope,
			name:String, span:SourceSpan):Array<TypedExpression> {
		if (arguments.length != expected.length)
			fail(DiagnosticCode.CALL_FORM, '"$name" expects ${expected.length} arguments, got ${arguments.length}',
				span);
		return [
			for (i in 0...arguments.length)
				bodyTyper.coerceArgument(bodyTyper.typeArgument(arguments, i, scope, expected[i]), expected[i], name,
				i + 1)
		];
	}

	/** Columnar version of `typeCallArguments`. */
	public function typeCallArgumentsId(arguments:AstExprList, expected:Array<CompilerType>, scope:Scope,
			name:String, span:SourceSpan):Array<TypedExprId> {
		if (arguments.length != expected.length)
			fail(DiagnosticCode.CALL_FORM, '"$name" expects ${expected.length} arguments, got ${arguments.length}',
				span);
		return [
			for (i in 0...arguments.length)
				bodyTyper.coerceArgumentId(bodyTyper.typeArgumentId(arguments, i, scope, expected[i]), expected[i],
				name, i + 1)
		];
	}

	public function typeExpressionValue(expression:AstExpression, scope:Scope,
			?expectedType:CompilerType):TypedExpression {
		session.immediateLambda = switch expression {
			case Lambda(_, _, _, span, _): span;
			default: null;
		};
		return bodyTyper.typeExpression(expression, scope, expectedType);
	}

	public function typeExpressionValueId(expression:AstExpression, scope:Scope,
			?expectedType:CompilerType):TypedExprId {
		session.immediateLambda = switch expression {
			case Lambda(_, _, _, span, _): span;
			default: null;
		};
		return bodyTyper.typeExpressionId(expression, scope, expectedType);
	}

	/**
	 * Argument `index` of a call to a declared function or a builtin method. A lambda written as one is taken to run during the
	 * call, as Haxe's null safety takes a callback the callee does not store (`TypingContext.nullSafetyClosure`).
	 */
	public function typeCallArgument(arguments:AstExprList, index:Int, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false, escaping:Bool = false):TypedExpression {
		session.immediateLambda = !escaping && arguments.kind(index) == KLambda ? arguments.span(index) : null;
		return bodyTyper.typeArgument(arguments, index, scope, expectedType, inferDynamicLambdaResult);
	}

	/** Columnar version of `typeCallArgument`. */
	public function typeCallArgumentId(arguments:AstExprList, index:Int, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false, escaping:Bool = false):TypedExprId {
		session.immediateLambda = !escaping && arguments.kind(index) == KLambda ? arguments.span(index) : null;
		return bodyTyper.typeArgumentId(arguments, index, scope, expectedType, inferDynamicLambdaResult);
	}

	/**
		Types a call's arguments against the callee's declared parameters, filling omitted ones. A virtual call
		(`virtualCall`) reaches the method's dispatch entry: it passes `Null<T>` for an argument with a value default, and
		null for an omitted argument the method that runs fills itself (`DefaultArguments`).
	**/
	public function typeDeclaredCallArguments(arguments:AstExprList, callee:AstFunction,
			scope:Scope, name:String, span:SourceSpan,
			?substitutions:Map<String, CompilerType>, virtualCall:Bool = false,
			?leading:TypedExpression):Array<TypedExpression> {
		// `leading` is a first argument typed already: a static extension's receiver.
		var offset = leading == null ? 0 : 1;
		arguments = NamedArguments.bind(callee.arguments, arguments, offset, name);
		arguments = RestArguments.pack(callee.arguments, arguments, offset, span);
		var parameters = callee.arguments,
			declared = bodyTyper.argumentTypesOf(callee, substitutions),
			required = parameters.length;
		arguments = VoidArguments.fillWritten(arguments, offset == 0 ? declared : declared.slice(offset),
			EmptyExpression(span));
		while (required > offset && AstPredicates.isOptionalArgument(parameters[required - 1]))
			required--;
		if (arguments.length + offset < required || arguments.length + offset > parameters.length) {
			var expected = required == parameters.length
				? '${required - offset}' : '${required - offset} to ${parameters.length - offset}';
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects $expected arguments, got ${arguments.length}',
				span);
		}
		var typed:Array<TypedExpression> = [],
			types = virtualCall ? [
				for (index in 0...parameters.length)
					DefaultArguments.dispatchType(parameters[index], declared[index], session.relations)
			] : declared;
		if (leading != null)
			typed.push(bodyTyper.coerceArgument(leading, types[0], name, 1));
		for (i in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments, i)) {
				typed.push(typeOmittedCallArgument(parameters, declared, types, scope, name, span, virtualCall,
					i + offset));
				continue;
			}
			var supplied = types[i + offset],
				escaping = compiler.syntax.AstPredicates.isEscapingArgument(parameters[i + offset]),
				value = typeCallArgument(arguments, i, scope, supplied, false, escaping);
			typed.push(bodyTyper.coerceArgument(value, supplied, name, i + 1 + offset));
		}
		for (i in arguments.length + offset...parameters.length)
			typed.push(typeOmittedCallArgument(parameters, declared, types, scope, name, span, virtualCall, i));
		for (i in 0...typed.length)
			typed[i] = bodyTyper.coerceArgument(typed[i], types[i], name, i + 1);
		bodyTyper.recordBorrowedArguments(typed, types, ArgumentFlags.ofArguments(parameters));
		return typed;
	}

	/** What an omitted parameter `i` passes: its default, or null where the method that runs fills it. */
	function typeOmittedCallArgument(parameters:Array<AstArgument>, declared:Array<CompilerType>,
			types:Array<CompilerType>, scope:Scope, name:String, span:SourceSpan, virtualCall:Bool,
			i:Int):TypedExpression {
		var parameter = parameters[i],
			expected = types[i],
			defaultValue = parameter.defaultValue;
		if (isSourceLocationParameter(parameter))
			return bodyTyper.coerce(bodyTyper.typeExpression(bodyTyper.posInfosExpression(span), scope, expected),
				expected, 'position argument ${i + 1} to "$name"');
		if (defaultValue == null || virtualCall && (DefaultArguments.filledByCallee(parameter, expected,
			session.relations) || DefaultArguments.valueDefault(parameter, declared[i], session.relations)))
			return bodyTyper.coerce(new TypedExpression(TNullLiteral, TNull, span), expected,
				'default argument ${i + 1} to "$name"');
		return bodyTyper.coerce(bodyTyper.typeDefaultExpression(parameter, expected, name), expected,
			'default argument ${i + 1} to "$name"');
	}

	/** Columnar version of `typeDeclaredCallArguments`. */
	public function typeDeclaredCallArgumentsId(arguments:AstExprList, callee:AstFunction,
			scope:Scope, name:String, span:SourceSpan,
			?substitutions:Map<String, CompilerType>, virtualCall:Bool = false,
			leadingId:TypedExprId = TypedExprId.NONE):Array<TypedExprId> {
		var offset = leadingId == TypedExprId.NONE ? 0 : 1;
		arguments = NamedArguments.bind(callee.arguments, arguments, offset, name);
		arguments = RestArguments.pack(callee.arguments, arguments, offset, span);
		var parameters = callee.arguments,
			declared = bodyTyper.argumentTypesOf(callee, substitutions),
			required = parameters.length;
		arguments = VoidArguments.fillWritten(arguments, offset == 0 ? declared : declared.slice(offset),
			EmptyExpression(span));
		while (required > offset && AstPredicates.isOptionalArgument(parameters[required - 1]))
			required--;
		if (arguments.length + offset < required || arguments.length + offset > parameters.length) {
			var expected = required == parameters.length
				? '${required - offset}' : '${required - offset} to ${parameters.length - offset}';
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects $expected arguments, got ${arguments.length}',
				span);
		}
		var typed:Array<TypedExprId> = [],
			types = virtualCall ? [
				for (index in 0...parameters.length)
					DefaultArguments.dispatchType(parameters[index], declared[index], session.relations)
			] : declared;
		if (leadingId != TypedExprId.NONE)
			typed.push(bodyTyper.coerceArgumentId(leadingId, types[0], name, 1));
		for (i in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments, i)) {
				typed.push(typeOmittedCallArgumentId(parameters, declared, types, scope, name, span, virtualCall,
					i + offset));
				continue;
			}
			var supplied = types[i + offset],
				escaping = compiler.syntax.AstPredicates.isEscapingArgument(parameters[i + offset]),
				valueId = typeCallArgumentId(arguments, i, scope, supplied, false, escaping);
			typed.push(bodyTyper.coerceArgumentId(valueId, supplied, name, i + 1 + offset));
		}
		for (i in arguments.length + offset...parameters.length)
			typed.push(typeOmittedCallArgumentId(parameters, declared, types, scope, name, span, virtualCall, i));
		for (i in 0...typed.length)
			typed[i] = bodyTyper.coerceArgumentId(typed[i], types[i], name, i + 1);
		bodyTyper.recordBorrowedArgumentsId(typed, types, ArgumentFlags.ofArguments(parameters));
		return typed;
	}

	/** Columnar version of `typeOmittedCallArgument`. */
	function typeOmittedCallArgumentId(parameters:Array<AstArgument>, declared:Array<CompilerType>,
			types:Array<CompilerType>, scope:Scope, name:String, span:SourceSpan, virtualCall:Bool,
			i:Int):TypedExprId {
		var b = bodyTyper.activeBuilder,
			parameter = parameters[i],
			expected = types[i],
			defaultValue = parameter.defaultValue;
		if (isSourceLocationParameter(parameter))
			return bodyTyper.coerceId(bodyTyper.typeExpressionId(bodyTyper.posInfosExpression(span), scope, expected),
				expected, 'position argument ${i + 1} to "$name"');
		if (defaultValue == null || virtualCall && (DefaultArguments.filledByCallee(parameter, expected,
			session.relations) || DefaultArguments.valueDefault(parameter, declared[i], session.relations)))
			return bodyTyper.coerceId(b.emitNullLiteral(TNull, span), expected,
				'default argument ${i + 1} to "$name"');
		return bodyTyper.coerceId(bodyTyper.typeDefaultExpressionId(parameter, expected, name), expected,
			'default argument ${i + 1} to "$name"');
	}

	/**
		Types a generic call's arguments while inferring its type parameters.
		`leading` holds arguments that are already typed, such as the receiver
		of an array method implemented as a library function. Lambda literals
		are typed after the other arguments, so `values.map(x -> x * 2)` learns
		`x : Int` from `values`; a type parameter that only the lambda's result
		can decide (`S` in `map<T, S>(values:Array<T>, f:T->S)`) is inferred from
		the lambda body.
	**/
	public function typeGenericCallArguments(fn:AstFunction, arguments:AstExprList, scope:Scope,
			span:SourceSpan, ?leading:Array<TypedExpression>,
			?presetSubstitutions:Map<String, CompilerType>, written = false, ?callName:String):{
				arguments:Array<TypedExpression>,
				substitutions:Map<String, CompilerType>
			} {
		return typeGenericArguments(BodyTyper.functionTypeParameters(fn), fn.arguments, arguments, scope, span, leading,
			presetSubstitutions, fn, written, callName);
	}

	/**
		`typeGenericCallArguments` for any callee whose `declaredArguments` mention the type parameters `parameters`: a
		generic function, or a generic enum's constructor (`EnumCalls.typeEnumConstructor`).
	**/
	public function typeGenericArguments(parameters:Array<String>, declaredArguments:Array<AstArgument>,
			arguments:AstExprList, scope:Scope, span:SourceSpan, ?leading:Array<TypedExpression>,
			?presetSubstitutions:Map<String, CompilerType>, ?fn:AstFunction, written = false, ?callName:String):{
				arguments:Array<TypedExpression>,
				substitutions:Map<String, CompilerType>
			} {
		// A call's name and argument numbers as its source writes them: a receiver passed first (`leading`) is not counted.
		var resolvedCallName:String = callName != null ? callName : (fn == null ? "constructor" : fn.name);
		arguments = NamedArguments.bind(declaredArguments, arguments, leading == null ? 0 : leading.length,
			resolvedCallName);
		arguments = RestArguments.pack(declaredArguments, arguments, leading == null ? 0 : leading.length, span);
		var substitutions:Map<String, CompilerType> = presetSubstitutions == null ? [] : copyMap(presetSubstitutions),
			typed:Array<Null<TypedExpression>> = [],
			offset = leading == null ? 0 : leading.length,
			lambdas:Null<Array<Int>> = null,
			// Parameters skipped before a named one: their defaults are typed once the arguments have fixed the types.
			firstSkipped = arguments.length;
		// A parameter a `Dynamic` expectation of the result gives (`trace(one(i -> p))`) is what the arguments leave it: Dynamic
		// only where they fix nothing, as Haxe's Dynamic unifies with any type. An owner's parameter is the receiver's, and a
		// `Dynamic` the call writes (`written`) is Dynamic.
		var fallbacks = written ? [] : [
			for (parameter => type in substitutions)
				if (type.match(TDynamic) && parameters.contains(parameter)) parameter
		];
		for (parameter in fallbacks)
			substitutions.remove(parameter);
		function settleFallbacks():Bool {
			var settled = false;
			for (parameter in fallbacks)
				if (!substitutions.exists(parameter)) {
					substitutions.set(parameter, TDynamic);
					settled = true;
				} else if (compiler.types.Monomorphs.isUnbound(requiredMapValue(substitutions, parameter)))
					compiler.types.Monomorphs.unify(requiredMapValue(substitutions, parameter), TDynamic);
			return settled;
		}
		if (leading != null)
			for (index in 0...leading.length) {
				genericInstantiation.inferArgumentTypeParameters(fn, index, declaredArguments[index],
					leading[index].type,
					parameters, substitutions, leading[index].span);
				typed.push(leading[index]);
			}
		for (index in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments, index)) {
				if (firstSkipped == arguments.length) firstSkipped = index;
				typed.push(null);
				continue;
			}
			if (isLambdaLiteral(arguments, index)) {
				if (lambdas == null) lambdas = [];
				lambdas.push(index);
				typed.push(null);
				continue;
			}
			var declared = declaredArguments[offset + index],
				expected:Null<CompilerType> = null;
			if (allTypeParametersBound(parameters, substitutions))
				expected = genericInstantiation.expectedArgumentType(fn, offset + index, declared, substitutions);
			var argument = typeCallArgument(arguments, index, scope, expected, expected != null);
			// Written type arguments are the call's: its arguments convert to them rather than refine them.
			if (!written)
				genericInstantiation.inferArgumentTypeParameters(fn, offset + index, declared, argument.type,
					parameters, substitutions, argument.span);
			else if (expected != null)
				argument = bodyTyper.coerceArgument(argument, expected, resolvedCallName, index + 1);
			typed.push(argument);
		}
		// Keep unresolved callbacks at the front in source order. Each write is at or behind the read cursor.
		while (lambdas != null && lambdas.length > 0) {
			var remaining = 0, pending = lambdas.length;
			for (position in 0...pending) {
				var index = lambdas[position];
				var declared = declaredArguments[offset + index],
					opened:Map<String, CompilerType> = [],
					expected = lambdaExpectation(declared.type, declared.span,
						arguments.span(index), parameters, substitutions, opened, fallbacks);
				if (expected == null && !lambdaParametersAnnotated(arguments.syntax(index))) {
					lambdas[remaining++] = index;
					continue;
				}
				var argument = typeCallArgument(arguments, index, scope, expected, expected != null);
				if (!written)
					genericInstantiation.inferArgumentTypeParameters(fn, offset + index, declared, argument.type,
						parameters, substitutions, argument.span);
				// A parameter only the callback's result fixes is the type variable its body filled (or left empty, which
				// `settleTypeArguments` settles where only this callback carries it).
				for (parameter => variable in opened)
					if (isUninferredParameter(parameter, substitutions))
						substitutions.set(parameter, variable);
				typed[offset + index] = argument;
			}
			lambdas.truncate(remaining);
			if (remaining == pending && !settleFallbacks() && !genericInstantiation.settleNullArguments(substitutions)) {
				// No callback supplies the missing parameter context. Preserve the
				// ordinary inference diagnostic rather than assuming Dynamic.
				var index = lambdas[0];
				bodyTyper.typeArgument(arguments, index, scope);
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Cannot infer generic callback context", span);
			}
		}
		settleFallbacks();
		for (index in firstSkipped...arguments.length) {
			if (!NamedArguments.isDefault(arguments, index)) continue;
			var declared = declaredArguments[offset + index];
			if (declared.defaultValue == null) {
				typed[offset + index] = new TypedExpression(TNullLiteral, TNull, span);
				continue;
			}
			if (!allTypeParametersBound(parameters, substitutions))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the type of the skipped parameter "${declared.name}" of "$resolvedCallName"; pass it',
					span);
			var expected = genericInstantiation.expectedArgumentType(fn, offset + index, declared, substitutions);
			typed[offset + index] = bodyTyper.coerce(bodyTyper.typeDefaultExpression(declared, expected,
				resolvedCallName), expected, 'default argument ${offset + index + 1} to "$resolvedCallName"');
		}
		if (fn != null && fn.isExtern != true)
			ConversionResolver.recordTypeParameterInstantiations(session, fn.name, parameters, substitutions);
		return {arguments: [for (argument in typed) requiredArgument(argument)], substitutions: substitutions};
	}

	static function requiredArgument(argument:Null<TypedExpression>):TypedExpression {
		if (argument == null)
			throw new InternalError("Generic call argument was not typed");
		return argument;
	}

	static function lambdaParametersAnnotated(expression:AstExpression):Bool
		return switch LambdaSyntax.literal(expression) {
			case Lambda(arguments, _, _, _):
				var annotated = true;
				for (argument in arguments)
					if ((switch (argument.type) {
						case InferredType: true;
						default: false;
					}))
						annotated = false;
				annotated;
			default:
				false;
		};

	/** Whether argument `index` is a lambda as written, which `LambdaSyntax.literal` looks for through its wrappings. */
	static function isLambdaLiteral(arguments:AstExprList, index:Int):Bool
		return switch arguments.kind(index) {
			case KLambda: true;
			case KAnnotatedExpression | KBlockExpression: LambdaSyntax.literal(arguments.syntax(index))
				.match(Lambda(_, _, _, _));
			default: false;
		};

	/**
		The function type a lambda argument (written at `argumentSpan`) is typed against. Its parameter types
		must be known; a result that still mentions an unbound type parameter opens a type variable for it
		(`openResult`), recorded in `opened`, which the lambda's body fills; `fallbacks` are the parameters a Dynamic
		expectation of the call's result gives.
	**/
	function lambdaExpectation(declared:AstType, span:SourceSpan, argumentSpan:SourceSpan, parameters:Array<String>,
			substitutions:Map<String, CompilerType>, opened:Map<String, CompilerType>,
			fallbacks:Array<String>):Null<CompilerType> {
		if (allTypeParametersBound(parameters, substitutions))
			return session.declarations.resolve(declared, span, substitutions);
		return switch declared {
			case FunctionType(arguments, result, flags):
				for (argument in arguments)
					if (mentionsUnbound(argument, parameters, substitutions))
						return null;
				var resolvedArguments = [
					for (argument in arguments)
						session.declarations.resolve(argument, span, substitutions)
				];
				CompilerType.TFunction(resolvedArguments,
					mentionsUnbound(result, parameters, substitutions) ? openResult(result, span, argumentSpan,
					parameters, substitutions, opened, fallbacks) : session.declarations.resolve(result, span,
					substitutions),
					ArgumentFlags.canonical(flags));
			default: null;
		};
	}

	/**
	 * A callback's expected result that mentions type parameters nothing has fixed yet (`f:T->Iterable<S>`): each is a type variable
	 * the callback's result fills, as in Haxe, so its body converts to the declared result (an Array to `Iterable<S>`) and the call
	 * infers the parameter from it. Each variable is made at the callback (`argumentSpan`), which carries it, and recorded in `opened`.
	 * Dynamic where no body is being typed, which could settle the variables.
	 */
	function openResult(result:AstType, span:SourceSpan, argumentSpan:SourceSpan, parameters:Array<String>,
			substitutions:Map<String, CompilerType>, opened:Map<String, CompilerType>,
			fallbacks:Array<String>):CompilerType {
		var open = copyMap(substitutions), made:Map<String, CompilerType> = [];
		for (parameter in parameters)
			// An unrelated variable would make later callbacks appear ready before their inputs are known.
			if (isUninferredParameter(parameter, open) && mentions(result, parameter)) {
				var variable = session.monomorphs.create('the type parameter "$parameter" of a callback\'s result',
					argumentSpan);
				if (variable == null)
					return TDynamic;
				open.set(parameter, variable);
				made.set(parameter, variable);
			}
		var resolved = session.declarations.resolve(result, span, open);
		// A recursive typedef's structure is named after its type arguments when it is resolved (`Node<T>`), so one resolved
		// while a variable is empty keeps that variable's spelling in its name, and two callbacks would share it: Dynamic, as
		// before results were opened.
		if (namesEmptyVariable(resolved, [])) {
			// Where the call's result is expected as Dynamic, the parameters are Dynamic, as that expectation gives them.
			for (parameter in made.keys())
				if (fallbacks.indexOf(parameter) < 0)
					return TDynamic;
			for (parameter in made.keys()) {
				open.set(parameter, TDynamic);
				opened.set(parameter, TDynamic);
			}
			return session.declarations.resolve(result, span, open);
		}
		for (parameter => variable in made)
			opened.set(parameter, variable);
		return resolved;
	}

	/** Whether `type` holds a recursive structure named while a type variable it mentions was empty. */
	static function namesEmptyVariable(type:CompilerType, seen:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TAnonymous(name, fields):
				if (seen.indexOf(fields) >= 0)
					false;
				else if (SemanticSignature.isRecursiveAnonymousName(name) && name.indexOf("unknown:") >= 0)
					true;
				else {
					seen.push(fields);
					var found = false;
					for (field in fields)
						if (namesEmptyVariable(field.type, seen))
							found = true;
					found;
				}
			case TNullable(element), TArray(element), TIterator(element): namesEmptyVariable(element, seen);
			case TMap(key, value): namesEmptyVariable(key, seen) || namesEmptyVariable(value, seen);
			case TInstance(_, _, arguments), TAbstract(_, arguments, _):
				var found = false;
				for (argument in arguments)
					if (namesEmptyVariable(argument, seen))
						found = true;
				found;
			case TFunction(arguments, result, _):
				var found = namesEmptyVariable(result, seen);
				for (argument in arguments)
					if (namesEmptyVariable(argument, seen))
						found = true;
				found;
			default: false;
		};

	static function mentionsUnbound(type:AstType, parameters:Array<String>,
			substitutions:Map<String, CompilerType>):Bool {
		for (parameter in parameters)
			if (isUninferredParameter(parameter, substitutions) && mentions(type, parameter))
				return true;
		return false;
	}

	static function mentions(type:AstType, parameter:String):Bool
		return switch type {
			case NamedType(name): name == parameter;
			case AppliedType(_, arguments): anyMentions(arguments, parameter);
			case ArrayType(element), NullableType(element): mentions(element, parameter);
			case MapType(key, value): mentions(key, parameter) || mentions(value, parameter);
			case FunctionType(arguments, result, _): mentions(result, parameter) || anyMentions(arguments, parameter);
			case AnonymousType(fields):
				for (field in fields)
					if (mentions(field.type, parameter)) return true;
				false;
			default: false;
		};

	static function anyMentions(types:Array<AstType>, parameter:String):Bool {
		for (type in types)
			if (mentions(type, parameter))
				return true;
		return false;
	}

	/**
	 * A call's arguments typed against a function value's parameters, its rest arguments packed. A call may omit the
	 * arguments the function type flags optional, as in Haxe: an omitted one is passed as null, and the function that runs
	 * replaces it with its own default. A local function whose declared type takes the value itself (`function add(extra:Int
	 * = 2):Int`) is called with its default.
	 */
	public function functionValueArguments(arguments:AstExprList, parameters:Array<CompilerType>,
			flags:Array<Int>,
			localParameters:Null<Array<AstArgument>>, scope:Scope, span:SourceSpan, callee:String,
			coercionName:String):Array<TypedExpression> {
		var restIndex = parameters.length - 1;
		arguments = restIndex >= 0
			&& RestArguments.isRestValue(parameters[restIndex]) ? RestArguments.packAt(restIndex, arguments,
			span) : RestArguments.packAt(-1, arguments, span);
		if (localParameters != null && localParameters.length != parameters.length)
			localParameters = null;
		var required = ArgumentFlags.requiredCount(flags, parameters.length);
		if (localParameters != null)
			while (required > 0 && AstPredicates.isOptionalArgument(localParameters[required - 1]))
				required--;
		if (arguments.length < required || arguments.length > parameters.length)
			fail(DiagnosticCode.CALL_FORM, '$callee expects ${parameters.length} arguments, got ${arguments.length}',
				span);
		var typed = [
			for (index in 0...arguments.length)
				bodyTyper.typeArgument(arguments, index, scope, parameters[index])
		];
		for (index in arguments.length...parameters.length) {
			var parameter = localParameters == null ? null : localParameters[index];
			typed.push(parameter != null
				&& DefaultArguments.valueDefault(parameter, parameters[index], session.relations)
				? bodyTyper.typeDefaultExpression(parameter, parameters[index],
				coercionName) : new TypedExpression(TNullLiteral,
				TNull, span));
		}
		var coerced = coerceArguments(typed, parameters, coercionName);
		bodyTyper.recordBorrowedArguments(coerced, parameters, flags);
		return coerced;
	}

	public static function copyMap<T>(source:Map<String, T>):Map<String, T> {
		var result:Map<String, T> = [];
		for (key => value in source)
			result.set(key, value);
		return result;
	}

	public static function isUninferredParameter(parameter:String, substitutions:Map<String, CompilerType>):Bool
		return switch substitutions.get(parameter) {
			case null | TNull: true;
			default: false;
		};

	public static function allTypeParametersBound(parameters:Array<String>,
			substitutions:Map<String, CompilerType>):Bool {
		for (parameter in parameters)
			if (isUninferredParameter(parameter, substitutions))
				return false;
		return true;
	}

	public static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Missing map entry "$name"');
		return value;
	}

	public static function isSourceLocationParameter(argument:AstArgument):Bool
		return argument.optional && switch argument.type {
			case NamedType(StdlibNames.SOURCE_LOCATION): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
