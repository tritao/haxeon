package compiler.types.typing.calls;

import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.NativeLayout;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypeRelations;
import compiler.semantic.SemanticSignature;
import compiler.core.StdlibNames;
import compiler.types.typing.RuntimeTypes;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.typing.ValuePlaceRules;
import compiler.types.typing.generators.HashGenerator;
import compiler.types.typing.TypeReflection;
import compiler.types.typing.TypeValues;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.enums.EnumCreation;
import compiler.types.typing.TypingSession;
import compiler.types.typing.generators.WireCodecGenerator;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.generators.CompareGenerator;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.ConversionResolver;

/**
 * The functions the compiler implements (`CallResolver`): the built-in functions, equality, comparison and hashing helpers,
 * type tests (`is`, `Std.isOfType`), runtime data, and the wire formats' encode and decode calls.
 */
@:nullSafety(Strict)
class BuiltinFunctionCalls {
	final calls:CallResolver;
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	public function new(calls:CallResolver, session:TypingSession, bodyTyper:BodyTyping) {
		this.calls = calls;
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	static function isFloatingMapKey(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation), TNullable(representation): isFloatingMapKey(representation);
			case TFloat, TNativeScalar("f32"): true;
			default: false;
		};

	/** `Hashing.hash` of `value`, with the helper its type asks for. */
	/** How `left` and `right`, of one `Comparable` type, are ordered, by the helper their type asks for (`CompareGenerator`). */
	public function compareCall(left:TypedExpression, right:TypedExpression, span:SourceSpan):TypedExpression {
		var helper = CompareGenerator.requestName(session, left.type, span);
		return new TypedExpression(TCall(helper, [left, right]), TInt, span);
	}

