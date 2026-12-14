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
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypeRelations;
import compiler.semantic.SemanticSignature;
import compiler.core.StdlibNames;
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
@:nullSafety(Strict)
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

	public function typeCollectionProtocolMethod(receiver:TypedExpression, name:String, scope:Scope):TypedExpression
		return switch receiver.type {
			case TArray(_):
				typeArrayMethod(receiver, name, AstExprList.empty(), receiver.span, scope);
			case TMap(_, _):
				typeMapMethod(receiver, name, AstExprList.empty(), receiver.span, scope);
			default: throw new InternalError("Expected a collection receiver");
		};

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
	public function typeArrayMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExpression {
		var element = arrayElement(receiver);
		// An element still to be fixed (`var list = []`) is checked once the push that fixes it has been typed.
		session.monomorphs.whenKnown(element, () -> {
			if (RuntimeType.arrayName(session.monomorphs.settled(element)) == null)
				fail(DiagnosticCode.RUNTIME_SUPPORT, "This array element type has no compiler-owned runtime ABI", span);
		});
		var build = ARRAY_INTRINSICS.get(name);
		// `join` is written in Haxe for any element; the runtime joins Strings itself.
		if (build == null && name == "join" && TypeRelations.equals(enumAbstractStorage(element), TString))
			build = (methods, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "join",
				call.arguments), TString, call.span);
		if (build == null)
			return typeArrayLibraryMethod(receiver, name, arguments, span, scope);
		var call = declaredBuiltinCall(StdlibNames.ARRAY_METHODS, "Array", name, receiver, arguments, span, scope);
		return build(this, call, arrayElement(receiver));
	}

	/**
	 * `receiver.name(arguments)` on a String: as `typeArrayMethod`, by `STRING_INTRINSICS` and the String methods' modules
	 * (`std.builtin.StringMethods`, `std.builtin.StringSpanMethods`); null when `receiver` is no String.
	 */
	public function typeStringMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):Null<TypedExpression> {
		if (!TypeRelations.equals(receiver.type, TString))
			return null;
		var build = STRING_INTRINSICS.get(name);
		if (build != null)
			return build(this,
				declaredBuiltinCall(StdlibNames.STRING_METHODS, "String", name, receiver, arguments, span,
				scope));
		var library = typeBuiltinMethod(BuiltinMethods.moduleGiving("String", name) ?? StdlibNames.STRING_METHODS,
			"String",
			receiver, name, arguments, span, scope);
		if (library != null)
			return library;
		throw MissingMember.field("String", name, span);
	}

	/**
	 * The array methods the compiler implements, each building its operation from the typed call and the receiver's element,
	 * with the effects it has on what typing knows. `std.builtin.ArrayMethods` declares exactly these as `extern` functions,
	 * which the typer (`ProgramTyper`) and `StdlibNamesMain` check.
	 */
	static final ARRAY_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall, CompilerType) -> TypedExpression> =
		["push" => (methods, call, element) -> new TypedExpression(TArrayPush(call.receiver, call.arguments[0]), TInt,
		call.span),
		"add" => (methods, call, element) -> new TypedExpression(TArrayPush(call.receiver, call.arguments[0]), TInt,
		call.span),
		"unshift" => (methods, call, element) -> methods.movingEntries(call,
		new TypedExpression(TArrayUnshift(call.receiver, call.arguments[0]), TInt, call.span)),
		"pop" => (methods, call, element) -> methods.movingEntries(call, methods.takeOrNull(call.receiver, element,
		array -> new TypedExpression(TArrayPop(array), element, call.span), call.span)),
		"shift" => (methods, call, element) -> methods.movingEntries(call, methods.takeOrNull(call.receiver, element,
		array -> new TypedExpression(TCollectionCall(array, "shift", []), element, call.span), call.span)),
		"insert" => (methods, call, element) -> methods.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "insert", call.arguments), TVoid, call.span)),
		"resize" => (methods, call, element) -> methods.movingEntries(call, methods.arrayResize(call, element)),
		"truncate" => (methods, call, element) -> methods.movingEntries(call, methods.arrayTruncate(call)),
		"reverse" => (methods, call, element) -> methods.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "reverse", []), TVoid, call.span)),
		"splice" => (methods, call, element) -> methods.movingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "splice", call.arguments), CompilerTypes.array(element),
		call.span)),
		"copy" => (methods, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "copy", []),
		CompilerTypes.array(element), call.span),
		"concat" => (methods, call, element) -> new TypedExpression(TCollectionCall(call.receiver, "concat",
		call.arguments), CompilerTypes.array(element), call.span),
		// The runtime takes the end, the length when it is omitted.
		"slice" => (methods, call, element) -> methods.withOptional(call, 1, true,
		(values, start, end) -> new TypedExpression(TCollectionCall(values, "slice", [
			start,
			end ?? new TypedExpression(TArrayLength(values), TInt, call.span)
		]), CompilerTypes.array(element), call.span)),
		"iterator" => (methods, call, element) -> methods.iterator(call.receiver, element, call.span),
		"sort" => (methods, call, element) -> {
			methods.calls.functionValues.invalidateClosureWrites(call.written.syntax(0), null, call.scope);
			call.scope.invalidateAllExpressions();
			methods.movingEntries(call, new TypedExpression(TArraySort(call.receiver, call.arguments[0]), TVoid,
				call.span));
		},
			"exists" => (methods, call, element) -> {
		methods.calls.functionValues.invalidateClosureWrites(call.written.syntax(0), null, call.scope);
		call.scope.invalidateAllExpressions();
		methods.arrayExists(call.receiver, element, call.arguments[0], call.span);
	},
		"indexOf" => (methods, call, element) -> methods.arraySearchCall("indexOf", call, element),
		"contains" => (methods, call, element) -> methods.arraySearchCall("contains", call, element),
		"remove" => (methods, call, element) -> methods.movingEntries(call,
		methods.arraySearchCall("remove", call, element))];

	/**
	 * The String methods the compiler implements, each building its operation from the typed call. `std.builtin.StringMethods`
	 * declares exactly these as `extern` functions.
	 */
	static final STRING_INTRINSICS:Map<String, (BuiltinMethodCalls,
		BuiltinCall) -> TypedExpression> = ["charAt" => (methods,
		call) -> new TypedExpression(TStringCharAt(call.receiver, call.arguments[0]), TString,
		call.span),
		"charCodeAt" => (methods, call) -> new TypedExpression(TStringCharCodeAt(call.receiver, call.arguments[0]),
		TInt,
		call.span),
		"indexOf" => (methods, call) -> methods.withOptional(call, 1, false, (text, needle, start) ->
			start == null ? new TypedExpression(TStringIndexOf(text, needle), TInt, call.span)
				: new TypedExpression(TCall("__string_index_of_from", [text, needle, start]), TInt, call.span)
		),
			"lastIndexOf" => (methods, call) -> methods.withOptional(call, 1, false, (text, needle, start) ->
		new TypedExpression(start == null ? TCall("__string_last_index_of", [text, needle])
			: TCall("__string_last_index_of_from", [text, needle, start]), TInt, call.span)
	),
		"substr" => (methods, call) -> methods.withOptional(call, 1, false,
		(text, position, length) -> methods.typeSubstr(text, position, length, call.span)),
		"substring" => (methods, call) -> methods.substring(call),
		"split" => (methods, call) -> new TypedExpression(TCall("__string_split", [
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
	public static final INT64_INTRINSICS:Map<String, BuiltinCall -> TypedExpression> = [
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
			build:(TypedExpression, TypedExpression, Null<TypedExpression>) -> TypedExpression):TypedExpression {
		function invoke(target:TypedExpression, values:Array<Null<TypedExpression>>):TypedExpression {
			var first = values[0];
			if (first == null)
				throw new InternalError("Missing required builtin call argument");
			return build(target, first, values[index]);
		}
		var arguments:Array<Null<TypedExpression>> = [];
		for (argument in call.arguments)
			arguments.push(argument);
		var optional = call.arguments[index],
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
			return invoke(call.receiver, arguments);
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
		var result = invoke(receiver, arguments);
		if (runtime) {
			var value = arguments[index],
				absent:Array<Null<TypedExpression>> = [],
				present:Array<Null<TypedExpression>> = [];
			for (argument in arguments) {
				absent.push(argument);
				present.push(argument);
			}
			if (value == null)
				throw new InternalError("A bound optional argument has no local");
			absent[index] = null;
			present[index] = new TypedExpression(TCast(value), ConversionResolver.nonNullable(value.type), call.span);
			var isNull = new TypedExpression(TEqual(value,
				new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, call.span)), value.type,
				call.span)), TBool, call.span),
				whenAbsent = invoke(receiver, absent);
			result = new TypedExpression(TConditional(isNull, whenAbsent, invoke(receiver, present)), whenAbsent.type,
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

	/**
	 * `text.substring(start, end)` of columnar operands, as through `std.builtin.StringMethods.substring`: `end` converts to its
	 * optional parameter, so one null at run time means the end of the text.
	 */
	public function stringSubstringId(textId:TypedExprId, startId:TypedExprId, endId:TypedExprId, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var optionalEndId = bodyTyper.coerceArgumentId(endId, CompilerTypes.nullable(TInt), "String.substring", 2);
		if (isOmittedId(b, optionalEndId))
			return b.emitExprDirect(KStringSubstring, TString, span, textId, startId, TypedExprId.NONE);
		if (b.exprKindAt(optionalEndId) == KNullableWrap)
			return b.emitExprDirect(KStringSubstring, TString, span, textId, startId, b.exprArg0At(optionalEndId));
		var context = session.currentContext.name,
			id = session.counters.nextBuiltinTemporary(context);
		var stmtMark = b.markStmts();
		inline function bind(valueId:TypedExprId, position:String):TypedExprId {
			var local = new TypedLocal('$' + 'builtin-$position:$context:$id');
			b.pushStmt(b.emitVarId(local, valueId, span));
			return b.emitLocal(local, b.exprTypeAt(valueId), span);
		}
		var recvLocalId = bind(textId, "receiver");
		var startLocalId = bind(startId, "argument0");
		var endLocalId = bind(optionalEndId, "argument1");
		var endType = b.exprTypeAt(endLocalId);
		var isNullId = b.emitBinary(KEqual, endLocalId,
			b.emitNullableWrapId(b.emitNullLiteral(TNull, span), endType, span), TBool, span);
		var whenAbsentId = b.emitExprDirect(KStringSubstring, TString, span, recvLocalId, startLocalId,
			TypedExprId.NONE);
		var whenPresentId = b.emitExprDirect(KStringSubstring, TString, span, recvLocalId, startLocalId,
			b.emitCastId(endLocalId, ConversionResolver.nonNullable(endType), span));
		var resultId = b.emitConditional(isNullId, whenAbsentId, whenPresentId, TString, span);
		var stmtCount = b.stmtStack.length - stmtMark;
		var stmtStart = b.commitStmts(stmtMark);
		return b.emitBlockExpr(stmtStart, stmtCount, resultId, TString, span);
	}

	static function isOmittedId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap: isOmittedId(b, b.exprArg0At(id));
			default: false;
		};

	function substring(call:BuiltinCall):TypedExpression
		return withOptional(call, 1, false,
			(text, start, end) -> new TypedExpression(TStringSubstring(text, start, end), TString,
			call.span));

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

	function typeArrayLibraryMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExpression {
		var library = typeBuiltinMethod(StdlibNames.ARRAY_METHODS, "Array", receiver, name, arguments, span, scope);
		if (library != null)
			return library;
		throw calls.missingOn(receiver, name, span);
	}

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
	public function declaredBuiltinCall(library:String, kind:String, name:String, receiver:TypedExpression,
			arguments:AstExprList, span:SourceSpan, scope:Scope):BuiltinCall {
		var declared = session.signatureOf(library + "." + name);
		if (declared == null)
			throw new InternalError('Module "$library", which declares $kind.$name, is not in the program');
		var method = builtinForm(declared, arguments, kind, name, span);
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var parameters = BodyTyper.functionTypeParameters(method), preset:Map<String, CompilerType> = [];
		genericInstantiation.inferArgumentTypeParameters(method, 0, method.arguments[0], receiver.type, parameters,
			preset,
			receiver.span);
		var fixed = true;
		for (parameter in parameters)
			if (!preset.exists(parameter)) {
				fixed = false;
				break;
			}
		var callName = '$kind.$name',
			prepared = calls.callArguments.typeGenericCallArguments(method, arguments, scope, span, [receiver], preset,
				fixed, callName),
			expected = genericInstantiation.instantiateExpanded(callName, method, prepared.arguments, span, scope,
				prepared.substitutions);
		var typed = [
			for (index in 1...prepared.arguments.length)
				bodyTyper.coerceArgument(prepared.arguments[index], expected[index], callName, index)
		];
		// The declaration includes the receiver. The written arguments start at parameter one.
		for (index in 0...typed.length)
			bodyTyper.recordBorrowedArgument(typed[index], expected[index + 1],
				ArgumentFlags.ofArgument(method.arguments[index + 1]));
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
	public function typeBuiltinMethod(library:String, kind:String, receiver:TypedExpression, name:String,
			arguments:AstExprList, span:SourceSpan, scope:Scope):Null<TypedExpression> {
		if (!BuiltinMethods.provides(library, name))
			return null;
		var extension = calls.staticExtensions.find(receiver.type, name, span);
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
			arguments:AstExprList, span:SourceSpan, scope:Scope):Null<TypedExpression> {
		var methodKey = library + "." + name,
			method = session.signatureOf(methodKey);
		if (method == null)
			return null;
		if (arguments.length + 1 > method.arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'$kind.$name expects ${method.arguments.length - 1} arguments, got ${arguments.length}',
				span);
		session.runtimeDependencyTracker.record(session.currentContext.name, library);
		var preset:Map<String, CompilerType> = [];
		var written = calls.callArguments.bindReceiverCallTypeArguments(method,
			BodyTyper.functionTypeParameters(method), preset, span);
		var prepared = calls.callArguments.typeGenericCallArguments(method, arguments, scope, span, [receiver], preset,
			written);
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

	/** Columnar version of `mapLoopSource`. */
	public static function mapLoopSourceId(b:TypedBodyBuilder, iterableId:TypedExprId,
			valueName:Null<String>):Null<{mapId:TypedExprId, bindsKey:Bool, bindsValue:Bool}> {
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

	public function typeIteratorMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
			span:SourceSpan, scope:Scope):TypedExpression {
		if (name != "hasNext" && name != "next") {
			var library = typeBuiltinMethod(StdlibNames.ITERATOR_METHODS, "Iterator", receiver, name, arguments, span,
				scope);
			if (library != null)
				return library;
			throw calls.missingOn(receiver, name, span);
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
	public function typeMapMethod(receiver:TypedExpression, name:String, arguments:AstExprList,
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
		throw calls.missingOn(receiver, name, span);
	}

	/**
	 * The map methods the compiler implements, each building its operation from the typed call and the map's key and value
	 * types, with the effects it has on what typing knows of the entries. `std.builtin.MapMethods` declares exactly these as
	 * `extern` functions.
	 */
	static final MAP_INTRINSICS:Map<String, (BuiltinMethodCalls, BuiltinCall, CompilerType,
		CompilerType) -> TypedExpression> = ["set" => (methods, call, key, value) -> {
			var entry = FlowAnalysis.mapEntryPlace(call.receiver, call.arguments[0], call.scope.places, true);
			if (entry != null)
				call.scope.refineExpression(entry, value, FlowAnalysis.entryFactsSurviveCalls(call.scope,
					call.receiver));
			new TypedExpression(TCollectionCall(call.receiver, "set", call.arguments), TVoid, call.span);
		},
			"get" => (methods, call, key, value) -> {
		var entry = FlowAnalysis.mapEntryPlace(call.receiver, call.arguments[0], call.scope.places, false),
			refined = entry == null ? null : call.scope.resolveExpression(entry);
		new TypedExpression(TMapGet(call.receiver, call.arguments[0]), refined ?? nullableMapValue(value), call.span);
	},
		"exists" => (methods, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "exists",
		call.arguments), TBool, call.span),
		// Another key spelling may name the same entry, so removing any key forgets what is known about all of them.
		"remove" => (methods, call, key, value) -> methods.forgettingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "remove", call.arguments), TBool, call.span)),
		"clear" => (methods, call, key, value) -> methods.forgettingEntries(call,
		new TypedExpression(TCollectionCall(call.receiver, "clear", []), TVoid, call.span)),
		"keys" => (methods, call, key, value) -> methods.iterator(new TypedExpression(TCollectionCall(call.receiver,
		"keys", []), CompilerTypes.array(key), call.span), key, call.span),
		"values" => (methods, call, key, value) -> methods.mapValues(call, value),
		"keyArray" => (methods, call, key,
		value) -> new TypedExpression(TCollectionCall(call.receiver, "keyArray", []),
		CompilerTypes.array(key), call.span),
		"valueArray" => (methods, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver,
		"valueArray", []), CompilerTypes.array(value), call.span),
		"iterator" => (methods, call, key, value) -> methods.mapValues(call, value),
		"copy" => (methods, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "copy", []),
		call.receiver.type, call.span),
		"size" => (methods, call, key, value) -> new TypedExpression(TCollectionCall(call.receiver, "size", []), TInt,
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

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}

/** A call of a built-in type's method the compiler implements, its arguments typed by the method's declaration. */
typedef BuiltinCall = {
	final receiver:TypedExpression;

	/** The arguments after the receiver, converted to the declared parameters; an omitted optional one is null. */
	final arguments:Array<TypedExpression>;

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
