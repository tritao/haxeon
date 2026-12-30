package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.core.DiagnosticCode;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstEnumParameter;
import compiler.syntax.Ast.AstSwitchExpressionCase;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypeRelations;
import compiler.semantic.SemanticSignature;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.enums.EnumConformanceMethods;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.MemberAccess;
import compiler.types.typing.enums.EnumReflection;

typedef EnumConstructorInfo = {
	?aliasType:CompilerType,
	?aliasName:String,
	?caseName:String,
	enumName:String,
	index:Int,
	params:Array<AstEnumParameter>,
	typeParameters:Array<String>
};

/**
 * Calls involving enums (`CallResolver`): constructing a case, an enum's own static and instance methods, the case lookup of
 * a name, the `match` of a pattern, and the functions on an enum value (`enumIndex`, `enumEq`, ...).
 */
class EnumCalls {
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

	/** `value.match(pattern)` on an enum value. */
	public function isEnumMatchId(receiverId:TypedExprId, name:String, arguments:AstExprList):Bool
		return name == "match" && arguments.length == 1
			&& bodyTyper.activeBuilder.exprTypeAt(receiverId).match(TInstance(NominalKind.Enum, _, _));

	/**
	 * Whether `object` matches `pattern`: `switch object { case pattern: true; default: false }`, with `object` evaluated once.
	 * As in Haxe, the pattern binds no names.
	 */
	public function typeEnumMatchId(object:AstExpression, pattern:AstExpression, span:SourceSpan,
			scope:Scope):TypedExprId {
		var matched = session.numberedTemporary("__haxeon_match"),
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
			var typedId =
				bodyTyper.typeExpressionId(BlockExpression([TemporaryDeclaration(matched, null, object, span)],
				SwitchExpression(TemporaryVariable(matched, span), cases, BoolLiteral(false, span), span), span),
				scope);
			patterns.pop();
			return typedId;
		} catch (error:Exception) {
			patterns.pop();
			throw error;
		}
	}

	/**
	 * The `Type` function `name` (`Type.enumConstructor`, `Type.enumParameters`, `Type.enumIndex`, `Type.enumEq`) on the typed
	 * value `valueId`, with the call's other arguments: written out where its enum is known, else a call of the function `Type`
	 * declares, which finds the enum at run time.
	 */
	public function typeEnumValueFunctionId(name:String, valueId:TypedExprId, others:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			kind = enumValueFunction(name),
			expected = kind == "enumEq" ? 1 : 0;
		if (others.length != expected)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${expected + 1} arguments, got ${others.length + 1}', span);
		var valueType = b.exprTypeAt(valueId),
			typed:Array<TypedExprId> = [
				for (index in 0...others.length)
					bodyTyper.coerceId(bodyTyper.typeArgumentId(others, index, scope, valueType), valueType,
					'$name value', DiagnosticCode.ASSIGNMENT_OR_BINDING)
			];
		// On a type parameter's value (`T:EnumValue`), which enum it reads is the representation's: the elaboration pass chooses.
		if (TypeRepresentation.mentionsTypeParameter(valueType)) {
			var argMark = b.markExprs();
			b.pushExpr(valueId);
			for (other in typed)
				b.pushExpr(other);
			var count = b.exprStack.length - argMark;
			return b.emitParameterOperationIds(EnumReflection(name), b.commitExprs(argMark), count, switch kind {
				case "enumIndex": TInt;
				case "enumConstructor": TString;
				case "enumParameters": TArray(TDynamic);
				default: TBool;
			}, span);
		}
		return enumValueOperationId(name, valueId, typed, scope, span);
	}

	public function enumValueOperationId(name:String, valueId:TypedExprId, others:Array<TypedExprId>, scope:Scope,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			kind = enumValueFunction(name);
		if (kind == "enumEq")
			return typeEnumEqId(valueId, others[0], span);
		var type = EnumReflection.enumType(b.exprTypeAt(valueId));
		// An enum known only at run time is read there, by the function the call names.
		if (type == null)
			return b.emitCall1(name, runTimeEnumValueId(name, valueId, span), switch kind {
				case "enumIndex": TInt;
				case "enumConstructor": TString;
				default: CompilerTypes.ARRAY_DYNAMIC;
			}, span);
		valueId = bodyTyper.coerceId(valueId, type, '$name value', DiagnosticCode.ASSIGNMENT_OR_BINDING);
		return switch kind {
			case "enumConstructor": EnumReflection.constructorNameId(session, bodyTyper, valueId, type, scope, span);
			case "enumParameters": EnumReflection.parametersId(session, bodyTyper, valueId, type, scope, span);
			case "enumIndex": b.emitEnumIndexId(valueId, span);
			default: throw new InternalError('Unknown enum value function "$name"');
		};
	}

	/**
	 * Which of the functions on an enum value `name` calls (`enumIndex`, `enumConstructor`, `enumParameters`, `enumEq`), or null
	 * for any other name. Haxe's `Type` declares them, and `runtime.EnumOf` too, which is what `haxe.EnumValueTools` calls, so
	 * the tools load no more than the runtime module (`Type` loads `Reflect` and more). They are not `StdlibNames`: those are
	 * roots every build types, and these are typed only where a call reaches them.
	 */
	public static function enumValueFunction(name:String):Null<String>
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
	function typeEnumEqId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			leftType = b.exprTypeAt(leftId);
		if (EnumReflection.enumType(leftType) != null) {
			var helper = EnumEqualityGenerator.requestReflectiveName(session, leftType, span);
			return b.emitCall2(helper, leftId,
				bodyTyper.coerceId(rightId, leftType, "Type.enumEq value", DiagnosticCode.ASSIGNMENT_OR_BINDING),
				TBool, span);
		}
		var left = runTimeEnumValueId("Type.enumEq", leftId, span),
			right = bodyTyper.coerceId(rightId, TDynamic, "Type.enumEq value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
		return b.emitCall2("$enum-dynamic-reflect", left, right, TBool, span);
	}

	/**
	 * `valueId` as `Dynamic`, for the function `name` on an enum value to find its enum at run time. Only a `Dynamic` or
	 * `EnumValue` value is read there: any other type whose enum is unknown is no enum value, and Haxe rejects it where it is
	 * written.
	 */
	function runTimeEnumValueId(name:String, valueId:TypedExprId, span:SourceSpan):TypedExprId {
		var valueType = bodyTyper.activeBuilder.exprTypeAt(valueId),
			held = switch valueType {
				case TNullable(inner): inner;
				case type: type;
			};
		if (!held.match(TDynamic) && !TypeRelations.isEnumValueType(held))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$name requires an enum value, got "${compiler.semantic.SemanticSignature.display(valueType)}"',
				span));
		return bodyTyper.coerceId(valueId, TDynamic, '$name value', DiagnosticCode.ASSIGNMENT_OR_BINDING);
	}

	/**
	 * The method `name` the enum `owner` declares, or null when it is no enum or declares none: a read of that method's
	 * signature, so code that names it is typed again when it is added, removed or changed, and only then.
	 */
	public function declaredEnumMethod(owner:String, name:String):Null<AstFunction> {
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
	public function enumTypeNamed(written:String):Null<String> {
		if (session.hasEnum(written))
			return written;
		var referenced = calls.typeReference(written);
		return referenced != null && session.hasEnum(referenced) ? referenced : null;
	}

	/** A call of the enum `owner`'s static `method`: a helper function over the arguments alone. */
	public function typeEnumStaticCallId(owner:String, method:AstFunction, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		MemberAccess.enumMethod(session, owner, method, span);
		return typeEnumMethodCallId(CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(owner)), method,
			TypedExprId.NONE, arguments, [], owner + "." + method.name, span, scope, expectedType);
	}

	/**
	 * A call of `method`, which the enum `type` declares, under the enum's `substitutions`: a helper function that takes
	 * `receiverId` first when the method is an instance one. A method with type parameters of its own infers them from its
	 * arguments and expected result, as a generic class method does, and its helper is typed once per those arguments.
	 */
	public function typeEnumMethodCallId(type:CompilerType, method:AstFunction, receiverId:TypedExprId,
			arguments:AstExprList, substitutions:Map<String, CompilerType>, displayName:String, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			parameters = BodyTyper.functionTypeParameters(method),
			typeArguments:Array<CompilerType> = [],
			typedIds:Array<TypedExprId>;
		var semanticCallee = switch type {
			case TInstance(NominalKind.Enum, owner, _): owner.name + "." + method.name;
			default: displayName;
		};
		if (parameters.length == 0)
			typedIds = calls.callArguments.typeDeclaredCallArgumentsId(arguments, method, scope, displayName, span,
				substitutions, false, TypedExprId.NONE, semanticCallee);
		else {
			substitutions = CallArguments.copyMap(substitutions);
			var written = calls.callArguments.bindTypeArguments(method.name, parameters, substitutions, span);
			if (!written && expectedType != null
				&& !TypeRelations.equals(expectedType, TVoid))
				genericInstantiation.inferTypeParameters(method.result, expectedType, parameters, substitutions, span);
			var prepared = calls.callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, null,
				substitutions, written, null, semanticCallee),
				writtenCount = prepared.argumentIds.length;
			substitutions = prepared.substitutions;
			var expected = genericInstantiation.instantiateId(displayName, method, prepared.argumentIds, span, scope,
				substitutions);
			typedIds = [
				for (index in 0...prepared.argumentIds.length)
					index < writtenCount ? bodyTyper.coerceArgumentId(prepared.argumentIds[index], expected[index],
					displayName, index + 1) : prepared.argumentIds[index]
			];
			typeArguments = [for (parameter in parameters) CallArguments.requiredMapValue(substitutions, parameter)];
		}
		var result = session.declarations.types.resultType(method, substitutions),
			methodName = method.name,
			helper = session.representedName(compiler.types.CompilerTypes.fn(typeArguments, type, []),
				instance -> switch instance {
					case TFunction(arguments, enumType, _):
						EnumConformanceMethods.name(EnumConformanceMethods.request(session, enumType, methodName,
							span,
							arguments), methodName, arguments);
					default: throw new InternalError("An enum method's instance is no function type");
				}, true);
		session.invalidateUnknownCall(scope);
		var mark = b.markExprs();
		if (receiverId != TypedExprId.NONE)
			b.pushExpr(receiverId);
		for (id in typedIds)
			b.pushExpr(id);
		var count = b.exprStack.length - mark,
			start = b.commitExprs(mark),
			callId = b.emitCallIds(helper, start, count, result, span);
		switch type {
			case TInstance(NominalKind.Enum, owner, _):
				var resolvedName = compiler.semantic.EnumConstants.constantOf(methodName) ?? methodName;
				b.attachExprExtra(callId, TypedExprId.NONE, null, owner.name + "." + resolvedName);
			default:
		}
		return callId;
	}

	public function typeEnumConstructorId(name:String, arguments:AstExprList, expectedType:Null<CompilerType>,
			enumCase:EnumConstructorInfo, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			instance = enumCase.aliasType ?? enumInstanceOf(enumCase, expectedType),
			typedArgumentIds:Array<TypedExprId>;
		if (instance == null && enumCase.typeParameters.length == 0)
			instance = CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(enumCase.enumName));
		var namedArgs:Null<Array<NamedArguments.BoundNamedArgument>> = null;
		if (NamedArguments.any(arguments)) {
			if (session.keepsCheckedBodies)
				namedArgs = [];
			arguments = NamedArguments.bind([
				for (parameter in enumCase.params)
					({
						name: parameter.name ?? "",
						type: parameter.type,
						span: parameter.span,
						optional: parameter.optional
					}:AstArgument)
			], arguments, 0, name, namedArgs);
		}
		if (instance != null)
			arguments = VoidArguments.fillWritten(arguments, [
				for (parameter in enumCase.params)
					enumParameterType(enumCase.typeParameters, parameter, instance)
			], EmptyExpression(span));
		var required = requiredEnumParameters(enumCase.params);
		if (arguments.length < required || arguments.length > enumCase.params.length)
			fail(DiagnosticCode.CALL_FORM,
				'Enum constructor "$name" expects $required to ${enumCase.params.length} arguments, got ${arguments.length}',
				CallArguments.aritySpan(arguments, enumCase.params.length, span));
		if (instance == null) {
			var parameters = enumCase.typeParameters;
			var declared:Array<AstArgument> = [];
			for (parameter in enumCase.params)
				declared.push({optional: false, name: parameter.name ?? "", type: parameter.type,
					span: parameter.span});
			var prepared = calls.callArguments.typeGenericArgumentsId(parameters, declared, arguments, scope, span);
			typedArgumentIds = prepared.argumentIds;
			instance = genericInstantiation.constructedEnumType(enumCase.enumName, parameters, prepared.substitutions,
				span);
		} else
			typedArgumentIds = [
				for (index in 0...arguments.length)
					NamedArguments.isDefault(arguments, index) ? b.emitNullLiteral(TNull, span)
					: bodyTyper.typeArgumentId(arguments, index, scope,
					enumParameterType(enumCase.typeParameters, enumCase.params[index], instance))
			];
		// A Void value written for a type parameter nothing has fixed yet makes it Void, as one fixed already takes it.
		for (index in 0...typedArgumentIds.length)
			if (VoidArguments.isVoid(b.exprTypeAt(typedArgumentIds[index])))
				compiler.types.Monomorphs.close(enumParameterType(enumCase.typeParameters, enumCase.params[index],
					instance), TVoid);
		var expected = [
			for (parameter in enumCase.params)
				enumParameterType(enumCase.typeParameters, parameter, instance)
		];
		if (namedArgs != null) {
			var resolvedCaseName = enumCase.caseName ?? compiler.core.QualifiedName.last(name);
			var prefix = enumCase.enumName + "." + resolvedCaseName + ".";
			for (arg in namedArgs) {
				var paramType = arg.position < expected.length ? expected[arg.position] : null;
				b.recordSemanticSpan(arg.span, prefix + arg.name, paramType);
			}
		}
		while (typedArgumentIds.length < expected.length)
			typedArgumentIds.push(b.emitNullLiteral(TNull, span));
		var checked = session.nullSafety.active();
		typedArgumentIds = [for (index in 0...typedArgumentIds.length) {
			var parameter = enumCase.params[index];
			var use = (checked && parameter != null
				&& !parameter.optional) ? NullSafetyUse.ParameterOf(name, parameter.name ?? "") : Unchecked;
			bodyTyper.coerceArgumentId(typedArgumentIds[index], expected[index], name, index + 1, use);
		}];
		var resultType:CompilerType = enumCase.aliasType ?? session.monomorphs.closeReached(instance);
		if (enumCase.aliasType == null && expectedType != null && enumInstanceOf(enumCase, expectedType) != null)
			resultType = expectedType;
		for (index in 0...typedArgumentIds.length)
			typedArgumentIds[index] = session.representation.boundaryCastId(b, typedArgumentIds[index],
				session.representation.enumStorageType(enumCase.typeParameters, enumCase.params[index], resultType));
		session.enumRepresentations.discover(resultType);
		var mark = b.markExprs();
		for (id in typedArgumentIds)
			b.pushExpr(id);
		var start = b.commitExprs(mark);
		var id = b.emitEnumConstructIds(enumCase.enumName, enumCase.index, start, typedArgumentIds.length, resultType,
			span);
		if (enumCase.aliasName != null)
			b.attachExprExtra(id, TypedExprId.NONE, null, enumCase.aliasName);
		return id;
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
		var classDecl = session.classForField(DeclarationId.of(owner), field);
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
			var constructor = !path.contains(".") ? uniqueEnumCaseInfo(path, 0, candidate.span) : enumCaseInfo(path);
			return constructor == null || constructor.params.length > 0 ? -1 : constructor.index;
		}
		return -1;
	}

	public function enumCaseInfo(name:String):Null<EnumConstructorInfo> {
		var qualifier = compiler.core.QualifiedName.parent(name);
		if (qualifier == null)
			return null;
		var qualifiedType = session.declarations.enumQualifierType(qualifier),
			resolvedEnumId = enumId(qualifiedType);
		if (resolvedEnumId == null || !session.enumDecls.existsById(resolvedEnumId.symbol))
			return null;
		return enumCaseInfoResolved(qualifier, qualifiedType, resolvedEnumId, compiler.core.QualifiedName.last(name));
	}

	/** The constructor `caseName` of the enum `qualifier` names, as `enumCaseInfo` finds `qualifier.caseName`. */
	public function enumCaseInfoOf(qualifier:String, caseName:String):Null<EnumConstructorInfo> {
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
					caseName: caseName,
					enumName: enumName,
					index: index,
					params: declaration.cases[index].params,
					typeParameters: declaration.typeParameters
				};
		return null;
	}

	public function uniqueEnumCaseInfo(name:String, argumentCount:Int, span:SourceSpan):Null<EnumConstructorInfo> {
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
					caseName: enumCase.name,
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

	public static function enumName(type:Null<CompilerType>):Null<String>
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

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