	public function hashCall(value:TypedExpression, span:SourceSpan):TypedExpression {
		var helper = HashGenerator.requestName(session, value.type, span);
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
			var helper = EnumEqualityGenerator.requestName(session, left.type, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		if (DeclaredConformance.usesEquality(session, left.type) && !typeParameter) {
			var helper = ValueEqualityGenerator.requestName(session, left.type, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		return new TypedExpression(TEqual(left, right), TBool, span);
	}

	public function typeRuntimeDataCall(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):Null<TypedExpression> {
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_ADDRESS)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.address expects 1 argument, got ${arguments.length}', span);
			return new TypedExpression(TRuntimeDataAddress(runtimeDataBytes(arguments.syntax(0), span)), TInt, span);
		}
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_LOAD_I32)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.loadI32 expects 1 argument, got ${arguments.length}', span);
			var address = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 0, scope), TInt,
				"runtime data address",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return new TypedExpression(TCall(StdlibNames.RUNTIME_DATA_LOAD_I32, [address]), TInt, span);
		}
		return null;
	}

	/** Lower calls to the stdlib declarations while retaining their identity for tooling. */
	public function typeWireCall(name:String, method:AstFunction, arguments:AstExprList, span:SourceSpan,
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
		if (calls.callArguments.bindTypeArguments(method.name, parameters, written, span))
			named = [for (parameter in parameters) CallArguments.requiredMapValue(written, parameter)];
		if (name == StdlibNames.RPC_METHOD_WIRE)
			return typeRpcDescriptor(name, arguments, span, scope,
				named == null ? expectedType : TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.RPC_METHOD),
				named), false);
		if (arguments.length != 1)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
		var format = json ? "JsonWire" : "MessagePack";
		if (method.name == "encode") {
			var value = calls.callArguments.typeCallArgument(arguments, 0, scope, named == null ? null : named[0]);
			if (named != null)
				value = bodyTyper.coerceArgument(value, named[0], name, 1);
			var encoder = codecName(value.type, span, json, true);
			return new TypedExpression(TCall(encoder, [value]), json ? TString : TBytes, span, false, null, null, name);
		}
		// The decoded type is the written one, or the expected `Result`'s value type: `var user:Result<User, WireError> =
		// MessagePack.decode(bytes)`, or `try`'s (`ExpressionTyper.propagatedExpectation`).
		var valueType = named != null ? named[0] : expectedValueType(format, expectedType, span);
		if (valueType == null || compiler.types.Monomorphs.isUnbound(valueType))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$format.decode needs the type it decodes: write it, $format.decode<T>(input), or expect a Result<T, WireError>',
				span));
		var inputType = json ? TString : TBytes,
			source = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 0, scope), inputType,
				'$format.decode input',
				DiagnosticCode.ASSIGNMENT_OR_BINDING),
			decoder = codecName(valueType, span, json, false);
		// The generated decoder throws a `WireFailure`, which `WireFailure.settle` returns as the `Err`.
		var inner = new Scope(scope), statements:Array<TypedStatement> = [];
		function hold(name:String, value:TypedExpression):AstExpression {
			var temporary = session.numberedTemporary(name),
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

	/**
	 * The name of the MessagePack, or with `json` the JSON, encoder (`encode`) or decoder of `type`, whose codec is requested for
	 * the type the code being typed stands for (`TypingSession.representedName`).
	 */
	function codecName(type:CompilerType, span:SourceSpan, json:Bool, encode:Bool):String {
		return session.representedName(type, known -> {
			var keyed = json ? WireCodecGenerator.requestJson(session, known,
				span) : WireCodecGenerator.request(session, known, span);
			return json ? (encode ? WireCodecGenerator.jsonEncodeName(keyed) : WireCodecGenerator.jsonDecodeName(keyed))
				: (encode ? WireCodecGenerator.encodeName(keyed) : WireCodecGenerator.decodeName(keyed));
		}, true);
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

	function typeRpcDescriptor(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, serviceMethod:Bool):TypedExpression {
		var count = serviceMethod ? 2 : 1;
		if (arguments.length != count)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects $count argument(s), got ${arguments.length}',
				span);
		var owner = StdlibNames.RPC_METHOD;
		if (expectedType != null)
			switch expectedType {
				case TInstance(NominalKind.Class, methodOwner, [request, response]) if (methodOwner.name == owner):
					var id = bodyTyper.coerceArgument(bodyTyper.typeArgument(arguments, 0, scope, TInt), TInt, name,
						1);
					var constructorArguments = [id], inner = new Scope(scope), statements:Array<TypedStatement> = [];
					for (type in [request, response]) {
						var keyed = session.helperType(type);
						constructorArguments.push(new TypedExpression(TFunctionRef(codecName(keyed, span, false, true)),
							TFunction([keyed], TBytes, []), span));
						// The generated decoder throws a `WireFailure`; the method's decoder returns it as the `Err`.
						var decoder =
							session.numberedTemporary("__haxeon_rpc_decoder" + constructorArguments.length + "_"),
							value = new TypedExpression(TFunctionRef(codecName(keyed, span, false, false)),
								TFunction([TBytes], keyed, []), span),
							binding = inner.define(decoder.name, value.type, span, true, null, false, null, decoder);
						bodyTyper.bindCell(binding, value.type);
						statements.push(TVar(binding.local, value, span));
						constructorArguments.push(bodyTyper.typeExpression(AnnotatedExpression(PrivateAccess,
							Call(StdlibNames.WIRE_FAILURE_DECODING, [TemporaryVariable(decoder, span)], span), span),
							inner));
					}
					var methodName = serviceMethod ? arguments.syntax(1) : NullLiteral(span);
					constructorArguments.push(bodyTyper.coerceArgument(calls.callArguments.typeExpressionValue(methodName,
						scope),
						TNullable(TString), name, 2));
					var constructor = session.signatures.required(owner + ".new");
					var typed = session.representation.adaptConstructorArguments(expectedType, owner, constructor,
						constructorArguments);
					session.invalidateUnknownCall(scope);
					return new TypedExpression(TBlockExpression(statements,
						new TypedExpression(TNew(owner, typed, true), expectedType, span)), expectedType, span, false,
						null, null, serviceMethod ? null : name);
				default:
			}
		throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
			"RpcMethod.wire needs its request and response types: write them, RpcMethod.wire<Request, Response>(id), or expect an RpcMethod<Request, Response>",
			span));
	}

	public function typeBuiltinCall(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType> = null):Null<TypedExpression> {
		if (name == "__reference_equal") {
			if (!span.file.isStandardLibrarySource)
				fail(DiagnosticCode.CONFORMANCE,
					'"__reference_equal" is a stdlib-only primitive; compare class references with ==', span);
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var left = calls.callArguments.typeCallArgument(arguments, 0, scope),
				right = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 1, scope), left.type,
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
			var array = calls.callArguments.typeCallArgument(arguments, 0, scope);
			if (!(switch array.type {
				case TArray(_): true;
				default: false;
			}))
				fail(DiagnosticCode.CONFORMANCE,
				'"__array_clear_slot" clears an array element, got "${compiler.semantic.SemanticSignature.display(array.type)}"',
				span);
			var index = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 1, scope), TInt,
				"array index",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return new TypedExpression(TCall("__array_clear_slot", [array, index]), TVoid, span);
		}
		if (name == "$value.place") {
			if (arguments.length != 1)
				throw new InternalError("Invalid compiler-generated place binding");
			var value = calls.callArguments.typeCallArgument(arguments, 0, scope);
			ValuePlaceRules.requireWritable(session, value, span);
			return new TypedExpression(TCall("$value.place", [value]), value.type, span);
		}

		if (StdlibNames.names(name, StdlibNames.EQUALITY_EQUALS)
			|| StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE)
			|| StdlibNames.names(name, StdlibNames.HASHING_KEY_EQUALS)) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var left = calls.callArguments.typeCallArgument(arguments, 0, scope),
				right = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 1, scope, left.type), left.type,
					"structural equality operand", DiagnosticCode.ASSIGNMENT_OR_BINDING);
			// On a type parameter's value, which equality applies is the representation's: the elaboration pass chooses it.
			if (TypeRepresentation.mentionsTypeParameter(left.type))
				return new TypedExpression(TParameterOperation(Equality(name), [left, right]), TBool, span);
			return equalityCall(name, left, right, span);
		}
		if (StdlibNames.names(name, StdlibNames.HASHING_HASH)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
			var value = calls.callArguments.typeCallArgument(arguments, 0, scope);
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
			var left = calls.callArguments.typeCallArgument(arguments, 0, scope),
				right = bodyTyper.coerce(bodyTyper.typeArgument(arguments, 1, scope, left.type), left.type,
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
				calls.callArguments.bindTypeArguments(name, ["T"], written, span);
			return bodyTyper.typeExpression(DiffIntrinsics.expand(session, name, written.get("T"), arguments.toSyntax(),
				span,
				argument -> calls.callArguments.typeExpressionValue(argument, scope).type,
				argument -> calls.callArguments.typeExpressionValue(argument, scope)),
				scope, expectedType);
		}
		if (EnumCreation.handles(name)) {
			var expanded = EnumCreation.expand(session, name, arguments.toSyntax(), span, expectedType);
			if (expanded != null)
				return bodyTyper.typeExpression(expanded, scope, expectedType);
			// An enum held as a value is created by `runtime.EnumOf`'s own code, through the enum's descriptor.
			var held = EnumCreation.held(name);
			return held == null ? null : calls.typeIntrinsicCallAs(name, held, arguments, span, scope, expectedType);
		}
		// The natives are ordinary calls; the code calling one asks for the enum or class creators it calls.
		if (name == EnumCreation.CREATE_NATIVE)
			EnumEqualityGenerator.requestCreators(session, span);
		else if (name == TypeReflection.CREATE_NATIVE || name == TypeReflection.CREATE_EMPTY_NATIVE)
			TypeReflection.requestCreators(session, span, name == TypeReflection.CREATE_EMPTY_NATIVE);
		if (TypeReflection.handles(name))
			// A class held as a value is made by `runtime.ClassOf`'s own code, through the class's descriptor.
			return TypeReflection.type(session, name, arguments, span,
				expression -> bodyTyper.typeExpression(expression, scope, expectedType),
				held -> calls.typeIntrinsicCallAs(name, held, arguments, span, scope, expectedType));
		if (EnumCalls.enumValueFunction(name) != null) {
			if (arguments.length == 0)
				fail(DiagnosticCode.CALL_FORM,
					'Function "$name" expects ${EnumCalls.enumValueFunction(name) == "enumEq" ? 2 : 1} arguments, got 0',
					span);
			return calls.enums.typeEnumValueFunction(name, calls.callArguments.typeCallArgument(arguments, 0, scope),
				arguments.slice(1), span,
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
			var left = calls.callArguments.typeCallArgument(arguments, 0, scope),
				right = bodyTyper.typeArgument(arguments, 1, scope, left.type);
			if (TypeRelations.equals(left.type, TString) && TypeRelations.equals(right.type, TString))
				return new TypedExpression(TCall("__string_compare_full", [left, right]), TInt, span);
			return null;
		}
		if (name == StdlibNames.MATH_CEIL) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.ceil" expects 1 argument, got ${arguments.length}',
					span);
			var value = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 0, scope), TFloat,
				"Math.ceil value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("ceil", "v"));
			return new TypedExpression(TCall("__math_ceil", [value]), TInt, span);
		}
		if (name == StdlibNames.MATH_FLOOR) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.floor" expects 1 argument, got ${arguments.length}',
					span);
			var value = bodyTyper.coerce(calls.callArguments.typeCallArgument(arguments, 0, scope), TFloat,
				"Math.floor value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("floor", "v"));
			return new TypedExpression(TCall("__math_floor", [value]), TInt, span);
		}
		if (name == StdlibNames.STD_INT) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Std.int" expects 1 argument, got ${arguments.length}', span);
			var value = ConversionResolver.plainValue(bodyTyper.typeArgument(arguments, 0, scope), bodyTyper);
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
			var bytes = calls.callArguments.typeCallArgument(arguments, 0, scope);
			switch bytes.type {
				case THlBytes, TAbstract(_, _, THlBytes):
				default:
					fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects hl.Bytes data", bytes.span);
			}
			bytes = session.representation.boundaryCast(bytes, THlBytes);
			var length = ConversionResolver.plainValue(bodyTyper.typeArgument(arguments, 1, scope, TInt),
				bodyTyper);
			if (!TypeRelations.equals(length.type, TInt))
				fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects an Int length", length.span);
			return new TypedExpression(TCall("__string_from_bytes", [bytes, length]), TString, span);
		}
		if (name == StdlibNames.STRING_FROM_CHAR_CODE) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM,
					'Function "String.fromCharCode" expects 1 argument, got ${arguments.length}', span);
			// Where the runtime has no native for it (Wasm), the stdlib implements it in Haxe.
			var library = session.signatureOf(StdlibNames.STRING_CODES_FROM_CHAR_CODE);
			if (library != null) {
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.STRING_CODES);
				return new TypedExpression(TCall(StdlibNames.STRING_CODES_FROM_CHAR_CODE,
					calls.callArguments.typeDeclaredCallArguments(arguments, library, scope,
					StdlibNames.STRING_CODES_FROM_CHAR_CODE,
					span)),
					TString, span);
			}
			var code = ConversionResolver.plainValue(bodyTyper.typeArgument(arguments, 0, scope, TInt),
				bodyTyper);
			if (!TypeRelations.equals(code.type, TInt))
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
			var high = runtimeDataHexDigit(encoded.charCodeAt(index * 2) ?? -1),
				low = runtimeDataHexDigit(encoded.charCodeAt(index * 2 + 1) ?? -1);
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
	function typeStdTypeTest(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExpression {
		var shortName = name.substr(name.lastIndexOf(".") + 1);
		if (arguments.length != 2)
			fail(DiagnosticCode.CALL_FORM, 'Function "Std.$shortName" expects 2 arguments, got ${arguments.length}',
				span);
		var value = testValue(calls.callArguments.typeCallArgument(arguments, 0, scope)),
			target = typeTestTarget(arguments.syntax(1), scope),
			// The type a cast to it gives, and whether it is a class (or, for `downcast`, an interface).
			castType:Null<CompilerType> = null,
			accepted = name == StdlibNames.STD_IS_OF_TYPE,
			targetHeld = target.held,
			targetType = target.type;
		if (targetHeld == null) {
			if (targetType != null)
				switch targetType {
					case TInstance(NominalKind.Class, _, _):
						castType = targetType;
						accepted = true;
					case TInstance(NominalKind.Interface, _, _):
						castType = targetType;
						accepted = accepted || name == StdlibNames.STD_DOWNCAST;
					default:
				}
		} else
			switch targetHeld.type {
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
		final resolvedHeld = targetHeld;
		final resolvedType = targetType;
		function test(tested:TypedExpression, exact:Bool):TypedExpression {
			var h = resolvedHeld;
			if (h != null)
				return heldTypeTest(tested, h, exact, span);
			var t = resolvedType;
			if (t == null)
				throw new InternalError("Type test target has neither type nor held expression");
			return typeTestOf(tested, t, exact ? Exact : Instance, span);
		}
		if (name != StdlibNames.STD_DOWNCAST)
			return test(value, name == StdlibNames.STD_IS_EXACT_TYPE);
		if (castType == null)
			throw new InternalError("Std.downcast target has no cast type");
		// `value` is evaluated once: test the held copy, then cast it or yield null.
		var held = new TypedLocal(session.temporaryName('$' + 'downcast:')),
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
		var typed = calls.callArguments.typeExpressionValue(argument, scope);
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
		return testValue(calls.callArguments.typeExpressionValue(argument, scope));

	function testValue(value:TypedExpression):TypedExpression
		return bodyTyper.coerce(value, TDynamic, "type test value",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);

	function typeTestOf(value:TypedExpression, target:CompilerType, kind:TypeTestKind, span:SourceSpan):TypedExpression
		return new TypedExpression(TTypeTest(value, target, kind), TBool, span);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
