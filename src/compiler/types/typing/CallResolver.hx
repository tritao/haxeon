package compiler.types.typing;

import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.LambdaName;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.core.DiagnosticCode;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.HxiAbi;
import compiler.ffi.HxiAbi.HxiAbiValue;
import compiler.ffi.HxiAbi.HxiIntegerSign;
import compiler.ffi.NativeLayout;
import compiler.runtime.BuiltinMethods;
import compiler.runtime.PlatformAbi;
import compiler.runtime.RuntimeType;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstReference;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstEnumParameter;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.syntax.Ast.AstSwitchExpressionCase;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.types.IntrinsicMembers;
import compiler.types.FunctionTypes;
import compiler.types.Type.CompilerType;
import compiler.types.IterationProtocol;
import compiler.types.IterationProtocol;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.analysis.ClosureEffects;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.analysis.AbstractConstructorNormalizer;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypeRelations;
import compiler.types.DeclarationIndex;
import compiler.semantic.SemanticSignature;
import compiler.semantic.StaticExtensionTable.StaticExtensionOwnerKind;
import compiler.core.StdlibNames;

typedef EnumConstructorInfo = {
	?aliasType:CompilerType,
	?aliasName:String,
	enumName:String,
	index:Int,
	params:Array<AstEnumParameter>,
	typeParameters:Array<String>
};

/** Resolves callable lookup, dispatch, construction, and source arguments. */
class CallResolver implements compiler.types.analysis.ClosureEffects.ClosureNames {
	final session:TypingSession;
	final genericInstantiation:GenericInstantiation;
	final bodyTyper:BodyTyping;
	final staticExtensions:StaticExtensions;

