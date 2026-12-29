package compiler.types.typing.calls;

import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstExprList;
import compiler.core.DiagnosticCode;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.runtime.BuiltinMethods;
import compiler.runtime.RuntimeType;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.Scope;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypeRelations;
import compiler.semantic.SemanticSignature;
import compiler.core.StdlibNames;
import compiler.types.typing.HaxeStringApi;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.GenericInstantiation;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.typing.DeclaredConformance;
import compiler.types.typing.TypeRepresentation;
import compiler.types.typing.TypingSession;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.MissingMember;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.ConversionResolver;

/**
 * The methods of the built-in types the compiler implements (`CallResolver`): `Array`, `String`, `Map`, `Iterator` and
 * `Int64` methods expanded in place or called on their standard library module, and how loops walk maps.
 */
class BuiltinMethodCalls {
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

	/** `receiverId.name()` of an array's or a map's protocol method, for a conversion (`ConversionResolver`). */
	public function typeCollectionProtocolMethodId(receiverId:TypedExprId, name:String, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			span = b.exprSpanAt(receiverId);
		return switch b.exprTypeAt(receiverId) {
			case TArray(_): typeArrayMethodId(receiverId, name, AstExprList.empty(), span, scope);
			case TMap(_, _): typeMapMethodId(receiverId, name, AstExprList.empty(), span, scope);
			default: throw new InternalError("Expected a collection receiver");
		};
	}

