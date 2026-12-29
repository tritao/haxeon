package compiler.types.typing.calls;

import std.text.StringBuilder;
import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.syntax.Ast.AstType;
import compiler.core.Source.SourceSpan;
import compiler.ffi.NativeLayout;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.analysis.FlowAnalysis;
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
import compiler.types.typing.generators.RpcServiceTyping;
import compiler.types.typing.generators.WireCodecGenerator;
import compiler.types.typing.generators.WireCodecGenerator.CodecFormat;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.generators.CompareGenerator;
import compiler.core.HxonEmbed;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.ConversionResolver;
import compiler.types.typing.HxonTyper;

/**
 * The functions the compiler implements (`CallResolver`): the built-in functions, equality, comparison and hashing helpers,
 * type tests (`is`, `Std.isOfType`), runtime data, and the wire formats' encode and decode calls.
 */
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

	/** How `leftId` and `rightId`, of one `Comparable` type, are ordered, by the helper their type asks for (`CompareGenerator`). */
	public function compareCallId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			helper = CompareGenerator.requestName(session, b.exprTypeAt(leftId), span);
		return b.emitCallIds(helper, b.commitExprIds([leftId, rightId]), 2, TInt, span);
	}

	/** `Hashing.hash` of `valueId`, with the helper its type asks for. */
	public function hashCallId(valueId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			helper = HashGenerator.requestName(session, b.exprTypeAt(valueId), span);
		return b.emitCallIds(helper, b.commitExprIds([valueId]), 1, TInt, span);
	}

	/**
	 * `leftId` compared with `rightId`, already converted to `leftId`'s type, by the equality intrinsic `name` (`Equality.equals`,
	 * `Equality.sameForChange` or `Hashing.keyEquals`), with the helper their type asks for.
	 */
	public function equalityCallId(name:String, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			leftType = b.exprTypeAt(leftId),
			mapKeyEquality = StdlibNames.names(name, StdlibNames.HASHING_KEY_EQUALS);
		if ((StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE)) && (switch leftType {
			case TTypeParameter(_, _) | TDynamic: true;
			default: false;
		}))
			return b.emitCallIds("$reactive.changeEquals", b.commitExprIds([leftId, rightId]), 2, TBool, span);
		if (mapKeyEquality && !DeclaredConformance.supportsHash(session, leftType))
			fail(DiagnosticCode.CONFORMANCE,
				DeclaredConformance.capabilityError(session, leftType, StdlibNames.HASHABLE), span);
		if ((mapKeyEquality || StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE))
			&& isFloatingMapKey(leftType))
			return b.emitCallIds("$map.floatKeyEquals", b.commitExprIds([leftId, rightId]), 2, TBool, span);
		if ((switch (leftType) {
			case TDynamic: true;
			default: false;
		})) {
			var rightDynId = bodyTyper.coerceId(rightId, TDynamic, "dynamic equality operand",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return b.emitCallIds("__dynamic_equal", b.commitExprIds([leftId, rightDynId]), 2, TBool, span);
		}
		var explicitEquality = StdlibNames.names(name, StdlibNames.EQUALITY_EQUALS);
		if (explicitEquality && !DeclaredConformance.supportsEquality(session, leftType))
			fail(DiagnosticCode.CONFORMANCE,
				DeclaredConformance.capabilityError(session, leftType, StdlibNames.EQUATABLE),
				span);
		if (explicitEquality) {
			// A plain abstract compares as its representation, as its == does.
			var leftValueId = DeclaredConformance.abstractEqualityOperandId(session, b, leftId),
				rightValueId = DeclaredConformance.abstractEqualityOperandId(session, b, rightId);
			if (leftValueId != TypedExprId.NONE && rightValueId != TypedExprId.NONE) {
				leftId = leftValueId;
				rightId = rightValueId;
				leftType = b.exprTypeAt(leftId);
			}
		}
		if (!explicitEquality && !mapKeyEquality && DeclaredConformance.usesIdentityEquality(leftType))
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		var structType = switch leftType {
			case TNullable(element) if (session.relations.isStruct(element)): element;
			default: leftType;
		};
		var typeParameter = switch leftType {
			case TTypeParameter(_, _): true;
			default: false;
		};
		if (session.relations.isStruct(structType) && !DeclaredConformance.supportsEquality(session, structType))
			fail(DiagnosticCode.CONFORMANCE,
				'Struct "${compiler.semantic.SemanticSignature.display(structType)}" does not conform to Equatable',
				span);
		var enumType = switch leftType {
			case TInstance(NominalKind.Enum, _, _): true;
			case TNullable(TInstance(NominalKind.Enum, _, _)): true;
			default: false;
		};
		if (enumType) {
			if (!DeclaredConformance.supportsEquality(session, leftType))
				fail(DiagnosticCode.CONFORMANCE,
					'Enum "${compiler.semantic.SemanticSignature.display(leftType)}" does not conform to Equatable',
					span);
			var helper = EnumEqualityGenerator.requestName(session, leftType, span);
			return b.emitCallIds(helper, b.commitExprIds([leftId, rightId]), 2, TBool, span);
		}
		if (DeclaredConformance.usesEquality(session, leftType) && !typeParameter) {
			var helper = ValueEqualityGenerator.requestName(session, leftType, span);
			return b.emitCallIds(helper, b.commitExprIds([leftId, rightId]), 2, TBool, span);
		}
		return b.emitBinary(KEqual, leftId, rightId, TBool, span);
	}

	public function typeRuntimeDataCallId(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_ADDRESS)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.address expects 1 argument, got ${arguments.length}', span);
			return b.emitRuntimeDataAddress(runtimeDataBytes(arguments.syntax(0), span), span);
		}
		if (StdlibNames.names(name, StdlibNames.RUNTIME_DATA_LOAD_I32)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'RuntimeData.loadI32 expects 1 argument, got ${arguments.length}', span);
			var addressId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 0, scope), TInt,
				"runtime data address",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return b.emitCallIds(StdlibNames.RUNTIME_DATA_LOAD_I32, b.commitExprIds([addressId]), 1, TInt, span);
		}
		return TypedExprId.NONE;
	}

	/** Lower calls to the stdlib declarations while retaining their identity for tooling. */
	public function typeWireCallId(name:String, method:AstFunction, arguments:AstExprList, span:SourceSpan,
			scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		switch name {
			case StdlibNames.JSON_SCHEMA_OF, StdlibNames.JSON_SCHEMA_TO_JSON:
				return typeJsonSchemaId(name, method, arguments, span);
			case StdlibNames.SERVICE_DISPATCH_OF, StdlibNames.SERVICE_DISPATCH_OF_ASYNC:
				var service = writtenTypeArgument(method, span),
					dispatchId = RpcServiceTyping.typeDispatchId(session, bodyTyper, service, arguments, span, scope,
						name == StdlibNames.SERVICE_DISPATCH_OF_ASYNC);
				bodyTyper.activeBuilder.attachExprExtra(dispatchId, -1, null, name);
				return dispatchId;
			default:
		}
		var codecFormat:CodecFormat = switch name {
			case StdlibNames.JSON_WIRE_ENCODE, StdlibNames.JSON_WIRE_DECODE: JsonWire;
			case StdlibNames.JSON_ENCODE, StdlibNames.JSON_DECODE: Json;
			case StdlibNames.TOML_DECODE: Toml;
			case StdlibNames.MESSAGE_PACK_ENCODE, StdlibNames.MESSAGE_PACK_DECODE,
				StdlibNames.RPC_METHOD_WIRE: MessagePack;
			default: return TypedExprId.NONE;
		};
		var b = bodyTyper.activeBuilder;
		// Type arguments written for the call (`MessagePack.decode<User>(bytes)`) name the type; else the value or the
		// expected type gives it.
		var parameters = BodyTyper.functionTypeParameters(method),
			written:Map<String, CompilerType> = [],
			named:Null<Array<CompilerType>> = null;
		if (calls.callArguments.bindTypeArguments(method.name, parameters, written, span))
			named = [for (parameter in parameters) CallArguments.requiredMapValue(written, parameter)];
		if (name == StdlibNames.RPC_METHOD_WIRE)
			return typeRpcDescriptorId(name, arguments, span, scope,
				named == null ? expectedType : TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.RPC_METHOD),
				named), false);
		if (arguments.length != 1)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
		var format = switch codecFormat {
			case MessagePack: "MessagePack";
			case JsonWire: "JsonWire";
			case Json: "Json";
			case Toml: "Toml";
		};
		var textFormat = codecFormat != MessagePack,
			isEncode = name == StdlibNames.MESSAGE_PACK_ENCODE || name == StdlibNames.JSON_WIRE_ENCODE
				|| name == StdlibNames.JSON_ENCODE;
		if (isEncode) {
			var valueId = calls.callArguments.typeCallArgumentId(arguments, 0, scope, named == null ? null : named[0]);
			if (named != null)
				valueId = bodyTyper.coerceArgumentId(valueId, named[0], name, 1);
			var encoder = codecName(b.exprTypeAt(valueId), span, codecFormat, true);
			var callId = b.emitCallIds(encoder, b.commitExprIds([valueId]), 1, textFormat ? TString : TBytes, span);
			b.attachExprExtra(callId, -1, null, name);
			return callId;
		}
		// The decoded type is the written one, or the expected `Result`'s value type: `var user:Result<User, WireError> =
		// MessagePack.decode(bytes)`, or `try`'s (`ExpressionTyper.propagatedExpectation`).
		var valueType = named != null ? named[0] : expectedValueType(format, expectedType, span);
		if (valueType == null || compiler.types.Monomorphs.isUnbound(valueType))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$format.decode needs the type it decodes: write it, $format.decode<T>(input), or expect a Result<T, WireError>',
				span));
		var inputType = textFormat ? TString : TBytes,
			sourceId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 0, scope), inputType,
				'$format.decode input',
				DiagnosticCode.ASSIGNMENT_OR_BINDING),
			decoder = codecName(valueType, span, codecFormat, false);
		// The generated decoder throws a `WireFailure`, which `WireFailure.settle` returns as the `Err`.
		var inner = Scope.open(scope), stmtMark = b.markStmts();
		function hold(tempName:String, heldId:TypedExprId):AstExpression {
			var heldType = b.exprTypeAt(heldId),
				temporary = session.numberedTemporary(tempName),
				binding = inner.define(temporary.name, heldType, span, true, null, false, null, temporary);
			bodyTyper.bindCell(binding, heldType);
			b.pushStmt(b.emitVarId(binding.local, heldId, span));
			return TemporaryVariable(temporary, span);
		}
		var decode = hold("__haxeon_wire_decode",
			b.emitFunctionRef(decoder, TFunction([inputType], valueType, []), span)),
			input = hold("__haxeon_wire_input", sourceId),
			settledId = bodyTyper.typeExpressionId(AnnotatedExpression(PrivateAccess,
				Call(StdlibNames.WIRE_FAILURE_SETTLE, [decode, input], span), span), inner, expectedType);
		var blockId = b.emitBlockSince(stmtMark, settledId, b.exprTypeAt(settledId), span);
		b.attachExprExtra(blockId, -1, null, name);
		return blockId;
	}

	/** The one type argument written for the call at `span` of `method`, or null for none. */
	function writtenTypeArgument(method:AstFunction, span:SourceSpan):Null<CompilerType> {
		var parameters = BodyTyper.functionTypeParameters(method), written:Map<String, CompilerType> = [];
		return calls.callArguments.bindTypeArguments(method.name, parameters, written, span)
			? written.get(parameters[0]) : null;
	}

	/** `JsonSchema.toJson<T>()`: the constant text the schema helper of `T` returns; `JsonSchema.of<T>()`: the value it reads as. */
	function typeJsonSchemaId(name:String, method:AstFunction, arguments:AstExprList, span:SourceSpan):TypedExprId {
		var type = writtenTypeArgument(method, span), shown = compiler.core.QualifiedName.last(name);
		if (type == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
				'JsonSchema.$shown needs the type it describes: write it, JsonSchema.$shown<T>()', span));
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 0 arguments, got ${arguments.length}', span);
		var b = bodyTyper.activeBuilder,
			helper = session.representedName(type, known -> WireCodecGenerator.requestSchema(session, known, span),
				true),
			id = b.emitCallIds(helper, 0, 0, TString, span);
		if (name == StdlibNames.JSON_SCHEMA_OF)
			id = b.emitCall1(StdlibNames.JSON_SCHEMA_PARSE, id,
				TInstance(NominalKind.Enum, DeclarationId.of(StdlibNames.JSON_VALUE), []), span);
		b.attachExprExtra(id, -1, null, name);
		return id;
	}

	/**
	 * The name of the encoder (`encode`) or decoder of `type` for `format`, whose codec is requested for the type the code
	 * being typed stands for (`TypingSession.representedName`).
	 */
	function codecName(type:CompilerType, span:SourceSpan, format:CodecFormat, encode:Bool):String {
		return session.representedName(type, known -> {
			var keyed = WireCodecGenerator.requestForFormat(session, known, span, format);
			return encode ? WireCodecGenerator.encodeNameFor(keyed, format) : WireCodecGenerator.decodeNameFor(keyed,
				format);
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

	function typeRpcDescriptorId(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, serviceMethod:Bool):TypedExprId {
		var count = serviceMethod ? 2 : 1;
		if (arguments.length != count)
			fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects $count argument(s), got ${arguments.length}',
				span);
		var owner = StdlibNames.RPC_METHOD,
			b = bodyTyper.activeBuilder;
		if (expectedType != null)
			switch expectedType {
				case TInstance(NominalKind.Class, methodOwner, [request, response]) if (methodOwner.name == owner):
					var id = bodyTyper.coerceArgumentId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt), TInt, name,
						1);
					var constructorArgumentIds = [id], inner = Scope.open(scope), stmtMark = b.markStmts();
					for (type in [request, response]) {
						var keyed = session.helperType(type);
						constructorArgumentIds.push(b.emitFunctionRef(codecName(keyed, span, MessagePack, true),
							TFunction([keyed], TBytes, []), span));
						// The generated decoder throws a `WireFailure`; the method's decoder returns it as the `Err`.
						var decoder =
							session.numberedTemporary("__haxeon_rpc_decoder" + constructorArgumentIds.length + "_"),
							decoderType = TFunction([TBytes], keyed, []),
							valueId = b.emitFunctionRef(codecName(keyed, span, MessagePack, false), decoderType, span),
							binding = inner.define(decoder.name, decoderType, span, true, null, false, null, decoder);
						bodyTyper.bindCell(binding, decoderType);
						b.pushStmt(b.emitVarId(binding.local, valueId, span));
						constructorArgumentIds.push(bodyTyper.typeExpressionId(AnnotatedExpression(PrivateAccess,
							Call(StdlibNames.WIRE_FAILURE_DECODING, [TemporaryVariable(decoder, span)], span), span),
							inner));
					}
					var methodName = serviceMethod ? arguments.syntax(1) : NullLiteral(span);
					constructorArgumentIds.push(bodyTyper.coerceArgumentId(calls.callArguments
						.typeExpressionValueId(methodName, scope),
						TNullable(TString), name, 2));
					var constructor = session.signatures.required(owner + ".new");
					var typedIds = session.representation.adaptConstructorArgumentsId(b, expectedType, owner,
						constructor, constructorArgumentIds);
					session.invalidateUnknownCall(scope);
					var newId = b.emitNewIds(owner, true, b.commitExprIds(typedIds), typedIds.length, expectedType,
						span);
					var blockId = b.emitBlockSince(stmtMark, newId, expectedType, span);
					if (!serviceMethod)
						b.attachExprExtra(blockId, -1, null, name);
					return blockId;
				default:
			}
		throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
			"RpcMethod.wire needs its request and response types: write them, RpcMethod.wire<Request, Response>(id), or expect an RpcMethod<Request, Response>",
			span));
	}

	public function typeBuiltinCallId(name:String, arguments:AstExprList, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType> = null):TypedExprId {
		if (name == HxonEmbed.CALL)
			return HxonTyper.typeId(calls, session, bodyTyper, arguments, span, scope, expectedType);
		if (name == StdlibNames.JSON_ENCODE || name == StdlibNames.JSON_DECODE || name == StdlibNames.TOML_DECODE
			|| name == StdlibNames.JSON_SCHEMA_OF || name == StdlibNames.JSON_SCHEMA_TO_JSON
			|| name == StdlibNames.SERVICE_DISPATCH_OF || name == StdlibNames.SERVICE_DISPATCH_OF_ASYNC) {
			var method = session.signatureOf(name);
			if (method != null) {
				var generatedId = typeWireCallId(name, method, arguments, span, scope, expectedType);
				if (generatedId != TypedExprId.NONE)
					return generatedId;
			}
		}
		var b = bodyTyper.activeBuilder;
		if (name == "__reference_equal") {
			if (!span.file.isStandardLibrarySource)
				fail(DiagnosticCode.CONFORMANCE,
					'"__reference_equal" is a stdlib-only primitive; compare class references with ==', span);
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var leftId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				leftType = b.exprTypeAt(leftId),
				rightId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 1, scope), leftType,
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
			if (!isReferenceIdentityType(leftType))
				fail(DiagnosticCode.CONFORMANCE,
					'Reference identity requires a managed object reference, got "${compiler.semantic.SemanticSignature.display(leftType)}"',
					span);
			return b.emitCallIds("__reference_equal", b.commitExprIds([leftId, rightId]), 2, TBool, span);
		}
		if (name == "__array_clear_slot") {
			if (!span.file.isStandardLibrarySource)
				fail(DiagnosticCode.CONFORMANCE, '"__array_clear_slot" is a stdlib-only primitive', span);
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var arrayId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				arrayType = b.exprTypeAt(arrayId);
			if (!(switch arrayType {
				case TArray(_): true;
				default: false;
			}))
				fail(DiagnosticCode.CONFORMANCE,
				'"__array_clear_slot" clears an array element, got "${compiler.semantic.SemanticSignature.display(arrayType)}"',
				span);
			var indexId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 1, scope), TInt,
				"array index",
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			return b.emitCallIds("__array_clear_slot", b.commitExprIds([arrayId, indexId]), 2, TVoid, span);
		}
		if (name == "$value.place") {
			if (arguments.length != 1)
				throw new InternalError("Invalid compiler-generated place binding");
			var valueId = calls.callArguments.typeCallArgumentId(arguments, 0, scope);
			ValuePlaceRules.requireWritableId(session, b, valueId, span);
			return b.emitCallIds("$value.place", b.commitExprIds([valueId]), 1, b.exprTypeAt(valueId), span);
		}

		if (StdlibNames.names(name, StdlibNames.EQUALITY_EQUALS)
			|| StdlibNames.names(name, StdlibNames.EQUALITY_SAME_FOR_CHANGE)
			|| StdlibNames.names(name, StdlibNames.HASHING_KEY_EQUALS)) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var leftId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				leftType = b.exprTypeAt(leftId),
				rightId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 1, scope, leftType), leftType,
					"structural equality operand", DiagnosticCode.ASSIGNMENT_OR_BINDING);
			// On a type parameter's value, which equality applies is the representation's: the elaboration pass chooses it.
			if (TypeRepresentation.mentionsTypeParameter(leftType))
				return b.emitParameterOperationIds(Equality(name), b.commitExprIds([leftId, rightId]), 2, TBool, span);
			return equalityCallId(name, leftId, rightId, span);
		}
		if (StdlibNames.names(name, StdlibNames.HASHING_HASH)) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 1 argument, got ${arguments.length}', span);
			var valueId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				valueType = b.exprTypeAt(valueId);
			if (!DeclaredConformance.supportsHash(session, valueType))
				fail(DiagnosticCode.CONFORMANCE,
					DeclaredConformance.capabilityError(session, valueType, StdlibNames.HASHABLE),
					span);
			// A type parameter's value hashes as its representation does: the elaboration pass chooses the helper.
			if (TypeRepresentation.mentionsTypeParameter(valueType))
				return b.emitParameterOperationIds(Hash, b.commitExprIds([valueId]), 1, TInt, span);
			return hashCallId(valueId, span);
		}
		if (StdlibNames.names(name, StdlibNames.COMPARISON_COMPARE)) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM, 'Function "$name" expects 2 arguments, got ${arguments.length}', span);
			var leftId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				leftType = b.exprTypeAt(leftId),
				rightId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 1, scope, leftType), leftType,
					"compared value", DiagnosticCode.ASSIGNMENT_OR_BINDING);
			if (!DeclaredConformance.supportsCompare(session, leftType))
				fail(DiagnosticCode.CONFORMANCE,
					DeclaredConformance.capabilityError(session, leftType, StdlibNames.COMPARABLE), span);
			// A type parameter's values compare as their representation does: the elaboration pass chooses the helper.
			if (TypeRepresentation.mentionsTypeParameter(leftType))
				return b.emitParameterOperationIds(Compare, b.commitExprIds([leftId, rightId]), 2, TInt, span);
			return compareCallId(leftId, rightId, span);
		}
		if (DiffIntrinsics.handles(name)) {
			// `Diff.all<T>()` names its type as a type argument.
			var written:Map<String, CompilerType> = [];
			if (StdlibNames.names(name, StdlibNames.DIFF_ALL))
				calls.callArguments.bindTypeArguments(name, ["T"], written, span);
			return bodyTyper.typeExpressionId(DiffIntrinsics.expand(session, name, written.get("T"),
				arguments.toSyntax(), span,
				argument -> b.exprTypeAt(calls.callArguments.typeExpressionValueId(argument, scope)),
				argument -> compiler.types.typing.keypaths.KeyPathTyping.knownId(session, b,
				calls.callArguments.typeExpressionValueId(argument, scope)),
				argument -> DiffIntrinsics.readsInPlaceId(b,
				calls.callArguments.typeExpressionValueId(argument, scope))),
				scope, expectedType);
		}
		if (EnumCreation.handles(name)) {
			var expanded = EnumCreation.expand(session, name, arguments.toSyntax(), span, expectedType);
			if (expanded != null)
				return bodyTyper.typeExpressionId(expanded, scope, expectedType);
			// An enum held as a value is created by `runtime.EnumOf`'s own code, through the enum's descriptor.
			var held = EnumCreation.held(name);
			return held == null ? TypedExprId.NONE : calls.typeIntrinsicCallAsId(name, held, arguments, span, scope,
				expectedType);
		}
		// The natives are ordinary calls; the code calling one asks for the enum or class creators it calls.
		if (name == EnumCreation.CREATE_NATIVE)
			EnumEqualityGenerator.requestCreators(session, span);
		else if (name == TypeReflection.CREATE_NATIVE || name == TypeReflection.CREATE_EMPTY_NATIVE)
			TypeReflection.requestCreators(session, span, name == TypeReflection.CREATE_EMPTY_NATIVE);
		if (TypeReflection.handles(name))
			// A class held as a value is made by `runtime.ClassOf`'s own code, through the class's descriptor.
			return TypeReflection.typeId(session, b, name, arguments, span,
				expression -> bodyTyper.typeExpressionId(expression, scope, expectedType),
				held -> calls.typeIntrinsicCallAsId(name, held, arguments, span, scope, expectedType));
		if (EnumCalls.enumValueFunction(name) != null) {
			if (arguments.length == 0)
				fail(DiagnosticCode.CALL_FORM,
					'Function "$name" expects ${EnumCalls.enumValueFunction(name) == "enumEq" ? 2 : 1} arguments, got 0',
					span);
			return calls.enums.typeEnumValueFunctionId(name,
				calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				arguments.slice(1), span, scope);
		}
		if (name == "$rpc.method")
			return typeRpcDescriptorId(name, arguments, span, scope, expectedType, true);
		if (name == StdlibNames.STD_IS_OF_TYPE || name == StdlibNames.STD_IS_EXACT_TYPE
			|| name == StdlibNames.STD_DOWNCAST)
			return typeStdTypeTestId(name, arguments, span, scope);
		if (name == StdlibNames.REFLECT_COMPARE) {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM,
					'Function "Reflect.compare" expects 2 arguments, got ${arguments.length}', span);
			var leftId = calls.callArguments.typeCallArgumentId(arguments, 0, scope),
				leftType = b.exprTypeAt(leftId),
				rightId = bodyTyper.typeArgumentId(arguments, 1, scope, leftType);
			if (TypeRelations.equals(leftType, TString) && TypeRelations.equals(b.exprTypeAt(rightId), TString)) {
				var compareTarget = "__string_compare_full";
				if (session.signatureOf(StdlibNames.WASM_STRINGS_COMPARE) != null) {
					session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.WASM_STRINGS);
					compareTarget = StdlibNames.WASM_STRINGS_COMPARE;
				}
				return b.emitCallIds(compareTarget, b.commitExprIds([leftId, rightId]), 2, TInt, span);
			}
			return TypedExprId.NONE;
		}
		if (name == StdlibNames.MATH_CEIL) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.ceil" expects 1 argument, got ${arguments.length}',
					span);
			var valueId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 0, scope), TFloat,
				"Math.ceil value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("ceil", "v"));
			return b.emitCallIds("__math_ceil", b.commitExprIds([valueId]), 1, TInt, span);
		}
		if (name == StdlibNames.MATH_FLOOR) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Math.floor" expects 1 argument, got ${arguments.length}',
					span);
			var valueId = bodyTyper.coerceId(calls.callArguments.typeCallArgumentId(arguments, 0, scope), TFloat,
				"Math.floor value",
				DiagnosticCode.ASSIGNMENT_OR_BINDING,
				ParameterOf("floor", "v"));
			return b.emitCallIds("__math_floor", b.commitExprIds([valueId]), 1, TInt, span);
		}
		if (name == StdlibNames.STD_INT) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM, 'Function "Std.int" expects 1 argument, got ${arguments.length}', span);
			var valueId = ConversionResolver.plainValueId(bodyTyper.typeArgumentId(arguments, 0, scope), bodyTyper);
			return switch b.exprTypeAt(valueId) {
				case TInt: valueId;
				case TFloat: b.emitCallIds("__std_int_f64", b.commitExprIds([valueId]), 1, TInt, span);
				case TDynamic: b.emitCallIds("__std_int_dynamic", b.commitExprIds([valueId]), 1, TInt, span);
				default:
					fail(DiagnosticCode.VALUE_CONVERSION, "Std.int expects an Int or Float", b.exprSpanAt(valueId));
					b.emitIntLiteral(0, TInt, span);
			};
		}
		if (name == "String.__alloc__") {
			if (arguments.length != 2)
				fail(DiagnosticCode.CALL_FORM,
					'Function "String.__alloc__" expects 2 arguments, got ${arguments.length}', span);
			var bytesId = calls.callArguments.typeCallArgumentId(arguments, 0, scope);
			switch b.exprTypeAt(bytesId) {
				case THlBytes, TAbstract(_, _, THlBytes):
				default:
					fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects runtime.RawBytes data",
						b.exprSpanAt(bytesId));
			}
			bytesId = session.representation.boundaryCastId(b, bytesId, THlBytes);
			var lengthId = ConversionResolver.plainValueId(bodyTyper.typeArgumentId(arguments, 1, scope, TInt),
				bodyTyper);
			if (!TypeRelations.equals(b.exprTypeAt(lengthId), TInt))
				fail(DiagnosticCode.VALUE_CONVERSION, "String.__alloc__ expects an Int length", b.exprSpanAt(lengthId));
			return b.emitCallIds("__string_from_bytes", b.commitExprIds([bytesId, lengthId]), 2, TString, span);
		}
		if (name == StdlibNames.STRING_FROM_CHAR_CODE) {
			if (arguments.length != 1)
				fail(DiagnosticCode.CALL_FORM,
					'Function "String.fromCharCode" expects 1 argument, got ${arguments.length}', span);
			// Where the runtime has no native for it (Wasm), the stdlib implements it in Haxe.
			var library = session.signatureOf(StdlibNames.STRING_CODES_FROM_CHAR_CODE);
			if (library != null) {
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.STRING_CODES);
				var argIds = calls.callArguments.typeDeclaredCallArgumentsId(arguments, library, scope,
					StdlibNames.STRING_CODES_FROM_CHAR_CODE, span);
				return b.emitCallIds(StdlibNames.STRING_CODES_FROM_CHAR_CODE, b.commitExprIds(argIds), argIds.length,
					TString, span);
			}
			var codeId = ConversionResolver.plainValueId(bodyTyper.typeArgumentId(arguments, 0, scope, TInt),
				bodyTyper);
			if (!TypeRelations.equals(b.exprTypeAt(codeId), TInt))
				fail(DiagnosticCode.VALUE_CONVERSION, "String.fromCharCode expects an Int code", b.exprSpanAt(codeId));
			return b.emitStringFromCharCodeId(codeId, span);
		}
		return TypedExprId.NONE;
	}

	function runtimeDataBytes(expression:AstExpression, span:SourceSpan):Array<Int> {
		var chunks = switch expression {
			case ArrayLiteral(values, _): values;
			default:
				fail(DiagnosticCode.VALUE_CONVERSION,
					"RuntimeData.address requires an array of hexadecimal string literals", span);
				[];
		};
		var hex = new StringBuilder();
		for (chunk in chunks)
			switch chunk {
				case StringLiteral(value, _):
					hex.append(value);
				default:
					fail(DiagnosticCode.VALUE_CONVERSION,
						"RuntimeData.address requires an array of hexadecimal string literals", span);
			}
		var encoded = hex.toString();
		var digits = encoded.utf8Bytes();
		if (digits.length == 0 || (digits.length & 7) != 0)
			fail(DiagnosticCode.VALUE_CONVERSION,
				"RuntimeData.address data must contain complete 32-bit hexadecimal words", span);
		var result:Array<Int> = [];
		for (index in 0...Std.int(digits.length / 2)) {
			var high = runtimeDataHexDigit(digits.get(index * 2)),
				low = runtimeDataHexDigit(digits.get(index * 2 + 1));
			if (high < 0 || low < 0)
				fail(DiagnosticCode.VALUE_CONVERSION, "RuntimeData.address data contains a non-hexadecimal character",
					span);
			result.push((high << 4) | low);
		}
		return result;
	}

	static function runtimeDataHexDigit(code:Int):Int
		return code >= 48 && code <= 57 ? code - 48 : code >= 65 && code <= 70 ? code - 55 : (code >= 97
			&& code <= 102) ? code - 87 : -1;

	/**
	 * Whether `value` is, at run time, a value of the type `targetName` (`value is Type`), or, when `exact`, of that class and
	 * not a subclass. Which names have a runtime type is `RuntimeTypes`'.
	 */
	public function typeTypeTestId(valueExpression:AstExpression, targetName:String, exact:Bool, span:SourceSpan,
			scope:Scope):TypedExprId
		return typeTestOfId(typeTestValueId(valueExpression, scope), RuntimeTypes.of(session, targetName, span),
			exact ? Exact : Instance, span);

	/**
	 * `value as? Type`: `value`, evaluated once, as a `Type` when it is one at run time (`typeTypeTestId`), else null. A
	 * number converts as a Dynamic read as that number does, so a whole number is a `Float` too.
	 */
	public function typeSafeCastId(valueExpression:AstExpression, written:AstType, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			target = safeCastTarget(written, span),
			result = CompilerTypes.nullable(target),
			typedId = calls.callArguments.typeExpressionValueId(valueExpression, scope),
			type = b.exprTypeAt(typedId);
		// A value that can be nothing else needs no test.
		if (TypeRelations.equals(type, target) || TypeRelations.equals(type, result))
			return bodyTyper.coerceId(typedId, result, "safe cast");
		return testedCastId(testValueId(typedId), result, span,
			testedId -> typeTestOfId(testedId, target, Instance, span),
			testedId -> bodyTyper.coerceId(testedId, target, "safe cast"));
	}

	/** `value` as a `Type` where a type test has just held of it (`ScopeMetadata.Tested`). */
	public function typeTestedCastId(valueExpression:AstExpression, written:AstType, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			target = safeCastTarget(written, span),
			typedId = calls.callArguments.typeExpressionValueId(valueExpression, scope);
		if (TypeRelations.equals(b.exprTypeAt(typedId), target))
			return bodyTyper.coerceId(typedId, target, "tested value");
		var views = FlowAnalysis.viewsBeside(session, target, b, typedId),
			castId = bodyTyper.coerceId(testValueId(typedId), target, "tested value");
		if (views != null)
			b.setExprViews(castId, views);
		return castId;
	}

	function safeCastTarget(written:AstType, span:SourceSpan):CompilerType
		return switch written {
			case NamedType(name): RuntimeTypes.of(session, name, span);
			default: throw new InternalError("`as?` is parsed with a type name");
		};

	/** `value`, a Dynamic evaluated once, as `cast` makes it a `result` when `test` holds of it, else null. */
	function testedCastId(valueId:TypedExprId, result:CompilerType, span:SourceSpan, test:(TypedExprId) -> TypedExprId,
			cast_:(TypedExprId) -> TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder,
			held = new TypedLocal(session.temporaryName('$' + 'downcast:')),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(held, valueId, span));
		var heldValueId = b.emitLocal(held, TDynamic, span),
			condId = test(heldValueId),
			thenId = b.emitNullableWrapId(cast_(heldValueId), result, span),
			elseId = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), result, span);
		return b.emitBlockSince(stmtMark, b.emitConditional(condId, thenId, elseId, result, span), result, span);
	}

	/**
	 * `Std.isOfType(value, type)`, `Std.isExactType` and `Std.downcast`: `type` is an ordinary value, and a type value whose
	 * type is known where it is written (`Std.isOfType(x, Child)`) tests as `x is Child` does, narrowing included.
	 */
	function typeStdTypeTestId(name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			shortName = compiler.core.QualifiedName.last(name);
		if (arguments.length != 2)
			fail(DiagnosticCode.CALL_FORM, 'Function "Std.$shortName" expects 2 arguments, got ${arguments.length}',
				span);
		var valueId = testValueId(calls.callArguments.typeCallArgumentId(arguments, 0, scope)),
			target = typeTestTargetId(arguments.syntax(1), scope),
			// The type a cast to it gives, and whether it is a class (or, for `downcast`, an interface).
			castType:Null<CompilerType> = null,
			accepted = name == StdlibNames.STD_IS_OF_TYPE,
			targetHeldId = target.heldId,
			targetType = target.type;
		if (targetHeldId == TypedExprId.NONE) {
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
			switch b.exprTypeAt(targetHeldId) {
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
		final resolvedHeldId = targetHeldId;
		final resolvedType = targetType;
		function test(testedId:TypedExprId, exact:Bool):TypedExprId {
			if (resolvedHeldId != TypedExprId.NONE)
				return heldTypeTestId(testedId, resolvedHeldId, exact, span);
			var t = resolvedType;
			if (t == null)
				throw new InternalError("Type test target has neither type nor held expression");
			return typeTestOfId(testedId, t, exact ? Exact : Instance, span);
		}
		if (name != StdlibNames.STD_DOWNCAST)
			return test(valueId, name == StdlibNames.STD_IS_EXACT_TYPE);
		if (castType == null)
			throw new InternalError("Std.downcast target has no cast type");
		var described = castType;
		return testedCastId(valueId, CompilerTypes.nullable(described), span, testedId -> test(testedId, false),
			testedId -> b.emitCastId(testedId, described, span));
	}

	/**
	 * What a type test's second argument tests for: the runtime type it names, when a type value's type is known where it is
	 * written (`type`), or the class or enum value it holds (`heldId`), tested at run time against the declarations the program
	 * has as values (`runtime.TypeTest`). A name written there reads as a type before an imported enum case of the same name
	 * (`Int(value)`, `String(value)`) does, as an expected type would choose it. A sized number (`Int16`) is a runtime type but
	 * no value yet, so its name reads as the type unless a local of that name hides it.
	 */
	function typeTestTargetId(argument:AstExpression, scope:Scope):{type:Null<CompilerType>, heldId:TypedExprId} {
		var b = bodyTyper.activeBuilder;
		switch argument {
			case Variable(name, span, reference):
				var written = reference == null ? name : reference.written ?? name;
				if ((written != name || (compiler.ffi.NativeLayout.scalarTag(written) != null
					&& bodyTyper.localAt(argument, scope) == null))
					&& RuntimeTypes.namesType(session, written))
					return {type: RuntimeTypes.of(session, written, span), heldId: TypedExprId.NONE};
			default:
		}
		var typedId = calls.callArguments.typeExpressionValueId(argument, scope),
			typedSpan = b.exprSpanAt(typedId);
		if (b.exprKindAt(typedId) == KClassRef)
			return {
				type: RuntimeTypes.of(session, b.stringAt(b.exprArg0At(typedId)), typedSpan),
				heldId: TypedExprId.NONE
			};
		if (TypeValues.descriptorKind(b.exprTypeAt(typedId)) == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				"A type test expects a type as its second argument", typedSpan));
		return {type: null, heldId: typedId};
	}

	/** Whether `valueId` is of the type `typeId` holds, a value of `Class<T>`, `Enum<T>` or `TypeValue` that may be null. */
	function heldTypeTestId(valueId:TypedExprId, typeId:TypedExprId, exact:Bool, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.TYPE_TEST);
		var descriptorId = b.emitCastId(typeId,
			CompilerTypes.nullableBareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)), span);
		return b.emitCallIds(exact ? StdlibNames.TYPE_TEST_IS_EXACT_INSTANCE : StdlibNames.TYPE_TEST_IS_INSTANCE,
			b.commitExprIds([valueId, descriptorId]), 2, TBool, span);
	}

	function typeTestValueId(argument:AstExpression, scope:Scope):TypedExprId
		return testValueId(calls.callArguments.typeExpressionValueId(argument, scope));

	function testValueId(valueId:TypedExprId):TypedExprId
		return bodyTyper.coerceId(valueId, TDynamic, "type test value",
			DiagnosticCode.ASSIGNMENT_OR_BINDING);

	function typeTestOfId(valueId:TypedExprId, target:CompilerType, kind:TypeTestKind, span:SourceSpan):TypedExprId
		return bodyTyper.activeBuilder.emitTypeTestId(valueId, target, kind, span);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