	public function new(session:TypingSession, genericInstantiation:GenericInstantiation, bodyTyper:BodyTyping) {
		this.session = session;
		this.genericInstantiation = genericInstantiation;
		this.bodyTyper = bodyTyper;
		this.staticExtensions = new StaticExtensions(session, genericInstantiation);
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
	public function typeGenericCall(call:AstExpression, written:Array<AstType>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var entry = {span: span, types: ([]: Array<CompilerType>), taken: false};
		writtenTypeArguments.push(entry);
		var typed = try {
			for (type in written)
				entry.types.push(session.declarations.resolve(type, span, session.currentContext.typeSubstitutions));
			bodyTyper.typeExpression(call, scope, expectedType);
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
		return typed;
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
	function bindTypeArguments(name:String, parameters:Array<String>, substitutions:Map<String, CompilerType>,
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
	function bindReceiverCallTypeArguments(fn:AstFunction, parameters:Array<String>,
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

	public function typeCallArguments(arguments:Array<AstExpression>, expected:Array<CompilerType>, scope:Scope,
			name:String, span:SourceSpan):Array<TypedExpression> {
		if (arguments.length != expected.length)
			fail(DiagnosticCode.CALL_FORM, '"$name" expects ${expected.length} arguments, got ${arguments.length}',
				span);
		return [
			for (i in 0...arguments.length)
				bodyTyper.coerceArgument(bodyTyper.typeExpression(arguments[i], scope, expected[i]), expected[i], name,
				i + 1)
		];
	}

	/** Resolve an abstract's declared @:op method using the semantic operand types. */
	public function typeAbstractOperator(symbol:String, operands:Array<TypedExpression>, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		if ((symbol == "|" || symbol == "&") && operands.length == 2)
			for (operand in operands)
				switch operand.type {
					case TAbstract(owner, _, _):
						var declaration = session.enumAbstractDecls.getById(owner.symbol);
						if (declaration != null && FlagsGenerator.conforms(session, declaration)) {
							if (!sameType(operands[0].type, operand.type) || !sameType(operands[1].type, operand.type))
								fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
									"Flags operators require two values of the same flags type", span);
							return new TypedExpression(TCall(FlagsGenerator.request(session, owner.name,
								symbol == "|" ? "$or" : "$and", span), operands),
								operand.type, span);
						}
					default:
				}

		var owners:Array<String> = [];
		for (operand in operands)
			switch operand.type {
				case TAbstract(name, _, underlying):
					if (((switch (underlying) {
						case TInt: true;
						default: false;
					}) || (switch (underlying) {
						case TFloat: true;
						default: false;
					})) && owners.indexOf(name.name) < 0)
						owners.push(name.name);
				default:
			}
		var selected:Null<{
			key:String,
			method:AstFunction,
			expected:Array<CompilerType>,
			score:Int
		}> = null,
			ambiguous:Null<String> = null;
		for (owner in owners) {
			var declaration = session.declarations.abstractDeclaration(owner);
			if (declaration == null)
				throw new InternalError('Missing abstract declaration "$owner"');
			for (method in declaration.methods) {
				if (method.arguments.length != operands.length
					|| !DeclarationIndex.methodDeclaresOperator(method, symbol))
					continue;
				var expected = bodyTyper.argumentTypesOf(method),
					score = 0,
					compatible = true;
				for (index in 0...operands.length) {
					if (TypeRelations.equals(operands[index].type, expected[index]))
						score++;
					else if (!session.relations.isAssignable(operands[index].type, expected[index]))
						compatible = false;
				}
				if (!compatible)
					continue;
				var key = owner + "." + method.name;
				if (selected != null && selected.score == score && ambiguous == null)
					ambiguous = key;
				if (selected == null || score > selected.score) {
					ambiguous = null;
					selected = {
						key: key,
						method: method,
						expected: expected,
						score: score
					};
				}
			}
		}
		if (selected == null)
			return null;
		if (ambiguous != null)
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'Ambiguous abstract operator "$symbol" between "${selected.key}" and "$ambiguous"', span);
		var resultType = bodyTyper.lowerType(selected.method.result, selected.method.span);
		if ((symbol == "<" || symbol == "<=" || symbol == ">" || symbol == ">=" || symbol == "==" || symbol == "!=")
			&& (switch (resultType) {
				case TBool: false;
				default: true;
			}))
				fail(DiagnosticCode.LOGIC_OR_COMPARISON, 'Abstract comparison operator "$symbol" must return Bool',
				selected.method.span);
		var arguments = [
			for (index in 0...operands.length)
				bodyTyper.coerce(operands[index], selected.expected[index], "abstract operator",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION)
		];
		session.invalidateCallEffects(selected.key, scope);
		return new TypedExpression(TCall(selected.key, arguments), resultType, span);
	}

	/** `value.match(pattern)` on an enum value. */
	public function isEnumMatch(receiver:TypedExpression, name:String, arguments:Array<AstExpression>):Bool
		return name == "match" && arguments.length == 1 && switch receiver.type {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	/**
	 * Whether `object` matches `pattern`: `switch object { case pattern: true; default: false }`, with `object` evaluated once.
	 * As in Haxe, the pattern binds no names.
	 */
	public function typeEnumMatch(object:AstExpression, pattern:AstExpression, span:SourceSpan,
			scope:Scope):TypedExpression {
		var matched = session.temporary("__haxeon_match" + span.start),
			patterns = session.currentContext.ensurePostfixMatchPatterns();
		var cases:Array<AstSwitchExpressionCase> = [
			{
				patterns: compiler.syntax.Parser.expandPatternAlternatives(pattern),
				guard: null,
				result: BoolLiteral(true, span),
				span: span
			}
		];
		patterns.push(compiler.syntax.Parser.expressionSpan(pattern));
		try {
			var typed = bodyTyper.typeExpression(BlockExpression([TemporaryDeclaration(matched, null, object, span)],
				SwitchExpression(TemporaryVariable(matched, span), cases, BoolLiteral(false, span), span), span),
				scope);
			patterns.pop();
			return typed;
		} catch (error:haxe.Exception) {
			patterns.pop();
			throw error;
		}
	}

	public function typeCollectionProtocolMethod(receiver:TypedExpression, name:String, scope:Scope):TypedExpression
		return switch receiver.type {
			case TArray(_):
				typeArrayMethod(receiver, name, [], receiver.span, scope);
			case TMap(_, _):
				typeMapMethod(receiver, name, [], receiver.span, scope);
			default: throw new InternalError("Expected a collection receiver");
		};

	/**
	 * `receiver.name(arguments)`: a member of the receiver's type, else a static extension (`StaticExtensions`), tried only once
	 * the type has no member `name`, as in Haxe. `declaredReceiver` is the receiver as written when its type is nullable
	 * (`receiver` is then its value): an extension whose first argument accepts null is passed it, null included.
	 */
	public function typeMethodCall(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, platformFirst:Bool = true, contextualGenericArguments:Bool = true,
			?declaredReceiver:TypedExpression):TypedExpression {
		try {
			var call = typeMemberCall(receiver, name, arguments, span, scope, expectedType, platformFirst,
				contextualGenericArguments);
			var declared = declaredReceiver == null ? receiver : declaredReceiver;
			// The member's span is made only where the checker looks.
			if (session.nullSafety.active())
				session.nullSafety.checkReceiver(declared, name, NullSafety.memberSpan(declared.span, name, span));
			return call;
		} catch (missing:MissingMember) {
			// Only this call's own member is missing (not one called among its arguments).
			if (missing.span != span)
				throw missing;
			switch receiver.expression {
				case TClassRef(owner):
					var extension = typeNameExtensionCall(owner, name, arguments, span, scope, expectedType);
					if (extension == null)
						throw missing;
					return extension;
				default:
			}
			if (name == "with") {
				var copied = typeStructWith(receiver, arguments, span, scope);
				if (copied != null)
					return copied;
			}
			var extension = typeStaticExtensionCall(declaredReceiver == null ? receiver : declaredReceiver, receiver,
				name,
				arguments, span, scope, expectedType);
			if (extension != null)
				return extension;
			// Haxe names the receiver's type as declared, nullable included (`Null<Box<Int>> has no field get`).
			if (declaredReceiver == null)
				throw missing;
			throw missingMember(declaredReceiver.type, name, span);
		}
	}

	/**
	 * `value.with(field: replacement, ...)` on a struct with a memberwise constructor and no `with` of its own: a copy of
	 * `value` with the named fields replaced, as `new S(...)` from the replacements and `value`'s other fields. The value is
	 * evaluated once, first, then the replacements in the order written, which names fields in their declared order. Null
	 * when the value is no such struct.
	 */
	function typeStructWith(receiver:TypedExpression, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var typeName = switch receiver.type {
			case TInstance(_, name, _): name.name;
			default: null;
		};
		var constructor = typeName == null ? null : session.signatures.get(typeName + ".new");
		if (constructor == null)
			return null;
		if (!compiler.semantic.ImplicitConstructors.isMemberwise(constructor))
			return null;
		for (argument in arguments)
			if (!argument.match(NamedArgument(_, _, _)))
				fail(DiagnosticCode.CALL_FORM, '`with` on "$typeName" takes the fields it replaces by name',
					compiler.syntax.Parser.expressionSpan(argument));
		// Every field may be left as it is.
		var fields:Array<AstArgument> = [
			for (argument in constructor.arguments)
				{name: argument.name, type: argument.type, span: argument.span, optional: true}
		];
		var bound = NamedArguments.bind(fields, arguments, 0, typeName + ".with"),
			held = session.temporary("__haxeon_with" + span.start),
			inner = new Scope(scope);
		var heldBinding = inner.define(held.name, receiver.type, span, true, null, false, null, held);
		var passed:Array<AstExpression> = [
			for (index in 0...fields.length)
				index < bound.length
				&& !NamedArguments.isDefault(bound[index]) ? bound[index] : Member(TemporaryVariable(held,
				span), fields[index].name, span)
		];
		var made = bodyTyper.typeExpression(New(typeName, passed, span), inner, receiver.type);
		return new TypedExpression(TBlockExpression([TVar(heldBinding.local, receiver, span)], made), made.type, span);
	}

	/**
	 * The call of the static extension `name` on `receiver` (`using`, `@:using`), as `Owner.name(receiver, arguments)`, or null
	 * when none applies. `declared` is the receiver as written, `receiver` its non-null value: the extension is passed the first
	 * when its first argument accepts null.
	 */
	function typeStaticExtensionCall(declared:TypedExpression, receiver:TypedExpression, name:String,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		var extension = staticExtensions.find(declared.type, name, span);
		if (extension == null && declared != receiver)
			extension = staticExtensions.find(receiver.type, name, span);
		if (extension == null)
			return null;
		var fn = extension.fn, key = extension.key;
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		if (arguments.length + 1 > fn.arguments.length
			&& !RestArguments.isRest(fn.arguments[fn.arguments.length - 1].type))
			fail(DiagnosticCode.CALL_FORM,
				'Function "$key" expects ${fn.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		var parameters = BodyTyper.functionTypeParameters(fn);
		if (parameters.length > 0) {
			var first = receiverFor(declared, receiver, null), preset:Map<String, CompilerType> = [];
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = bindReceiverCallTypeArguments(fn, parameters, preset, span);
			if (!written && expectedType != null
				&& !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(fn.result, expectedType, parameters, preset, span);
			var prepared = typeGenericCallArguments(fn, arguments, scope, span, [first], preset, written);
			var info = session.methodInfoOf(key);
			return genericInstantiation.specialize(key, fn, prepared.arguments, span, scope,
				info == null ? null : info.owner, true, prepared.substitutions);
		}
		var first = receiverFor(declared, receiver, bodyTyper.argumentTypesOf(fn, [])[0]),
			typed = typeDeclaredCallArguments(arguments, fn, scope, key, span, null, false, first);
		return applyCallEffect(new TypedExpression(session.isCNativeFunction(key) ? TCNativeCall(key,
			typed) : TCall(key, typed), bodyTyper.functionResultType(fn, fn.span), span), key, scope);
	}

	/**
	 * `receiver.name` read as a value where the receiver's type has no member `name`: the static extension `Owner.name` with the
	 * receiver bound as its first argument, as Haxe makes it (`var trim = text.trim;`), or null when no extension applies. The
	 * receiver is evaluated once, where it is read; the value is a function of the extension's other arguments. A generic
	 * extension takes its type arguments from the receiver.
	 */
	public function boundStaticExtension(receiver:TypedExpression, name:String, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		if (receiver.expression.match(TClassRef(_)))
			return null;
		var value = BodyTyper.unwrapNullable(receiver), extension = staticExtensions.find(receiver.type, name, span);
		if (extension == null && value != receiver)
			extension = staticExtensions.find(value.type, name, span);
		if (extension == null)
			return null;
		var fn = extension.fn;
		if (extension.owner.kind != ModuleFunctions)
			MemberAccess.method(session, extension.owner.name, name, span);
		var key = extension.key;
		return boundFunction(value, fn, key, name, span, scope,
			passed -> BodyTyper.functionTypeParameters(fn).length == 0 ? ClosureCall(Variable(key, span), passed,
			span) : Call(key, passed, span));
	}

	/**
	 * `value.name` read as a value where the built-in type of `value` declares the method `name` (ADR 0020): the declaration
	 * bound to the value, which it calls as `value.name(...)`. It comes before a static extension of the name, as for a call
	 * (`typeBuiltinMethod`). Null when the type declares no such method.
	 */
	public function boundBuiltinMethod(receiver:TypedExpression, name:String, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var value = BodyTyper.unwrapNullable(receiver), library = builtinMethodModule(value.type);
		if (library == null)
			return null;
		var fn = session.signatures.get(library + "." + name);
		if (fn == null)
			return null;
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		return boundFunction(value, fn, library + "." + name, name, span, scope,
			passed -> MethodCall(passed[0], name, passed.slice(1), span));
	}

	/** The module declaring the methods of the built-in type `type`, or null for any other type. */
	static function builtinMethodModule(type:CompilerType):Null<String>
		return switch compiler.types.Monomorphs.resolve(type) {
			case TArray(_): StdlibNames.ARRAY_METHODS;
			case TString: StdlibNames.STRING_METHODS;
			case TMap(_, _): StdlibNames.MAP_METHODS;
			case TIterator(_): StdlibNames.ITERATOR_METHODS;
			case TInt: StdlibNames.INT_METHODS;
			case TFloat: StdlibNames.FLOAT_METHODS;
			default: null;
		};

	/**
	 * The function `fn`, declared `key`, with its first argument bound to `value`: a lambda of the rest that holds the value,
	 * evaluated once, and calls `makeCall` of the held value and its own arguments.
	 */
	function boundFunction(value:TypedExpression, fn:AstFunction, key:String, name:String, span:SourceSpan, scope:Scope,
			makeCall:Array<AstExpression>->AstExpression):TypedExpression {
		var parameters = BodyTyper.functionTypeParameters(fn), substitutions:Map<String, CompilerType> = [];
		if (parameters.length > 0) {
			genericInstantiation.inferArgumentTypeParameters(fn, 0, fn.arguments[0], value.type, parameters,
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
			held = session.temporary("__haxeon_bound" + span.start),
			inner = new Scope(scope),
			arguments:Array<AstArgument> = [],
			passed:Array<AstExpression> = [TemporaryVariable(held, span)];
		var heldBinding = inner.define(held.name, value.type, span, true, null, false, null, held);
		bodyTyper.bindCell(heldBinding, value.type);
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
		], result, FunctionTypes.ofArguments(arguments)),
			call = makeCall(passed),
			bound = bodyTyper.typeExpression(Lambda(arguments, [switch result {
				case TVoid: Expression(call, span);
				default: Return(call, span);
			}], LambdaName.declared(DeclaredLambda.Bound, name, span.start), span), inner, expected);
		return new TypedExpression(TBlockExpression([TVar(heldBinding.local, value, span)], bound), bound.type,
			span);
	}

	/**
	 * The `Type` function `name` (`Type.enumConstructor`, `Type.enumParameters`, `Type.enumIndex`, `Type.enumEq`) on the typed
	 * value `value`, with the call's other arguments: written out where its enum is known, else a call of the function `Type`
	 * declares, which finds the enum at run time.
	 */
	function typeEnumValueFunction(name:String, value:TypedExpression, others:Array<AstExpression>, span:SourceSpan,
			scope:Scope):TypedExpression {
		var kind = enumValueFunction(name), expected = kind == "enumEq" ? 1 : 0;
		if (others.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${expected + 1} arguments, got ${others.length + 1}', span);
		var typed = [
			for (other in others)
				bodyTyper.coerce(bodyTyper.typeExpression(other, scope, value.type), value.type, '$name value',
				DiagnosticCode.ASSIGNMENT_OR_BINDING)
		];
		// On a type parameter's value (`T:EnumValue`), which enum it reads is the representation's: the elaboration pass chooses.
		if (TypeRepresentation.mentionsTypeParameter(value.type))
			return new TypedExpression(TParameterOperation(EnumReflection(name), [value].concat(typed)), switch kind {
				case "enumIndex": TInt;
				case "enumConstructor": TString;
				case "enumParameters": TArray(TDynamic);
				default: TBool;
			}, span);
		return enumValueOperation(name, value, typed, scope, span);
	}

	/** `typeEnumValueFunction` with the call's other arguments typed: where the value's type is known, as elaboration knows it. */
	public function enumValueOperation(name:String, value:TypedExpression, others:Array<TypedExpression>, scope:Scope,
			span:SourceSpan):TypedExpression {
		var kind = enumValueFunction(name);
		if (kind == "enumEq")
			return typeEnumEq(value, others[0], span);
		var type = EnumReflection.enumType(value.type);
		// An enum known only at run time is read there, by the function the call names.
		if (type == null)
			return new TypedExpression(TCall(name, [runTimeEnumValue(name, value, span)]), switch kind {
				case "enumIndex": TInt;
				case "enumConstructor": TString;
				default: CompilerTypes.ARRAY_DYNAMIC;
			}, span);
		value = bodyTyper.coerce(value, type, '$name value', DiagnosticCode.ASSIGNMENT_OR_BINDING);
		return switch kind {
			case "enumConstructor": EnumReflection.constructorName(session, bodyTyper, value, scope, span);
			case "enumParameters": EnumReflection.parameters(session, bodyTyper, value, scope, span);
			case "enumIndex": new TypedExpression(TEnumIndex(value), TInt, span);
			default: throw new InternalError('Unknown enum value function "$name"');
		};
	}

	/**
	 * Which of the functions on an enum value `name` calls (`enumIndex`, `enumConstructor`, `enumParameters`, `enumEq`), or null
	 * for any other name. Haxe's `Type` declares them, and `runtime.EnumOf` too, which is what `haxe.EnumValueTools` calls, so
	 * the tools load no more than the runtime module (`Type` loads `Reflect` and more). They are not `StdlibNames`: those are
	 * roots every build types, and these are typed only where a call reaches them.
	 */
	static function enumValueFunction(name:String):Null<String>
		return ENUM_VALUE_FUNCTIONS.get(name);

	/**
	 * The functions `enumValueFunction` routes, each to its kind. Every one is declared in the standard library
	 * (`tests/compiler/StdlibNamesMain.hx`): `runtime.EnumOf.enumEq`'s body is a call of itself that only this routing writes out.
	 */
	public static final ENUM_VALUE_FUNCTIONS:Map<String, String> = [
		"Type.enumIndex" => "enumIndex",
		"runtime.EnumOf.enumIndex" => "enumIndex",
		"Type.enumConstructor" => "enumConstructor",
		"runtime.EnumOf.enumConstructor" => "enumConstructor",
		"Type.enumParameters" => "enumParameters",
		"runtime.EnumOf.enumParameters" => "enumParameters",
		"Type.enumEq" => "enumEq",
		"runtime.EnumOf.enumEq" => "enumEq"
	];

	/**
	 * `Type.enumEq(left, right)`: an enum value's constructors and arguments compared deeply, through its reflective equality;
	 * on `Dynamic` values, through the concrete enum each holds.
	 */
	function typeEnumEq(leftValue:TypedExpression, rightValue:TypedExpression, span:SourceSpan):TypedExpression {
		if (EnumReflection.enumType(leftValue.type) != null) {
			var helper = EnumEqualityGenerator.requestReflectiveName(session, leftValue.type,
				session.currentContext.name, span);
			return new TypedExpression(TCall(helper, [
				leftValue,
				bodyTyper.coerce(rightValue, leftValue.type, "Type.enumEq value", DiagnosticCode.ASSIGNMENT_OR_BINDING)
			]), TBool, span);
		}
		var left = runTimeEnumValue("Type.enumEq", leftValue, span),
			right = bodyTyper.coerce(rightValue, TDynamic, "Type.enumEq value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
		return new TypedExpression(TCall("$enum-dynamic-reflect", [left, right]), TBool, span);
	}

	/**
	 * `value` as `Dynamic`, for the function `name` on an enum value to find its enum at run time. Only a `Dynamic` value is
	 * read there: any other type whose enum is unknown is no enum value, and Haxe rejects it where it is written.
	 */
	function runTimeEnumValue(name:String, value:TypedExpression, span:SourceSpan):TypedExpression {
		if (!value.type.match(TDynamic | TNullable(TDynamic)))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$name requires an enum value, got "${compiler.semantic.SemanticSignature.display(value.type)}"',
				span));
		return bodyTyper.coerce(value, TDynamic, '$name value', DiagnosticCode.ASSIGNMENT_OR_BINDING);
	}

	/**
	 * The receiver an extension is passed: as written where the first argument takes null (`Null<T>`, `Dynamic`, or a generic
	 * one, whose type the receiver fixes), else its non-null value, as a member call reads it.
	 */
	function receiverFor(declared:TypedExpression, receiver:TypedExpression,
			first:Null<CompilerType>):TypedExpression {
		if (declared == receiver)
			return receiver;
		if (first == null)
			return declared;
		return switch first {
			case TNullable(_), TDynamic, TNull: declared;
			default: receiver;
		};
	}

	/** A call of a method the platform implements (`PlatformAbi.method`), loading the stdlib module it is written in. */
	function typePlatformMethodCall(receiver:TypedExpression,
			method:{arguments:Array<CompilerType>, result:CompilerType, nativeName:String},
			arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope, name:String):TypedExpression {
		var module = PlatformAbi.sourceModule(method.nativeName);
		if (module != null)
			session.runtimeDependencyTracker.record(session.currentContext.name, module);
		// A method written in Haxe is typed against its declaration once its module is loaded, which gives it optional arguments.
		var declared = module == null ? null : session.signatures.get(method.nativeName);
		var call = declared == null ? [receiver].concat(typeCallArguments(arguments, method.arguments, scope,
			name, span)) : typeDeclaredCallArguments(arguments, declared, scope, method.nativeName, span, null, false,
			receiver);
		if (!PlatformAbi.signalsOutsideBounds(method.nativeName))
			return new TypedExpression(TCall(method.nativeName, call), method.result, span);
		// The check stays at the call site, so a write inside the bytes calls no Haxe function.
		session.runtimeDependencyTracker.record(session.currentContext.name,
			PlatformAbi.sourceModule(StdlibNames.BYTES_OUTSIDE_BOUNDS));
		var stored = new TypedExpression(TCall(method.nativeName, call), CompilerType.TBool, span),
			outside = new TypedExpression(TCall(StdlibNames.BYTES_OUTSIDE_BOUNDS, []), CompilerType.TVoid, span);
		return new TypedExpression(TBlockExpression([
			TIf(new TypedExpression(TNot(stored), CompilerType.TBool, span), [TExpression(outside, span)], [], span)
		], new TypedExpression(TVoidLiteral, CompilerType.TVoid, span)), method.result, span);
	}

	function typeMemberCall(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, platformFirst:Bool, contextualGenericArguments:Bool):TypedExpression {
		var synthesized = TypeParameterMembers.synthesizedMember(session, receiver, name);
		if (synthesized != null && name == "rawValue")
			fail(DiagnosticCode.CALL_FORM, 'rawValue is a property: read it as `value.rawValue`', span);
		if (synthesized != null) {
			if (arguments.length != synthesized.arguments.length)
				fail(DiagnosticCode.CALL_FORM,
					'$name expects ${synthesized.arguments.length} arguments, got ${arguments.length}', span);
			typeCallArguments(arguments, synthesized.arguments, scope, name, span);
			return new TypedExpression(TCast(receiver), synthesized.result, span);
		}
		receiver = TypeParameterMembers.receiver(session, bodyTyper, receiver, name, span);
		var dynamicMethod = DynamicMethods.resolve(session, receiver, name, span);
		if (dynamicMethod != null) {
			var callee = session.representation.boundaryCast(dynamicMethod.storage, dynamicMethod.type, receiver.type);
			return callDynamicMethod(callee, name, arguments, span, scope, dynamicMethod.method, expectedType,
				dynamicMethod.substitutions);
		}
		var pathCall = KeyPathOperations.call(session, receiver, name, arguments, span, scope, bodyTyper);
		if (pathCall != null)
			return pathCall;
		if (isRawPointerType(receiver.type)) {
			var rawPointerCall = typeRawPointerMethod(receiver, name, arguments, span, scope, expectedType);
			if (rawPointerCall != null)
				return rawPointerCall;
		}
		var platformMethod = PlatformAbi.method(receiver.type, name);
		if (platformFirst && platformMethod != null)
			return typePlatformMethodCall(receiver, platformMethod, arguments, span, scope, name);
		var stringCall = typeStringMethod(receiver, name, arguments, span, scope);
		if (stringCall != null)
			return stringCall;
		if (isMap(receiver.type))
			return typeMapMethod(receiver, name, arguments, span, scope);
		if (isArray(receiver.type))
			return typeArrayMethod(receiver, name, arguments, span, scope);
		if (isIterator(receiver.type))
			return typeIteratorMethod(receiver, name, arguments, span, scope);
		if (!platformFirst && platformMethod != null)
			return typePlatformMethodCall(receiver, platformMethod, arguments, span, scope, name);
		var forwardedArray = AbstractForwarding.arrayStorage(session, receiver.type, name);
		if (forwardedArray != null)
			return typeArrayMethod(session.representation.boundaryCast(receiver, forwardedArray), name, arguments, span,
				scope);
		var forwardedMap = AbstractForwarding.mapStorage(session, receiver.type, name);
		if (forwardedMap != null)
			return typeMapMethod(session.representation.boundaryCast(receiver, forwardedMap), name, arguments, span,
				scope);
		var abstractCall = typeAbstractMethodCall(receiver, name, arguments, span, scope);
		if (abstractCall != null)
			return abstractCall;
		var fieldCall = typeFunctionFieldCall(receiver, name, arguments, span, scope);
		if (fieldCall != null)
			return fieldCall;
		// A number's methods are Haxe functions too (ADR 0007, section 24).
		var numberMethods = switch compiler.types.Monomorphs.follow(receiver.type) {
			case TInt: {module: StdlibNames.INT_METHODS, kind: "Int"};
			case TFloat: {module: StdlibNames.FLOAT_METHODS, kind: "Float"};
			case TInt64: {module: StdlibNames.INT64_METHODS, kind: "Int64"};
			default: null;
		};
		if (numberMethods != null) {
			var build = numberMethods.module == StdlibNames.INT64_METHODS ? INT64_INTRINSICS.get(name) : null;
			if (build != null)
				return build(declaredBuiltinCall(StdlibNames.INT64_METHODS, "Int64", name, receiver, arguments, span,
					scope));
			var library = typeBuiltinMethod(numberMethods.module, numberMethods.kind, receiver, name, arguments, span,
				scope);
			if (library != null)
				return library;
		}
		// An iterator made in Haxe has the iterator methods too (ADR 0007, section 22).
		if (hasIteratorMethods(receiver.type, name)) {
			var library = typeBuiltinMethod(StdlibNames.ITERATOR_METHODS, "Iterator", receiver, name, arguments, span,
				scope);
			if (library != null)
				return library;
		}
		return resolveInstanceMethod(receiver, name, arguments, span, scope, expectedType, contextualGenericArguments);
	}

	/**
	 * Whether a value of `type` reaches the iterator methods for `name`: it is an iterator as `for` reads one, a structure of
	 * `hasNext():Bool` and `next():T` or a class or interface with those methods, and declares no method `name` of its own.
	 */
	function hasIteratorMethods(type:CompilerType, name:String):Bool {
		var followed = compiler.types.Monomorphs.follow(type);
		return switch followed {
			case TAnonymous(_, _): isIteratorStructure(followed);
			case TInstance(kind, owner, _) if (kind == NominalKind.Class || kind == NominalKind.Interface):
				findMethod(owner.name, name) == null
					&& IterationProtocol.element(session.declarations, followed, false) != null;
			default: false;
		};
	}

	/** Whether `type` is a structure of exactly `hasNext():Bool` and `next():T`, as `Iterator<T>` is. */
	static function isIteratorStructure(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TAnonymous(_, fields) if (fields.length == 2):
				var hasNext = false, next = false;
				for (field in fields)
					switch [field.name, field.type] {
						case ["hasNext", TFunction(arguments, TBool, _)] if (arguments.length == 0):
							hasNext = true;
						case ["next", TFunction(arguments, _, _)] if (arguments.length == 0):
							next = true;
						default:
					}
				hasNext && next;
			default: false;
		};

	public function typeRawPointerNullCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		if (name == "RawPtr.frameBytes" || StringTools.endsWith(name, ".RawPtr.frameBytes"))
			return typeFrameBytesCall(arguments, span, expectedType);
		if (name != "RawPtr.nullPtr" && !StringTools.endsWith(name, ".RawPtr.nullPtr"))
			return null;
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'RawPtr.nullPtr expects no arguments, got ${arguments.length}', span);
		return switch expectedType {
			case TAbstract(declaration, typeArguments,
				_) if (isRawPointerAbstract(declaration.name) && typeArguments.length == 1):
				new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), expectedType, span);
			case _:
				fail(DiagnosticCode.VALUE_CONVERSION, "RawPtr.nullPtr needs an expected RawPtr<T> type", span);
				null;
		};
	}

	/** `RawPtr.frameBytes(N)`: bytes in the caller's frame, on the targets that declare it (`IrHlFrameStorage.FRAME_BYTES`). */
	function typeFrameBytesCall(arguments:Array<AstExpression>, span:SourceSpan,
			expectedType:Null<CompilerType>):TypedExpression {
		var leftOut = session.declarations.leftOutDeclaration("runtime.memory.RawPtr", "frameBytes");
		if (leftOut != null)
			fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
		var size = arguments.length == 1 ? (switch arguments[0] {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case _: 0;
		}) : 0;
		if (size <= 0)
			fail(DiagnosticCode.CALL_FORM, "RawPtr.frameBytes expects one positive constant byte count", span);
		return switch expectedType {
			case TAbstract(declaration, typeArguments,
				_) if (isRawPointerAbstract(declaration.name) && typeArguments.length == 1):
				new TypedExpression(TCall("$rawptr.frameBytes", [new TypedExpression(TIntLiteral(size), TInt, span)]),
					expectedType, span);
			case _:
				fail(DiagnosticCode.VALUE_CONVERSION, "RawPtr.frameBytes needs an expected RawPtr<T> type", span);
				null;
		};
	}

	static function isFloatingMapKey(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation), TNullable(representation): isFloatingMapKey(representation);
			case TFloat, TNativeScalar("f32"): true;
			default: false;
		};

	function typeRawPointerMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		var typeArguments = switch receiver.type {
			case TAbstract(declaration, arguments, _) if (isRawPointerAbstract(declaration.name)): arguments;
			case _: return null;
		};
		if (typeArguments.length != 1)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "RawPtr<T> requires exactly one pointee type", span);
		var pointee = typeArguments[0];
		switch name {
			case "isNull":
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.isNull expects no arguments", span);
				return new TypedExpression(TCall("$rawptr.isNull", [receiver]), TBool, span);
			case "load":
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.load expects no arguments", span);
				if (NativeLayout.isNativeValue(pointee))
					fail(DiagnosticCode.NATIVE_OR_CATCH,
						"Native records are address-only and cannot be loaded by value", span);
				return rawPointerAccess("load", [receiver], span);
			case "store":
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.store expects one value", span);
				if (NativeLayout.isNativeValue(pointee))
					fail(DiagnosticCode.NATIVE_OR_CATCH,
						"Native records are address-only and cannot be stored by value", span);
				if (flatValueRecordName(pointee) == null && !TypeRepresentation.mentionsTypeParameter(pointee))
					nativeMemoryLayout(pointee, span);
				var value = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, pointee), pointee,
					"RawPtr.store value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return rawPointerAccess("store", [receiver, value], span);
			case "offset":
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.offset expects one element count", span);
				if (!TypeRepresentation.mentionsTypeParameter(pointee))
					nativePointerStride(pointee, span);
				var count = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, TInt), TInt,
					"RawPtr.offset count", DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return rawPointerAccess("offset", [receiver, count], span);
			case "byteOffset":
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.byteOffset expects one byte count", span);
				var count = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, TInt), TInt,
					"RawPtr.byteOffset count",
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
				return new TypedExpression(TCall("$rawptr.byteOffset", [receiver, count]), receiver.type, span);
			case "castTo":
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, "RawPtr.castTo expects no arguments", span);
				return switch expectedType {
					case TAbstract(declaration, castArguments,
						_) if (isRawPointerAbstract(declaration.name) && castArguments.length == 1):
						session.representation.boundaryCast(receiver, expectedType);
					case _:
						fail(DiagnosticCode.VALUE_CONVERSION, "RawPtr.castTo needs an expected RawPtr<U> type", span);
						null;
				};
			case _:
				return null;
		}
		return null;
	}

	function nativeMemoryLayout(type:CompilerType, span:SourceSpan):{size:Int, signed:Bool} {
		// A type parameter's layout is its specialization's. A body is typed with its parameters as themselves only to be checked
		// (an abstract's member nothing calls), and the code of no specialization comes from it.
		if (type.match(TTypeParameter(_, _)))
			return {size: 0, signed: false};
		if (NativeLayout.isNativeValue(type)) {
			var name = switch type {
				case TInstance(NominalKind.NativeValue, name, _): name;
				case _: throw new InternalError("Native value type check lost its nominal type");
			};
			var layout = session.nativeLayoutById(name.symbol);
			if (layout == null)
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Native value "$name" has no layout for ABI target "${session.nativeAbiTarget}"', span);
			return {size: layout.size, signed: false};
		}
		var shown = compiler.semantic.SemanticSignature.display(type);
		var hxiType = try NativeLayout.fieldType(type) catch (_:Dynamic) {
			// A generic class's own methods are typed with its parameters erased, so memory of `T` there has no layout.
			var erased =
				"; in a generic class's own methods its type parameters are erased, so use the memory where its type is known";
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$shown" has no fixed native memory layout${type.match(TDynamic) ? erased : ""}', span);
			cast null;
		}, abi = HxiAbi.forTarget(session.nativeAbiTarget), layout = abi.layout(hxiType);
		if (layout == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$shown" has no fixed native memory layout for "${session.nativeAbiTarget}"', span);
		var signed = switch abi.classify(hxiType) {
			case IntegerValue(_, HxiIntegerSign.Signed) | EnumerationValue(_, _, HxiIntegerSign.Signed): true;
			case _: false;
		};
		return {size: layout.size, signed: signed};
	}

	function flatValueRecordName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class, name, []) if (session.hasNativeLayoutById(name.symbol)): name.name;
			case _: null;
		};

	function nativePointerStride(type:CompilerType, span:SourceSpan):Int {
		var name = flatValueRecordName(type);
		if (name != null) {
			var layout = session.nativeLayoutsByName.get(name);
			if (layout == null)
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Flat value "$name" has no layout for ABI target "${session.nativeAbiTarget}"', span);
			return layout.size;
		}
		if ((switch (type) {
			case TDynamic: true;
			default: false;
		})) {
			var context = session.currentContext,
				substitutions = [
					for (parameter in context.typeSubstitutions.keys())
						'$parameter=${Std.string(context.typeSubstitutions.get(parameter))}'
				].join(", ");
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'RawPtr.offset needs a concrete element layout, got Dynamic while typing "${context.functionName}" (substitutions: [$substitutions])',
				span);
		}
		return nativeMemoryLayout(type, span).size;
	}

	static function isRawPointerType(type:CompilerType):Bool
		return switch type {
			case TAbstract(name, _, _) if (isRawPointerAbstract(name.name)): true;
			case _: false;
		};

	static function isRawPointerAbstract(declaration:String):Bool
		return declaration == "RawPtr" || StringTools.endsWith(declaration, ".RawPtr");

	function typeExpressionValue(expression:AstExpression, scope:Scope, ?expectedType:CompilerType):TypedExpression
		return typeCallArgument(expression, scope, expectedType);

	/**
	 * An argument of a call to a declared function or a builtin method. A lambda written as one is taken to run during the call, as
	 * Haxe's null safety takes a callback the callee does not store (`TypingContext.nullSafetyClosure`).
	 */
	function typeCallArgument(argument:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression {
		session.immediateLambda = switch argument {
			case Lambda(_, _, _, span, _): span;
			default: null;
		};
		return bodyTyper.typeExpression(argument, scope, expectedType, inferDynamicLambdaResult);
	}

	/**
		Types a call's arguments against the callee's declared parameters, filling omitted ones. A virtual call
		(`virtualCall`) reaches the method's dispatch entry: it passes `Null<T>` for an argument with a value default, and
		null for an omitted argument the method that runs fills itself (`DefaultArguments`).
	**/
	public function typeDeclaredCallArguments(arguments:Array<AstExpression>, callee:AstFunction,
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
		arguments = VoidArguments.fill(arguments, offset == 0 ? declared : declared.slice(offset),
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
			if (NamedArguments.isDefault(arguments[i])) {
				typed.push(typeOmittedCallArgument(parameters, declared, types, scope, name, span, virtualCall,
					i + offset));
				continue;
			}
			var supplied = types[i + offset],
				value = typeCallArgument(arguments[i], scope, supplied);
			typed.push(bodyTyper.coerceArgument(value, supplied, name, i + 1 + offset));
		}
		for (i in arguments.length + offset...parameters.length)
			typed.push(typeOmittedCallArgument(parameters, declared, types, scope, name, span, virtualCall, i));
		for (i in 0...typed.length)
			typed[i] = bodyTyper.coerceArgument(typed[i], types[i], name, i + 1);
		bodyTyper.recordBorrowedArguments(typed, types, FunctionTypes.ofArguments(parameters));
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

	/**
		Types a generic call's arguments while inferring its type parameters.
		`leading` holds arguments that are already typed, such as the receiver
		of an array method implemented as a library function. Lambda literals
		are typed after the other arguments, so `values.map(x -> x * 2)` learns
		`x : Int` from `values`; a type parameter that only the lambda's result
		can decide (`S` in `map<T, S>(values:Array<T>, f:T->S)`) is inferred from
		the lambda body.
	**/
	public function typeGenericCallArguments(fn:AstFunction, arguments:Array<AstExpression>, scope:Scope,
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
		generic function, or a generic enum's constructor (`typeEnumConstructor`).
	**/
	function typeGenericArguments(parameters:Array<String>, declaredArguments:Array<AstArgument>,
			arguments:Array<AstExpression>, scope:Scope, span:SourceSpan, ?leading:Array<TypedExpression>,
			?presetSubstitutions:Map<String, CompilerType>, ?fn:AstFunction, written = false, ?callName:String):{
				arguments:Array<TypedExpression>,
				substitutions:Map<String, CompilerType>
			} {
		// A call's name and argument numbers as its source writes them: a receiver passed first (`leading`) is not counted.
		callName = callName ?? (fn == null ? "constructor" : fn.name);
		arguments = NamedArguments.bind(declaredArguments, arguments, leading == null ? 0 : leading.length, callName);
		arguments = RestArguments.pack(declaredArguments, arguments, leading == null ? 0 : leading.length, span);
		var substitutions:Map<String, CompilerType> = presetSubstitutions == null ? [] : copyMap(presetSubstitutions),
			typed:Array<Null<TypedExpression>> = [],
			offset = leading == null ? 0 : leading.length,
			lambdas:Array<Int> = [],
			// Parameters skipped before a named one: their defaults are typed once the arguments have fixed the types.
			skipped:Array<Int> = [];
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
			if (NamedArguments.isDefault(arguments[index])) {
				skipped.push(index);
				typed.push(null);
				continue;
			}
			if (isLambdaLiteral(arguments[index])) {
				lambdas.push(index);
				typed.push(null);
				continue;
			}
			var declared = declaredArguments[offset + index],
				expected:Null<CompilerType> = null;
			if (allTypeParametersBound(parameters, substitutions))
				expected = genericInstantiation.expectedArgumentType(fn, offset + index, declared, substitutions);
			var argument = typeCallArgument(arguments[index], scope, expected, expected != null);
			// Written type arguments are the call's: its arguments convert to them rather than refine them.
			if (!written)
				genericInstantiation.inferArgumentTypeParameters(fn, offset + index, declared, argument.type,
					parameters, substitutions, argument.span);
			else if (expected != null)
				argument = bodyTyper.coerceArgument(argument, expected, callName, index + 1);
			typed.push(argument);
		}
		while (lambdas.length > 0) {
			var progressed = false;
			for (index in lambdas.copy()) {
				var declared = declaredArguments[offset + index],
					opened:Map<String, CompilerType> = [],
					expected = lambdaExpectation(declared.type, declared.span,
						compiler.syntax.Parser.expressionSpan(arguments[index]), parameters, substitutions, opened,
						fallbacks);
				if (expected == null && !lambdaParametersAnnotated(arguments[index]))
					continue;
				var argument = typeCallArgument(arguments[index], scope, expected, expected != null);
				if (!written)
					genericInstantiation.inferArgumentTypeParameters(fn, offset + index, declared, argument.type,
						parameters, substitutions, argument.span);
				// A parameter only the callback's result fixes is the type variable its body filled (or left empty, which
				// `settleTypeArguments` settles where only this callback carries it).
				for (parameter => variable in opened)
					if (isUninferredParameter(parameter, substitutions))
						substitutions.set(parameter, variable);
				typed[offset + index] = argument;
				lambdas.remove(index);
				progressed = true;
			}
			if (!progressed && !settleFallbacks() && !genericInstantiation.settleNullArguments(substitutions)) {
				// No callback supplies the missing parameter context. Preserve the
				// ordinary inference diagnostic rather than assuming Dynamic.
				var index = lambdas[0];
				bodyTyper.typeExpression(arguments[index], scope);
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Cannot infer generic callback context", span);
			}
		}
		settleFallbacks();
		for (index in skipped) {
			var declared = declaredArguments[offset + index];
			if (declared.defaultValue == null) {
				typed[offset + index] = new TypedExpression(TNullLiteral, TNull, span);
				continue;
			}
			if (!allTypeParametersBound(parameters, substitutions))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the type of the skipped parameter "${declared.name}" of "$callName"; pass it', span);
			var expected = genericInstantiation.expectedArgumentType(fn, offset + index, declared, substitutions);
			typed[offset + index] = bodyTyper.coerce(bodyTyper.typeDefaultExpression(declared, expected, callName),
				expected, 'default argument ${offset + index + 1} to "$callName"');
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

	static function isLambdaLiteral(expression:AstExpression):Bool
		return switch LambdaSyntax.literal(expression) {
			case Lambda(_, _, _, _): true;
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
					FunctionTypes.canonical(flags));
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
			if (isUninferredParameter(parameter, open)) {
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
			substitutions:Map<String, CompilerType>):Bool
		return switch type {
			case NamedType(name): parameters.indexOf(name) >= 0 && isUninferredParameter(name, substitutions);
			case AppliedType(_, arguments): anyMentionsUnbound(arguments, parameters, substitutions);
			case ArrayType(element), NullableType(element): mentionsUnbound(element, parameters, substitutions);
			case MapType(key, value): mentionsUnbound(key, parameters, substitutions)
				|| mentionsUnbound(value, parameters, substitutions);
			case FunctionType(arguments, result, _): mentionsUnbound(result, parameters,
				substitutions) || anyMentionsUnbound(arguments, parameters, substitutions);
			case AnonymousType(fields): anyMentionsUnbound([for (field in fields) field.type], parameters,
				substitutions);
			default: false;
		};

	static function anyMentionsUnbound(types:Array<AstType>, parameters:Array<String>,
			substitutions:Map<String, CompilerType>):Bool {
		for (type in types)
			if (mentionsUnbound(type, parameters, substitutions))
				return true;
		return false;
	}

	public function findMethod(className:String, name:String):Null<SemanticMethodInfo>
		return MemberAccess.methodInfo(session, className, name);

	/**
	 * `dynamicValue.method(arguments)`: the method is looked up by name when the program runs and called with its
	 * arguments as Dynamic values, and what it returns is Dynamic. It may run any code, so nothing known about the
	 * captured variables or fields survives it, as for a call through a function value of unknown body.
	 */
	function resolveDynamicMethodCall(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		var callee = new TypedExpression(TCall(StdlibNames.DYNAMIC_ACCESS_FIELD, [
			receiver,
			new TypedExpression(TStringLiteral(name), TString, span)
		]), TDynamic, span),
			typedArguments = [
				for (argument in arguments)
					bodyTyper.coerce(bodyTyper.typeExpression(argument, scope, TDynamic), TDynamic,
					'argument to dynamic method "$name"')
			];
		session.invalidateUnknownCall(scope);
		return new TypedExpression(TClosureCall(callee, typedArguments), TDynamic, span);
	}

	public function resolveInstanceMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, contextualGenericArguments:Bool = true):TypedExpression {
		if (sameType(receiver.type, TDynamic)) {
			// A Dynamic value takes an extension whose first argument is Dynamic before its field is looked up at run time.
			var extension = typeStaticExtensionCall(receiver, receiver, name, arguments, span, scope, expectedType);
			return extension != null ? extension : resolveDynamicMethodCall(receiver, name, arguments, span, scope);
		}
		var enumMethod = EnumConformanceMethods.method(session, receiver.type, name);
		if (enumMethod != null) {
			switch receiver.type {
				case TInstance(NominalKind.Enum, owner, _):
					if (enumMethod.isStatic)
						fail(DiagnosticCode.NAME_OR_MEMBER,
							'Static method "$owner.$name" is called on the enum, not a value',
							span);
					MemberAccess.enumMethod(session, owner.name, enumMethod, span);
				default:
			}
			if (name == "equals") {
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, 'Method "equals" expects 1 argument, got ${arguments.length}', span);
				var other = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, receiver.type),
					receiver.type,
					"enum equality operand");
				session.invalidateUnknownCall(scope);
				var helper = EnumEqualityGenerator.requestName(session, receiver.type, session.currentContext.name,
					span);
				return new TypedExpression(TCall(helper, [receiver, other]), TBool, span);
			}
			if (name == "hash") {
				if (arguments.length != 0)
					fail(DiagnosticCode.CALL_FORM, 'Method "hash" expects 0 arguments, got ${arguments.length}', span);
				session.invalidateUnknownCall(scope);
				var helper = HashGenerator.requestName(session, receiver.type, session.currentContext.name, span);
				return new TypedExpression(TCall(helper, [receiver]), TInt, span);
			}
			var substitutions:Map<String, CompilerType> = [];
			switch receiver.type {
				case TInstance(NominalKind.Enum, owner, typeArguments):
					var declaration = session.enumDecls.getById(owner.symbol);
					if (declaration == null)
						throw new InternalError('Missing enum declaration "$owner"');
					for (index in 0...declaration.typeParameters.length)
						substitutions.set(declaration.typeParameters[index],
							index < typeArguments.length ? typeArguments[index] : TTypeParameter(owner,
							declaration.typeParameters[index]));
				default:
					throw new InternalError("Enum method without an enum receiver");
			}
			return typeEnumMethodCall(receiver.type, enumMethod, receiver, arguments, substitutions, name, span, scope,
				expectedType);
		}
		// A class named as a receiver is its static members' owner; its type is the class value's, `Class<T>`.
		var className:Null<String>, ownerId:Null<DeclarationId> = null, classReference = false;
		switch receiver.expression {
			case TClassRef(referenced):
				className = referenced;
				classReference = true;
			default:
				switch receiver.type {
					case TInstance(Class, value, _), TInstance(Interface, value, _):
						ownerId = value;
						className = value.name;
					default:
						className = null;
				}
		}
		if (className == null)
			throw missingOn(receiver, name, span);
		var methodInfo = ownerId != null
			? MemberAccess.methodInfoById(session, ownerId, name) : findMethod(className, name);
		if (classReference && methodInfo != null && methodInfo.isStatic) {
			var methodKey = methodInfo.qualifiedName,
				method = methodInfo.signature;
			MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
			var generated = typeWireCall(methodKey, method, arguments, span, scope, expectedType);
			if (generated != null)
				return generated;
			var parameters = BodyTyper.functionTypeParameters(method);
			if (parameters.length > 0) {
				var preset:Map<String, CompilerType> = [];
				var written = bindTypeArguments(method.name, parameters, preset, span);
				var prepared = typeGenericCallArguments(method, arguments, scope, span, null, preset, written);
				return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope,
					methodInfo.owner, true, prepared.substitutions);
			}
			var typed = typeDeclaredCallArguments(arguments, method, scope, methodKey, span);
			return applyCallEffect(new TypedExpression(TCall(methodKey, typed),
				bodyTyper.functionResultType(method, method.span),
				span), methodKey, scope);
		}
		// A static field that holds a function (`static var build:Void->Int`) is called as its value is, as in Haxe: read the field,
		// then call what it holds, with the arity, optional arguments and effects of any function value.
		if (classReference && (methodInfo == null || !methodInfo.isStatic)) {
			var field = bodyTyper.findStaticFieldNullable(className, name);
			if (field != null) {
				var qualified = field.owner + "." + name;
				return typeClosureCall(Variable(qualified, span), arguments, span, scope, qualified);
			}
		}
		if (methodInfo == null || methodInfo.isStatic)
			throw classReference ? missingStatic(className, name, span) : missingMember(receiver.type, name, span);
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		var methodOwnerType = ownerId != null && ownerId.symbol == methodInfo.ownerSymbol
			? receiver.type : projectNominal(receiver.type, methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType);
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, receiver, arguments, span, scope);
		if (session.relations.isValueClass(receiver.type) && !session.isPureCall(methodKey)
			&& !session.isReadOnlyReceiver(methodKey))
			ValuePlaceRules.requireWritable(session, receiver, span);
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var preset = copyMap(substitutions),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = typeGenericCallArguments(method, arguments, scope, span, null, preset, written);
			return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope, methodInfo.owner,
				false, prepared.substitutions,
				receiver);
		}
		var semanticArguments = typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
			substitutions, method.isExtern != true),
			physicalArguments = session.representation.adaptMethodArguments(methodOwnerType, methodInfo.owner, method,
				semanticArguments, method.isExtern != true),
			methodResult = session.representation.resolveMethodResult(methodOwnerType, methodInfo.owner, method),
			call = new TypedExpression(TMethodCall(receiver, methodKey, physicalArguments), methodResult.physical,
				span),
			castCall = session.representation.memberResultBoundary(call, methodResult, methodOwnerType,
				methodInfo.owner,
				method);
		if (scope != null)
			session.invalidateCallEffects(methodKey, scope);
		return session.isNoReturnCall(methodKey) ? new TypedExpression(TNoReturn(castCall), TNever,
			castCall.span) : castCall;
	}

	static function declaresMethod(declaration:AstAbstract, name:String, isStatic:Bool):Bool {
		for (method in declaration.methods)
			if (method.name == name && method.isStatic == isStatic)
				return true;
		return false;
	}

	/**
	 * `receiver.rawValue`, the code a raw-value enum or a `Flags` value holds, read as a property; null when `receiver` has no
	 * synthesized one. A type parameter bound by `Flags` reads its specialization's.
	 */
	public function synthesizedRawValue(receiver:TypedExpression, span:SourceSpan):Null<TypedExpression> {
		var synthesized = TypeParameterMembers.synthesizedMember(session, receiver, "rawValue");
		if (synthesized != null)
			return new TypedExpression(TCast(receiver), synthesized.result, span);
		var owner = switch receiver.type {
			case TAbstract(name, _, _): name;
			default: return null;
		};
		var declaration = session.enumAbstractDecls.getById(owner.symbol);
		if (declaration == null)
			return null;
		if (RawEnumGenerator.conforms(session, declaration))
			return new TypedExpression(TCall(RawEnumGenerator.request(session, owner.name, "rawValue", span),
				[receiver]),
				bodyTyper.lowerType(declaration.underlying, declaration.span), span);
		if (FlagsGenerator.conforms(session, declaration) && !declaresMethod(declaration, "rawValue", false)) {
			var info = FlagsGenerator.signature(owner.name, "rawValue", FlagsGenerator.storage(bodyTyper, declaration));
			return new TypedExpression(TCall(FlagsGenerator.request(session, owner.name, "rawValue", span), [receiver]),
				info.result, span);
		}
		return null;
	}

	public function typeAbstractMethodCall(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var abstractId:DeclarationId, typeArguments:Array<CompilerType>;
		// A class named as a receiver has its statics as members, though its type is the abstract `Class<T>`.
		if (receiver.expression.match(TClassRef(_)))
			return null;
		switch receiver.type {
			case TAbstract(id, arguments, _):
				abstractId = id;
				typeArguments = arguments;
			default:
				return null;
		}
		var abstractName = abstractId.name;
		var rawDeclaration = session.enumAbstractDecls.getById(abstractId.symbol);
		if (name == "rawValue" && rawDeclaration != null && !declaresMethod(rawDeclaration, name, false)
			&& (RawEnumGenerator.conforms(session, rawDeclaration) || FlagsGenerator.conforms(session, rawDeclaration)))
			fail(DiagnosticCode.CALL_FORM, 'rawValue is a property: read it as `value.rawValue`', span);
		// A member the abstract declares itself wins over the one its conformance synthesizes.
		if (rawDeclaration != null && declaresMethod(rawDeclaration, name, false))
			rawDeclaration = null;
		if (rawDeclaration != null && FlagsGenerator.conforms(session, rawDeclaration)
			&& FlagsGenerator.isMember(name, false)) {
			var info = FlagsGenerator.signature(abstractName, name, FlagsGenerator.storage(bodyTyper, rawDeclaration)),
				typed = typeCallArguments(arguments, info.arguments.slice(1), scope, name, span);
			return new TypedExpression(TCall(FlagsGenerator.request(session, abstractName, name, span),
				[receiver].concat(typed)), info.result, span);
		}

		if (name == "toString" && rawDeclaration != null && RawEnumGenerator.conforms(session, rawDeclaration)) {
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, '$name expects no arguments', span);
			return new TypedExpression(TCall(RawEnumGenerator.request(session, abstractName, name, span),
				[receiver]), TString, span);
		}
		var declaration = session.declarations.abstractDeclarationById(abstractId.symbol);
		if (declaration == null)
			throw new InternalError('Missing abstract declaration "$abstractName"');
		var method:Null<AstFunction> = null;
		for (candidate in declaration.methods)
			if (candidate.name == name && !candidate.isStatic && candidate.name != "new")
				method = candidate;
		if (method == null)
			throw missingOn(receiver, name, span);
		var methodKey = abstractName + "." + name,
			signature = session.signatures.required(methodKey),
			substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
				typeArguments);
		MemberAccess.methodDeclared(session, abstractName, name, signature, span);
		if (declaration.isExtern == true || method.isExtern == true) {
			var typed = typeDeclaredCallArguments(arguments, signature, scope, methodKey, span,
				substitutions),
				callArguments:Array<TypedExpression> = [
					session.representation.boundaryCast(receiver,
						session.representation.semanticType(declaration.underlying, declaration.span, substitutions))
				];
			for (argument in typed)
				callArguments.push(argument);
			return new TypedExpression(TCall(methodKey, callArguments),
				session.declarations.types.resultType(signature, substitutions),
				span);
		}
		var typedArguments = [for (argument in arguments) bodyTyper.typeExpression(argument, scope)];
		return genericInstantiation.specialize(methodKey, signature, typedArguments, span, scope, abstractName, false,
			substitutions, receiver);
	}

	/**
	 * A call of the accessor `accessor` (`get_x`, `set_x`) of an abstract's property on `receiver`, a value of the abstract, with
	 * `arguments` typed already. The property's visibility was checked (`AbstractProperties.accessor`), not the accessor's. A
	 * `@:to` function, which the conversion calls wherever it is private, is called the same way.
	 */
	public function typeAbstractAccessorCall(receiver:TypedExpression, accessor:String,
			arguments:Array<TypedExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		var abstractId:DeclarationId, typeArguments:Array<CompilerType>;
		switch receiver.type {
			case TAbstract(id, arguments, _):
				abstractId = id;
				typeArguments = arguments;
			default:
				throw new InternalError('Accessor "$accessor" is called on a value of no abstract');
		}
		var abstractName = abstractId.name;
		var declaration = session.declarations.abstractDeclarationById(abstractId.symbol);
		if (declaration == null)
			throw new InternalError('Missing abstract declaration "$abstractName"');
		var methodKey = abstractName + "." + accessor,
			signature = session.signatures.required(methodKey),
			substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
				typeArguments);
		if (declaration.isExtern == true || signature.isExtern == true)
			return new TypedExpression(TCall(methodKey, [
				session.representation.boundaryCast(receiver,
					session.representation.semanticType(declaration.underlying, declaration.span, substitutions))
			].concat(arguments)), session.declarations.types.resultType(signature, substitutions), span);
		return genericInstantiation.specialize(methodKey, signature, arguments, span, scope, abstractName, false,
			substitutions, receiver);
	}

	public function typeFunctionFieldCall(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		var callableFieldType = bodyTyper.findFieldType(receiver.type, name);
		if (callableFieldType == null)
			return null;
		return switch callableFieldType {
			case TFunction(argumentTypes, result, flags):
				var typed = functionValueArguments(arguments, argumentTypes, flags, null, scope, span,
					'Function field "$name"', name);
				new TypedExpression(TClosureCall(bodyTyper.typedMember(receiver, name, span), typed), result, span);
			default:
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call non-function field "$name"', span);
				null;
		};
	}

	public function typeImplicitFunctionFieldCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope):Null<TypedExpression> {
		var thisType = scope.receiverType(),
			callableFieldType = thisType == null ? null : bodyTyper.findFieldType(thisType, name);
		if (callableFieldType == null) {
			// A static field of the class (or a base) that holds a function (`static var twice:Int->Int`), called by its bare name:
			// read the field, then call what it holds as any function value is called, as the qualified form `C.twice(4)` is.
			var owner = session.currentContext.lexicalOwner,
				staticField = owner == null ? null : bodyTyper.findStaticFieldNullable(owner, name);
			if (staticField == null)
				return null;
			var qualified = staticField.owner + "." + name;
			return typeClosureCall(Variable(qualified, span, reference), arguments, span, scope, qualified);
		}
		var fieldCallable = typeExpressionValue(Variable(name, span, reference), scope);
		return switch fieldCallable.type {
			case TFunction(argumentTypes, result, flags):
				var typed = functionValueArguments(arguments, argumentTypes, flags, null, scope, span,
					'Function field "$name"', name);
				new TypedExpression(TClosureCall(fieldCallable, typed), result, span);
			default:
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call non-function field "$name"', span);
				null;
		};
	}

	/**
	 * `RawPtr.load`, `store` or `offset` (`name`) through `arguments[0]`, with the value or count after it. Where the pointee
	 * mentions a type parameter, its layout is the representation's: the elaboration pass makes the access
	 * (`rawPointerOperation`).
	 */
	function rawPointerAccess(name:String, arguments:Array<TypedExpression>, span:SourceSpan):TypedExpression {
		var pointee = rawPointee(arguments[0]);
		return TypeRepresentation.mentionsTypeParameter(pointee)
			? new TypedExpression(TParameterOperation(RawPointer(name),
			arguments), rawPointerResult(name, arguments[0], pointee), span) : rawPointerOperation(name, arguments,
			span);
	}

	static function rawPointee(receiver:TypedExpression):CompilerType
		return switch receiver.type {
			case TAbstract(_, [pointee], _): pointee;
			default: throw new InternalError("A raw pointer access on a value that is no RawPtr");
		};

	static function rawPointerResult(name:String, receiver:TypedExpression, pointee:CompilerType):CompilerType
		return switch name {
			case "load": pointee;
			case "store": TVoid;
			default: receiver.type;
		};

	/** `RawPtr.load`, `store` or `offset` (`name`) through `arguments[0]`, with its pointee's layout. */
	public function rawPointerOperation(name:String, arguments:Array<TypedExpression>,
			span:SourceSpan):TypedExpression {
		var receiver = arguments[0], pointee = rawPointee(receiver);
		return switch name {
			case "load" if (flatValueRecordName(pointee) != null):
				new TypedExpression(TCall("$rawptr.load.flat", [receiver]), pointee, span);
			case "load":
				var layout = nativeMemoryLayout(pointee, span);
				new TypedExpression(TCall("$rawptr.load", [
					receiver,
					new TypedExpression(TIntLiteral(layout.size), TInt, span),
					new TypedExpression(TBoolLiteral(layout.signed), TBool, span)
				]), pointee, span);
			case "store" if (flatValueRecordName(pointee) != null):
				new TypedExpression(TCall("$rawptr.store.flat", [receiver, arguments[1]]), TVoid, span);
			case "store":
				new TypedExpression(TCall("$rawptr.store", [
					receiver,
					arguments[1],
					new TypedExpression(TIntLiteral(nativeMemoryLayout(pointee, span).size), TInt, span)
				]), TVoid, span);
			case "offset":
				new TypedExpression(TCall("$rawptr.offset", [
					receiver,
					arguments[1],
					new TypedExpression(TIntLiteral(nativePointerStride(pointee, span)), TInt, span)
				]), receiver.type, span);
			default: throw new InternalError('Unknown raw pointer access "$name"');
		};
	}

	/** The element type of `type`, a `runtime.memory.Span` or a subclass of one, or null for another type. */
	function spanElement(type:CompilerType):Null<CompilerType>
		return switch projectNominal(type, StdlibNames.SPAN) {
			case TInstance(NominalKind.Class, name, [element]) if (name.name == StdlibNames.SPAN): element;
			case TNullable(inner): spanElement(inner);
			default: null;
		};

	/** The call of the intrinsic instance method `member` on `receiver`, expanded. */
	function typeIntrinsicMember(member:String, receiver:TypedExpression, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		if (member == StdlibNames.SPAN_GET)
			return typeSpanGet(receiver, arguments, span, scope);
		if (member == StdlibNames.RPC_SERVE || member == StdlibNames.RPC_OF) {
			// The service interface is the call's type argument: `connection.serve<Greeter>(implementation)`.
			var operation = compiler.core.QualifiedName.last(member), written:Map<String, CompilerType> = [];
			bindTypeArguments(operation, ["Service"], written, span);
			return RpcServiceTyping.typeCall(session, bodyTyper, receiver, member, operation, written.get("Service"),
				arguments, span, scope);
		}
		throw new InternalError('Intrinsic method "$member" has no expansion');
	}

	/**
	 * `Span.get` on `receiver`, a span or a subclass of one. A span of a type parameter reads as its representation's
	 * layout says: the elaboration pass makes the read (`spanElementOperation`).
	 */
	function typeSpanGet(receiver:TypedExpression, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope):TypedExpression {
		var element = spanElement(receiver.type);
		if (element == null)
			throw new InternalError("Span.get on a value that is no Span");
		if (arguments.length != 1)
			fail(DiagnosticCode.CALL_FORM, 'Span.get expects 1 argument, got ${arguments.length}', span);
		var index = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, TInt), TInt, "span index",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if (TypeRepresentation.mentionsTypeParameter(element))
			return new TypedExpression(TParameterOperation(SpanElement, [receiver, index]), element, span);
		return spanElementOperation([receiver, index], span);
	}

	/** `Span.get` of `arguments[0]` at index `arguments[1]`, with its element's layout. */
	public function spanElementOperation(arguments:Array<TypedExpression>, span:SourceSpan):TypedExpression {
		var element = spanElement(arguments[0].type);
		if (element == null)
			throw new InternalError("A span read on a value that is no Span");
		if (NativeLayout.isNativeValue(element) || flatValueRecordName(element) != null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "A Span reads scalar elements only", span);
		var layout = nativeMemoryLayout(element, span);
		return new TypedExpression(TCall("$span.element", [
			arguments[0],
			arguments[1],
			new TypedExpression(TIntLiteral(layout.size), TInt, span),
			new TypedExpression(TBoolLiteral(layout.signed), TBool, span)
		]), element, span);
	}

	/** `Hashing.hash` of `value`, with the helper its type asks for. */
	/** How `left` and `right`, of one `Comparable` type, are ordered, by the helper their type asks for (`CompareGenerator`). */
	public function compareCall(left:TypedExpression, right:TypedExpression, span:SourceSpan):TypedExpression {
		var helper = CompareGenerator.requestName(session, left.type, session.currentContext.name, span);
		return new TypedExpression(TCall(helper, [left, right]), TInt, span);
	}

	public function hashCall(value:TypedExpression, span:SourceSpan):TypedExpression {
		var helper = HashGenerator.requestName(session, value.type, session.currentContext.name, span);
		return new TypedExpression(TCall(helper, [value]), TInt, span);
	}

	/**
	 * `left` compared with `right`, already converted to `left`'s type, by the equality intrinsic `name` (`Equality.equals`,
	 * `Equality.sameForChange` or `Hashing.keyEquals`), with the helper their type asks for.
	 */
	public function equalityCall(name:String, left:TypedExpression, right:TypedExpression,
			span:SourceSpan):TypedExpression {
		var mapKeyEquality = StdlibNames.names(name, StdlibNames.HASHING_KEY_EQUALS);
		if ((StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE)) && (switch left.type {
			case TTypeParameter(_, _) | TDynamic: true;
			default: false;
		}))
			return new TypedExpression(TCall("$reactive.changeEquals", [left, right]), TBool, span);
		if (mapKeyEquality && !DeclaredConformance.supportsHash(session, left.type))
			fail(DiagnosticCode.CONFORMANCE,
				DeclaredConformance.capabilityError(session, left.type, StdlibNames.HASHABLE), span);
		if ((mapKeyEquality || StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE))
			&& isFloatingMapKey(left.type))
			return new TypedExpression(TCall("$map.floatKeyEquals", [left, right]), TBool, span);
		if ((switch (left.type) {
			case TDynamic: true;
			default: false;
		}))
			return new TypedExpression(TCall("__dynamic_equal", [
				left,
				bodyTyper.coerce(right, TDynamic, "dynamic equality operand", DiagnosticCode.ASSIGNMENT_OR_BINDING)
			]), TBool, span);
		var explicitEquality = StdlibNames.names(name, StdlibNames.EQUALITY_EQUALS);
		if (explicitEquality && !DeclaredConformance.supportsEquality(session, left.type))
			fail(DiagnosticCode.CONFORMANCE,
				DeclaredConformance.capabilityError(session, left.type, StdlibNames.EQUATABLE),
				span);
		if (explicitEquality) {
			// A plain abstract compares as its representation, as its == does.
			var leftValue = DeclaredConformance.abstractEqualityOperand(session, left),
				rightValue = DeclaredConformance.abstractEqualityOperand(session, right);
			if (leftValue != null && rightValue != null) {
				left = leftValue;
				right = rightValue;
			}
		}
		if (!explicitEquality && !mapKeyEquality && DeclaredConformance.usesIdentityEquality(left.type))
			return new TypedExpression(TEqual(left, right), TBool, span);
		var structType = switch left.type {
			case TNullable(element) if (session.relations.isStruct(element)): element;
			default: left.type;
		};
		var typeParameter = switch left.type {
			case TTypeParameter(_, _): true;
			default: false;
		};
		if (session.relations.isStruct(structType) && !DeclaredConformance.supportsEquality(session, structType))
			fail(DiagnosticCode.CONFORMANCE,
				'Struct "${compiler.semantic.SemanticSignature.display(structType)}" does not conform to Equatable',
				span);
		var enumType = switch left.type {
			case TInstance(NominalKind.Enum, _, _): true;
			case TNullable(TInstance(NominalKind.Enum, _, _)): true;
			default: false;
		};
		if (enumType) {
			if (!DeclaredConformance.supportsEquality(session, left.type))
				fail(DiagnosticCode.CONFORMANCE,
					'Enum "${compiler.semantic.SemanticSignature.display(left.type)}" does not conform to Equatable',
					span);
			var helper = EnumEqualityGenerator.requestName(session, left.type, session.currentContext.name, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		if (DeclaredConformance.usesEquality(session, left.type) && !typeParameter) {
			var helper = ValueEqualityGenerator.requestName(session, left.type, session.currentContext.name, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		return new TypedExpression(TEqual(left, right), TBool, span);
	}

	public function typeClosureCall(callee:AstExpression, arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			callableName:Null<String> = null,
			invalidateAllExpressions:Bool = true, ?expectedType:CompilerType):TypedExpression {
		// A `try` expression is an immediately called lambda; where its value is discarded, its branches may differ in type.
		var discarded = (switch (expectedType) {
			case TVoid: true;
			default: false;
		}) && arguments.length == 0 && switch callee {
			case Lambda(lambdaArguments, _, _, _): lambdaArguments.length == 0;
			default: false;
		}, typedCallee = bodyTyper.typeExpression(callee, scope, discarded ? CompilerTypes.VOID_VOID_FUNCTION : null);
		// Where null safety checks, calling a nullable function value is its finding, as in Haxe; elsewhere it is no function.
		if (session.nullSafety.active() && typedCallee.type.match(TNullable(TFunction(_, _, _)))) {
			session.nullSafety.checkCallee(typedCallee);
			typedCallee = BodyTyper.unwrapNullable(typedCallee);
		} else
			session.nullSafety.checkCallee(typedCallee);
		var functionType = switch typedCallee.type {
			case TFunction(parameters, result, flags): {arguments: parameters, result: result, flags: flags};
			default: null;
		};
		if ((switch (typedCallee.type) {
			case TDynamic: true;
			default: false;
		})) {
			var typedArguments = [
				for (argument in arguments)
					bodyTyper.coerce(bodyTyper.typeExpression(argument, scope, TDynamic), TDynamic,
					"argument to dynamic function")
			];
			session.invalidateUnknownCall(scope);
			return new TypedExpression(TClosureCall(typedCallee, typedArguments), TDynamic, span);
		}
		if (functionType == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, callableName == null
				? "Cannot call non-function expression" : 'Cannot call non-function "$callableName"', span);
		var calleeLocal = callableName == null ? null : bodyTyper.localAt(callee, scope),
			calleeFunction = calleeLocal == null ? null : calleeLocal.localFunction,
			typedArguments = functionValueArguments(arguments, functionType.arguments, functionType.flags,
				calleeFunction == null ? null : calleeFunction.arguments, scope, span,
				callableName == null ? "Function expression" : 'Function value "$callableName"',
				callableName == null ? "function expression" : callableName);
		invalidateClosureWrites(callee, callableName, scope);
		if (invalidateAllExpressions)
			scope.invalidateAllExpressions();
		return new TypedExpression(TClosureCall(typedCallee, typedArguments), functionType.result, span);
	}

	public function instantiateLocalValue(local:LocalGenericFunction, value:TypedExpression,
			expected:Null<CompilerType>):TypedExpression {
		if (local.signature.isInline == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot create closure on inline closure", value.span);
		var substitutions = local.enclosing.copy();
		if (expected != null)
			genericInstantiation.inferFromType(local.semantic, expected, local.parameters, substitutions, value.span);
		var type = localInstantiation(local, substitutions, value.span);
		return local.value(session, value, substitutions, type);
	}

	function localInstantiation(local:LocalGenericFunction, substitutions:Map<String, CompilerType>,
			span:SourceSpan):CompilerType {
		genericInstantiation.settleNullArguments(substitutions);
		for (parameter in local.parameters)
			if (!substitutions.exists(parameter))
				substitutions.set(parameter,
					LocalGenericFunction.variable(session, 'type parameter "$parameter"', span));
		for (constraint in local.signature.typeConstraints ?? []) {
			var actual = requiredMapValue(substitutions, constraint.parameter),
				bound = session.declarations.resolve(constraint.type, constraint.span, substitutions);
			session.monomorphs.whenKnown(TFunction([actual], bound, []),
				() -> genericInstantiation.checkConstraint(constraint, substitutions, span));
		}
		return local.instantiate(substitutions, session.relations);
	}

	function typeLocalGenericCall(local:LocalGenericFunction, callee:TypedExpression,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expected:Null<CompilerType>):TypedExpression {
		var name = local.signature.name, preset = local.enclosing.copy(), declaration = local.signature.span;
		if (local.signature.isInline == true && span.file.origin == declaration.file.origin
			&& span.start >= declaration.start && span.end <= declaration.end)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Inline function cannot be recursive", declaration);
		var written = bindTypeArguments(name, local.parameters, preset, span);
		if (!written)
			switch local.semantic {
				case TFunction(_, result, _) if (expected != null && !expected.match(TVoid)):
					genericInstantiation.inferFromType(result, expected, local.parameters, preset, span);
				default:
			}
		var declared = local.signature.arguments,
			count = declared.length,
			rest = count > 0 && RestArguments.isRest(declared[count - 1].type),
			required = FunctionTypes.requiredCount(FunctionTypes.ofArguments(declared), rest ? count - 1 : count);
		if (arguments.length < required || arguments.length > count && !rest)
			fail(DiagnosticCode.CALL_FORM, 'Incorrect number of arguments to "$name"', span);
		var prepared = typeGenericCallArguments(local.signature, arguments, scope, span, null, preset, written),
			type = localInstantiation(local, prepared.substitutions, span);
		return switch type {
			case TFunction(parameters, result, _):
				var typed = coerceArguments(prepared.arguments, parameters, name),
					variant = local.value(session, callee, prepared.substitutions, type);
				for (index in typed.length...parameters.length)
					typed.push(bodyTyper.coerceArgument(new TypedExpression(TNullLiteral, TNull, span),
						parameters[index], name, index + 1));
				invalidateClosureWrites(Variable(name, span), name, scope);
				scope.invalidateAllExpressions();
				new TypedExpression(TClosureCall(variant, typed), result, span);
			default:
				throw new InternalError("Generic local without a function type");
		};
	}

	/** A call of the local inline function `local`: its body, where the call is (`LocalInlineFunctions.call`). */
	function typeInlineCall(name:String, local:compiler.types.analysis.Scope.LocalFunction,
			arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var declared = local.span;
		if (declared != null && declared.file.origin == span.file.origin && span.start >= declared.start
			&& span.end <= declared.end)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Inline function cannot be recursive", declared);
		if (arguments.length != local.arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Function value "$name" expects ${local.arguments.length} arguments, got ${arguments.length}',
				span);
		return bodyTyper.typeExpression(compiler.types.analysis.LocalInlineFunctions.call(local.arguments, local.body,
			local.result, arguments, span), scope, expectedType);
	}

	/**
	 * A call's arguments typed against a function value's parameters, its rest arguments packed. A call may omit the
	 * arguments the function type flags optional, as in Haxe: an omitted one is passed as null, and the function that runs
	 * replaces it with its own default. A local function whose declared type takes the value itself (`function add(extra:Int
	 * = 2):Int`) is called with its default.
	 */
	function functionValueArguments(arguments:Array<AstExpression>, parameters:Array<CompilerType>,
			flags:Array<Int>,
			localParameters:Null<Array<AstArgument>>, scope:Scope, span:SourceSpan, callee:String,
			coercionName:String):Array<TypedExpression> {
		var restIndex = parameters.length - 1;
		arguments = restIndex >= 0
			&& RestArguments.isRestValue(parameters[restIndex]) ? RestArguments.packAt(restIndex, arguments,
			span) : RestArguments.packAt(-1, arguments, span);
		if (localParameters != null && localParameters.length != parameters.length)
			localParameters = null;
		var required = FunctionTypes.requiredCount(flags, parameters.length);
		if (localParameters != null)
			while (required > 0 && AstPredicates.isOptionalArgument(localParameters[required - 1]))
				required--;
		if (arguments.length < required || arguments.length > parameters.length)
			fail(DiagnosticCode.CALL_FORM, '$callee expects ${parameters.length} arguments, got ${arguments.length}',
				span);
		var typed = [
			for (index in 0...arguments.length)
				bodyTyper.typeExpression(arguments[index], scope, parameters[index])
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

	function invalidateClosureWrites(callee:AstExpression, callableName:Null<String>, scope:Scope):Void {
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

	function callDynamicMethod(callee:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope, ?method:AstFunction, ?expectedType:CompilerType,
			?ownerSubstitutions:Map<String, CompilerType>):TypedExpression {
		if (method != null && BodyTyper.functionTypeParameters(method).length > 0) {
			var preset:Map<String, CompilerType> = ownerSubstitutions == null ? [] : copyMap(ownerSubstitutions),
				parameters = BodyTyper.functionTypeParameters(method),
				arity = method.arguments.length,
				rest = arity > 0 && RestArguments.isRest(method.arguments[arity - 1].type),
				required = FunctionTypes.requiredCount(FunctionTypes.ofArguments(method.arguments),
					rest ? arity - 1 : arity);
			if (arguments.length < required || arguments.length > arity && !rest)
				fail(DiagnosticCode.CALL_FORM, 'Wrong number of arguments to "$name"', span);
			for (parameter in parameters)
				preset.remove(parameter);
			var written = bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = typeGenericCallArguments(method, arguments, scope, span, null, preset, written);
			for (parameter in parameters)
				if (!prepared.substitutions.exists(parameter))
					prepared.substitutions.set(parameter, TDynamic);
			genericInstantiation.validateConstraints(method, prepared.substitutions, span);
			var semantic = DynamicMethods.functionType(session, method, prepared.substitutions);
			return switch [callee.type, semantic] {
				case [TFunction(physicalArguments, physicalResult, _), TFunction(semanticArguments, semanticResult, _)]:
					var supplied = prepared.arguments;
					for (_ in supplied.length...semanticArguments.length)
						supplied.push(new TypedExpression(TNullLiteral, TNull, span));
					var typed = coerceArguments(supplied, semanticArguments, name);
					session.invalidateUnknownCall(scope);
					return session.representation.boundaryCast(new TypedExpression(TClosureCall(callee, [
						for (index in 0...typed.length) session.representation.boundaryCast(typed[index],
							physicalArguments[index])
					]), physicalResult, span), semanticResult);
				default: throw new InternalError("Dynamic method without a function type");
			};
		}
		return switch callee.type {
			case TFunction(parameters, result, flags):
				var typed = functionValueArguments(arguments, parameters, flags, null, scope, span,
					'Function field "$name"', name);
				session.invalidateUnknownCall(scope);
				new TypedExpression(TClosureCall(callee, typed), result, span);
			default: throw new InternalError("Dynamic method without a function type");
		};
	}

	public function resolveFunctionCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		name = session.staticReference(name);
		// A static method of a class or abstract by its qualified name (`C.m()`, or `m()` inside C); module functions have no info.
		var calledMethod = session.methodInfoOf(name);
		if (calledMethod != null)
			MemberAccess.method(session, calledMethod.owner, name.substr(name.lastIndexOf(".") + 1), span);
		var signature = session.signatures.get(name),
			hasSignature = signature != null;
		if (calledMethod == null && signature != null) {
			// A module-level function: written `internal`, it is called from its own package only.
			if (signature.visibility.isInternal())
				compiler.types.InternalAccess.require(session.declarations.sourcePackages, name, signature.span, span);
		}
		if (signature != null && signature.isDynamic == true) {
			if (BodyTyper.functionTypeParameters(signature).length == 0)
				return typeClosureCall(Variable(name, span, reference), arguments, span, scope, name);
			if (calledMethod == null)
				throw new InternalError("Dynamic method without a declaring type");
			var owner = DynamicMethods.staticOwner(session, calledMethod.owner),
				type = DynamicMethods.functionType(session, signature, DynamicMethods.eraseParameters(signature, [])),
				callee = new TypedExpression(TStaticField(owner, compiler.core.QualifiedName.last(name)), type, span);
			return callDynamicMethod(callee, name, arguments, span, scope, signature, expectedType);
		}
		if (signature != null && BodyTyper.functionTypeParameters(signature).length > 0) {
			var infoOwner:Null<String> = calledMethod == null ? null : calledMethod.owner,
				infoStatic = calledMethod == null ? true : calledMethod.isStatic;
			var preset:Map<String, CompilerType> = [];
			var parameters = BodyTyper.functionTypeParameters(signature),
				written = bindTypeArguments(name, parameters, preset, span);
			// As a method call does, a type parameter the arguments do not give is the expected result's.
			if (!written && expectedType != null && !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(signature.result, expectedType, parameters, preset, span);
			var prepared = typeGenericCallArguments(signature, arguments, scope, span, null, preset, written);
			if (signature.isExtern == true)
				return genericNativeCall(name, signature, prepared.arguments, prepared.substitutions, span, scope);
			return genericInstantiation.specialize(name, signature, prepared.arguments, span, scope, infoOwner,
				infoStatic, prepared.substitutions);
		}
		var expectedArguments:Array<CompilerType> = [],
			result:CompilerType = TVoid;
		if (signature != null) {
			expectedArguments = bodyTyper.argumentTypesOf(signature);
			result = bodyTyper.functionResultType(signature, signature.span);
		} else if (session.externals.exists(name)) {
			var external = requiredMapValue(session.externals, name);
			expectedArguments = external.arguments;
			result = external.result;
		} else {
			var dot = name.lastIndexOf(".");
			var leftOut = dot > 0 ? session.declarations.leftOutDeclaration(name.substr(0, dot),
				name.substr(dot + 1)) : null;
			if (leftOut != null)
				fail(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(leftOut), span);
			if (dot > 0 && isStaticOwner(name.substr(0, dot))) {
				var extension = typeNameExtensionCall(name.substr(0, dot), name.substr(dot + 1), arguments, span, scope,
					expectedType);
				if (extension != null)
					return extension;
				throw missingStatic(name.substr(0, dot), name.substr(dot + 1), span);
			}
			if (dot > 0 && compiler.runtime.BuiltinMethods.isType(name.substr(0, dot)))
				throw missingBuiltinStatic(name.substr(0, dot), name.substr(dot + 1), span);
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedFunction, name, span));
		}
		// trace takes any value and any further values, as Haxe's `trace(v:Dynamic, ...rest)` does (the rest become the position's
		// customParams), and prints a line in haxe.Log's form: "path/File.hx:12: v, p1, p2", each value as Std.string gives it and
		// the path relative to its source root. The newline matters beyond looks: hosts that print by line (a browser console)
		// would otherwise hold it back.
		var traced = name == "trace" && !hasSignature;
		if (traced && arguments.length == 0)
			fail(DiagnosticCode.CALL_FORM, 'Function "trace" expects at least 1 argument, got 0', span);
		if (!traced && !hasSignature && arguments.length != expectedArguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${expectedArguments.length} arguments, got ${arguments.length}',
				span);
		// The prelude's print and println take any value, converted as interpolation converts it (`'$value'`), and println ends
		// the line, which a host that prints by line needs to show it at once.
		var printed = (name == "print" || name == "println") && !hasSignature;
		var typed = traced ? [traceLine(arguments, scope, span)] : printed ? [printedText(name, arguments[0], scope,
			span)] : signature != null ? typeDeclaredCallArguments(arguments, signature, scope, name,
			span) : typeCallArguments(arguments, expectedArguments, scope, name, span);
		session.invalidateCallEffects(name, scope);
		return namedCall(name, typed, result, span);
	}

	/**
	 * The call of the function `name` with `typed`, of type `result`: a C native's own call when it is one, and one that does not
	 * return when the function never does.
	 */
	function namedCall(name:String, typed:Array<TypedExpression>, result:CompilerType,
			span:SourceSpan):TypedExpression {
		var call = new TypedExpression(session.isCNativeFunction(name) ? TCNativeCall(name, typed) : TCall(name,
			typed), result, span);
		return session.isNoReturnCall(name) ? new TypedExpression(TNoReturn(call), TNever, call.span) : call;
	}

	/**
	 * A call of a generic extern function: the native has one signature, its type parameters erased (`ExternTyper`), so the
	 * call passes its arguments as that signature takes them and reads the result back as the type the call instantiates. The
	 * conversions are the compiler's, not the program's: a value read back is one the program gave the native as that type.
	 */
	function genericNativeCall(name:String, signature:AstFunction, arguments:Array<TypedExpression>,
			substitutions:Map<String, CompilerType>, span:SourceSpan, scope:Scope):TypedExpression {
		var expected = genericInstantiation.instantiate(name, signature, arguments, span, scope, substitutions),
			erased = DynamicMethods.eraseParameters(signature, []),
			native = bodyTyper.argumentTypesOf(signature, erased),
			typed = [
				for (index in 0...arguments.length)
					bodyTyper.coerceArgument(bodyTyper.coerceArgument(arguments[index], expected[index], name,
					index + 1),
					native[index], name, index + 1)
			],
			call = namedCall(name, typed, session.representation.semanticType(signature.result, span, erased), span);
		session.invalidateCallEffects(name, scope);
		return call.type == TNever ? call : session.representation.boundaryCast(call,
			session.representation.semanticType(signature.result, span, substitutions));
	}

	/** The text `print(value)` or `println(value)` writes: `value` converted as interpolation converts it, with a newline for println. */
	function printedText(name:String, value:AstExpression, scope:Scope, span:SourceSpan):TypedExpression {
		var text = StringConversion.convert(session, bodyTyper.typeExpression(value, scope, TDynamic), bodyTyper,
			scope);
		return name == "println"
			? new TypedExpression(TAdd(text, new TypedExpression(TStringLiteral("\n"), TString, span)), TString, span)
			: text;
	}

	/** The line `trace(v, p1, ...)` prints: its location, then each value converted as Std.string converts it, joined by ", ". */
	function traceLine(arguments:Array<AstExpression>, scope:Scope, span:SourceSpan):TypedExpression {
		function text(value:String):TypedExpression
			return new TypedExpression(TStringLiteral(value), TString, span);
		function join(left:TypedExpression, right:TypedExpression):TypedExpression
			return new TypedExpression(TAdd(left, right), TString, span);
		var line = text(span.file.path + ":" + span.file.lineAt(span.start) + ": ");
		for (index in 0...arguments.length) {
			if (index > 0)
				line = join(line, text(", "));
			line = join(line, StringConversion.convert(session,
				bodyTyper.typeExpression(arguments[index], scope, TDynamic), bodyTyper, scope));
		}
		return join(line, text("\n"));
	}

	public function resolveImplicitMethodCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope,
			expectedType:Null<CompilerType>):Null<TypedExpression> {
		var owner = session.currentContext.lexicalOwner;
		if (name.indexOf(".") >= 0 || owner == null)
			return null;
		// An abstract's own instance method called without a receiver is a call on `this`, whose type
		// arguments are the method's: they are not inferred again from the call's arguments.
		var abstractDeclaration = session.declarations.abstracts.get(owner);
		if (abstractDeclaration != null && scope.receiverType() != null)
			for (candidate in abstractDeclaration.methods)
				if (candidate.name == name && !candidate.isStatic && candidate.name != "new")
					return typeAbstractMethodCall(session.representation
						.boundaryCast(typeExpressionValue(Variable("this", span), scope),
						scope.receiverType()), name, arguments, span,
						scope);
		// So is an enum's own instance method, where `this` is the value; its static method needs no receiver.
		var enumMethod = declaredEnumMethod(owner, name);
		if (enumMethod != null && enumMethod.isStatic)
			return typeEnumStaticCall(owner, enumMethod, arguments, span, scope, expectedType);
		if (enumMethod != null && scope.receiverType() != null)
			return typeMethodCall(typeExpressionValue(Variable("this", span), scope), name, arguments, span, scope,
				expectedType);
		var methodInfo = findMethod(owner, name);
		if (methodInfo == null)
			return null;
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		// An intrinsic instance method (`Span.get`) is expanded where the receiver is typed: the call is on `this`.
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments, span, scope);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner)) {
			if (methodInfo.isStatic)
				return resolveFunctionCall(methodKey, arguments, span, reference, scope, expectedType);
			return typeMethodCall(bodyTyper.implicitReceiver(span, scope), name, arguments, span, scope, expectedType);
		}
		if (BodyTyper.functionTypeParameters(method).length > 0) {
			var receiver:Null<TypedExpression> = null;
			if (!methodInfo.isStatic) {
				if (scope.receiverType() == null)
					fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object',
						span);
				receiver = typeExpressionValue(Variable("this", span), scope);
			}
			// As through an explicit `this`: the owner's parameters are the receiver's.
			var preset:Map<String, CompilerType> = receiver == null
				? [] : copyMap(session.representation.nominalSubstitutions(projectNominal(receiver.type,
				methodInfo.owner))),
				parameters = BodyTyper.functionTypeParameters(method);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = bindTypeArguments(method.name, parameters, preset, span);
			if (!written && expectedType != null
				&& !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, preset, span);
			var prepared = typeGenericCallArguments(method, arguments, scope, span, null, preset, written);
			return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope, methodInfo.owner,
				methodInfo.isStatic,
				prepared.substitutions, receiver);
		}

		if (methodInfo.isStatic) {
			var typed = typeDeclaredCallArguments(arguments, method, scope, methodKey, span);
			return applyCallEffect(new TypedExpression(TCall(methodKey, typed),
				bodyTyper.functionResultType(method, method.span),
				span), methodKey, scope);
		}
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Instance method "$methodKey" requires an object', span);
		var receiver = typeExpressionValue(Variable("this", span), scope),
			methodOwnerType = projectNominal(receiver.type, methodInfo.owner),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType),
			semanticArguments = typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
				substitutions, method.isExtern != true),
			physicalArguments = session.representation.adaptMethodArguments(methodOwnerType, methodInfo.owner, method,
				semanticArguments, method.isExtern != true),
			methodResult = session.representation.resolveMethodResult(methodOwnerType, methodInfo.owner, method),
			call = new TypedExpression(TMethodCall(receiver, methodKey, physicalArguments), methodResult.physical,
				span);
		return applyCallEffect(session.representation.memberResultBoundary(call, methodResult, methodOwnerType,
			methodInfo.owner, method), methodKey, scope);
	}

	public function typeNamedCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var rawOwnerEnd = name.lastIndexOf(".");
		if (rawOwnerEnd > 0) {
			var written = name.substring(0, rawOwnerEnd),
				abstractName = session.enumAbstractName(written),
				owner = abstractName == null ? written : abstractName,
				member = name.substring(rawOwnerEnd + 1),
				declaration = abstractName == null ? null : session.enumAbstractDecls.get(abstractName);
			if (declaration != null && declaresMethod(declaration, member, true))
				declaration = null;
			if (declaration != null && FlagsGenerator.conforms(session, declaration)
				&& FlagsGenerator.isMember(member, true)) {
				var info = FlagsGenerator.signature(owner, member, FlagsGenerator.storage(bodyTyper, declaration)),
					typed = typeCallArguments(arguments, info.arguments, scope, name, span);
				return new TypedExpression(TCall(FlagsGenerator.request(session, owner, member, span), typed),
					info.result, span);
			}
		}

		if (rawOwnerEnd > 0 && name.substring(rawOwnerEnd + 1) == "fromRaw") {
			var rawOwner = session.enumAbstractName(name.substring(0, rawOwnerEnd)),
				declaration = rawOwner == null ? null : session.enumAbstractDecls.get(rawOwner);
			if (declaration != null && !declaresMethod(declaration, "fromRaw", true)
				&& RawEnumGenerator.conforms(session, declaration)) {
				if (arguments.length != 1)
					fail(DiagnosticCode.CALL_FORM, "fromRaw expects one argument", span);
				var raw = bodyTyper.lowerType(declaration.underlying, declaration.span),
					argument = bodyTyper.coerce(bodyTyper.typeExpression(arguments[0], scope, raw), raw,
						"fromRaw argument");
				return new TypedExpression(TCall(RawEnumGenerator.request(session, rawOwner, "fromRaw", span),
					[argument]),
					TNullable(TAbstract(DeclarationId.of(rawOwner), [], raw)), span);
			}
		}
		if (StringTools.startsWith(name, "super.") && name.indexOf(".", 6) < 0)
			return typeSuperMethodCall(name.substring(6), arguments, span, scope);
		// A canonical module function is only the fallback for a bare source call; members still win.
		var sourceName = AstReference.bareName(reference);
		if (sourceName != null && sourceName.indexOf(".") < 0 && sourceName != name) {
			var fieldCall = typeImplicitFunctionFieldCall(sourceName, arguments, span, reference, scope);
			if (fieldCall != null)
				return fieldCall;
			var methodCall = resolveImplicitMethodCall(sourceName, arguments, span, reference, scope, expectedType);
			if (methodCall != null)
				return methodCall;
		}
		var calleeLocal = bodyTyper.localAt(Variable(name, span, reference), scope);
		if (calleeLocal != null) {
			// A local function runs a known body, so a call through it only clears facts when that body might.
			var local = calleeLocal.localFunction;
			if (local != null && local.generic != null) {
				var callee = bodyTyper.typeVariableExpression(name, span, reference, scope, null, calleeLocal, true);
				return typeLocalGenericCall(local.generic, callee, arguments, span, scope, expectedType);
			}
			if (local != null && local.isInline == true)
				return typeInlineCall(name, local, arguments, span, scope, expectedType);
			return typeClosureCall(Variable(name, span, reference), arguments, span, scope, name,
				local == null || !session.localFunctionIsPure(local,
				session.currentContext.lexicalOwner));
		}
		if (name.indexOf(".") < 0) {
			var fieldCall = typeImplicitFunctionFieldCall(name, arguments, span, reference, scope);
			if (fieldCall != null)
				return fieldCall;
			var methodCall = resolveImplicitMethodCall(name, arguments, span, reference, scope, expectedType);
			if (methodCall != null)
				return methodCall;
		}
		var receiverName:Null<String> = null,
			receiver:Null<TypedExpression> = null,
			methodName:Null<String> = null,
			lastDot = name.lastIndexOf(".");
		if (lastDot >= 0) {
			methodName = name.substring(lastDot + 1);
			// A declared function needs no receiver: its path is split only when it may name one.
			if (!session.signatures.exists(name)) {
				// A value in scope wins; otherwise the longest dotted prefix that
				// names a type is the receiver, so "pkg.Type.FIELD.method()"
				// types FIELD as a static member of pkg.Type.
				var source = reference == null || reference.written == null ? name : reference.written,
					firstDot = source.indexOf("."),
					path = name,
					firstMember = 1;
				receiverName = firstDot < 0 ? source : source.substring(0, firstDot);
				receiver = bodyTyper.resolveReceiver(receiverName, span, reference, scope);
				// A type is no value: the resolved name's longest type prefix names the receiver, which can be a sub-type of the
				// module the first part names (`Lib.Helper.no()`).
				if (receiver != null && receiver.expression.match(TClassRef(_)))
					receiver = null;
				if (receiver != null)
					path = source;
				// The first `prefixLength` parts of `name` end at `cut`, the dot after them.
				var prefixLength = dots(name), cut = lastDot;
				while (receiver == null && prefixLength >= 1) {
					var prefix = name.substring(0, cut);
					if (session.declarations.isPlaceholderAlias(prefix)) {
						receiverName = prefix;
						receiver = new TypedExpression(TNullLiteral, TDynamic,
							BodyTyper.referencePrefixSpan(prefix, span));
						firstMember = prefixLength;
					} else {
						var referenced = typeReference(prefix);
						if (referenced != null) {
							receiverName = prefix;
							receiver = TypeValues.classReference(referenced, span);
							firstMember = prefixLength;
						}
					}
					prefixLength--;
					cut = name.lastIndexOf(".", cut - 1);
				}
				// Members between the receiver and the method: the path is split only when there are any.
				if (receiver != null && firstMember < dots(path)) {
					var parts = splitPath(path);
					for (index in firstMember...parts.length - 1)
						receiver = bodyTyper.typedMemberWithFlow(receiver, parts[index],
							BodyTyper.referencePrefixSpan(parts.slice(0, index + 1).join("."), span), scope);
				}
			}
		}
		var declaredReceiver = receiver;
		if (receiver != null)
			receiver = bodyTyper.methodReceiver(receiver);
		var expectedEnumName = enumName(expectedType);
		var enumCase = expectedEnumName != null && reference != null
			&& reference.isBare ? enumCaseInfoOf(expectedEnumName,
			name.indexOf(".") < 0 ? name : compiler.core.QualifiedName.last(name)) : null;
		if (enumCase == null) {
			enumCase = enumCaseInfo(name);
			if (enumCase == null && expectedEnumName != null && name.indexOf(".") < 0)
				enumCase = enumCaseInfoOf(expectedEnumName, name);
			if (enumCase == null && name.indexOf(".") < 0)
				enumCase = uniqueEnumCaseInfo(name, arguments.length, span);
		}
		if (enumCase != null)
			return typeEnumConstructor(name, arguments, expectedType, enumCase, span, scope);
		if (receiver != null && methodName != null) {
			if (isEnumMatch(receiver, methodName, arguments))
				return typeEnumMatch(Variable(name.substring(0, name.lastIndexOf(".")), span, reference), arguments[0],
					span,
					scope);
			return typeMethodCall(receiver, methodName, arguments, span, scope, expectedType, false, false,
				declaredReceiver == receiver ? null : declaredReceiver);
		}
		// Nothing else names the receiver: a constructor without arguments can ("Color.Red.getIndex()", "Red.getIndex()"), and
		// so can an enum abstract value ("Color.Blue.label()", "Blue.label()").
		if (methodName != null && !session.signatures.exists(name)) {
			var prefix = name.substring(0, name.lastIndexOf(".")),
				constructor = enumCaseInfo(prefix);
			if (constructor == null && prefix.indexOf(".") < 0)
				constructor = uniqueEnumCaseInfo(prefix, 0, span);
			if (constructor != null && constructor.params.length == 0) {
				var value = typeEnumConstructor(prefix, [], null, constructor, span, scope);
				if (isEnumMatch(value, methodName, arguments))
					return typeEnumMatch(Variable(prefix, span, reference), arguments[0], span, scope);
				return typeMethodCall(value, methodName, arguments, span, scope, expectedType, false, false);
			}
			var abstractValue = bodyTyper.enumAbstractValueReference(prefix,
				BodyTyper.referencePrefixSpan(prefix, span));
			if (abstractValue != null)
				return typeMethodCall(abstractValue, methodName, arguments, span, scope, expectedType, false, false);
		}
		if (lastDot > 0) {
			var enumOwner = enumTypeNamed(name.substring(0, lastDot)),
				enumMethod = enumOwner == null ? null : declaredEnumMethod(enumOwner, name.substring(lastDot + 1));
			if (enumMethod != null && enumMethod.isStatic)
				return typeEnumStaticCall(enumOwner, enumMethod, arguments, span, scope, expectedType);
		}
		var method = session.signatures.get(name);
		if (method != null && method.isStatic) {
			var generated = typeWireCall(name, method, arguments, span, scope, expectedType);
			if (generated != null)
				return generated;
		}
		return resolveFunctionCall(name, arguments, span, reference, scope, expectedType);
	}

	/**
	 * The method `name` the enum `owner` declares, or null when it is no enum or declares none: a read of that method's
	 * signature, so code that names it is typed again when it is added, removed or changed, and only then.
	 */
	function declaredEnumMethod(owner:String, name:String):Null<AstFunction> {
		var declaration = session.enumDecls.header(owner);
		if (declaration == null)
			return null;
		session.readMember(FactAspect.Signature, owner, name);
		if (declaration.methods == null)
			return null;
		for (candidate in declaration.methods)
			if (candidate.name == name)
				return candidate;
		return null;
	}

	/** The enum a written type name denotes, or null. */
	function enumTypeNamed(written:String):Null<String> {
		if (session.enumDecls.exists(written))
			return written;
		var referenced = typeReference(written);
		return referenced != null && session.enumDecls.exists(referenced) ? referenced : null;
	}

	/** A call of the enum `owner`'s static `method`: a helper function over the arguments alone. */
	function typeEnumStaticCall(owner:String, method:AstFunction, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		MemberAccess.enumMethod(session, owner, method, span);
		return typeEnumMethodCall(CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(owner)), method, null,
			arguments, [],
			owner + "." + method.name, span, scope, expectedType);
	}

	/**
	 * A call of `method`, which the enum `type` declares, under the enum's `substitutions`: a helper function that takes
	 * `receiver` first when the method is an instance one. A method with type parameters of its own infers them from its
	 * arguments and expected result, as a generic class method does, and its helper is typed once per those arguments.
	 */
	function typeEnumMethodCall(type:CompilerType, method:AstFunction, receiver:Null<TypedExpression>,
			arguments:Array<AstExpression>, substitutions:Map<String, CompilerType>, displayName:String,
			span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var parameters = BodyTyper.functionTypeParameters(method),
			typeArguments:Array<CompilerType> = [],
			typed:Array<TypedExpression>;
		if (parameters.length == 0)
			typed = typeDeclaredCallArguments(arguments, method, scope, displayName, span, substitutions);
		else {
			substitutions = copyMap(substitutions);
			// A Void expectation is a statement whose result is discarded, not a result of type Void.
			var written = bindTypeArguments(method.name, parameters, substitutions, span);
			if (!written && expectedType != null
				&& !sameType(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, substitutions, span);
			var prepared = typeGenericCallArguments(method, arguments, scope, span, null, substitutions, written),
				written = prepared.arguments.length;
			substitutions = prepared.substitutions;
			var expected = genericInstantiation.instantiate(displayName, method, prepared.arguments, span, scope,
				substitutions);
			// The omitted arguments' defaults come coerced already.
			typed = [
				for (index in 0...prepared.arguments.length)
					index < written ? bodyTyper.coerceArgument(prepared.arguments[index], expected[index], displayName,
					index + 1) : prepared.arguments[index]
			];
			typeArguments = [for (parameter in parameters) requiredMapValue(substitutions, parameter)];
		}
		// The instance is named for the types the body stands for, as its receiver's enum is (`TypingSession.helperType`).
		typeArguments = [for (argument in typeArguments) session.helperType(argument)];
		var result = session.declarations.types.resultType(method, substitutions),
			keyed = EnumConformanceMethods.request(session, type, method.name, session.currentContext.name, span,
				typeArguments);
		session.invalidateUnknownCall(scope);
		return new TypedExpression(TCall(EnumConformanceMethods.name(keyed, method.name, typeArguments),
			receiver == null ? typed : [receiver].concat(typed)), result, span);
	}

	function typeEnumConstructor(name:String, arguments:Array<AstExpression>, expectedType:Null<CompilerType>,
			enumCase:EnumConstructorInfo, span:SourceSpan,
			scope:Scope):TypedExpression {
		var instance = enumCase.aliasType ?? enumInstanceOf(enumCase, expectedType),
			typedArguments:Array<TypedExpression>;
		if (instance == null && enumCase.typeParameters.length == 0)
			instance = CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(enumCase.enumName));
		if (NamedArguments.any(arguments))
			arguments = NamedArguments.bind([
				for (parameter in enumCase.params)
					({
						name: parameter.name ?? "",
						type: parameter.type,
						span: parameter.span,
						optional: parameter.optional
					}:AstArgument)
			], arguments, 0, name);
		if (instance != null)
			arguments = VoidArguments.fill(arguments, [
				for (parameter in enumCase.params)
					enumParameterType(enumCase.typeParameters, parameter, instance)
			], EmptyExpression(span));
		var required = requiredEnumParameters(enumCase.params);
		if (arguments.length < required || arguments.length > enumCase.params.length)
			fail(DiagnosticCode.CALL_FORM,
				'Enum constructor "$name" expects $required to ${enumCase.params.length} arguments, got ${arguments.length}',
				span);
		if (instance == null) {
			// A generic enum's constructor infers its type parameters as a generic function call does, from its arguments
			// (`GenericInstantiation.constructedEnumType`).
			var parameters = enumCase.typeParameters;
			var declared:Array<AstArgument> = [];
			for (parameter in enumCase.params)
				declared.push({optional: false, name: parameter.name ?? "", type: parameter.type,
					span: parameter.span});
			var prepared = typeGenericArguments(parameters, declared, arguments, scope, span);
			typedArguments = prepared.arguments;
			instance = genericInstantiation.constructedEnumType(enumCase.enumName, parameters, prepared.substitutions,
				span);
		} else
			typedArguments = [
				for (index in 0...arguments.length)
					NamedArguments.isDefault(arguments[index]) ? new TypedExpression(TNullLiteral, TNull,
					span) : bodyTyper.typeExpression(arguments[index],
					scope, enumParameterType(enumCase.typeParameters, enumCase.params[index], instance))
			];
		var expected = [
			for (parameter in enumCase.params)
				enumParameterType(enumCase.typeParameters, parameter, instance)
		];
		while (typedArguments.length < expected.length)
			typedArguments.push(new TypedExpression(TNullLiteral, TNull, span));
		// As coerceArguments, with the parameters' names for the null-safety checker where it looks; an optional one may take null.
		var checked = session.nullSafety.active();
		typedArguments = [for (index in 0...typedArguments.length) {
			var parameter = enumCase.params[index];
			var use = checked && parameter != null
				&& !parameter.optional ? NullSafetyUse.ParameterOf(name, parameter.name ?? "") : Unchecked;
			bodyTyper.coerceArgument(typedArguments[index], expected[index], name, index + 1, use);
		}];
		// The constructed enum's storage is named after its type arguments, so a literal's structure among them closes here.
		var resultType:CompilerType = enumCase.aliasType ?? session.monomorphs.closeReached(instance);
		if (enumCase.aliasType == null && enumInstanceOf(enumCase, expectedType) != null)
			resultType = expectedType;
		for (index in 0...typedArguments.length)
			typedArguments[index] = session.representation.boundaryCast(typedArguments[index],
				session.representation.enumStorageType(enumCase.typeParameters, enumCase.params[index], resultType));
		return new TypedExpression(TEnumConstruct(enumCase.enumName, enumCase.index, typedArguments), resultType, span,
			false, null, null, enumCase.aliasName);
	}

	/**
	 * The instance of `enumCase`'s enum that `expectedType` names with every type argument (`Option<Int>`, also through `Null<>`
	 * or an abstract), whose arguments the constructor takes; null when it names none.
	 */
	static function enumInstanceOf(enumCase:EnumConstructorInfo, expectedType:Null<CompilerType>):Null<CompilerType> {
		var instance = enumInstance(expectedType);
		return switch instance {
			case TInstance(Enum, name, arguments) if (name.name == enumCase.enumName
				&& arguments.length == enumCase.typeParameters.length):
				instance;
			default: null;
		};
	}

	/**
	 * The index of the constructor without arguments that `owner.field` always holds: a static `final` field initialized
	 * with one (`static final DEFAULT = Mode.Fast;`, or a bare constructor of an enum in the same file), else -1.
	 */
	public function staticFinalConstructor(owner:String, field:String):Int {
		var classDecl = session.classDecls.get(owner);
		if (classDecl == null)
			return -1;
		for (candidate in classDecl.fields) {
			if (candidate.name != field || !candidate.isStatic || !candidate.isFinal)
				continue;
			var initializer = candidate.initializer;
			var path = initializer == null ? null : switch initializer {
				case Variable(name, _): name;
				case Member(Variable(owner, _), name, _): owner + "." + name;
				default: null;
			};
			if (path == null)
				return -1;
			var constructor = path.indexOf(".") < 0 ? uniqueEnumCaseInfo(path, 0, candidate.span) : enumCaseInfo(path);
			return constructor == null || constructor.params.length > 0 ? -1 : constructor.index;
		}
		return -1;
	}

	public function enumCaseInfo(name:String):Null<EnumConstructorInfo> {
		var separator = name.lastIndexOf(".");
		if (separator < 0)
			return null;
		var qualifier = name.substring(0, separator),
			qualifiedType = session.declarations.enumQualifierType(qualifier),
			resolvedEnumId = enumId(qualifiedType);
		if (resolvedEnumId == null || !session.enumDecls.existsById(resolvedEnumId.symbol))
			return null;
		return enumCaseInfoResolved(qualifier, qualifiedType, resolvedEnumId, name.substring(separator + 1));
	}

	/** The constructor `caseName` of the enum `qualifier` names, as `enumCaseInfo` finds `qualifier.caseName`. */
	function enumCaseInfoOf(qualifier:String, caseName:String):Null<EnumConstructorInfo> {
		var qualifiedType = session.declarations.enumQualifierType(qualifier),
			resolvedEnumId = enumId(qualifiedType);
		if (resolvedEnumId == null || !session.enumDecls.existsById(resolvedEnumId.symbol))
			return null;
		return enumCaseInfoResolved(qualifier, qualifiedType, resolvedEnumId, caseName);
	}

	function enumCaseInfoResolved(qualifier:String, qualifiedType:Null<CompilerType>, enumId:DeclarationId,
			caseName:String):Null<EnumConstructorInfo> {
		// A constructor named alone reads that constructor: its index and parameters, not the enum's other ones.
		var enumName = enumId.name;
		var declaration = session.enumConstructorDeclarationById(enumId, caseName);
		for (index in 0...declaration.cases.length)
			if (declaration.cases[index].name == caseName)
				return {
					aliasType: qualifier == enumName ? null : qualifiedType,
					aliasName: qualifier == enumName ? null : qualifier,
					enumName: enumName,
					index: index,
					params: declaration.cases[index].params,
					typeParameters: declaration.typeParameters
				};
		return null;
	}

	function uniqueEnumCaseInfo(name:String, argumentCount:Int, span:SourceSpan):Null<EnumConstructorInfo> {
		var found:Null<EnumConstructorInfo> = null;
		for (entry in session.enumsInFile(span.file.path)) {
			var declaration = entry.declaration;
			for (index in 0...declaration.cases.length) {
				var enumCase = declaration.cases[index];
				if (enumCase.name != name
					|| argumentCount < requiredEnumParameters(enumCase.params)
					|| argumentCount > enumCase.params.length)
					continue;
				if (found != null)
					return null;
				found = {
					enumName: entry.name,
					index: index,
					params: enumCase.params,
					typeParameters: declaration.typeParameters
				};
			}
		}
		return found;
	}

	function enumParameterType(typeParameters:Array<String>, parameter:AstEnumParameter,
			instance:Null<CompilerType>):CompilerType {
		return session.representation.enumParameterType(typeParameters, parameter, instance);
	}

	static function requiredEnumParameters(parameters:Array<AstEnumParameter>):Int {
		var minimum = 0;
		for (index in 0...parameters.length)
			if (!parameters[index].optional)
				minimum = index + 1;
		return minimum;
	}

	static function enumId(type:Null<CompilerType>):Null<DeclarationId>
		return switch enumInstance(type) {
			case TInstance(Enum, name, _): name;
			default: null;
		};

	static function enumName(type:Null<CompilerType>):Null<String>
		return switch enumInstance(type) {
			case TInstance(Enum, name, _): name.name;
			default: null;
		};

	static function enumInstance(type:Null<CompilerType>):Null<CompilerType>
		return switch type {
			case TInstance(Enum, _, _): type;
			case TNullable(inner), TAbstract(_, _, inner): enumInstance(inner);
			default: null;
		};

	static function splitPath(path:String):Array<String>
		return path.split(".");

	/** How many dots `path` has: one fewer than its parts. */
	static function dots(path:String):Int {
		var count = 0;
		for (index in 0...path.length)
			if (StringTools.fastCodeAt(path, index) == ".".code)
				count++;
		return count;
	}

	/** The type a qualified name denotes, when its static members can be accessed: the name itself, or the enum abstract a typedef names. */
	function isStaticOwner(name:String):Bool
		return session.classDecls.exists(name) || session.declarations.enums.exists(name)
			|| session.declarations.abstractDeclaration(name) != null
			|| session.declarations.leftOutDeclaration(name) != null;

	/** The type whose statics a type's name stands for, as Haxe spells it (`Class<Foo>`, `Enum<Color>`, `Abstract<Flag>`). */
	function staticOwner(name:String):String
		return session.declarations.abstractDeclaration(name) != null
			? 'Abstract<$name>' : session.declarations.enums.exists(name)
			? 'Enum<$name>' : 'Class<$name>';

	/**
	 * `Owner.name(arguments)` where the type `owner` has no static `name`: an extension of the type as a value (`Class<Owner>`,
	 * `Enum<Owner>`), as Haxe applies `using haxe.EnumTools` to `Color.getName()`; null when none applies. An abstract's name
	 * stands only for its statics, so it takes none.
	 */
	function typeNameExtensionCall(owner:String, name:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):Null<TypedExpression> {
		if (session.declarations.abstractDeclaration(owner) != null)
			return null;
		var value:Null<TypedExpression> = null;
		if (session.declarations.enums.exists(owner))
			value = TypeValues.enumReference(owner, span);
		else if (session.interfaceDecls.exists(owner))
			value = TypeValues.interfaceReference(owner, span);
		else if (session.classDecls.exists(owner))
			value = TypeValues.classReference(owner, span);
		return value == null ? null : typeStaticExtensionCall(value, value, name, arguments, span, scope,
			expectedType);
	}

	/** The error for a static member `owner` lacks: one `@:only` left out of this build names its targets. */
	/** The error for `owner.member`, where `owner` is a built-in type with no static `member`; it lists the ones it has. */
	public static function missingBuiltinStatic(owner:String, member:String, span:SourceSpan):CompileError {
		var statics = compiler.runtime.BuiltinMethods.staticsOf(owner) ?? [],
			diagnostic = new Diagnostic(DiagnosticCode.NAME_OR_MEMBER, '$owner has no static "$member"', span);
		diagnostic.notes.push(statics.length == 0
			? '$owner has no statics' : 'the statics of $owner are ${statics.join(", ")}');
		// Haxe's helpers (`Int64.make`) are its class's, in the compatibility package (ADR 0007 section 26).
		var compat = compiler.runtime.BuiltinMethods.compatOf(owner);
		if (compat != null)
			diagnostic.importCandidates.push(compat);
		return new CompileError(diagnostic);
	}

	function missingStatic(owner:String, name:String, span:SourceSpan):MissingMember {
		var leftOut = session.declarations.leftOutDeclaration(owner) ?? session.declarations.leftOutDeclaration(owner,
			name);
		return leftOut != null ? MissingMember.leftOut(leftOut, span) : MissingMember.field(staticOwner(owner), name,
			span);
	}

	/** The error for a member `receiver` lacks: a static one when the receiver is a class named as such. */
	function missingOn(receiver:TypedExpression, name:String, span:SourceSpan):MissingMember
		return switch receiver.expression {
			case TClassRef(owner): missingStatic(owner, name, span);
			default: missingMember(receiver.type, name, span);
		};

	/** The error for a member a value of `type` lacks: one `@:only` left out of this build names its targets. */
	function missingMember(type:CompilerType, name:String, span:SourceSpan):MissingMember {
		var leftOut = switch compiler.types.Monomorphs.follow(type) {
			case TInstance(_, owner, _),
				TAbstract(owner, _, _): session.declarations.leftOutDeclaration(owner.name, name);
			default: null;
		};
		return leftOut != null ? MissingMember.leftOut(leftOut,
			span) : MissingMember.field(MissingMember.haxeType(type), name,
			span);
	}

	function typeReference(name:String):Null<String> {
		if (session.classDecls.exists(name) || PlatformAbi.isType(name))
			return name;
		return session.enumAbstractName(name);
	}

	public function typeSuperCall(arguments:Array<AstExpression>, span:SourceSpan, scope:Scope):TypedExpression {
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.classDecls.exists(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "super() requires a base-class constructor", span);
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (argument in arguments)
				bodyTyper.typeExpression(argument, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TVoid, span);
		}
		var resolvedBase = switch baseInstance {
			case TInstance(_, name, _): name;
			default: DeclarationId.of("");
		},
			substitutions = session.representation.nominalSubstitutions(baseInstance),
			constructorName = resolvedBase.name + ".new",
			method = session.signatures.get(constructorName),
			hasConstructor = method != null,
			expected = hasConstructor ? null : PlatformAbi.constructorArguments(resolvedBase.name),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$resolvedBase" expects ${resolvedExpected.length} arguments, got ${arguments.length}',
				span);
		if (method != null)
			MemberAccess.methodDeclared(session, resolvedBase.name, "new", method, span);
		var semanticArguments = method != null ? typeDeclaredCallArguments(arguments,
			method, scope,
			constructorName, span, substitutions) : typeCallArguments(arguments, resolvedExpected, scope,
			constructorName, span),
			physicalArguments = session.representation.adaptConstructorArguments(baseInstance, resolvedBase.name,
				method,
				semanticArguments);
		return new TypedExpression(TSuperCall(resolvedBase.name, physicalArguments), TVoid, span);
	}

	/** `super.name(...)` calls the base-class body directly, bypassing virtual dispatch. */
	function typeSuperMethodCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope):TypedExpression {
		var owner = session.currentContext.lexicalOwner,
			baseType:Null<AstType> = null;
		if (owner != null && session.classDecls.exists(owner))
			baseType = session.classDecls.required(owner).base;
		if (baseType == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'super.$name() requires a base class', span);
		if (scope.receiverType() == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'super.$name() requires an instance method', span);
		var baseInstance = session.declarations.resolve(baseType, span, session.currentContext.typeSubstitutions);
		if (session.declarations.isToleratedSupertype(baseType, baseInstance)) {
			for (argument in arguments)
				bodyTyper.typeExpression(argument, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TDynamic, span);
		}
		var baseName = switch baseInstance {
			case TInstance(_, value, _): value.name;
			default: null;
		};
		var methodInfo = baseName == null ? null : findMethod(baseName, name);
		if (methodInfo == null && hasToleratedSupertypeAncestor(baseInstance)) {
			for (argument in arguments)
				bodyTyper.typeExpression(argument, scope, TDynamic);
			return new TypedExpression(TNullLiteral, TDynamic, span);
		}
		if (methodInfo == null || methodInfo.isStatic)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Base class has no instance method "$name"', span);
		var methodKey = methodInfo.qualifiedName,
			method = methodInfo.signature;
		// No class replaces an intrinsic instance method (`Span.get`), so the base's is this object's: expand it on `this`.
		if (IntrinsicMembers.isMember(methodKey, method))
			return typeIntrinsicMember(methodKey, bodyTyper.implicitReceiver(span, scope), arguments, span, scope);
		if (method.isExtern == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Missing body for base method "$methodKey"', span);
		if (method.isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name: "$methodKey" is abstract', span);
		MemberAccess.methodDeclared(session, methodInfo.owner, name, method, span);
		if (DynamicMethods.isDynamic(session, method, methodInfo.owner))
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot call super.$name since it\'s a dynamic method', span);
		if (BodyTyper.functionTypeParameters(method).length > 0)
			fail(DiagnosticCode.RUNTIME_SUPPORT, 'super.$name() cannot call a generic method yet', span);
		var receiver = typeExpressionValue(Variable("this", span), scope),
			methodOwnerType = projectNominal(receiver.type, methodInfo.owner),
			physicalOwner = session.representation.representedOwner(methodOwnerType),
			substitutions = session.representation.nominalSubstitutions(methodOwnerType),
			semanticArguments = typeDeclaredCallArguments(arguments, method, scope, methodKey, span,
				substitutions),
			physicalArguments = session.representation.adaptMethodArguments(methodOwnerType, methodInfo.owner, method,
				semanticArguments),
			methodResult = session.representation.resolveMethodResult(methodOwnerType, methodInfo.owner, method),
			call = new TypedExpression(TCall(physicalOwner == null ? methodKey : physicalOwner.name + "." + name,
				[receiver].concat(physicalArguments)),
				methodResult.physical, span);
		return applyCallEffect(session.representation.memberResultBoundary(call, methodResult, methodOwnerType,
			methodInfo.owner, method), methodKey, scope);
	}

	/** Whether walking up the superclass chain from `baseInstance` reaches a tolerated missing supertype. */
	function hasToleratedSupertypeAncestor(baseInstance:CompilerType):Bool {
		var current = baseInstance,
			seen:Map<String, Bool> = [];
		while (true) {
			var currentName = switch current {
				case TInstance(_, value, _): value.name;
				default: null;
			};
			if (currentName == null || seen.exists(currentName) || !session.classDecls.exists(currentName))
				return false;
			seen.set(currentName, true);
			var parent = session.classDecls.required(currentName);
			if (parent.base == null)
				return false;
			var inherited = session.representation.nominalSubstitutions(current),
				next = session.declarations.resolve(parent.base, parent.span, inherited);
			if (session.declarations.isToleratedSupertype(parent.base, next))
				return true;
			current = next;
		}
	}

	public function typeRuntimeDataCall(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_ADDRESS)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.address expects 1 argument, got ${arguments.length}', span);
			return new TypedExpression(TRuntimeDataAddress(runtimeDataBytes(arguments[0], span)), TInt, span);
		}
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_LOAD_I32)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.loadI32 expects 1 argument, got ${arguments.length}', span);
			var address = bodyTyper.coerce(typeExpressionValue(arguments[0], scope), TInt, "runtime data address",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return new TypedExpression(TCall(StdlibNames.RUNTIME_DATA_LOAD_I32, [address]), TInt, span);
		}
		return null;
	}

	/** Lower calls to the stdlib declarations while retaining their identity for tooling. */
	function typeWireCall(name:String, method:AstFunction, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):Null<TypedExpression> {
		var json = switch name {
			case StdlibNames.JSON_WIRE_ENCODE, StdlibNames.JSON_WIRE_DECODE: true;
			case StdlibNames.MESSAGE_PACK_ENCODE, StdlibNames.MESSAGE_PACK_DECODE: false;
			case StdlibNames.RPC_METHOD_WIRE: false;
			default: return null;
		};
		// Type arguments written for the call (`MessagePack.decode<User>(bytes)`) name the type; else the value or the
		// expected type gives it.
		var parameters = BodyTyper.functionTypeParameters(method),
			written:Map<String, CompilerType> = [],
			named:Null<Array<CompilerType>> = null;
		if (bindTypeArguments(method.name, parameters, written, span))
			named = [for (parameter in parameters) requiredMapValue(written, parameter)];
		if (name == StdlibNames.RPC_METHOD_WIRE)
			return typeRpcDescriptor(name, arguments, span, scope,
				named == null ? expectedType : TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.RPC_METHOD),
				named), false);
		if (arguments.length != 1)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
		var format = json ? "JsonWire" : "MessagePack";
		if (method.name == "encode") {
			var value = typeExpressionValue(arguments[0], scope, named == null ? null : named[0]);
			if (named != null)
				value = bodyTyper.coerceArgument(value, named[0], name, 1);
			var keyed = json ? WireCodecGenerator.requestJson(session, value.type, session.currentContext.name, span)
				: WireCodecGenerator.request(session, value.type, session.currentContext.name, span),
				encoder = json ? WireCodecGenerator.jsonEncodeName(keyed) : WireCodecGenerator.encodeName(keyed);
			return new TypedExpression(TCall(encoder, [value]), json ? TString : TBytes, span, false, null, null, name);
		}
		// The decoded type is the written one, or the expected `Result`'s value type: `var user:Result<User, WireError> =
		// MessagePack.decode(bytes)`, or `try`'s (`ExpressionTyper.propagatedExpectation`).
		var valueType = named != null ? named[0] : expectedValueType(format, expectedType, span);
		if (valueType == null || compiler.types.Monomorphs.isUnbound(valueType))
			fail(DiagnosticCode.VALUE_CONVERSION,
				'$format.decode needs the type it decodes: write it, $format.decode<T>(input), or expect a Result<T, WireError>',
				span);
		var inputType = json ? TString : TBytes,
			source = bodyTyper.coerce(typeExpressionValue(arguments[0], scope), inputType, '$format.decode input',
				DiagnosticCode.ASSIGNMENT_OR_BINDING),
			keyed = json ? WireCodecGenerator.requestJson(session, valueType, session.currentContext.name, span)
				: WireCodecGenerator.request(session, valueType, session.currentContext.name, span),
			decoder = json ? WireCodecGenerator.jsonDecodeName(keyed) : WireCodecGenerator.decodeName(keyed);
		// The generated decoder throws a `WireFailure`, which `WireFailure.settle` returns as the `Err`.
		var inner = new Scope(scope), statements:Array<TypedStatement> = [];
		function hold(name:String, value:TypedExpression):AstExpression {
			var temporary = session.temporary(name + span.start),
				binding = inner.define(temporary.name, value.type, span, true, null, false, null, temporary);
			bodyTyper.bindCell(binding, value.type);
			statements.push(TVar(binding.local, value, span));
			return TemporaryVariable(temporary, span);
		}
		var decode = hold("__haxeon_wire_decode",
			new TypedExpression(TFunctionRef(decoder), TFunction([inputType], valueType, []), span)),
			input = hold("__haxeon_wire_input", source),
			settled = bodyTyper.typeExpression(AnnotatedExpression(PrivateAccess,
				Call(StdlibNames.WIRE_FAILURE_SETTLE, [decode, input], span), span), inner, expectedType);
		return new TypedExpression(TBlockExpression(statements, settled), settled.type, span, false, null, null, name);
	}

	/** The value type of the `Result` a decode is expected to give, or null where nothing is expected. */
	static function expectedValueType(format:String, expectedType:Null<CompilerType>,
			span:SourceSpan):Null<CompilerType>
		return switch expectedType == null ? null : compiler.types.Monomorphs.follow(expectedType) {
			case null, TNull: null;
			case TInstance(NominalKind.Enum, result, [value, _]) if (result == DeclarationId.RESULT): value;
			default: throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$format.decode gives a Result<T, WireError>; expect one, or take its value with try', span));
		};

	function typeRpcDescriptor(name:String, arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, serviceMethod:Bool):TypedExpression {
		var count = serviceMethod ? 2 : 1;
		if (arguments.length != count)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects $count argument(s), got ${arguments.length}',
				span);
		var owner = StdlibNames.RPC_METHOD;
		switch expectedType {
			case TInstance(NominalKind.Class, methodOwner, [request, response]) if (methodOwner.name == owner):
				var id = bodyTyper.coerceArgument(bodyTyper.typeExpression(arguments[0], scope, TInt), TInt, name,
					1);
				var constructorArguments = [id], inner = new Scope(scope), statements:Array<TypedStatement> = [];
				for (type in [request, response]) {
					var keyed = WireCodecGenerator.request(session, type, session.currentContext.name, span);
					constructorArguments.push(new TypedExpression(TFunctionRef(WireCodecGenerator.encodeName(keyed)),
						TFunction([keyed], TBytes, []), span));
					// The generated decoder throws a `WireFailure`; the method's decoder returns it as the `Err`.
					var decoder =
						session.temporary("__haxeon_rpc_decoder" + constructorArguments.length + "_" + span.start),
						value = new TypedExpression(TFunctionRef(WireCodecGenerator.decodeName(keyed)),
							TFunction([TBytes], keyed, []), span),
						binding = inner.define(decoder.name, value.type, span, true, null, false, null, decoder);
					bodyTyper.bindCell(binding, value.type);
					statements.push(TVar(binding.local, value, span));
					constructorArguments.push(bodyTyper.typeExpression(AnnotatedExpression(PrivateAccess,
						Call(StdlibNames.WIRE_FAILURE_DECODING, [TemporaryVariable(decoder, span)], span), span),
						inner));
				}
				var methodName = serviceMethod ? arguments[1] : NullLiteral(span);
				constructorArguments.push(bodyTyper.coerceArgument(typeExpressionValue(methodName, scope),
					TNullable(TString), name, 2));
				var constructor = session.signatures.required(owner + ".new");
				var typed = session.representation.adaptConstructorArguments(expectedType, owner, constructor,
					constructorArguments);
				session.invalidateUnknownCall(scope);
				return new TypedExpression(TBlockExpression(statements,
					new TypedExpression(TNew(owner, typed, true), expectedType, span)), expectedType, span, false,
					null, null, serviceMethod ? null : name);
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
					"RpcMethod.wire needs its request and response types: write them, RpcMethod.wire<Request, Response>(id), or expect an RpcMethod<Request, Response>",
					span));
		}
	}

	public function typeBuiltinCall(name:String, arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType> = null):Null<TypedExpression> {
		if (name == "__reference_equal") {
			if (!span.file.isStandardLibrarySource)
				fail(DiagnosticCode.CONFORMANCE,
					'"__reference_equal" is a stdlib-only primitive; compare class references with ==', span);
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var left = typeExpressionValue(arguments[0], scope),
				right = bodyTyper.coerce(typeExpressionValue(arguments[1], scope), left.type,
					"reference identity operand",
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
			function isReferenceIdentityType(type:CompilerType):Bool
				return switch type {
					case TAnonymous(_, _), TDynamic, TTypeParameter(_,
						_), TString, TBytes, THlBytes, TArray(_), TIterator(_), TMap(_, _), TNativeAbstract(_),
						TInstance(NominalKind.Interface, _, _): true;
					case TInstance(NominalKind.Class, _, _): !session.relations.isStruct(type);
					case TNullable(inner): isReferenceIdentityType(inner);
					case TAbstract(_, _, representation): isReferenceIdentityType(representation);
					default: false;
				};
			if (!isReferenceIdentityType(left.type))
				fail(DiagnosticCode.CONFORMANCE,
					'Reference identity requires a managed object reference, got "${compiler.semantic.SemanticSignature.display(left.type)}"',
					span);
			return new TypedExpression(TCall("__reference_equal", [left, right]), TBool, span);
		}
		if (name == "__array_clear_slot") {
			if (!span.file.isStandardLibrarySource)
				fail(DiagnosticCode.CONFORMANCE, '"__array_clear_slot" is a stdlib-only primitive', span);
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var array = typeExpressionValue(arguments[0], scope);
			if (!(switch array.type {
				case TArray(_): true;
				default: false;
			}))
				fail(DiagnosticCode.CONFORMANCE,
				'"__array_clear_slot" clears an array element, got "${compiler.semantic.SemanticSignature.display(array.type)}"',
				span);
			var index = bodyTyper.coerce(typeExpressionValue(arguments[1], scope), TInt, "array index",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return new TypedExpression(TCall("__array_clear_slot", [array, index]), TVoid, span);
		}
		if (name == "$value.place") {
			if (arguments.length != 1)
				throw new InternalError("Invalid compiler-generated place binding");
			var value = typeExpressionValue(arguments[0], scope);
			ValuePlaceRules.requireWritable(session, value, span);
			return new TypedExpression(TCall("$value.place", [value]), value.type, span);
		}

		if (StdlibNames.names(name, StdlibNames.EQUALITY_EQUALS)
			|| StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE)
			|| StdlibNames.names(name, StdlibNames.HASHING_KEY_EQUALS)) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var left = typeExpressionValue(arguments[0], scope),
				right = bodyTyper.coerce(bodyTyper.typeExpression(arguments[1], scope, left.type), left.type,
					"structural equality operand", DiagnosticCode.ASSIGNMENT_OR_BINDING);
			// On a type parameter's value, which equality applies is the representation's: the elaboration pass chooses it.
			if (TypeRepresentation.mentionsTypeParameter(left.type))
				return new TypedExpression(TParameterOperation(Equality(name), [left, right]), TBool, span);
			return equalityCall(name, left, right, span);
		}
		if (StdlibNames.names(name, StdlibNames.HASHING_HASH)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
			var value = typeExpressionValue(arguments[0], scope);
			if (!DeclaredConformance.supportsHash(session, value.type))
				fail(DiagnosticCode.CONFORMANCE,
					DeclaredConformance.capabilityError(session, value.type, StdlibNames.HASHABLE),
					span);
			// A type parameter's value hashes as its representation does: the elaboration pass chooses the helper.
			if (TypeRepresentation.mentionsTypeParameter(value.type))
				return new TypedExpression(TParameterOperation(Hash, [value]), TInt, span);
			return hashCall(value, span);
		}
		if (StdlibNames.names(name, StdlibNames.COMPARISON_COMPARE)) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var left = typeExpressionValue(arguments[0], scope),
				right = bodyTyper.coerce(bodyTyper.typeExpression(arguments[1], scope, left.type), left.type,
					"compared value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
			if (!DeclaredConformance.supportsCompare(session, left.type))
				fail(DiagnosticCode.CONFORMANCE,
					DeclaredConformance.capabilityError(session, left.type, StdlibNames.COMPARABLE), span);
			// A type parameter's values compare as their representation does: the elaboration pass chooses the helper.
			if (TypeRepresentation.mentionsTypeParameter(left.type))
				return new TypedExpression(TParameterOperation(Compare, [left, right]), TInt, span);
			return compareCall(left, right, span);
		}
		if (DiffIntrinsics.handles(name)) {
			// `Diff.all<T>()` names its type as a type argument.
			var written:Map<String, CompilerType> = [];
			if (StdlibNames.names(name, StdlibNames.DIFF_ALL))
				bindTypeArguments(name, ["T"], written, span);
			return bodyTyper.typeExpression(DiffIntrinsics.expand(session, name, written.get("T"), arguments, span,
				argument -> typeExpressionValue(argument, scope).type,
				argument -> typeExpressionValue(argument, scope)),
				scope, expectedType);
		}
		if (EnumCreation.handles(name))
			return bodyTyper.typeExpression(EnumCreation.expand(session, name, arguments, span, expectedType), scope,
				expectedType);
		if (TypeReflection.handles(name))
			return TypeReflection.type(session, name, arguments, span,
				expression -> bodyTyper.typeExpression(expression, scope, expectedType));
		if (enumValueFunction(name) != null) {
			if (arguments.length == 0)
				fail(DiagnosticCode.CALL_FORM,
					'Function "$name" expects ${enumValueFunction(name) == "enumEq" ? 2 : 1} arguments, got 0', span);
			return typeEnumValueFunction(name, typeExpressionValue(arguments[0], scope), arguments.slice(1), span,
				scope);
		}
		if (name == "$rpc.method")
			return typeRpcDescriptor(name, arguments, span, scope, expectedType, true);
		if (name == StdlibNames.STD_IS_OF_TYPE || name == StdlibNames.STD_IS_EXACT_TYPE
			|| name == StdlibNames.STD_DOWNCAST)
			return typeStdTypeTest(name, arguments, span, scope);
		if (name == StdlibNames.REFLECT_COMPARE) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM,
					'Function "Reflect.compare" expects 2 arguments, got ${arguments.length}', span);
			var left = typeExpressionValue(arguments[0], scope),
				right = bodyTyper.typeExpression(arguments[1], scope, left.type);
			if (sameType(left.type, TString) && sameType(right.type, TString))
				return new TypedExpression(TCall("__string_compare_full", [left, right]), TInt, span);
			return null;
		}
		if (name == StdlibNames.MATH_CEIL) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.ceil" expects 1 argument, got ${arguments.length}',
					span);
			var value = bodyTyper.coerce(typeExpressionValue(arguments[0], scope), TFloat, "Math.ceil value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("ceil", "v"));
			return new TypedExpression(TCall("__math_ceil", [value]), TInt, span);
		}
		if (name == StdlibNames.MATH_FLOOR) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.floor" expects 1 argument, got ${arguments.length}',
					span);
			var value = bodyTyper.coerce(typeExpressionValue(arguments[0], scope), TFloat, "Math.floor value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("floor", "v"));
			return new TypedExpression(TCall("__math_floor", [value]), TInt, span);
		}
		if (name == StdlibNames.STD_INT) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Std.int" expects 1 argument, got ${arguments.length}', span);
			var value = ConversionResolver.plainValue(bodyTyper.typeExpression(arguments[0], scope), bodyTyper);
			return switch value.type {
				case TInt: value;
				case TFloat: new TypedExpression(TCall("__std_int_f64", [value]), TInt, span);
				case TDynamic: new TypedExpression(TCall("__std_int_dynamic", [value]), TInt, span);
				default:
					fail(DiagnosticCode.VALUE_CONVERSION, "Std.int expects an Int or Float", value.span);
					new TypedExpression(TIntLiteral(0), TInt, span);
			};
		}
		if (name == "String.__alloc__") {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM,
					'Function "String.__alloc__" expects 2 arguments, got ${arguments.length}', span);
			var bytes = typeExpressionValue(arguments[0], scope);
			switch bytes.type {
				case THlBytes, TAbstract(_, _, THlBytes):
				default:
					fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects hl.Bytes data", bytes.span);
			}
			bytes = session.representation.boundaryCast(bytes, THlBytes);
			var length = ConversionResolver.plainValue(bodyTyper.typeExpression(arguments[1], scope, TInt),
				bodyTyper);
			if (!sameType(length.type, TInt))
				fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects an Int length", length.span);
			return new TypedExpression(TCall("__string_from_bytes", [bytes, length]), TString, span);
		}
		if (name == StdlibNames.STRING_FROM_CHAR_CODE) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM,
					'Function "String.fromCharCode" expects 1 argument, got ${arguments.length}', span);
			// Where the runtime has no native for it (Wasm), the stdlib implements it in Haxe.
			var library = session.signatures.get(StdlibNames.STRING_CODES_FROM_CHAR_CODE);
			if (library != null) {
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.STRING_CODES);
				return new TypedExpression(TCall(StdlibNames.STRING_CODES_FROM_CHAR_CODE,
					typeDeclaredCallArguments(arguments, library, scope, StdlibNames.STRING_CODES_FROM_CHAR_CODE,
					span)),
					TString, span);
			}
			var code = ConversionResolver.plainValue(bodyTyper.typeExpression(arguments[0], scope, TInt),
				bodyTyper);
			if (!sameType(code.type, TInt))
				fail(DiagnosticCode.VALUE_CONVERSION, "String.fromCharCode expects an Int code", code.span);
			return new TypedExpression(TStringFromCharCode(code), TString, span);
		}
		return null;
	}

	function runtimeDataBytes(expression:AstExpression, span:SourceSpan):Array<Int> {
		var chunks = switch expression {
			case ArrayLiteral(values, _): values;
			default:
				fail(DiagnosticCode.VALUE_CONVERSION,
					"RuntimeData.address requires an array of hexadecimal string literals", span);
				[];
		};
		var hex = new StringBuf();
		for (chunk in chunks)
			switch chunk {
				case StringLiteral(value, _):
					hex.add(value);
				default:
					fail(DiagnosticCode.VALUE_CONVERSION,
						"RuntimeData.address requires an array of hexadecimal string literals", span);
			}
		var encoded = hex.toString();
		if (encoded.length == 0 || (encoded.length & 7) != 0)
			fail(DiagnosticCode.VALUE_CONVERSION,
				"RuntimeData.address data must contain complete 32-bit hexadecimal words", span);
		var result:Array<Int> = [];
		for (index in 0...Std.int(encoded.length / 2)) {
			var high = runtimeDataHexDigit(encoded.charCodeAt(index * 2)),
				low = runtimeDataHexDigit(encoded.charCodeAt(index * 2 + 1));
			if (high < 0 || low < 0)
				fail(DiagnosticCode.VALUE_CONVERSION, "RuntimeData.address data contains a non-hexadecimal character",
					span);
			result.push((high << 4) | low);
		}
		return result;
	}

	static function runtimeDataHexDigit(code:Int):Int
		return code >= 48 && code <= 57 ? code - 48 : code >= 65 && code <= 70 ? code - 55 : code >= 97
			&& code <= 102 ? code - 87 : -1;

	function applyCallEffect(call:TypedExpression, name:String, ?scope:Scope):TypedExpression {
		if (scope != null)
			session.invalidateCallEffects(name, scope);
		return session.isNoReturnCall(name) ? new TypedExpression(TNoReturn(call), TNever, call.span) : call;
	}

	function projectNominal(type:CompilerType, target:String):CompilerType {
		var projected = session.declarations.inheritance.project(type, target);
		return projected == null ? type : projected;
	}

	static function sameType(left:CompilerType, right:CompilerType):Bool
		return TypeRelations.equals(left, right);

	static function isArray(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	static function isIterator(type:CompilerType):Bool
		return switch type {
			case TIterator(_): true;
			default: false;
		};

	static function isMap(type:CompilerType):Bool
		return switch type {
			case TMap(_, _): true;
			default: false;
		};

	static function copyMap<T>(source:Map<String, T>):Map<String, T> {
		var result:Map<String, T> = [];
		for (key => value in source)
			result.set(key, value);
		return result;
	}

	/**
	 * `receiver.substr(position, length)` over the `substring` primitive. A negative position counts from the end of
	 * the string and a negative length selects nothing, as in Haxe. Unless the position and length are constants that
	 * need no adjustment, the receiver, position and length are evaluated once, in order, into temporaries.
	 */
	function typeSubstr(receiver:TypedExpression, position:TypedExpression, length:Null<TypedExpression>,
			span:SourceSpan):TypedExpression {
		function nonNegativeConstant(value:TypedExpression)
			return switch value.expression {
				case TIntLiteral(literal): literal >= 0;
				default: false;
			};
		if (nonNegativeConstant(position) && (length == null || nonNegativeConstant(length))) {
			var end = length == null ? null : new TypedExpression(TAdd(position, length), TInt, span);
			return new TypedExpression(TStringSubstring(receiver, position, end), TString, span);
		}
		var contextName = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(contextName);
		var receiverName = new TypedLocal('$' + 'substr-receiver:$contextName:$id'),
			positionName = new TypedLocal('$' + 'substr-position:$contextName:$id'),
			lengthName = new TypedLocal('$' + 'substr-length:$contextName:$id'),
			startName = new TypedLocal('$' + 'substr-start:$contextName:$id'),
			receiverLocal = new TypedExpression(TLocal(receiverName), TString, span),
			positionLocal = new TypedExpression(TLocal(positionName), TInt, span),
			lengthLocal = new TypedExpression(TLocal(lengthName), TInt, span),
			startLocal = new TypedExpression(TLocal(startName), TInt, span),
			zero = new TypedExpression(TIntLiteral(0), TInt, span),
			fromEnd = new TypedExpression(TAdd(new TypedExpression(TStringLength(receiverLocal), TInt, span),
				positionLocal), TInt, span),
			normalized = new TypedExpression(TConditional(new TypedExpression(TLess(positionLocal, zero), TBool, span),
				new TypedExpression(TConditional(new TypedExpression(TLess(fromEnd, zero), TBool, span), zero, fromEnd),
				TInt, span), positionLocal),
				TInt, span),
			clampedLength = new TypedExpression(TConditional(new TypedExpression(TLess(lengthLocal, zero), TBool, span),
				zero, lengthLocal), TInt, span),
			end = length == null ? null : new TypedExpression(TAdd(startLocal, clampedLength), TInt, span),
			statements:Array<compiler.types.TypedAst.TypedStatement> = [
				TVar(receiverName, receiver, span),
				TVar(positionName, position, span)
			];
		if (length != null)
			statements.push(TVar(lengthName, length, span));
		statements.push(TVar(startName, normalized, span));
		return new TypedExpression(TBlockExpression(statements,
			new TypedExpression(TStringSubstring(receiverLocal, startLocal, end), TString, span)),
			TString, span);
	}

	static function isEnumValue(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	/**
	 * `Array.indexOf`, `contains` or `remove` (`name`) of `value`, of the element type, in `receiver`; with `request`, the
	 * element's equality helper is requested here.
	 */
	public function arraySearch(name:String, receiver:TypedExpression, value:TypedExpression, span:SourceSpan,
			request:Bool):TypedExpression {
		var element = switch receiver.type {
			case TArray(element): element;
			default: throw new InternalError("An array search on a value that is no array");
		};
		if (request)
			requestArrayValueEquality(element, span);
		if (name == "remove")
			return new TypedExpression(TCollectionCall(receiver, "remove", [value]), TBool, span);
		var base = switch element {
			case TNullable(inner): inner;
			default: element;
		};
		var index = new TypedExpression(TCollectionCall(receiver,
			(session.relations.isValueClass(base)
			|| isEnumValue(base)
			|| isDynamicType(base)) ? "value_index_of" : "index_of", [value]), TInt, span);
		return name == "indexOf" ? index : new TypedExpression(TLessEqual(new TypedExpression(TIntLiteral(0), TInt,
			span), index), TBool, span);
	}

	function requestArrayValueEquality(element:CompilerType, span:SourceSpan):Void {
		var value = switch element {
			case TNullable(inner): inner;
			default: element;
		};
		var enumValue = switch value {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};
		if (enumValue) {
			if (!DeclaredConformance.has(session, value, StdlibNames.EQUATABLE))
				fail(DiagnosticCode.CONFORMANCE,
					'Enum "${compiler.semantic.SemanticSignature.display(value)}" does not conform to Equatable', span);
			var origin = session.currentContext.name;
			// Code generation names the helper after the element's settled type.
			session.monomorphs.afterKnown(element,
				known -> EnumEqualityGenerator.request(session, known, origin, span));
			return;
		}
		if (!session.relations.isValueClass(value))
			return;
		if (!DeclaredConformance.has(session, value, StdlibNames.EQUATABLE))
			fail(DiagnosticCode.CONFORMANCE,
				'Struct "${compiler.semantic.SemanticSignature.display(value)}" does not conform to Equatable', span);
		var origin = session.currentContext.name;
		session.monomorphs.afterKnown(element, known -> ValueEqualityGenerator.request(session, known, origin, span));
	}

	/**
	 * `receiver.name(arguments)` on an array. A method the compiler implements (`ARRAY_INTRINSICS`) has its arguments typed by
	 * its declaration in `std.builtin.ArrayMethods` and then builds its operation; any other is that module's Haxe function
	 * (ADR 0020).
	 */
	public function typeArrayMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		var element = arrayElement(receiver);
		// An element still to be fixed (`var list = []`) is checked once the push that fixes it has been typed.
		session.monomorphs.whenKnown(element, () -> {
			if (RuntimeType.arrayName(session.monomorphs.settled(element)) == null)
				fail(DiagnosticCode.RUNTIME_SUPPORT, "This array element type has no compiler-owned runtime ABI", span);
		});
		var build = ARRAY_INTRINSICS.get(name);
		// `join` is written in Haxe for any element; the runtime joins Strings itself.
		if (build == null && name == "join" && sameType(enumAbstractStorage(element), TString))
			build = (resolver, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "join",
				call.arguments), TString, call.span);
		if (build == null)
			return typeArrayLibraryMethod(receiver, name, arguments, span, scope);
		var call = declaredBuiltinCall(StdlibNames.ARRAY_METHODS, "Array", name, receiver, arguments, span, scope);
		return build(this, call, arrayElement(receiver));
	}

	/**
	 * `receiver.name(arguments)` on a String: as `typeArrayMethod`, by `STRING_INTRINSICS` and `std.builtin.StringMethods`;
	 * null when `receiver` is no String.
	 */
	public function typeStringMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):Null<TypedExpression> {
		if (!sameType(receiver.type, TString))
			return null;
		var build = STRING_INTRINSICS.get(name);
		if (build != null)
			return build(this,
				declaredBuiltinCall(StdlibNames.STRING_METHODS, "String", name, receiver, arguments, span,
				scope));
		var library = typeBuiltinMethod(StdlibNames.STRING_METHODS, "String", receiver, name, arguments, span, scope);
		if (library != null)
			return library;
		throw MissingMember.field("String", name, span);
	}

	/**
	 * The array methods the compiler implements, each building its operation from the typed call and the receiver's element,
	 * with the effects it has on what typing knows. `std.builtin.ArrayMethods` declares exactly these as `extern` functions,
	 * which the typer (`ProgramTyper`) and `StdlibNamesMain` check.
	 */
	static final ARRAY_INTRINSICS:Map<String, (CallResolver, BuiltinCall, CompilerType) -> TypedExpression> =
		["push" => (resolver, call, element) -> new TypedExpression(TArrayPush(call.receiver, call.arguments[0]), TInt,
		call.span),
		"add" => (resolver, call, element) -> new TypedExpression(TArrayPush(call.receiver, call.arguments[0]), TInt,
		call.span),
		"unshift" => (resolver, call, element) -> resolver.movingEntries(call,
		new TypedExpression(TArrayUnshift(call.receiver, call.arguments[0]), TInt, call.span)),
		"pop" => (resolver, call, element) -> resolver.movingEntries(call, resolver.takeOrNull(call.receiver, element,
		array -> new TypedExpression(TArrayPop(array), element, call.span), call.span)),
		"shift" => (resolver, call, element) -> resolver.movingEntries(call, resolver.takeOrNull(call.receiver, element,
		array -> new TypedExpression(TCollectionCall(array, "shift", []), element, call.span), call.span)),
		"insert" => (resolver, call, element) -> resolver.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "insert", call.arguments), TVoid, call.span)),
		"resize" => (resolver, call, element) -> resolver.movingEntries(call, resolver.arrayResize(call, element)),
		"truncate" => (resolver, call, element) -> resolver.movingEntries(call, resolver.arrayTruncate(call)),
		"reverse" => (resolver, call, element) -> resolver.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "reverse", []), TVoid, call.span)),
		"splice" => (resolver, call, element) -> resolver.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "splice", call.arguments), CompilerTypes.array(element),
		call.span)),
		"copy" => (resolver, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "copy", []),
		CompilerTypes.array(element), call.span),
		"concat" => (resolver, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "concat",
		call.arguments), CompilerTypes.array(element), call.span),
		// The runtime takes the end, the length when it is omitted.
		"slice" => (resolver, call, element) -> resolver.withOptional(call, 1, true,
		(values, arguments) -> new TypedExpression(TCollectionCall(values, "slice", [
			arguments[0],
			arguments[1] ?? new TypedExpression(TArrayLength(values), TInt, call.span)
		]), CompilerTypes.array(element), call.span)),
		"iterator" => (resolver, call, element) -> resolver.iterator(call.receiver, element, call.span),
		"sort" => (resolver, call, element) -> {
			resolver.invalidateClosureWrites(call.written[0], null, call.scope);
			call.scope.invalidateAllExpressions();
			resolver.movingEntries(call, new TypedExpression(TArraySort(call.receiver, call.arguments[0]), TVoid,
				call.span));
		},
			"exists" => (resolver, call, element) -> {
		resolver.invalidateClosureWrites(call.written[0], null, call.scope);
		call.scope.invalidateAllExpressions();
		resolver.arrayExists(call.receiver, element, call.arguments[0], call.span);
	},
		"indexOf" => (resolver, call, element) -> resolver.arraySearchCall("indexOf", call, element),
		"contains" => (resolver, call, element) -> resolver.arraySearchCall("contains", call, element),
		"remove" => (resolver, call, element) -> resolver.movingEntries(call,
		resolver.arraySearchCall("remove", call, element))];

	/**
	 * The String methods the compiler implements, each building its operation from the typed call. `std.builtin.StringMethods`
	 * declares exactly these as `extern` functions.
	 */
	static final STRING_INTRINSICS:Map<String, (CallResolver, BuiltinCall) -> TypedExpression> = ["charAt" => (resolver,
		call) -> new TypedExpression(TStringCharAt(call.receiver, call.arguments[0]), TString,
		call.span),
		"charCodeAt" => (resolver, call) -> new TypedExpression(TStringCharCodeAt(call.receiver, call.arguments[0]),
		TInt,
		call.span),
		"indexOf" => (resolver, call) -> resolver.withOptional(call, 1, false, (text, arguments) -> {
			var start = arguments[1];
			start == null ? new TypedExpression(TStringIndexOf(text, arguments[0]), TInt, call.span)
				: new TypedExpression(TCall("__string_index_of_from", [text, arguments[0], start]), TInt, call.span);
		}),
			"lastIndexOf" => (resolver, call) -> resolver.withOptional(call, 1, false, (text, arguments) -> {
		var start = arguments[1];
		new TypedExpression(start == null ? TCall("__string_last_index_of", [text, arguments[0]])
			: TCall("__string_last_index_of_from", [text, arguments[0], start]), TInt, call.span);
	}),
		"substr" => (resolver, call) -> resolver.withOptional(call, 1, false,
		(text, arguments) -> resolver.typeSubstr(text, arguments[0], arguments[1], call.span)),
		"substring" => (resolver, call) -> resolver.withOptional(call, 1, false,
		(text, arguments) -> new TypedExpression(TStringSubstring(text, arguments[0], arguments[1]), TString,
		call.span)),
		"split" => (resolver, call) -> new TypedExpression(TCall("__string_split", [
			call.receiver,
			call.arguments[0]
		]),
		CompilerTypes.ARRAY_STRING, call.span)];

	/**
	 * Whether the compiler expands each call of the function `name` instead of calling it: an intrinsic (`StdlibNames`), or a
	 * built-in type's method it implements (`std.builtin.ArrayMethods.push`). Either is declared `extern`, without a body.
	 */
	public static function expandsEachCall(name:String):Bool
		return StdlibNames.isIntrinsic(name) || implementsBuiltinMethod(name);

	/** Whether the compiler implements the built-in method `name` (`std.builtin.ArrayMethods.push`), declared `extern`. */
	public static function implementsBuiltinMethod(name:String):Bool {
		var dot = name.lastIndexOf(".");
		return dot > 0 && builtinIntrinsics(name.substr(0, dot)).indexOf(name.substr(dot + 1)) >= 0;
	}

	/** The methods the compiler implements of the built-in type whose methods `module` declares. */
	public static function builtinIntrinsics(module:String):Array<String>
		return module == StdlibNames.ARRAY_METHODS ? [for (name in ARRAY_INTRINSICS.keys()) name]
			: module == StdlibNames.STRING_METHODS ? [for (name in STRING_INTRINSICS.keys()) name]
			: module == StdlibNames.MAP_METHODS ? [for (name in MAP_INTRINSICS.keys()) name]
			: module == StdlibNames.INT64_METHODS ? [for (name in INT64_INTRINSICS.keys()) name] : [];

	/**
	 * The Int64 methods the compiler implements: the conversions, which each target does with an instruction of its own
	 * (`IrOpcode.Int64ToInt`, `Int64ToFloat`). `std.builtin.Int64Methods` declares exactly these as `extern` functions.
	 */
	static final INT64_INTRINSICS:Map<String, BuiltinCall -> TypedExpression> = [
		"toInt" => call -> new TypedExpression(TCall(StdlibNames.INT64_TO_INT, [call.receiver]), TInt, call.span),
		"toFloat" => call -> new TypedExpression(TCall(StdlibNames.INT64_TO_FLOAT, [call.receiver]), TFloat, call.span)
	];

	/** `result`, an operation that moves or removes the array's elements: what typing knew of its entries no longer holds. */
	function movingEntries(call:BuiltinCall, result:TypedExpression):TypedExpression {
		call.scope.invalidateRegion(FlowRegion.ArrayEntries);
		return result;
	}

	/**
	 * The operation `build` makes of `call` with its optional argument `index` present (its value) or absent (null). An
	 * argument that is null only at run time has the receiver and the arguments evaluated once, in order, into locals, and
	 * chooses between the two operations; so does an absent one when `repeatsReceiver`, `build` then reading the receiver twice.
	 */
	function withOptional(call:BuiltinCall, index:Int, repeatsReceiver:Bool,
			build:(TypedExpression, Array<Null<TypedExpression>>) -> TypedExpression):TypedExpression {
		var arguments:Array<Null<TypedExpression>> = call.arguments.copy(),
			optional = call.arguments[index],
			runtime = false;
		if (isOmitted(optional))
			arguments[index] = null;
		else
			switch optional.expression {
				case TNullableWrap(inner): arguments[index] = inner;
				default: runtime = true;
			}
		var receiverLocal = call.receiver.expression.match(TLocal(_));
		if (!runtime && (!repeatsReceiver || arguments[index] != null || receiverLocal))
			return build(call.receiver, arguments);
		var context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			statements:Array<compiler.types.TypedAst.TypedStatement> = [];
		function bind(value:TypedExpression, position:String):TypedExpression {
			var name = new TypedLocal('$' + 'builtin-$position:$context:$id');
			statements.push(TVar(name, value, call.span));
			return new TypedExpression(TLocal(name), value.type, call.span);
		}
		var receiver = bind(call.receiver, "receiver");
		for (position in 0...arguments.length) {
			var argument = arguments[position];
			if (argument != null)
				arguments[position] = bind(argument, 'argument$position');
		}
		var result = build(receiver, arguments);
		if (runtime) {
			var value = arguments[index], absent = arguments.copy(), present = arguments.copy();
			if (value == null)
				throw new InternalError("A bound optional argument has no local");
			absent[index] = null;
			present[index] = new TypedExpression(TCast(value), ConversionResolver.nonNullable(value.type), call.span);
			var isNull = new TypedExpression(TEqual(value,
				new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, call.span)), value.type,
				call.span)), TBool, call.span),
				whenAbsent = build(receiver, absent);
			result = new TypedExpression(TConditional(isNull, whenAbsent, build(receiver, present)), whenAbsent.type,
				call.span);
		}
		return new TypedExpression(TBlockExpression(statements, result), result.type, call.span);
	}

	/**
	 * `values.resize(length)` or `values.resize(length, fill)` (ADR 0030). Without `fill` the new elements are the element
	 * type's natural default, so the form is an error on a type that has none. With it the runtime resizes the array, growing
	 * its storage once, and each new element is then assigned `fill` (a struct copied, a reference shared) before any code can
	 * read it.
	 */
	function arrayResize(call:BuiltinCall, element:CompilerType):TypedExpression {
		var length = call.arguments[0];
		if (call.arguments.length == 1) {
			session.monomorphs.whenKnown(element, () -> {
				var known = session.monomorphs.settled(element);
				if (!hasNaturalDefault(known))
					fail(DiagnosticCode.ARRAY_GROWTH,
						'Array<${compiler.semantic.SemanticSignature.display(known)}>.resize(length) would make elements no code '
						+ 'wrote: use truncate(length) to shorten, resize(length, fill) to grow, or Array<Null<T>> for slots filled later',
						call.span);
			});
			return new TypedExpression(TCollectionCall(call.receiver, "resize", [length]), TVoid, call.span);
		}
		var value = call.arguments[1],
			context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			prefix = '$' + 'array-resize:$context:$id',
			arrayLocal = new TypedLocal(prefix + ":array"),
			sizeLocal = new TypedLocal(prefix + ":length"),
			fillerLocal = new TypedLocal(prefix + ":fill"),
			indexLocal = new TypedLocal(prefix + ":index"),
			array = new TypedExpression(TLocal(arrayLocal), call.receiver.type, call.span),
			size = new TypedExpression(TLocal(sizeLocal), TInt, call.span),
			filler = new TypedExpression(TLocal(fillerLocal), value.type, call.span),
			index = new TypedExpression(TLocal(indexLocal), TInt, call.span);
		return new TypedExpression(TBlockExpression([
			TVar(arrayLocal, call.receiver, call.span),
			TVar(sizeLocal, length, call.span),
			TVar(fillerLocal, value, call.span),
			TVar(indexLocal, new TypedExpression(TArrayLength(array), TInt, call.span), call.span),
			TExpression(new TypedExpression(TCollectionCall(array, "resize", [size]), TVoid, call.span), call.span),
			TWhile(new TypedExpression(TLess(index, size), TBool, call.span), [
				TIndexAssign(array, index, filler, call.span),
				TIncrement(indexLocal, TInt, 1, call.span)
			], call.span)
		], new TypedExpression(TVoidLiteral, TVoid, call.span)), TVoid, call.span);
	}

	/** `values.truncate(length)` (ADR 0030): the runtime's shortening, only when the array is longer than `length`. */
	function arrayTruncate(call:BuiltinCall):TypedExpression {
		var context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			prefix = '$' + 'array-truncate:$context:$id',
			arrayLocal = new TypedLocal(prefix + ":array"),
			sizeLocal = new TypedLocal(prefix + ":length"),
			array = new TypedExpression(TLocal(arrayLocal), call.receiver.type, call.span),
			size = new TypedExpression(TLocal(sizeLocal), TInt, call.span);
		return new TypedExpression(TBlockExpression([
			TVar(arrayLocal, call.receiver, call.span),
			TVar(sizeLocal, call.arguments[0], call.span),
			TIf(new TypedExpression(TLess(size, new TypedExpression(TArrayLength(array), TInt, call.span)), TBool,
				call.span), [
					TExpression(new TypedExpression(TCollectionCall(array, "resize", [size]), TVoid, call.span),
						call.span)
				], [], call.span)
		], new TypedExpression(TVoidLiteral, TVoid, call.span)), TVoid, call.span);
	}

	/**
	 * `new Array<T>(length)` with a length that may not be 0 makes `length` elements, each the element type's natural default:
	 * an error (E1035) where the type has none, as `resize(length)` is.
	 */
	public function checkNewArrayElements(element:CompilerType, span:SourceSpan):Void
		session.monomorphs.whenKnown(element, () -> {
			var known = session.monomorphs.settled(element);
			if (!hasNaturalDefault(known))
				fail(DiagnosticCode.ARRAY_GROWTH,
					'new Array<${compiler.semantic.SemanticSignature.display(known)}>(length) would make elements no code wrote: '
					+ 'start from [] and push, or use Array<Null<T>> for slots filled later', span);
		});

	/**
	 * Whether `element` has a natural default (ADR 0030): zero for a number, false for a Bool, null for a nullable type or
	 * Dynamic, and an abstract's representation's unless it is an enum abstract, whose zero may be no case. Strings, objects,
	 * structs, enums, functions, maps and type parameters have none.
	 */
	function hasNaturalDefault(element:CompilerType):Bool
		return switch element {
			case TInt | TInt64 | TFloat | TBool | TNativeScalar(_) | TNullable(_) | TDynamic: true;
			case TAbstract(owner, _, representation): !session.enumAbstractDecls.existsById(owner.symbol)
				&& hasNaturalDefault(representation);
			case TMonomorph(_): hasNaturalDefault(session.monomorphs.settled(element));
			default: false;
		};

	/** `values.indexOf(x)`, `contains` or `remove`: a search comparing elements as `==` does for their type. */
	function arraySearchCall(name:String, call:BuiltinCall, element:CompilerType):TypedExpression {
		var value = call.arguments[0];
		if (name == "indexOf")
			switch enumAbstractStorage(element) {
				case TInt, TFloat, TBool, TString, TNativeScalar("f32" | "i8" | "u8" | "i16" | "u16" | "u32" | "u64"):
				default:
					if (RuntimeType.arrayName(element) != "ref")
						fail(DiagnosticCode.RUNTIME_SUPPORT,
							"Array.indexOf currently supports primitive, String, and reference arrays only", call.span);
			}
		// A value class's equality may run code typing cannot see.
		if (session.relations.isValueClass(ConversionResolver.nonNullable(element)))
			session.invalidateUnknownCall(call.scope);
		// On a type parameter's element, the equality the search uses is the representation's: the elaboration pass chooses it.
		if (TypeRepresentation.mentionsTypeParameter(element))
			return new TypedExpression(TParameterOperation(ArraySearch(name), [call.receiver, value]),
				name == "indexOf" ? TInt : TBool, call.span);
		requestArrayValueEquality(element, call.span);
		return arraySearch(name, call.receiver, value, call.span, false);
	}

	/** Whether `argument` is the null an omitted optional argument of a declared built-in method takes. */
	static function isOmitted(argument:TypedExpression):Bool
		return switch argument.expression {
			case TNullLiteral: true;
			case TNullableWrap(inner): isOmitted(inner);
			default: false;
		};

	function arrayElement(receiver:TypedExpression):CompilerType
		return switch compiler.types.Monomorphs.resolve(receiver.type) {
			case TArray(value): value;
			default: throw new InternalError("Not an array");
		};

	function typeArrayLibraryMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		var library = typeBuiltinMethod(StdlibNames.ARRAY_METHODS, "Array", receiver, name, arguments, span, scope);
		if (library != null)
			return library;
		throw missingOn(receiver, name, span);
	}

	/**
	 * `receiver.name(arguments)`, of a method the compiler implements, typed as a call of its declaration in `library`
	 * (`kind` names the type in diagnostics): the receiver's type arguments are the call's, as a generic class's are its
	 * methods', so the arguments convert to them (`floats.push(4)`) rather than refine them, and an element still to be fixed
	 * is fixed by them (`[].push(1)`).
	 */
	function declaredBuiltinCall(library:String, kind:String, name:String, receiver:TypedExpression,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope):BuiltinCall {
		var declared = session.signatures.get(library + "." + name);
		if (declared == null)
			throw new InternalError('Module "$library", which declares $kind.$name, is not in the program');
		var given = [for (argument in arguments) if (!argument.match(NamedArgument(_, _, _))) argument].length,
			named = arguments.length - given,
			method:Null<AstFunction> = null,
			counts:Array<String> = [];
		// The first form whose parameter count fits; with named arguments, the declaration's own.
		for (form in AstFunctions.forms(declared)) {
			var required = form.arguments.length;
			while (required > 1 && AstPredicates.isOptionalArgument(form.arguments[required - 1]))
				required--;
			if (method == null
				&& (named > 0 ? form == declared : given >= required - 1 && given <= form.arguments.length - 1))
				method = form;
			counts.push(required == form.arguments.length
				? '${required - 1}' : '${required - 1} to ${form.arguments.length - 1}');
		}
		if (method == null) {
			var expected = counts.join(" or ");
			throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
				'$kind.$name expects $expected argument${expected == "1" ? "" : "s"}, got $given', span));
		}
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var parameters = BodyTyper.functionTypeParameters(method), preset:Map<String, CompilerType> = [];
		genericInstantiation.inferArgumentTypeParameters(method, 0, method.arguments[0], receiver.type, parameters,
			preset,
			receiver.span);
		var fixed = [for (parameter in parameters) if (!preset.exists(parameter)) parameter].length == 0,
			callName = '$kind.$name',
			prepared = typeGenericCallArguments(method, arguments, scope, span, [receiver], preset, fixed, callName),
			expected = genericInstantiation.instantiateExpanded(callName, method, prepared.arguments, span, scope,
				prepared.substitutions);
		var typed = [
			for (index in 1...prepared.arguments.length)
				bodyTyper.coerceArgument(prepared.arguments[index], expected[index], callName, index)
		];
		// A callback the declaration does not mark @:escaping is only called while the method runs.
		bodyTyper.recordBorrowedArguments(typed, expected.slice(1),
			FunctionTypes.ofArguments(method.arguments).slice(1));
		return {
			receiver: receiver,
			arguments: typed,
			written: arguments,
			span: span,
			scope: scope
		};
	}

	/** `values.exists(predicate)`: the elements tried in order until `predicate` accepts one. */
	function arrayExists(receiver:TypedExpression, element:CompilerType, predicate:TypedExpression,
			span:SourceSpan):TypedExpression {
		var predicateType = predicate.type;
		var context = session.currentContext.name;
		var id = session.counters.nextFunctionAdapter(context);
		var prefix = "$array-exists:" + context + ":" + id;
		var arrayName = new TypedLocal(prefix + ":array"),
			predicateName = new TypedLocal(prefix + ":predicate"),
			indexName = new TypedLocal(prefix + ":index"),
			resultName = new TypedLocal(prefix + ":result");
		var array = new TypedExpression(TLocal(arrayName), receiver.type, span);
		var index = new TypedExpression(TLocal(indexName), TInt, span);
		var call = new TypedExpression(TClosureCall(new TypedExpression(TLocal(predicateName), predicateType, span),
			[new TypedExpression(TIndex(array, index), element, span)]),
			TBool, span);
		var statements:Array<compiler.types.TypedAst.TypedStatement> = [
			TVar(arrayName, receiver, span),
			TVar(predicateName, predicate, span),
			TVar(indexName, new TypedExpression(TIntLiteral(0), TInt, span), span),
			TVar(resultName, new TypedExpression(TBoolLiteral(false), TBool, span), span),
			TWhile(new TypedExpression(TLess(index, new TypedExpression(TArrayLength(array), TInt, span)), TBool,
				span), [
					TIf(call, [
						TAssign(resultName, new TypedExpression(TBoolLiteral(true), TBool, span), span),
						TBreak(span)
					], [], span),
					TIncrement(indexName, TInt, 1, span)
				], span)
		];
		return new TypedExpression(TBlockExpression(statements,
			new TypedExpression(TLocal(resultName), TBool, span)), TBool, span);
	}

	/** Choose a raw collection operation without changing the nominal element checked at the call site. */
	function enumAbstractStorage(type:CompilerType):CompilerType
		return switch type {
			case TAbstract(owner, _,
				representation) if (session.enumAbstractDecls.existsById(owner.symbol))
				: enumAbstractStorage(representation);
			default: type;
		};

	static function isDynamicType(type:CompilerType):Bool
		return switch type {
			case TDynamic: true;
			default: false;
		};

	/**
	 * `receiver.name(arguments)` as `library.name(receiver, arguments)` when the stdlib module `library` gives it, for the
	 * built-in types' methods written in Haxe (`BuiltinMethods`); `kind` names the receiver's type in errors. Null when the
	 * module does not give `name`.
	 *
	 * A built-in method is the type's own member, as one the compiler implements is: it comes before a static extension of
	 * the name, as a member does in Haxe. Ported code written for an extension of the name (`using Lambda` and an array's
	 * `fold`, whose arguments differ) then fails to type, and the error names the extension it can call instead.
	 */
	function typeBuiltinMethod(library:String, kind:String, receiver:TypedExpression, name:String,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope):Null<TypedExpression> {
		if (!BuiltinMethods.provides(library, name))
			return null;
		var extension = staticExtensions.find(receiver.type, name, span);
		if (extension == null)
			return typeLibraryMethod(library, kind, receiver, name, arguments, span, scope);
		try {
			return typeLibraryMethod(library, kind, receiver, name, arguments, span, scope);
		} catch (error:CompileError) {
			error.diagnostic.notes.push('$kind\'s own $name comes before the static extension ${extension.key}; '
				+ 'to call the extension, write ${extension.key}(value, ...)');
			throw error;
		}
	}

	/** `receiver.name(arguments)` as `library.name(receiver, arguments)` when the stdlib module `library` declares it. */
	function typeLibraryMethod(library:String, kind:String, receiver:TypedExpression, name:String,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope):Null<TypedExpression> {
		var methodKey = library + "." + name,
			method = session.signatures.get(methodKey);
		if (method == null)
			return null;
		if (arguments.length + 1 > method.arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'$kind.$name expects ${method.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var preset:Map<String, CompilerType> = [];
		var written = bindReceiverCallTypeArguments(method, BodyTyper.functionTypeParameters(method), preset, span);
		var prepared = typeGenericCallArguments(method, arguments, scope, span, [receiver], preset, written);
		return genericInstantiation.specialize(methodKey, method, prepared.arguments, span, scope, library, true,
			prepared.substitutions);
	}

	function iterator(values:TypedExpression, element:CompilerType, span:SourceSpan):TypedExpression {
		// This becomes a typed IteratorNew IR operation. A Dynamic coercion can
		// replace an enum array with its erased view and lose the element type.
		return new TypedExpression(TCall("__iterator_new", [values]), CompilerTypes.iterator(element), span);
	}

	/**
	 * The map a loop or comprehension over `iterable` walks in place (ADR 0029), with what it binds, or null. A loop over
	 * a map binds each value, or each key and value when it names both; one over `map.keys()` binds the keys, and one over
	 * `map.values()` or `map.iterator()` the values.
	 */
	public static function mapLoopSource(iterable:TypedExpression, valueName:Null<String>):Null<MapLoopSource> {
		switch iterable.type {
			case TMap(_, _): return {map: iterable, bindsKey: valueName != null, bindsValue: true};
			default:
		}
		if (valueName != null)
			return null;
		var projection = switch iterable.expression {
			case TCall("__iterator_new", [source]): switch source.expression {
					case TToDynamic(inner): inner;
					default: source;
				}
			default: null;
		};
		return projection == null ? null : switch projection.expression {
			case TCollectionCall(map, operation = "keys" | "values", []) if (map.type.match(TMap(_, _))): {
				map: map,
				bindsKey: operation == "keys",
				bindsValue: operation == "values"
			};
			default: null;
		};
	}

	/**
	 * What a loop over `iterable` reads. An iteration parameter that a specialized body holds as a map is read as a copy of
	 * the values, which the `iterator()` an unspecialized body calls gives: only a loop over a map itself walks it.
	 */
	public static function iterationParameterSource(iterable:TypedExpression, scope:Scope):TypedExpression {
		var value = switch iterable.type {
			case TMap(_, value): value;
			default: return iterable;
		};
		var binding = switch iterable.expression {
			case TLocal(local): scope.localBinding(local);
			default: null;
		};
		return binding != null && binding.iterationParameter ? new TypedExpression(TCollectionCall(iterable,
			"valueArray", []), CompilerTypes.array(value), iterable.span) : iterable;
	}

	public static function mapKeyIteratorSource(value:TypedExpression):Null<TypedExpression>
		return switch value.expression {
			case TCollectionCall(map, "keys", []): map;
			case TCall("__iterator_new", [source]), TToDynamic(source), TCast(source),
				TAbiCast(source): mapKeyIteratorSource(source);
			default: null;
		};

	public function typeIteratorMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		if (name != "hasNext" && name != "next") {
			var library = typeBuiltinMethod(StdlibNames.ITERATOR_METHODS, "Iterator", receiver, name, arguments, span,
				scope);
			if (library != null)
				return library;
			throw missingOn(receiver, name, span);
		}
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'Iterator.$name expects no arguments', span);
		return switch name {
			case "hasNext": new TypedExpression(TCall("__iterator_has_next", [receiver]), TBool, span);
			case "next":
				var element = switch receiver.type {
					case TIterator(value): value;
					default: throw new InternalError("Not an iterator");
				};
				new TypedExpression(TCall("__iterator_next", [receiver]), element, span);
			default: throw new InternalError('Unknown Iterator method "$name"');
		};
	}

	/**
	 * `receiver.name(arguments)` on a map: as `typeArrayMethod`, by `MAP_INTRINSICS` and `std.builtin.MapMethods`.
	 */
	public function typeMapMethod(receiver:TypedExpression, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope):TypedExpression {
		var entry = switch receiver.type {
			case TMap(key, value): {key: key, value: value};
			default: throw new InternalError("Not a map");
		};
		DeclaredConformance.requireMapRuntime(session, entry.key, entry.value, span);
		var build = MAP_INTRINSICS.get(name);
		if (build != null)
			return build(this,
				declaredBuiltinCall(StdlibNames.MAP_METHODS, "Map", name, receiver, arguments, span, scope),
				entry.key, entry.value);
		var library = typeBuiltinMethod(StdlibNames.MAP_METHODS, "Map", receiver, name, arguments, span, scope);
		if (library != null)
			return library;
		throw missingOn(receiver, name, span);
	}

	/**
	 * The map methods the compiler implements, each building its operation from the typed call and the map's key and value
	 * types, with the effects it has on what typing knows of the entries. `std.builtin.MapMethods` declares exactly these as
	 * `extern` functions.
	 */
	static final MAP_INTRINSICS:Map<String, (CallResolver, BuiltinCall, CompilerType,
		CompilerType) -> TypedExpression> = ["set" => (resolver, call, key, value) -> {
			var entry = FlowAnalysis.mapEntryPlace(call.receiver, call.arguments[0], call.scope.places, true);
			if (entry != null)
				call.scope.refineExpression(entry, value, FlowAnalysis.entryFactsSurviveCalls(call.scope,
					call.receiver));
			new TypedExpression(TCollectionCall(call.receiver, "set", call.arguments), TVoid, call.span);
		},
			"get" => (resolver, call, key, value) -> {
		var entry = FlowAnalysis.mapEntryPlace(call.receiver, call.arguments[0], call.scope.places, false),
			refined = entry == null ? null : call.scope.resolveExpression(entry);
		new TypedExpression(TMapGet(call.receiver, call.arguments[0]), refined ?? nullableMapValue(value), call.span);
	},
		"exists" => (resolver, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "exists",
		call.arguments), TBool, call.span),
		// Another key spelling may name the same entry, so removing any key forgets what is known about all of them.
		"remove" => (resolver, call, key, value) -> resolver.forgettingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "remove", call.arguments), TBool, call.span)),
		"clear" => (resolver, call, key, value) -> resolver.forgettingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "clear", []), TVoid, call.span)),
		"keys" => (resolver, call, key, value) -> resolver.iterator(new TypedExpression(TCollectionCall(call.receiver,
		"keys", []), CompilerTypes.array(key), call.span), key, call.span),
		"values" => (resolver, call, key, value) -> resolver.mapValues(call, value),
		"keyArray" => (resolver, call, key,
		value) -> new TypedExpression(TCollectionCall(call.receiver, "keyArray", []),
		CompilerTypes.array(key), call.span),
		"valueArray" => (resolver, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver,
		"valueArray", []), CompilerTypes.array(value), call.span),
		"iterator" => (resolver, call, key, value) -> resolver.mapValues(call, value),
		"copy" => (resolver, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "copy", []),
		call.receiver.type, call.span),
		"size" => (resolver, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "size", []), TInt,
		call.span)];

	/** `map.values()`: an iterator over a snapshot of the values. */
	function mapValues(call:BuiltinCall, value:CompilerType):TypedExpression
		return iterator(new TypedExpression(TCollectionCall(call.receiver, "values", []), CompilerTypes.array(value),
			call.span), value, call.span);

	/** `result`, an operation that removes the map's entries: what typing knew of any entry no longer holds. */
	function forgettingEntries(call:BuiltinCall, result:TypedExpression):TypedExpression {
		// A map never named has no entry facts, here or in any branch this one's effects are replayed into.
		var map = FlowAnalysis.accessPlace(call.receiver, call.scope.places, false);
		if (map != null)
			call.scope.eraseRegion(FlowRegion.EntriesOf(map));
		return result;
	}

	public static function nullableMapValue(type:CompilerType):CompilerType
		return CompilerTypes.nullable(type);

	public static inline function hasRuntimeConstructor(hasExplicit:Bool,
			decl:Null<compiler.syntax.Ast.AstClass>):Bool
		return hasExplicit || (decl != null && compiler.semantic.ImplicitConstructors.hasInstanceInitializers(decl));

	public function typeInferredClassConstruction(typeName:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var declaration = session.classDecls.required(typeName),
			parameters = declaration.typeParameters,
			substitutions:Map<String, CompilerType> = [];
		var constructorExpectation = switch expectedType {
			case TNullable(element): element;
			default: expectedType;
		};
		var contextualArguments:Null<Array<CompilerType>> = null;
		switch constructorExpectation {
			case TInstance(NominalKind.Class, expectedName, values):
				if (expectedName.name == typeName)
					contextualArguments = values;
			default:
		}
		if (contextualArguments != null)
			for (index in 0...parameters.length)
				if (index < contextualArguments.length)
					substitutions.set(parameters[index], contextualArguments[index]);

		var constructorName = typeName + ".new",
			constructor = session.signatures.get(constructorName),
			hasRuntimeCtor = hasRuntimeConstructor(constructor != null, declaration);
		if (constructor == null) {
			if (arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
					span);
		} else {
			var required = constructor.arguments.length;
			arguments = NamedArguments.bind(constructor.arguments, arguments, 0, constructorName);
			while (required > 0 && AstPredicates.isOptionalArgument(constructor.arguments[required - 1]))
				required--;
			if (arguments.length < required || arguments.length > constructor.arguments.length) {
				var expected = required == constructor.arguments.length
					? '$required' : '$required to ${constructor.arguments.length}';
				fail(DiagnosticCode.CALL_FORM,
					'Function "$constructorName" expects $expected arguments, got ${arguments.length}', span);
			}
		}

		var typed:Array<TypedExpression> = [],
			// Parameters skipped before a named one: their defaults are typed once the arguments have fixed the types.
			skipped:Array<Int> = [];
		for (index in 0...arguments.length) {
			if (NamedArguments.isDefault(arguments[index])) {
				skipped.push(index);
				typed.push(new TypedExpression(TNullLiteral, TNull, span));
				continue;
			}
			var expectedArgument:Null<CompilerType> = null;
			if (allTypeParametersBound(parameters, substitutions) && constructor != null)
				expectedArgument = genericInstantiation.expectedArgumentType(constructor, index,
					constructor.arguments[index], substitutions);
			var argument = typeExpressionValue(arguments[index], scope, expectedArgument);
			if (constructor != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, constructor.arguments[index],
					argument.type, parameters, substitutions, argument.span);
			typed.push(argument);
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "$typeName"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(typeName, declaration.typeConstraints, substitutions, span);

		if (constructor != null) {
			var semanticExpected = bodyTyper.argumentTypesOf(constructor, substitutions);
			for (index in skipped) {
				var parameter = constructor.arguments[index];
				if (parameter.defaultValue != null)
					typed[index] = bodyTyper.typeDefaultExpression(parameter, semanticExpected[index], constructorName);
			}
			for (index in arguments.length...constructor.arguments.length) {
				var parameter = constructor.arguments[index],
					defaultValue = parameter.defaultValue;
				if (isSourceLocationParameter(parameter))
					typed.push(typeExpressionValue(bodyTyper.posInfosExpression(span), scope, semanticExpected[index]));
				else if (defaultValue == null)
					typed.push(new TypedExpression(TNullLiteral, TNull, span));
				else
					typed.push(bodyTyper.typeDefaultExpression(parameter, semanticExpected[index], constructorName));
			}
			typed = coerceArguments(typed, semanticExpected, constructorName);
			bodyTyper.recordBorrowedArguments(typed, semanticExpected,
				FunctionTypes.ofArguments(constructor.arguments));
		}
		if (declaration.isExtern != true)
			ConversionResolver.recordTypeParameterInstantiations(session, typeName, parameters, substitutions);
		var typeArguments = [for (parameter in parameters) requiredMapValue(substitutions, parameter)],
			valueType = CompilerTypes.instance(NominalKind.Class, DeclarationId.of(typeName), typeArguments),
			representationArguments = session.representation.adaptConstructorArguments(valueType, typeName, constructor,
				typed);
		return new TypedExpression(TNew(typeName, representationArguments, hasRuntimeCtor),
			valueType, span);
	}

	/** Resolves explicit and inferred class construction, including abstract constructors. */
	public function typeConstruction(typeName:String, typeArguments:Array<AstType>, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, hasExplicitTypeArguments:Bool):TypedExpression {
		var alias = session.declarations.aliases.get(typeName);
		if (alias != null) {
			if (compiler.types.DeclarationIndex.isPlaceholderAliasDecl(alias)) {
				for (argument in arguments)
					bodyTyper.typeExpression(argument, scope, TDynamic);
				return new TypedExpression(TNullLiteral, TDynamic, span);
			}
			return typeAliasConstruction(alias, typeArguments, arguments, span, scope, expectedType,
				hasExplicitTypeArguments);
		}
		MemberAccess.method(session, typeName, "new", span);
		if (session.declarations.abstracts.exists(typeName))
			return typeAbstractConstruction(typeName, typeArguments, arguments, span, scope, expectedType);
		if (session.classDecls.exists(typeName) && session.classDecls.required(typeName).isAbstract == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Class "$typeName" is abstract: construct one of its subclasses', span);
		if (hasExplicitTypeArguments) {
			var classDecl = session.classDecls.get(typeName);
			if (classDecl == null || session.interfaceDecls.exists(typeName))
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedClass, typeName, span));
			var valueType = session.representation.semanticType(AppliedType(typeName, typeArguments), span,
				session.currentContext.typeSubstitutions),
				substitutions = session.representation.nominalSubstitutions(valueType),
				constructorName = typeName + ".new",
				constructor = session.signatures.get(constructorName),
				hasRuntimeCtor = hasRuntimeConstructor(constructor != null, classDecl);
			if (classDecl.isExtern != true)
				ConversionResolver.recordTypeParameterInstantiations(session, typeName, classDecl.typeParameters,
					substitutions);
			new AnonymousTypeRegistry(session).register(valueType);
			if (constructor == null && arguments.length != 0)
				fail(DiagnosticCode.CALL_FORM, 'Constructor "$typeName" expects 0 arguments, got ${arguments.length}',
					span);
			var semanticArguments = constructor == null ? [] : typeDeclaredCallArguments(arguments,
				constructor, scope, constructorName, span,
				substitutions),
				typed = session.representation.adaptConstructorArguments(valueType, typeName, constructor,
					semanticArguments);
			return new TypedExpression(TNew(typeName, typed, hasRuntimeCtor), valueType, span);
		}
		var classDecl = session.classDecls.get(typeName);
		if ((classDecl == null && !PlatformAbi.isType(typeName))
			|| (classDecl == null && session.interfaceDecls.exists(typeName)))
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedClass, typeName, span));
		if (classDecl != null && classDecl.typeParameters.length > 0)
			return typeInferredClassConstruction(typeName, arguments, span, scope, expectedType);
		var constructorName = typeName + ".new",
			constructor = session.signatures.get(constructorName),
			hasConstructor = constructor != null,
			hasRuntimeCtor = hasRuntimeConstructor(hasConstructor, classDecl);
		var expected = hasConstructor ? null : PlatformAbi.constructorArguments(typeName),
			resolvedExpected:Array<CompilerType> = [];
		if (expected != null)
			resolvedExpected = expected;
		if (!hasConstructor && arguments.length != resolvedExpected.length)
			fail(DiagnosticCode.CALL_FORM,
				'Constructor "$typeName" expects ${resolvedExpected.length} arguments, got ${arguments.length}', span);
		var typed = constructor != null ? typeDeclaredCallArguments(arguments,
			constructor, scope,
			constructorName, span) : typeCallArguments(arguments, resolvedExpected, scope, constructorName, span),
			nativeConstructor = PlatformAbi.constructorNative(typeName),
			valueType = PlatformAbi.valueType(typeName);
		return nativeConstructor == null
			? new TypedExpression(TNew(typeName, typed, hasRuntimeCtor), valueType,
			span) : new TypedExpression(TCall(nativeConstructor, typed), valueType, span);
	}

	/**
	 * `new` through a typedef constructs the type it names, as in Haxe. Type arguments written on the typedef are put into its
	 * target; when a generic typedef is written without them, the target's are inferred as for the target itself.
	 */
	function typeAliasConstruction(alias:compiler.syntax.Ast.AstTypeAlias, typeArguments:Array<AstType>,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			hasExplicitTypeArguments:Bool):TypedExpression {
		var target = alias.type, inferred = !hasExplicitTypeArguments && alias.typeParameters.length > 0;
		if (hasExplicitTypeArguments) {
			// Checks the arguments against the typedef's parameters and constraints before they reach the target.
			session.declarations.resolve(AppliedType(alias.name, typeArguments), span,
				session.currentContext.typeSubstitutions);
			target = compiler.semantic.ImplicitConstructors.substitute(target, [
				for (index in 0...typeArguments.length)
					alias.typeParameters[index] => typeArguments[index]
			]);
		}
		return switch target {
			case NamedType(name): typeConstruction(name, [], arguments, span, scope, expectedType, false);
			case AppliedType(name, _) if (inferred): typeConstruction(name, [], arguments, span, scope, expectedType,
				false);
			case AppliedType(name, targetArguments): typeConstruction(name, targetArguments, arguments, span, scope,
				expectedType, true);
			default:
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedClass, alias.name, span));
		};
	}

	function typeAbstractConstruction(name:String, typeArguments:Array<AstType>, arguments:Array<AstExpression>,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		var decl = session.declarations.abstracts.required(name),
			constructorName = name + ".new",
			constructor = session.signatures.get(constructorName);
		if (constructor == null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Abstract "$name" has no constructor', span);
		var inferred = typeArguments.length == 0
			&& decl.typeParameters.length > 0 ? inferAbstractConstruction(decl, constructor, arguments, span, scope,
			expectedType) : null,
			valueType = inferred != null ? inferred.type : typeArguments.length == 0
				? session.representation.semanticType(NamedType(name),
				span, session.currentContext.typeSubstitutions)
				: session.representation.semanticType(AppliedType(name, typeArguments), span,
				session.currentContext.typeSubstitutions);
		if (decl.isExtern == true) {
			var typed = typeDeclaredCallArguments(arguments, constructor, scope, constructorName, span);
			return new TypedExpression(TCall(constructorName, typed), valueType, span);
		}
		var substitutions = switch valueType {
			case TAbstract(_, appliedArguments, _):
				session.representation.typeParameterSubstitutions(decl.typeParameters, appliedArguments);
			default: new Map<String, CompilerType>();
		}, representation = session.representation.abstractUnderlying(valueType);
		var normalized = AbstractConstructorNormalizer.normalize(constructor, decl.underlying),
			table = session.types;
		if (table != null)
			table.alias(normalized, constructor);
		var typedArguments = inferred != null ? inferred.arguments : [
			for (argument in arguments)
				bodyTyper.typeExpression(argument, scope)
		],
			constructed:TypedExpression;
		try {
			constructed = genericInstantiation.specialize(constructorName, normalized, typedArguments, span, scope,
				name, true, substitutions);
		} catch (error:CompileError) {
			throw AbstractConstructorNormalizer.constructorError(error, constructorName);
		}
		return session.representation.boundaryCast(bodyTyper.coerce(constructed, representation,
			'abstract constructor "$constructorName"', DiagnosticCode.TYPE_CONSTRAINT), valueType);
	}

	/**
	 * `new Box(values)` of a generic abstract without type arguments: as Haxe infers them, from the arguments, typed against the
	 * constructor's arguments once those before bind them; a parameter they leave open takes the expected type's
	 * (`var b:Box<Int> = new Box(...)`). The expected type does not steer the arguments: `var b:Box<Float> = new Box([1])` is an
	 * error, as in Haxe.
	 */
	function inferAbstractConstruction(decl:compiler.syntax.Ast.AstAbstract, constructor:AstFunction,
			arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):{
				type:CompilerType,
				arguments:Array<TypedExpression>
			} {
		var parameters = decl.typeParameters, substitutions:Map<String, CompilerType> = [];
		var typed:Array<TypedExpression> = [];
		for (index in 0...arguments.length) {
			var declared = index < constructor.arguments.length ? constructor.arguments[index] : null,
				expectedArgument = declared != null
					&& allTypeParametersBound(parameters, substitutions)
					? genericInstantiation.expectedArgumentType(constructor,
					index, declared, substitutions) : null,
				argument = bodyTyper.typeExpression(arguments[index], scope, expectedArgument);
			if (declared != null)
				genericInstantiation.inferArgumentTypeParameters(constructor, index, declared, argument.type,
					parameters,
					substitutions, argument.span);
			typed.push(argument);
		}
		switch expectedType {
			case TAbstract(expectedName, values, _),
				TNullable(TAbstract(expectedName, values, _)) if (expectedName.name == decl.name):
				for (index in 0...parameters.length)
					if (index < values.length) {
						var inferred = substitutions.get(parameters[index]);
						if (isUninferredParameter(parameters[index], substitutions))
							substitutions.set(parameters[index], values[index]);
						else if (Monomorphs.follow(inferred).match(TMonomorph(_))) {
							// An argument that left it open (`[]`) takes it, as a type variable unifies.
							Monomorphs.unify(inferred, values[index]);
							substitutions.set(parameters[index], Monomorphs.resolve(inferred));
						}
					}
			default:
		}
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer generic type parameter "$parameter" for constructor "${decl.name}"', span);
		genericInstantiation.settleNullArguments(substitutions);
		validateTypeParameterConstraints(decl.name, decl.typeConstraints, substitutions, span);
		return {
			type: TAbstract(DeclarationId.of(decl.name),
				[for (parameter in parameters) requiredMapValue(substitutions, parameter)],
				session.representation.semanticType(decl.underlying, decl.span, substitutions)),
			arguments: typed
		};
	}

	static function isUninferredParameter(parameter:String, substitutions:Map<String, CompilerType>):Bool
		return switch substitutions.get(parameter) {
			case null | TNull: true;
			default: false;
		};

	static function allTypeParametersBound(parameters:Array<String>, substitutions:Map<String, CompilerType>):Bool {
		for (parameter in parameters)
			if (isUninferredParameter(parameter, substitutions))
				return false;
		return true;
	}

	function validateTypeParameterConstraints(name:String, constraints:Null<Array<AstTypeConstraint>>,
			substitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		if (constraints == null)
			return;
		for (constraint in constraints) {
			var actual = requiredMapValue(substitutions, constraint.parameter),
				expected = session.declarations.resolve(constraint.type, constraint.span, substitutions);
			if ((switch (actual) {
				case TDynamic: true;
				default: false;
			}))
				fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Cannot construct "$name" with Dynamic for constrained type parameter "${constraint.parameter}"; its conformance must be known',
				span);
			if (!session.relations.satisfiesConstraint(actual, expected)) {
				var detail = session.relations.constraintFailure(actual, expected);
				fail(session.relations.recursiveCapabilityFailure(actual, expected)
					? DiagnosticCode.CONFORMANCE : DiagnosticCode.TYPE_CONSTRAINT,
					'Type argument for "${constraint.parameter}" on "$name" does not satisfy constraint "${SemanticSignature.type(expected)}"'
					+ (detail == null ? "" : ': $detail'),
					span);
			}
		}
	}

	static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		if (!source.exists(name))
			throw new InternalError('Missing map entry "$name"');
		return source.get(name);
	}

	public static function isSourceLocationParameter(argument:AstArgument):Bool
		return argument.optional && switch argument.type {
			case NamedType(StdlibNames.SOURCE_LOCATION): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));

	/**
	 * `pop` and `shift` as Haxe types them: `Null<T>`, null when the array is empty (the runtime operation itself requires an
	 * element). The receiver is evaluated once.
	 */
	function takeOrNull(receiver:TypedExpression, element:CompilerType, take:TypedExpression->TypedExpression,
			span:SourceSpan):TypedExpression {
		var resultType:CompilerType = switch element {
			case TNullable(_): element;
			default: CompilerTypes.nullable(element);
		};
		var id = new TypedLocal('$' + 'array-take:${session.currentContext.arrayTakeTemporary++}'),
			array = new TypedExpression(TLocal(id), receiver.type, span),
			empty = new TypedExpression(TEqual(new TypedExpression(TArrayLength(array), TInt, span),
				new TypedExpression(TIntLiteral(0), TInt, span)), TBool,
				span),
			taken = take(array),
			present = taken.type.match(TNullable(_)) ? taken : new TypedExpression(TNullableWrap(taken), resultType,
				span),
			nothing = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), resultType,
				span);
		return new TypedExpression(TBlockExpression([TVar(id, receiver, span)],
			new TypedExpression(TConditional(empty, nothing, present), resultType, span)),
			resultType, span);
	}

	/**
	 * Whether `value` is, at run time, a value of the type `targetName` (`value is Type`), or, when `exact`, of that class and
	 * not a subclass. Which names have a runtime type is `RuntimeTypes`'.
	 */
	public function typeTypeTest(valueExpression:AstExpression, targetName:String, exact:Bool, span:SourceSpan,
			scope:Scope):TypedExpression
		return typeTestOf(typeTestValue(valueExpression, scope), RuntimeTypes.of(session, targetName, span),
			exact ? Exact : Instance, span);

	/**
	 * `Std.isOfType(value, type)`, `Std.isExactType` and `Std.downcast`: `type` is an ordinary value, and a type value whose
	 * type is known where it is written (`Std.isOfType(x, Child)`) tests as `x is Child` does, narrowing included.
	 */
	function typeStdTypeTest(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			scope:Scope):TypedExpression {
		var shortName = name.substr(name.lastIndexOf(".") + 1);
		if (arguments.length != 2)
			fail(DiagnosticCode.CALL_FORM, 'Function "Std.$shortName" expects 2 arguments, got ${arguments.length}',
				span);
		var value = typeTestValue(arguments[0], scope),
			target = typeTestTarget(arguments[1], scope),
			// The type a cast to it gives, and whether it is a class (or, for `downcast`, an interface).
			castType:CompilerType = null,
			accepted = name == StdlibNames.STD_IS_OF_TYPE;
		if (target.held == null)
			switch target.type {
				case TInstance(NominalKind.Class, _, _):
					castType = target.type;
					accepted = true;
				case TInstance(NominalKind.Interface, _, _):
					castType = target.type;
					accepted = accepted || name == StdlibNames.STD_DOWNCAST;
				default:
			}
				else
				switch target.held.type {
					case TAbstract(kind, [described], _) | TNullable(TAbstract(kind, [described], _)) if (kind.name
						== StdlibNames.CLASS || kind.name == StdlibNames.TYPE_VALUE):
						castType = described;
						accepted = true;
					default:
				}
		if (!accepted)
			fail(DiagnosticCode.VALUE_CONVERSION, name == StdlibNames.STD_DOWNCAST
				? "Std.downcast expects a class or interface as its second argument"
				: "Std.isExactType expects a class as its second argument", span);
		function test(tested:TypedExpression, exact:Bool):TypedExpression
			return target.held == null ? typeTestOf(tested, target.type, exact ? Exact : Instance,
				span) : heldTypeTest(tested, target.held, exact, span);
		if (name != StdlibNames.STD_DOWNCAST)
			return test(value, name == StdlibNames.STD_IS_EXACT_TYPE);
		// `value` is evaluated once: test the held copy, then cast it or yield null.
		var held = new TypedLocal('$' + 'downcast:${span.start}'),
			heldValue = new TypedExpression(TLocal(held), TDynamic, span),
			result = CompilerTypes.nullable(castType);
		return new TypedExpression(TBlockExpression([TVar(held, value, span)],
			new TypedExpression(TConditional(test(heldValue, false),
			new TypedExpression(TNullableWrap(new TypedExpression(TCast(heldValue), castType, span)), result, span),
			new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), result, span)),
			result, span)),
			result, span);
	}

	/**
	 * What a type test's second argument tests for: the runtime type it names, when a type value's type is known where it is
	 * written (`type`), or the class or enum value it holds (`held`), tested at run time against the declarations the program
	 * has as values (`runtime.TypeTest`). A name written there reads as a type before an imported enum case of the same name
	 * (`Int(value)`, `String(value)`) does, as an expected type would choose it. A sized number (`Int16`) is a runtime type but
	 * no value yet, so its name reads as the type unless a local of that name hides it.
	 */
	function typeTestTarget(argument:AstExpression, scope:Scope):{type:Null<CompilerType>, held:Null<TypedExpression>} {
		switch argument {
			case Variable(name, span, reference):
				var written = reference == null ? name : reference.written ?? name;
				if ((written != name || compiler.ffi.NativeLayout.scalarTag(written) != null
					&& bodyTyper.localAt(argument, scope) == null)
					&& RuntimeTypes.namesType(session, written))
					return {type: RuntimeTypes.of(session, written, span), held: null};
			default:
		}
		var typed = typeExpressionValue(argument, scope);
		switch typed.expression {
			case TClassRef(declaration): return {type: RuntimeTypes.of(session, declaration, typed.span), held: null};
			default:
		}
		if (TypeValues.descriptorKind(typed.type) == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				"A type test expects a type as its second argument", typed.span));
		return {type: null, held: typed};
	}

	/** Whether `value` is of the type `type` holds, a value of `Class<T>`, `Enum<T>` or `TypeValue` that may be null. */
	function heldTypeTest(value:TypedExpression, type:TypedExpression, exact:Bool, span:SourceSpan):TypedExpression {
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.TYPE_TEST);
		var descriptor = new TypedExpression(TCast(type),
			CompilerTypes.nullableBareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)), span);
		return new TypedExpression(TCall(exact
			? StdlibNames.TYPE_TEST_IS_EXACT_INSTANCE : StdlibNames.TYPE_TEST_IS_INSTANCE,
			[value, descriptor]), TBool, span);
	}

	function typeTestValue(argument:AstExpression, scope:Scope):TypedExpression
		return bodyTyper.coerce(typeExpressionValue(argument, scope), TDynamic, "type test value",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);

	function typeTestOf(value:TypedExpression, target:CompilerType, kind:TypeTestKind, span:SourceSpan):TypedExpression
		return new TypedExpression(TTypeTest(value, target, kind), TBool, span);
}

/** A call of a built-in type's method the compiler implements, its arguments typed by the method's declaration. */
typedef BuiltinCall = {
	final receiver:TypedExpression;

	/** The arguments after the receiver, converted to the declared parameters; an omitted optional one is null. */
	final arguments:Array<TypedExpression>;

	/** The arguments as written, for the effects a closure argument has. */
	final written:Array<AstExpression>;

	final span:SourceSpan;
	final scope:Scope;
}

/** A map a loop walks, and whether the loop binds its keys, its values, or both. */
typedef MapLoopSource = {
	final map:TypedExpression;
	final bindsKey:Bool;
	final bindsValue:Bool;
}