	/**
	 * `receiver.substr(position, length)` over the `substring` primitive. A negative position counts from the end of
	 * the string and a negative length selects nothing, as in Haxe. Unless the position and length are constants that
	 * need no adjustment, the receiver, position and length are evaluated once, in order, into temporaries. `lengthId` is
	 * `TypedExprId.NONE` when omitted.
	 */
	function typeSubstrId(receiverId:TypedExprId, positionId:TypedExprId, lengthId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		inline function nonNegativeConstant(id:TypedExprId):Bool
			return b.exprKindAt(id) == KIntLiteral && b.exprArg0At(id) >= 0;
		if (nonNegativeConstant(positionId) && (lengthId == TypedExprId.NONE || nonNegativeConstant(lengthId))) {
			var endId = lengthId == TypedExprId.NONE ? TypedExprId.NONE : b.emitBinary(KAdd, positionId, lengthId, TInt,
				span);
			return emitStringSubstringId(receiverId, positionId, endId, span);
		}
		var contextName = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(contextName);
		var receiverName = new TypedLocal('$' + 'substr-receiver:$contextName:$id'),
			positionName = new TypedLocal('$' + 'substr-position:$contextName:$id'),
			lengthName = new TypedLocal('$' + 'substr-length:$contextName:$id'),
			startName = new TypedLocal('$' + 'substr-start:$contextName:$id');
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(receiverName, receiverId, span));
		b.pushStmt(b.emitVarId(positionName, positionId, span));
		if (lengthId != TypedExprId.NONE)
			b.pushStmt(b.emitVarId(lengthName, lengthId, span));
		var receiverLocal = b.emitLocal(receiverName, TString, span),
			positionLocal = b.emitLocal(positionName, TInt, span),
			zero = b.emitIntLiteral(0, TInt, span),
			fromEnd = b.emitBinary(KAdd, b.emitStringLength(receiverLocal, span), positionLocal, TInt, span),
			normalized = b.emitConditional(b.emitBinary(KLess, positionLocal, zero, TBool, span),
				b.emitConditional(b.emitBinary(KLess, fromEnd, zero, TBool, span), zero, fromEnd, TInt, span),
				positionLocal, TInt, span);
		b.pushStmt(b.emitVarId(startName, normalized, span));
		var startLocal = b.emitLocal(startName, TInt, span),
			endId = TypedExprId.NONE;
		if (lengthId != TypedExprId.NONE) {
			var lengthLocal = b.emitLocal(lengthName, TInt, span);
			endId = b.emitBinary(KAdd, startLocal,
				b.emitConditional(b.emitBinary(KLess, lengthLocal, zero, TBool, span), zero, lengthLocal, TInt, span),
				TInt,
				span);
		}
		return b.emitBlockSince(stmtMark, emitStringSubstringId(receiverLocal, startLocal, endId, span), TString, span);
	}

	static function isEnumValue(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	/**
	 * `Array.indexOf`, `contains` or `remove` (`name`) of `valueId`, of the element type, in `receiverId`; with `request`, the
	 * element's equality helper is requested here. The elaboration pass makes it for a type parameter's element.
	 */
	public function arraySearchId(name:String, receiverId:TypedExprId, valueId:TypedExprId, span:SourceSpan,
			request:Bool = false, ?scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			element = searchedElement(b.exprTypeAt(receiverId)),
			operation = indexOperation(element);
		if (request)
			requestArrayValueEquality(element, span);
		if (name == "remove") {
			if (operation == "index_of") {
				var wasm = wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_REMOVE, [receiverId, valueId], element, span,
					scope ?? new Scope());
				if (wasm != TypedExprId.NONE)
					return wasm;
			}
			return collectionCallId(receiverId, "remove", [valueId], TBool, span);
		}
		var indexId = if (operation == "index_of") {
			var wasm = wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_INDEX_OF, [receiverId, valueId], element, span,
				scope ?? new Scope());
			wasm != TypedExprId.NONE ? wasm : collectionCallId(receiverId, operation, [valueId], TInt, span);
		} else collectionCallId(receiverId, operation, [valueId], TInt, span);
		return name == "indexOf" ? indexId : b.emitBinary(KLessEqual, b.emitIntLiteral(0, TInt, span), indexId, TBool,
			span);
	}

	static function searchedElement(type:CompilerType):CompilerType
		return switch type {
			case TArray(element): element;
			default: throw new InternalError("An array search on a value that is no array");
		};

	/** The runtime's search of an array of `element`: by value for structs, enums and Dynamic, else by identity. */
	function indexOperation(element:CompilerType):String {
		var base = switch element {
			case TNullable(inner): inner;
			default: element;
		};
		return (session.relations.isValueClass(base) || isEnumValue(base)
			|| isDynamicType(base)) ? "value_index_of" : "index_of";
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
			// Code generation names the helper after the element's settled type.
			session.monomorphs.afterKnown(element,
				known -> EnumEqualityGenerator.request(session, known, span));
			return;
		}
		if (!session.relations.isValueClass(value))
			return;
		if (!DeclaredConformance.has(session, value, StdlibNames.EQUATABLE))
			fail(DiagnosticCode.CONFORMANCE,
				'Struct "${compiler.semantic.SemanticSignature.display(value)}" does not conform to Equatable', span);
		session.monomorphs.afterKnown(element, known -> ValueEqualityGenerator.request(session, known, span));
	}

	/**
	 * `receiver.name(arguments)` on an array. A method the compiler implements (`ARRAY_INTRINSICS`) has its arguments typed by
	 * its declaration in `std.builtin.ArrayMethods` and then builds its operation; any other is that module's Haxe function
	 * (ADR 0020).
	 */
	public function typeArrayMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			element = arrayElement(b.exprTypeAt(receiverId));
		// An element still to be fixed (`var list = []`) is checked once the push that fixes it has been typed.
		session.monomorphs.whenKnown(element, () -> {
			if (RuntimeType.arrayName(session.monomorphs.settled(element)) == null)
				fail(DiagnosticCode.RUNTIME_SUPPORT, "This array element type has no compiler-owned runtime ABI", span);
		});
		var build = ARRAY_INTRINSICS.get(name);
		// `join` is written in Haxe for any element; the runtime joins Strings itself.
		if (build == null && name == "join" && TypeRelations.equals(enumAbstractStorage(element), TString))
			build = (methods, call, element) -> {
				var wasm = methods.wasmArrayCallId(StdlibNames.WASM_ARRAYS_JOIN_STRINGS,
					[call.receiverId, call.argumentIds[0]], TString, call.span);
				wasm != TypedExprId.NONE ? wasm : methods.collectionCallId(call.receiverId, "join", call.argumentIds,
					TString, call.span);
			};
		if (build == null) {
			var libraryId = typeBuiltinMethodId(StdlibNames.ARRAY_METHODS, "Array", receiverId, name, arguments, span,
				scope);
			if (libraryId != TypedExprId.NONE)
				return libraryId;
			throw calls.missingOnId(receiverId, name, span);
		}
		var call = declaredBuiltinCallId(StdlibNames.ARRAY_METHODS, "Array", name, receiverId, arguments, span, scope);
		return build(this, call, arrayElement(b.exprTypeAt(receiverId)));
	}

	/**
	 * `receiver.name(arguments)` on a String: as `typeArrayMethodId`, by `STRING_INTRINSICS` and the String methods' modules
	 * (`std.builtin.StringMethods`, `std.builtin.StringSpanMethods`); `TypedExprId.NONE` when `receiver` is no String.
	 */
	public function typeStringMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		if (!TypeRelations.equals(bodyTyper.activeBuilder.exprTypeAt(receiverId), TString))
			return TypedExprId.NONE;
		HaxeStringApi.require(session, name, span);
		var build = STRING_INTRINSICS.get(name);
		if (build != null)
			return build(this,
				declaredBuiltinCallId(StdlibNames.STRING_METHODS, "String", name, receiverId, arguments, span, scope));
		var libraryId = typeBuiltinMethodId(BuiltinMethods.moduleGiving("String", name) ?? StdlibNames.STRING_METHODS,
			"String", receiverId, name, arguments, span, scope);
		if (libraryId != TypedExprId.NONE)
			return libraryId;
		throw MissingMember.field("String", name, span);
	}

	/**
	 * The array methods the compiler implements, each building its operation from the typed call and the receiver's element,
	 * with the effects it has on what typing knows. `std.builtin.ArrayMethods` declares exactly these as `extern` functions,
	 * which the typer (`ProgramTyper`) and `StdlibNamesMain` check.
	 */
	static final ARRAY_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall, CompilerType) -> TypedExprId> =
		["push" => (methods, call, element) -> methods.pushId(call),
		"add" => (methods, call, element) -> methods.pushId(call),
		"unshift" => (methods, call, element) -> methods.movingEntries(call,
		{var wasm = methods.wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_UNSHIFT,
		[call.receiverId, call.argumentIds[0]], element, call.span, call.scope, true);
	wasm != TypedExprId.NONE ? wasm : methods.bodyTyper.activeBuilder.emitBinary(KArrayUnshift, call.receiverId,
		call.argumentIds[0], TInt, call.span);
	}),
		"pop" => (methods, call, element) -> methods.movingEntries(call, methods.takeOrNullId(call.receiverId, element,
		arrayId -> methods.bodyTyper.activeBuilder.emitUnary(KArrayPop, arrayId, element, call.span), call.span)),
		"shift" => (methods, call, element) -> methods.movingEntries(call,
		{var wasm = methods.wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_SHIFT, [call.receiverId], element,
		call.span, call.scope, true);
	wasm != TypedExprId.NONE ? wasm : methods.takeOrNullId(call.receiverId, element,
		arrayId -> methods.collectionCallId(arrayId, "shift", [], element, call.span), call.span);
	}),
		"insert" => (methods, call, element) -> methods.movingEntries(call,
		{var wasm = methods.wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_INSERT,
		[call.receiverId, call.argumentIds[0], call.argumentIds[1]], element, call.span, call.scope, true);
	wasm != TypedExprId.NONE ? wasm : methods.collectionCallId(call.receiverId, "insert", call.argumentIds,
		TVoid, call.span);
	}),
		"resize" => (methods, call, element) -> methods.movingEntries(call, methods.arrayResizeId(call, element)),
		"truncate" => (methods, call, element) -> methods.movingEntries(call, methods.arrayTruncateId(call)),
		"reverse" => (methods, call, element) -> methods.movingEntries(call,
		{var wasm = methods.wasmGenericArrayCallId(StdlibNames.WASM_ARRAYS_REVERSE, [call.receiverId], element,
		call.span, call.scope, true);
	wasm != TypedExprId.NONE ? wasm : methods.collectionCallId(call.receiverId, "reverse", [], TVoid,
		call.span);
	}),
		"splice" => (methods, call, element) -> methods.movingEntries(call,
		methods.collectionCallId(call.receiverId, "splice", call.argumentIds, CompilerTypes.array(element),
		call.span)),
		"copy" => (methods, call, element) -> methods.collectionCallId(call.receiverId, "copy", [],
		CompilerTypes.array(element), call.span),
		"concat" => (methods, call, element) -> methods.collectionCallId(call.receiverId, "concat", call.argumentIds,
		CompilerTypes.array(element), call.span),
		// The runtime takes the end, the length when it is omitted.
		"slice" => (methods, call, element) -> methods.withOptionalId(call, 1, true,
		(valuesId, startId, endId) -> methods.collectionCallId(valuesId, "slice", [
			startId,
			endId != TypedExprId.NONE ? endId : methods.bodyTyper.activeBuilder.emitArrayLength(valuesId, call.span)
		], CompilerTypes.array(element), call.span)),
		"iterator" => (methods, call, element) -> methods.iteratorId(call.receiverId, element, call.span),
		"sort" => (methods, call, element) -> {
		methods.calls.functionValues.invalidateClosureWrites(call.written.syntax(0), null, call.scope);
		call.scope.invalidateAllExpressions();
		methods.movingEntries(call, methods.bodyTyper.activeBuilder.emitBinary(KArraySort, call.receiverId,
			call.argumentIds[0], TVoid, call.span));
	},
		"exists" => (methods, call, element) -> {
		methods.calls.functionValues.invalidateClosureWrites(call.written.syntax(0), null, call.scope);
		call.scope.invalidateAllExpressions();
		methods.arrayExistsId(call.receiverId, element, call.argumentIds[0], call.span);
	},
		"indexOf" => (methods, call, element) -> methods.arraySearchCallId("indexOf", call, element),
		"contains" => (methods, call, element) -> methods.arraySearchCallId("contains", call, element),
		"remove" => (methods, call, element) -> methods.movingEntries(call,
		methods.arraySearchCallId("remove", call, element))];

	/**
	 * The String methods the compiler implements, each building its operation from the typed call. `std.builtin.StringMethods`
	 * declares exactly these as `extern` functions.
	 */
	static final STRING_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall) -> TypedExprId> =
		["charAt" => (methods, call) -> methods.emitStringCharAtId(call.receiverId, call.argumentIds[0], call.span),
		"charCodeAt" => (methods, call) -> methods.bodyTyper.activeBuilder.emitBinary(KStringCharCodeAt,
		call.receiverId, call.argumentIds[0], TInt, call.span),
		"indexOf" => (methods, call) -> methods.withOptionalId(call, 1, false,
		(textId, needleId, startId) -> methods.emitStringIndexOfId(textId, needleId, startId, call.span)),
		"lastIndexOf" => (methods, call) -> methods.withOptionalId(call, 1, false,
		(textId, needleId, startId) -> {
			var wasm = methods.wasmStringCallId(StdlibNames.WASM_STRINGS_LAST_INDEX_OF, [
				textId,
				needleId,
				startId == TypedExprId.NONE ? methods.bodyTyper.activeBuilder.emitIntLiteral(0x7fffffff, TInt,
					call.span) : startId
			], TInt, call.span);
			wasm != TypedExprId.NONE ? wasm : startId == TypedExprId.NONE
				? methods.callId("__string_last_index_of", [textId, needleId], TInt, call.span)
				: methods.callId("__string_last_index_of_from", [textId, needleId, startId], TInt, call.span);
		}),
			"substr" => (methods, call) -> methods.withOptionalId(call, 1, false,
			(textId, positionId, lengthId) -> methods.typeSubstrId(textId, positionId, lengthId, call.span)),
			"substring" => (methods, call) -> methods.substringId(call),
			"split" => (methods, call) -> {
		var wasm = methods.wasmStringCallId(StdlibNames.WASM_STRINGS_SPLIT, [call.receiverId, call.argumentIds[0]],
			CompilerTypes.ARRAY_STRING, call.span);
		wasm != TypedExprId.NONE ? wasm : methods.callId("__string_split", [call.receiverId, call.argumentIds[0]],
			CompilerTypes.ARRAY_STRING, call.span);
	}];

	/**
	 * Whether the compiler expands each call of the function `name` instead of calling it: an intrinsic (`StdlibNames`), or a
	 * built-in type's method it implements (`std.builtin.ArrayMethods.push`). Either is declared `extern`, without a body.
	 */
	public static function expandsEachCall(name:String):Bool
		return StdlibNames.isIntrinsic(name) || implementsBuiltinMethod(name);

	/** Whether the compiler implements the built-in method `name` (`std.builtin.ArrayMethods.push`), declared `extern`. */
	public static function implementsBuiltinMethod(name:String):Bool {
		var module = compiler.core.QualifiedName.parent(name);
		return module != null && !module.isEmpty()
			&& builtinIntrinsics(module).contains(compiler.core.QualifiedName.last(name));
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
	static final INT64_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall) -> TypedExprId> = [
		"toInt" => (methods, call) -> methods.callId(StdlibNames.INT64_TO_INT, [call.receiverId], TInt, call.span),
		"toFloat" => (methods, call) -> methods.callId(StdlibNames.INT64_TO_FLOAT, [call.receiverId], TFloat,
			call.span)
	];

	/** `receiver.name(arguments)` of an Int64 method the compiler implements; `TypedExprId.NONE` for any other. */
	public function typeInt64IntrinsicId(receiverId:TypedExprId, name:String, arguments:AstExprList, span:SourceSpan,
			scope:Scope):TypedExprId {
		var build = INT64_INTRINSICS.get(name);
		return build == null ? TypedExprId.NONE : build(this,
			declaredBuiltinCallId(StdlibNames.INT64_METHODS, "Int64", name, receiverId, arguments, span, scope));
	}

	/** `name(arguments)`, a call of the function `name`. */
	function callId(name:String, argumentIds:Array<TypedExprId>, type:CompilerType, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return b.emitCallIds(name, b.commitExprIds(argumentIds), argumentIds.length, type, span);
	}

	/** `receiver.operation(arguments)` of the runtime's collection operations. */
	function collectionCallId(receiverId:TypedExprId, operation:String, argumentIds:Array<TypedExprId>,
			type:CompilerType, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return b.emitCollectionCallIds(receiverId, operation, b.commitExprIds(argumentIds), argumentIds.length, type,
			span);
	}

	/** `resultId`, an operation that moves or removes the array's elements: what typing knew of its entries no longer holds. */
	function movingEntries(call:BuiltinCall, resultId:TypedExprId):TypedExprId {
		FlowAnalysis.elementsStoredId(call.scope, bodyTyper.activeBuilder, call.receiverId);
		return resultId;
	}

	/** `array.push(value)`: the value may be the element an index known only to be past the end now reads. */
	function pushId(call:BuiltinCall):TypedExprId {
		var b = bodyTyper.activeBuilder, valueId = call.argumentIds[0];
		FlowAnalysis.elementsStoredId(call.scope, b, call.receiverId, b.exprTypeAt(valueId));
		return b.emitBinary(KArrayPush, call.receiverId, valueId, TInt, call.span);
	}

	/**
	 * The operation `build` makes of `call` with its optional argument `index` present (its value) or absent
	 * (`TypedExprId.NONE`). An argument that is null only at run time has the receiver and the arguments evaluated once, in
	 * order, into locals, and chooses between the two operations; so does an absent one when `repeatsReceiver`, `build` then
	 * reading the receiver twice.
	 */
	function withOptionalId(call:BuiltinCall, index:Int, repeatsReceiver:Bool,
			build:(TypedExprId, TypedExprId, TypedExprId) -> TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder;
		function invoke(targetId:TypedExprId, valueIds:Array<TypedExprId>):TypedExprId {
			var firstId = valueIds[0];
			if (firstId == TypedExprId.NONE)
				throw new InternalError("Missing required builtin call argument");
			return build(targetId, firstId, valueIds[index]);
		}
		var argumentIds = call.argumentIds.copy(),
			optionalId = call.argumentIds[index],
			runtime = false;
		if (isOmittedId(b, optionalId))
			argumentIds[index] = TypedExprId.NONE;
		else if (b.exprKindAt(optionalId) == KNullableWrap)
			argumentIds[index] = b.exprArg0At(optionalId);
		else
			runtime = true;
		var receiverLocal = b.exprKindAt(call.receiverId) == KLocal;
		if (!runtime && (!repeatsReceiver || argumentIds[index] != TypedExprId.NONE || receiverLocal))
			return invoke(call.receiverId, argumentIds);
		var context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			stmtMark = b.markStmts();
		function bind(valueId:TypedExprId, position:String):TypedExprId {
			var local = new TypedLocal('$' + 'builtin-$position:$context:$id');
			b.pushStmt(b.emitVarId(local, valueId, call.span));
			return b.emitLocal(local, b.exprTypeAt(valueId), call.span);
		}
		var receiverId = bind(call.receiverId, "receiver");
		for (position in 0...argumentIds.length)
			if (argumentIds[position] != TypedExprId.NONE)
				argumentIds[position] = bind(argumentIds[position], 'argument$position');
		if (!runtime) {
			var resultId = invoke(receiverId, argumentIds);
			return b.emitBlockSince(stmtMark, resultId, b.exprTypeAt(resultId), call.span);
		}
		var valueId = argumentIds[index],
			valueType = b.exprTypeAt(valueId),
			absentIds = argumentIds.copy(),
			presentIds = argumentIds.copy();
		absentIds[index] = TypedExprId.NONE;
		presentIds[index] = b.emitCastId(valueId, ConversionResolver.nonNullable(valueType), call.span);
		var isNullId = b.emitBinary(KEqual, valueId,
			b.emitNullableWrapId(b.emitNullLiteral(TNull, call.span), valueType, call.span), TBool, call.span),
			whenAbsentId = invoke(receiverId, absentIds),
			resultType = b.exprTypeAt(whenAbsentId);
		return b.emitBlockSince(stmtMark, b.emitConditional(isNullId, whenAbsentId, invoke(receiverId, presentIds),
			resultType, call.span), resultType, call.span);
	}

	/**
	 * `values.resize(length)` or `values.resize(length, fill)` (ADR 0030). Without `fill` the new elements are the element
	 * type's natural default, so the form is an error on a type that has none. With it the runtime resizes the array, growing
	 * its storage once, and each new element is then assigned `fill` (a struct copied, a reference shared) before any code can
	 * read it.
	 */
	function arrayResizeId(call:BuiltinCall, element:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder,
			span = call.span,
			lengthId = call.argumentIds[0];
		if (call.argumentIds.length == 1) {
			session.monomorphs.whenKnown(element, () -> {
				var known = session.monomorphs.settled(element);
				if (!hasNaturalDefault(known))
					fail(DiagnosticCode.ARRAY_GROWTH,
						'Array<${compiler.semantic.SemanticSignature.display(known)}>.resize(length) would make elements no code '
						+ 'wrote: use truncate(length) to shorten, resize(length, fill) to grow, or Array<Null<T>> for slots filled later',
						span);
			});
			return collectionCallId(call.receiverId, "resize", [lengthId], TVoid, span);
		}
		var valueId = call.argumentIds[1],
			context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			prefix = '$' + 'array-resize:$context:$id',
			arrayLocal = new TypedLocal(prefix + ":array"),
			sizeLocal = new TypedLocal(prefix + ":length"),
			fillerLocal = new TypedLocal(prefix + ":fill"),
			indexLocal = new TypedLocal(prefix + ":index"),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(arrayLocal, call.receiverId, span));
		b.pushStmt(b.emitVarId(sizeLocal, lengthId, span));
		b.pushStmt(b.emitVarId(fillerLocal, valueId, span));
		var arrayId = b.emitLocal(arrayLocal, b.exprTypeAt(call.receiverId), span),
			sizeId = b.emitLocal(sizeLocal, TInt, span),
			fillerId = b.emitLocal(fillerLocal, b.exprTypeAt(valueId), span),
			indexId = b.emitLocal(indexLocal, TInt, span);
		b.pushStmt(b.emitVarId(indexLocal, b.emitArrayLength(arrayId, span), span));
		b.pushStmt(b.emitExpressionStmtId(collectionCallId(arrayId, "resize", [sizeId], TVoid, span), span));
		var bodyMark = b.markStmts();
		b.pushStmt(b.emitIndexAssignId(arrayId, indexId, fillerId, span));
		b.pushStmt(b.emitIncrement(indexLocal, TInt, 1, span));
		var bodyCount = b.stmtStack.length - bodyMark,
			bodyStart = b.commitStmts(bodyMark);
		b.pushStmt(b.emitWhileId(b.emitBinary(KLess, indexId, sizeId, TBool, span), bodyStart, bodyCount, span));
		return b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
	}

	/** `values.truncate(length)` (ADR 0030): the runtime's shortening, only when the array is longer than `length`. */
	function arrayTruncateId(call:BuiltinCall):TypedExprId {
		var b = bodyTyper.activeBuilder,
			span = call.span,
			context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context),
			prefix = '$' + 'array-truncate:$context:$id',
			arrayLocal = new TypedLocal(prefix + ":array"),
			sizeLocal = new TypedLocal(prefix + ":length"),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(arrayLocal, call.receiverId, span));
		b.pushStmt(b.emitVarId(sizeLocal, call.argumentIds[0], span));
		var arrayId = b.emitLocal(arrayLocal, b.exprTypeAt(call.receiverId), span),
			sizeId = b.emitLocal(sizeLocal, TInt, span),
			thenMark = b.markStmts();
		b.pushStmt(b.emitExpressionStmtId(collectionCallId(arrayId, "resize", [sizeId], TVoid, span), span));
		var thenCount = b.stmtStack.length - thenMark,
			thenStart = b.commitStmts(thenMark);
		b.pushStmt(b.emitIfId(b.emitBinary(KLess, sizeId, b.emitArrayLength(arrayId, span), TBool, span), thenStart,
			thenCount, 0, 0, span));
		return b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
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
	function arraySearchCallId(name:String, call:BuiltinCall, element:CompilerType):TypedExprId {
		var valueId = call.argumentIds[0];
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
		if (TypeRepresentation.mentionsTypeParameter(element)) {
			var b = bodyTyper.activeBuilder;
			return b.emitParameterOperationIds(ArraySearch(name), b.commitExprIds([call.receiverId, valueId]), 2,
				name == "indexOf" ? TInt : TBool, call.span);
		}
		requestArrayValueEquality(element, call.span);
		return arraySearchId(name, call.receiverId, valueId, call.span, false, call.scope);
	}

	/**
	 * `text.substring(start, end)` of columnar operands, as through `std.builtin.StringMethods.substring`: `end` converts to its
	 * optional parameter, so one null at run time means the end of the text.
	 */
	public function stringSubstringId(textId:TypedExprId, startId:TypedExprId, endId:TypedExprId, span:SourceSpan,
			scope:Scope):TypedExprId
		return substringId({
			receiverId: textId,
			argumentIds: [
				startId,
				bodyTyper.coerceArgumentId(endId, CompilerTypes.nullable(TInt), "String.substring", 2)
			],
			written: AstExprList.empty(),
			span: span,
			scope: scope
		});

	function substringId(call:BuiltinCall):TypedExprId
		return withOptionalId(call, 1, false,
			(textId, startId, endId) -> emitStringSubstringId(textId, startId, endId, call.span));

	public function emitStringCharAtId(textId:TypedExprId, indexId:TypedExprId, span:SourceSpan):TypedExprId {
		var wasm = wasmStringCallId(StdlibNames.WASM_STRINGS_CHAR_AT, [textId, indexId], TString, span);
		return wasm != TypedExprId.NONE ? wasm : bodyTyper.activeBuilder.emitBinary(KStringCharAt, textId, indexId,
			TString, span);
	}

	public function emitStringIndexOfId(textId:TypedExprId, needleId:TypedExprId, startId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var wasm = wasmStringCallId(StdlibNames.WASM_STRINGS_INDEX_OF, [
			textId,
			needleId,
			startId == TypedExprId.NONE ? bodyTyper.activeBuilder.emitIntLiteral(0, TInt, span) : startId
		], TInt, span);
		return wasm != TypedExprId.NONE ? wasm : startId == TypedExprId.NONE
			? bodyTyper.activeBuilder.emitBinary(KStringIndexOf, textId, needleId, TInt, span)
			: callId("__string_index_of_from", [textId, needleId, startId], TInt, span);
	}

	public function emitStringSubstringId(textId:TypedExprId, startId:TypedExprId, endId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var wasm = endId == TypedExprId.NONE ? wasmStringCallId(StdlibNames.WASM_STRINGS_SUBSTRING_TO_END,
			[textId, startId], TString, span) : wasmStringCallId(StdlibNames.WASM_STRINGS_SUBSTRING,
			[textId, startId, endId], TString, span);
		return wasm != TypedExprId.NONE ? wasm : bodyTyper.activeBuilder.emitExprDirect(KStringSubstring, TString,
			span, textId, startId, endId);
	}

	function wasmStringCallId(functionName:String, argumentIds:Array<TypedExprId>, resultType:CompilerType,
			span:SourceSpan):TypedExprId {
		if (session.signatureOf(functionName) == null)
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.WASM_STRINGS);
		return callId(functionName, argumentIds, resultType, span);
	}

	function wasmArrayCallId(functionName:String, argumentIds:Array<TypedExprId>, resultType:CompilerType,
			span:SourceSpan):TypedExprId {
		if (session.signatureOf(functionName) == null)
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.WASM_ARRAYS);
		return callId(functionName, argumentIds, resultType, span);
	}

	function wasmGenericArrayCallId(functionName:String, argumentIds:Array<TypedExprId>, element:CompilerType,
			span:SourceSpan, scope:Scope, moves = false):TypedExprId {
		var value = ConversionResolver.nonNullable(element);
		if (session.relations.isValueClass(value))
			return TypedExprId.NONE;
		// A Dynamic array may be a view of a struct array (`cast`), whose elements box when they move one at a time: the
		// backend's Dynamic operation moves them in place.
		if (moves && (switch compiler.types.Monomorphs.resolve(value) {
			case TDynamic: true;
			default: false;
		}))
			return TypedExprId.NONE;
		var method = session.signatureOf(functionName);
		if (method == null)
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.WASM_ARRAYS);
		return genericInstantiation.specializeId(functionName, method, argumentIds, span, scope,
			StdlibNames.WASM_ARRAYS, true, ["T" => element], TypedExprId.NONE, true);
	}

	/** Whether `id` is the null an omitted optional argument of a declared built-in method takes. */
	static function isOmittedId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap: isOmittedId(b, b.exprArg0At(id));
			default: false;
		};

	static function arrayElement(type:CompilerType):CompilerType
		return switch compiler.types.Monomorphs.resolve(type) {
			case TArray(value): value;
			default: throw new InternalError("Not an array");
		};

	/** The receiver occupies the first parameter and is never optional. */
	static function requiredArguments(method:AstFunction):Int {
		var required = method.arguments.length;
		while (required > 1 && AstPredicates.isOptionalArgument(method.arguments[required - 1]))
			required--;
		return required - 1;
	}

	/** Named calls use the declaration. Positional calls take the first matching form. */
	static function builtinForm(declared:AstFunction, arguments:AstExprList, kind:String, name:String,
			span:SourceSpan):AstFunction {
		for (index in 0...arguments.length)
			if (arguments.kind(index) == KNamedArgument) return declared;
		var given = arguments.length;
		if (given >= requiredArguments(declared) && given < declared.arguments.length) return declared;
		var counts:Array<String> = [];
		for (form in AstFunctions.forms(declared)) {
			var required = requiredArguments(form), total = form.arguments.length - 1;
			if (given >= required && given <= total) return form;
			counts.push(required == total ? '$required' : '$required to $total');
		}
		var expected = counts.join(" or ");
		throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
			'$kind.$name expects $expected argument${expected == "1" ? "" : "s"}, got $given', span));
	}

	/**
	 * `receiver.name(arguments)`, of a method the compiler implements, typed as a call of its declaration in `library`
	 * (`kind` names the type in diagnostics): the receiver's type arguments are the call's, as a generic class's are its
	 * methods', so the arguments convert to them (`floats.push(4)`) rather than refine them, and an element still to be fixed
	 * is fixed by them (`[].push(1)`).
	 */
	function declaredBuiltinCallId(library:String, kind:String, name:String, receiverId:TypedExprId,
			arguments:AstExprList, span:SourceSpan, scope:Scope):BuiltinCall {
		var b = bodyTyper.activeBuilder;
		var declared = session.signatureOf(library + "." + name);
		if (declared == null)
			throw new InternalError('Module "$library", which declares $kind.$name, is not in the program');
		var method = builtinForm(declared, arguments, kind, name, span);
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var parameters = BodyTyper.functionTypeParameters(method), preset:Map<String, CompilerType> = [];
		genericInstantiation.inferArgumentTypeParameters(method, 0, method.arguments[0], b.exprTypeAt(receiverId),
			parameters, preset, b.exprSpanAt(receiverId));
		var fixed = true;
		for (parameter in parameters)
			if (!preset.exists(parameter)) {
				fixed = false;
				break;
			}
		var callName = '$kind.$name',
			prepared = calls.callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, [receiverId],
				preset, fixed, callName),
			expected = genericInstantiation.instantiateExpandedId(callName, method, prepared.argumentIds, span, scope,
				prepared.substitutions);
		var typed = [
			for (index in 1...prepared.argumentIds.length)
				bodyTyper.coerceArgumentId(prepared.argumentIds[index], expected[index], callName, index)
		];
		// The declaration includes the receiver. The written arguments start at parameter one.
		for (index in 0...typed.length)
			bodyTyper.recordBorrowedArgumentId(typed[index], expected[index + 1],
				ArgumentFlags.ofArgument(method.arguments[index + 1]));
		return {
			receiverId: receiverId,
			argumentIds: typed,
			written: arguments,
			span: span,
			scope: scope
		};
	}

	/** `values.exists(predicate)`: the elements tried in order until `predicate` accepts one. */
	function arrayExistsId(receiverId:TypedExprId, element:CompilerType, predicateId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			context = session.currentContext.name,
			id = session.counters.nextFunctionAdapter(context),
			prefix = "$array-exists:" + context + ":" + id,
			arrayName = new TypedLocal(prefix + ":array"),
			predicateName = new TypedLocal(prefix + ":predicate"),
			indexName = new TypedLocal(prefix + ":index"),
			resultName = new TypedLocal(prefix + ":result"),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(arrayName, receiverId, span));
		b.pushStmt(b.emitVarId(predicateName, predicateId, span));
		b.pushStmt(b.emitVarId(indexName, b.emitIntLiteral(0, TInt, span), span));
		b.pushStmt(b.emitVarId(resultName, b.emitBoolLiteral(false, TBool, span), span));
		var arrayId = b.emitLocal(arrayName, b.exprTypeAt(receiverId), span),
			indexId = b.emitLocal(indexName, TInt, span),
			elementId = b.emitIndexIds(arrayId, indexId, element, span),
			callId = b.emitClosureCallIds(b.emitLocal(predicateName, b.exprTypeAt(predicateId), span),
				b.commitExprIds([elementId]), 1, TBool, span),
			bodyMark = b.markStmts(),
			thenMark = b.markStmts();
		b.pushStmt(b.emitAssignId(resultName, b.emitBoolLiteral(true, TBool, span), span));
		b.pushStmt(b.emitBreak(span));
		var thenCount = b.stmtStack.length - thenMark,
			thenStart = b.commitStmts(thenMark);
		b.pushStmt(b.emitIfId(callId, thenStart, thenCount, 0, 0, span));
		b.pushStmt(b.emitIncrement(indexName, TInt, 1, span));
		var bodyCount = b.stmtStack.length - bodyMark,
			bodyStart = b.commitStmts(bodyMark);
		b.pushStmt(b.emitWhileId(b.emitBinary(KLess, indexId, b.emitArrayLength(arrayId, span), TBool, span),
			bodyStart, bodyCount, span));
		return b.emitBlockSince(stmtMark, b.emitLocal(resultName, TBool, span), TBool, span);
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
	public function typeBuiltinMethodId(library:String, kind:String, receiverId:TypedExprId, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		if (!BuiltinMethods.provides(library, name))
			return TypedExprId.NONE;
		var extension = calls.staticExtensions.find(bodyTyper.activeBuilder.exprTypeAt(receiverId), name, span);
		if (extension == null)
			return typeLibraryMethodId(library, kind, receiverId, name, arguments, span, scope);
		try {
			return typeLibraryMethodId(library, kind, receiverId, name, arguments, span, scope);
		} catch (error:CompileError) {
			error.diagnostic.notes.push('$kind\'s own $name comes before the static extension ${extension.key}; '
				+ 'to call the extension, write ${extension.key}(value, ...)');
			throw error;
		}
	}

	/** `receiverId.name(arguments)` as `library.name(receiverId, arguments)` when the stdlib module `library` declares it. */
	function typeLibraryMethodId(library:String, kind:String, receiverId:TypedExprId, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope):TypedExprId {
		var methodKey = library + "." + name,
			method = session.signatureOf(methodKey);
		if (method == null)
			return TypedExprId.NONE;
		if (arguments.length + 1 > method.arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'$kind.$name expects ${method.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var preset:Map<String, CompilerType> = [];
		var written = calls.callArguments.bindReceiverCallTypeArguments(method,
			BodyTyper.functionTypeParameters(method), preset, span);
		var prepared = calls.callArguments.typeGenericCallArgumentsId(method, arguments, scope, span, [receiverId],
			preset, written);
		return genericInstantiation.specializeId(methodKey, method, prepared.argumentIds, span, scope, library, true,
			prepared.substitutions);
	}

	function iteratorId(valuesId:TypedExprId, element:CompilerType, span:SourceSpan):TypedExprId {
		// This becomes a typed IteratorNew IR operation. A Dynamic coercion can
		// replace an enum array with its erased view and lose the element type.
		return callId("__iterator_new", [valuesId], CompilerTypes.iterator(element), span);
	}

	/**
	 * The map a loop or comprehension over `iterableId` walks in place (ADR 0029), with what it binds, or null.
	 */
	public static function mapLoopSourceId(b:TypedBodyBuilder, iterableId:TypedExprId,
			valueName:Null<String>):Null<{
				mapId:TypedExprId,
				bindsKey:Bool,
				bindsValue:Bool
			}> {
		switch b.exprTypeAt(iterableId) {
			case TMap(_, _): return {mapId: iterableId, bindsKey: valueName != null, bindsValue: true};
			default:
		}
		if (valueName != null)
			return null;
		var projectionId = switch b.exprKindAt(iterableId) {
			case KCall if (b.stringAt(b.exprArg0At(iterableId)) == "__iterator_new"
				&& b.exprAuxAt(iterableId) == 1):
				var sourceId:TypedExprId = b.poolAt(b.exprArg1At(iterableId));
				b.exprKindAt(sourceId) == KToDynamic ? b.exprArg0At(sourceId) : sourceId;
			default: TypedExprId.NONE;
		};
		if (projectionId == TypedExprId.NONE)
			return null;
		return switch b.exprKindAt(projectionId) {
			case KCollectionCall if (b.exprAuxAt(projectionId) < 0):
				var op = b.stringAt(b.exprArg1At(projectionId));
				var mapId:TypedExprId = b.exprArg0At(projectionId);
				if ((op == "keys" || op == "values") && b.exprTypeAt(mapId).match(TMap(_, _))) {
					mapId: mapId,
					bindsKey: op == "keys",
					bindsValue: op == "values"
				} else null;
			default: null;
		};
	}

	/** Columnar version of `iterationParameterSource`. */
	public static function iterationParameterSourceId(b:TypedBodyBuilder, iterableId:TypedExprId,
			scope:Scope):TypedExprId {
		var value = switch b.exprTypeAt(iterableId) {
			case TMap(_, value): value;
			default: return iterableId;
		};
		var binding = b.exprKindAt(iterableId) == KLocal
			? scope.localBinding(b.localAt(b.exprArg0At(iterableId))) : null;
		return binding != null && binding.iterationParameter
			? b.emitCollectionCallIds(iterableId, "valueArray", 0, 0, CompilerTypes.array(value),
			b.exprSpanAt(iterableId))
			: iterableId;
	}

	/** Columnar version of `mapKeyIteratorSource`; returns `TypedExprId.NONE` when not a map key iterator. */
	public static function mapKeyIteratorSourceId(b:TypedBodyBuilder, valueId:TypedExprId):TypedExprId
		return switch b.exprKindAt(valueId) {
			case KCollectionCall if (b.exprAuxAt(valueId) < 0
				&& b.stringAt(b.exprArg1At(valueId)) == "keys"):
				b.exprArg0At(valueId);
			case KCall if (b.stringAt(b.exprArg0At(valueId)) == "__iterator_new" && b.exprAuxAt(valueId) == 1):
				mapKeyIteratorSourceId(b, b.poolAt(b.exprArg1At(valueId)));
			case KToDynamic | KCast | KAbiCast:
				mapKeyIteratorSourceId(b, b.exprArg0At(valueId));
			default: TypedExprId.NONE;
		};

	public function typeIteratorMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		if (name != "hasNext" && name != "next") {
			var libraryId = typeBuiltinMethodId(StdlibNames.ITERATOR_METHODS, "Iterator", receiverId, name, arguments,
				span, scope);
			if (libraryId != TypedExprId.NONE)
				return libraryId;
			throw calls.missingOnId(receiverId, name, span);
		}
		if (arguments.length != 0)
			fail(DiagnosticCode.CALL_FORM, 'Iterator.$name expects no arguments', span);
		return switch name {
			case "hasNext": callId("__iterator_has_next", [receiverId], TBool, span);
			case "next":
				var element = switch bodyTyper.activeBuilder.exprTypeAt(receiverId) {
					case TIterator(value): value;
					default: throw new InternalError("Not an iterator");
				};
				callId("__iterator_next", [receiverId], element, span);
			default: throw new InternalError('Unknown Iterator method "$name"');
		};
	}

	/**
	 * `receiver.name(arguments)` on a map: as `typeArrayMethodId`, by `MAP_INTRINSICS` and `std.builtin.MapMethods`.
	 */
	public function typeMapMethodId(receiverId:TypedExprId, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExprId {
		var entry = switch bodyTyper.activeBuilder.exprTypeAt(receiverId) {
			case TMap(key, value): {key: key, value: value};
			default: throw new InternalError("Not a map");
		};
		DeclaredConformance.requireMapRuntime(session, entry.key, entry.value, span);
		var build = MAP_INTRINSICS.get(name);
		if (build != null)
			return build(this,
				declaredBuiltinCallId(StdlibNames.MAP_METHODS, "Map", name, receiverId, arguments, span, scope),
				entry.key, entry.value);
		var libraryId = typeBuiltinMethodId(StdlibNames.MAP_METHODS, "Map", receiverId, name, arguments, span, scope);
		if (libraryId != TypedExprId.NONE)
			return libraryId;
		throw calls.missingOnId(receiverId, name, span);
	}

	/**
	 * The map methods the compiler implements, each building its operation from the typed call and the map's key and value
	 * types, with the effects it has on what typing knows of the entries. `std.builtin.MapMethods` declares exactly these as
	 * `extern` functions.
	 */
	static final MAP_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall, CompilerType,
		CompilerType) -> TypedExprId> = ["set" => (methods, call, key, value) -> {
			FlowAnalysis.entryStoredId(call.scope, methods.bodyTyper.activeBuilder, call.receiverId,
				call.argumentIds[0],
				value);
			methods.collectionCallId(call.receiverId, "set", call.argumentIds, TVoid, call.span);
		},
			"get" => (methods, call, key, value) -> FlowAnalysis.mapReadId(methods.bodyTyper.activeBuilder, call.scope,
			call.receiverId, call.argumentIds[0], value, call.span),
			"exists" => (methods, call, key, value) -> methods.collectionCallId(call.receiverId, "exists",
			call.argumentIds,
			TBool, call.span),
			// Another key spelling may name the same entry, so removing any key forgets what is known about all of them.
			"remove" => (methods, call, key, value) -> methods.forgettingEntries(call,
			methods.collectionCallId(call.receiverId, "remove", call.argumentIds, TBool, call.span)),
			"clear" => (methods, call, key, value) -> methods.forgettingEntries(call,
			methods.collectionCallId(call.receiverId, "clear", [], TVoid, call.span)),
			"keys" => (methods, call, key,
			value) -> methods.iteratorId(methods.collectionCallId(call.receiverId, "keys", [],
			CompilerTypes.array(key), call.span), key, call.span),
			"values" => (methods, call, key, value) -> methods.mapValuesId(call, value),
			"keyArray" => (methods, call, key, value) -> methods.collectionCallId(call.receiverId, "keyArray", [],
			CompilerTypes.array(key), call.span),
			"valueArray" => (methods, call, key, value) -> methods.collectionCallId(call.receiverId, "valueArray", [],
			CompilerTypes.array(value), call.span),
			"iterator" => (methods, call, key, value) -> methods.mapValuesId(call, value),
			"copy" => (methods, call, key, value) -> methods.collectionCallId(call.receiverId, "copy", [],
			methods.bodyTyper.activeBuilder.exprTypeAt(call.receiverId), call.span),
			"size" => (methods, call, key, value) -> methods.collectionCallId(call.receiverId, "size", [], TInt,
			call.span)];

	/** `map.values()`: an iterator over a snapshot of the values. */
	function mapValuesId(call:BuiltinCall, value:CompilerType):TypedExprId
		return iteratorId(collectionCallId(call.receiverId, "values", [], CompilerTypes.array(value), call.span), value,
			call.span);

	/** `resultId`, an operation that removes the map's entries: what typing knew of any entry, by any name of the map, no longer holds. */
	function forgettingEntries(call:BuiltinCall, resultId:TypedExprId):TypedExprId {
		call.scope.invalidateRegion(FlowRegion.MapEntries);
		// A map never named has no entry facts, here or in any branch this one's effects are replayed into.
		var map = FlowAnalysis.accessPlaceId(bodyTyper.activeBuilder, call.receiverId, call.scope, false);
		if (map != null)
			call.scope.eraseRegion(FlowRegion.EntriesOf(map));
		return resultId;
	}

	public static function nullableMapValue(type:CompilerType):CompilerType
		return CompilerTypes.nullable(type);

	/**
	 * `pop` and `shift` as Haxe types them: `Null<T>`, null when the array is empty (the runtime operation itself requires an
	 * element). The receiver is evaluated once.
	 */
	function takeOrNullId(receiverId:TypedExprId, element:CompilerType, take:(TypedExprId) -> TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var resultType:CompilerType = switch element {
			case TNullable(_): element;
			default: CompilerTypes.nullable(element);
		};
		var local = new TypedLocal('$' + 'array-take:${session.currentContext.arrayTakeTemporary++}'),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(local, receiverId, span));
		var arrayId = b.emitLocal(local, b.exprTypeAt(receiverId), span),
			emptyId = b.emitBinary(KEqual, b.emitArrayLength(arrayId, span), b.emitIntLiteral(0, TInt, span), TBool,
				span),
			takenId = take(arrayId),
			presentId = b.exprTypeAt(takenId).match(TNullable(_)) ? takenId : b.emitNullableWrapId(takenId, resultType,
				span),
			nothingId = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), resultType, span);
		return b.emitBlockSince(stmtMark, b.emitConditional(emptyId, nothingId, presentId, resultType, span),
			resultType,
			span);
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}

/** A call of a built-in type's method the compiler implements, its arguments typed by the method's declaration. */
typedef BuiltinCall = {
	final receiverId:TypedExprId;

	/** The arguments after the receiver, converted to the declared parameters; an omitted optional one is null. */
	final argumentIds:Array<TypedExprId>;

	/** The arguments as written, for the effects a closure argument has. */
	final written:AstExprList;

	final span:SourceSpan;
	final scope:Scope;
}

/** A map a loop walks, and whether the loop binds its keys, its values, or both. */
typedef MapLoopSource = {
	final map:TypedExpression;
	final bindsKey:Bool;
	final bindsValue:Bool;
}
