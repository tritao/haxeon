package compiler.types;

import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;

/**
 * A local of a typed function, as the typed tree names it where the local is declared, read or written. One object per
 * binding: `Scope.define` makes it, and every node about that binding holds the same one. `text` is the local's identity
 * as text, which consumers still key by until they move to the object (docs/design/INTEGER_IDENTITIES.md, "Locals in the
 * typed tree").
 */
@:lifetime(typed)
final class TypedLocal {
	public final text:String;

	/** The name the local has in the source, which a debugger shows; null for one the compiler made or named itself. */
	public final sourceName:Null<String>;

	/**
	 * The receiver (`this`): one local for every function, as the keyword is, since a function has at most one. Code typed
	 * apart and spliced into a function (a constructor's field initializers) and generated code read the same receiver.
	 */
	public static final RECEIVER = new TypedLocal("this");

	/** Set on a lifted local of an `async` body: the slot it is (`AsyncLowerer`). */
	public var asyncSlot:Null<compiler.syntax.AsyncPlan.AsyncSlot> = null;

	public function new(text:String, ?sourceName:String) {
		this.text = text;
		this.sourceName = sourceName;
	}
}

/** Expression paired with its resolved semantic type and original source span. */
@:lifetime(typed)
class TypedExpression {
	public final expression:TypedExpressionKind;
	public final type:CompilerType;
	public final span:SourceSpan;

	/** The fields below, which few expressions set: null when none is. */
	final extra:Null<TypedExpressionExtra>;

	public var stableFlowValue(get, never):Bool;

	/** Source symbol retained when resolution erases it, such as a constant or typedef qualifier. */
	public var semanticReference(get, never):Null<String>;

	/** Map whose keys are represented by this array, when the value originated from Map.keys(). */
	public var mapKeySource(get, never):Null<TypedExpression>;

	/** Declared storage type for a captured value whose flow type may be narrowed. */
	public var storageType(get, never):Null<CompilerType>;

	/**
	 * On a boundary the elaboration pass made (`GenericElaboration`), the conversion it stands for in the body's own type
	 * parameters; null on every other node.
	 */
	public var parameterSource(get, never):Null<TypedParameterSource>;

	/** Whether a `TCast` carries a runtime non-null boundary check (ADR 0041 Stage 2). */
	public var nonNullCast(get, never):Bool;

	static final STABLE_ONLY_EXTRA = new TypedExpressionExtra(true, null, null, null, null, false);
	static final NON_NULL_ONLY_EXTRA = new TypedExpressionExtra(false, null, null, null, null, true);
	static final STABLE_NON_NULL_EXTRA = new TypedExpressionExtra(true, null, null, null, null, true);

	public function new(expression, type, span, stableFlowValue:Bool = false, ?mapKeySource:TypedExpression,
			?storageType:CompilerType,
			?semanticReference:String, ?parameterSource:TypedParameterSource, nonNullCast:Bool = false) {
		this.expression = expression;
		this.type = type;
		this.span = span;
		this.extra = (mapKeySource != null || storageType != null || semanticReference != null
			|| parameterSource != null) ? new TypedExpressionExtra(stableFlowValue, mapKeySource, storageType,
			semanticReference, parameterSource, nonNullCast) : (stableFlowValue && nonNullCast ? STABLE_NON_NULL_EXTRA
			: (stableFlowValue ? STABLE_ONLY_EXTRA : (nonNullCast ? NON_NULL_ONLY_EXTRA : null)));
	}

	inline function get_stableFlowValue():Bool {
		var extra = this.extra;
		return extra != null && extra.stableFlowValue;
	}

	inline function get_semanticReference():Null<String> {
		var extra = this.extra;
		return extra == null ? null : extra.semanticReference;
	}

	inline function get_mapKeySource():Null<TypedExpression> {
		var extra = this.extra;
		return extra == null ? null : extra.mapKeySource;
	}

	inline function get_storageType():Null<CompilerType> {
		var extra = this.extra;
		return extra == null ? null : extra.storageType;
	}

	inline function get_parameterSource():Null<TypedParameterSource> {
		var extra = this.extra;
		return extra == null ? null : extra.parameterSource;
	}

	inline function get_nonNullCast():Bool {
		var extra = this.extra;
		return extra != null && extra.nonNullCast;
	}
}

/** What a `TypedExpression` holds beyond its kind, type and span, for the few that hold any of it. */
@:lifetime(typed)
private final class TypedExpressionExtra {
	public final stableFlowValue:Bool;
	public final mapKeySource:Null<TypedExpression>;
	public final storageType:Null<CompilerType>;
	public final semanticReference:Null<String>;
	public final parameterSource:Null<TypedParameterSource>;
	public final nonNullCast:Bool;

	public function new(stableFlowValue:Bool, mapKeySource:Null<TypedExpression>, storageType:Null<CompilerType>,
			semanticReference:Null<String>, parameterSource:Null<TypedParameterSource>, nonNullCast:Bool = false) {
		this.stableFlowValue = stableFlowValue;
		this.mapKeySource = mapKeySource;
		this.storageType = storageType;
		this.semanticReference = semanticReference;
		this.parameterSource = parameterSource;
		this.nonNullCast = nonNullCast;
	}
}

/**
 * The semantic side of a boundary between a type parameter and another type: `source` converted to `target`, both as the body's
 * own typing has them (`T` to `Dynamic`, `Dynamic` to `T`, `T` to its bound), and the substitution the boundary was made for.
 * Lowering reads it where the physical conversion alone loses what the value is (docs/design/GENERIC_TYPING_ONCE.md, stage 2).
 */
typedef TypedParameterSource = {
	final source:CompilerType;
	final target:CompilerType;
	final substitutions:Map<String, CompilerType>;

	/**
	 * Whether the conversion reads a member of a `@:generic` class's shared specialization at a caller, as the argument the
	 * caller's own type gives it (`TypeRepresentation.withMemberSource`): the typer proved the value is of `target`, since the
	 * shared class only stores, loads and passes it, so a target where a reference cast changes nothing at run time need not
	 * check it (`IrBuilder.provenCast`).
	 */
	final ?proven:Bool;
}

/** Which operation a `TParameterOperation` stands for; the elaboration pass chooses its helper for the substituted types. */
@:lifetime(typed)
enum ParameterOperation {
	/** An equality intrinsic, by name (`Equality.equals`, `Equality.sameForChange`, `Hashing.keyEquals`). */
	Equality(name:String);

	/** `Array.indexOf`, `contains` or `remove`, by name, of a value in an array. */
	ArraySearch(name:String);

	/** `Hashing.hash` of a value. */
	Hash;

	/** `Comparison.compare` of two values. */
	Compare;

	/** A value turned into a String, as concatenation and `Std.string` do (`StringConversion`). */
	ToString;

	/** `RawPtr.load`, `store` or `offset`, by name, whose access depends on the pointee's layout. */
	RawPointer(name:String);

	/** `Span.get`, whose read depends on the element's layout. */
	SpanElement;

	/**
	 * `Type.enumIndex`, `enumConstructor`, `enumParameters` or `enumEq`, by name, of a value whose enum is the representation's:
	 * read where it is for an enum, at run time for `Dynamic`.
	 */
	EnumReflection(name:String);

	/**
	 * A type parameter's value compared to null, the operands in order: a test where the representation can be null, `false`
	 * where it cannot (an `Int`), as comparing that type to null gives.
	 */
	NullComparison;

	/**
	 * A numeric or bitwise binary operator (`+`, `-`, `*`, `/`, `%`, `&`, `^`, `|`, `<<`, `>>`, `>>>`, `<`, `<=`) on a
	 * constrained numeric type parameter (`Numeric`, `Signed`, `Integer`, `Floating`).
	 */
	NumericBinary(op:Int);

	/** A numeric unary operator (`0`: unary `-` on `T:Signed`, `1`: bitwise `~` on `T:Integer`). */
	NumericUnary(op:Int);

	/** An integer literal coerced to a constrained numeric type parameter (`T:Numeric`). */
	NumericIntLiteral(value:Int, target:CompilerType);

	/** A floating-point literal coerced to a constrained floating-point type parameter (`T:Floating`). */
	NumericFloatLiteral(value:Float, target:CompilerType);

	/** `sizeof`, `alignof`, `offsetof` or `typeInfo` of a type: its layout or descriptor. */
	LayoutQuery(kind:compiler.syntax.Ast.NativeLayoutQueryKind, type:CompilerType, field:Null<String>);

	/**
	 * `Bytes.sizeOf`, `alignOf`, `getStruct` or `setStruct`, by name, of the flat struct `type`, whose layout gives the size,
	 * alignment and each field's place (`BytesStructCalls`).
	 */
	BytesStruct(name:String, type:CompilerType);

	/**
	 * A call of a generic function or method whose type arguments mention a type parameter: the callee's specialization is
	 * named and requested for the substituted types (`GenericInstantiation.makeCall`). Its one argument is the call as the
	 * analyses of the body read it, `TCall(baseName, arguments)`, the receiver first when it has one.
	 */
	GenericCall(call:ParameterGenericCall);

	/**
	 * Code whose form depends on what types the body's own type parameters stand for, made by `decision` for each
	 * representation (`TypingSession.represent`). Its one argument is the code as the analyses of the body read it
	 * (`DecisionShape`).
	 */
	Represented(decision:ParameterDecision);
}

/**
 * What a decision the elaboration pass makes (`ParameterOperation.Represented`) is to the analyses that read the body before the
 * pass: the operation's one argument, its view, is an ordinary node over the values the decision is made of, so a field read
 * narrows, a span passed to a borrowing parameter is borrowed, and a conversion is read through, as in the code it becomes.
 */
enum DecisionShape {
	/** A conversion of its one value: the view is the value. */
	Converts;

	/** A read of member `name` of its receiver, `stable` as a final field of a stable receiver is: `TField(receiver, name)`. */
	Reads(name:String, stable:Bool);

	/** A call of method `name` on its receiver: `TMethodCall(receiver, name, arguments)`. */
	Calls(name:String);

	/** A key path's `$set` on a root and a value: `TClosureCall(TField(path, "$set"), [root, value])`. */
	SetsPath;
}

/**
 * Code the typer leaves for the elaboration pass to make (`ParameterOperation.Represented`): `make` makes it of the values in its
 * view (`shape`), as typed, and of `types`, the types it depends on, in the body's typing context (`context`), where the body's
 * own type parameters stand for what `TypingContext.localTypeRepresentation` gives them.
 */
@:lifetime(typed)
final class ParameterDecision {
	public final types:Array<CompilerType>;
	public final context:compiler.types.typing.TypingContext;
	public final shape:DecisionShape;
	public final makeId:(compiler.types.TypedBody.TypedBodyBuilder, Array<CompilerType>,
		Array<compiler.types.TypedBody.TypedExprId>) -> compiler.types.TypedBody.TypedExprId;

	public function new(types:Array<CompilerType>, context:compiler.types.typing.TypingContext, shape:DecisionShape,
			@:escaping makeId:(compiler.types.TypedBody.TypedBodyBuilder, Array<CompilerType>,
		Array<compiler.types.TypedBody.TypedExprId>) -> compiler.types.TypedBody.TypedExprId) {
		this.types = types;
		this.context = context;
		this.shape = shape;
		this.makeId = makeId;
	}

	/** The decision with each of its types passed through `map`. */
	public function mapTypes(map:(CompilerType) -> CompilerType):ParameterDecision
		return new ParameterDecision([for (type in types) map(type)], context, shape, makeId);

	/** The decision in `newContext`, keeping its types, shape, and builder. */
	public function inContext(newContext:compiler.types.typing.TypingContext):ParameterDecision
		return new ParameterDecision(types, newContext, shape, makeId);

	/** Columnar view of `valueIds` as `shape` reads them, of type `type` (`DecisionShape`). */
	public static function viewId(b:compiler.types.TypedBody.TypedBodyBuilder, shape:DecisionShape,
			valueIds:Array<compiler.types.TypedBody.TypedExprId>, type:CompilerType,
			span:SourceSpan):compiler.types.TypedBody.TypedExprId
		return switch shape {
			case Converts: valueIds[0];
			case Reads(name, stable): b.emitField(valueIds[0], name, type, span, stable);
			case Calls(name):
				var args = valueIds.slice(1);
				b.emitMethodCallIds(valueIds[0], name, b.commitExprIds(args), args.length, type, span);
			case SetsPath:
				var setterId = b.emitField(valueIds[0], "$set", TDynamic, span),
					args = valueIds.slice(1);
				b.emitClosureCallIds(setterId, b.commitExprIds(args), args.length, type, span);
		};

	/** The columnar value IDs in `src` that `viewId` (`viewId`) was made of. */
	public static function valuesId(src:compiler.types.TypedBody, shape:DecisionShape,
			viewId:compiler.types.TypedBody.TypedExprId):Array<compiler.types.TypedBody.TypedExprId>
		return switch shape {
			case Converts: [viewId];
			case Reads(_, _):
				if (src.exprKindAt(viewId) != KField)
					throw new compiler.core.InternalError("A decision's view is not of its shape");
				[src.exprArg0At(viewId)];
			case Calls(_):
				if (src.exprKindAt(viewId) != KMethodCall)
					throw new compiler.core.InternalError("A decision's view is not of its shape");
				var out:Array<compiler.types.TypedBody.TypedExprId> = [src.exprArg0At(viewId)];
				var meta = src.exprAuxAt(viewId);
				if (meta >= 0) {
					var start = src.poolAt(meta), count = src.poolAt(meta + 1);
					for (i in 0...count)
						out.push(src.poolAt(start + i));
				}
				out;
			case SetsPath:
				if (src.exprKindAt(viewId) != KClosureCall)
					throw new compiler.core.InternalError("A decision's view is not of its shape");
				var calleeId:compiler.types.TypedBody.TypedExprId = src.exprArg0At(viewId);
				if (src.exprKindAt(calleeId) != KField)
					throw new compiler.core.InternalError("A decision's view is not of its shape");
				var out:Array<compiler.types.TypedBody.TypedExprId> = [src.exprArg0At(calleeId)];
				var start = src.exprArg1At(viewId), count = src.exprAuxAt(viewId);
				for (i in 0...count)
					out.push(src.poolAt(start + i));
				out;
		};
}

/**
 * A generic call as typing it gives it, before its callee's specialization is chosen (`ParameterOperation.GenericCall`): the
 * callee `fn` (its iteration parameters replaced, `GenericInstantiation.ITERATION_ARGUMENT`), named `baseName`, of `owner`, with
 * the type arguments `substitutions`, the collections `concrete` passed for its iteration parameters, and the constant key paths
 * passed (`constants` by parameter name, `constantIndices` by argument, `constantPolicies` for the name).
 */
@:lifetime(typed)
final class ParameterGenericCall {
	public final baseName:String;
	public final fn:compiler.syntax.Ast.AstFunction;
	public final owner:Null<String>;
	public final isStatic:Bool;
	public final hasReceiver:Bool;
	public final substitutions:Map<String, CompilerType>;
	public final concrete:Array<CompilerType>;
	public final constants:Map<String, String>;
	public final constantIndices:Map<Int, Bool>;
	public final constantPolicies:Array<String>;

	public function new(baseName:String, fn:compiler.syntax.Ast.AstFunction, owner:Null<String>, isStatic:Bool,
			hasReceiver:Bool, substitutions:Map<String, CompilerType>, concrete:Array<CompilerType>,
			constants:Map<String, String>, constantIndices:Map<Int, Bool>, constantPolicies:Array<String>) {
		this.baseName = baseName;
		this.fn = fn;
		this.owner = owner;
		this.isStatic = isStatic;
		this.hasReceiver = hasReceiver;
		this.substitutions = substitutions;
		this.concrete = concrete;
		this.constants = constants;
		this.constantIndices = constantIndices;
		this.constantPolicies = constantPolicies;
	}

	/** The call with each type passed through `map`. */
	public function mapTypes(map:(CompilerType) -> CompilerType):ParameterGenericCall
		return new ParameterGenericCall(baseName, fn, owner, isStatic, hasReceiver,
			[for (name => type in substitutions) name => map(type)], [for (type in concrete) map(type)], constants,
			constantIndices, constantPolicies);
}

/** Which conversion a `TParameterConversion` stands for; the elaboration pass makes it for the substituted types. */
enum ParameterConversionKind {
	/** A value converted to an expected type (`ConversionResolver.coerce`). */
	Coerce;

	/** A value crossing between its physical and semantic type (`TypeRepresentation.boundaryCast`). */
	Boundary;

	/** An unsafe `cast` of a value to a type (`ExpressionTyper.typeCast`). */
	Cast;

	/** A value bound to a new location, which a value class copies (`ValueCopy.bind`). */
	Bind;
}

/** Type-checked expression operations consumed by IR generation. */
@:lifetime(typed)
enum TypedExpressionKind {
	TIntLiteral(value:Int);

	/** A 64-bit integer constant beyond Int's range, by its high and low 32 bits: `Int64` is built-in (ADR 0007 section 26). */
	TInt64Literal(high:Int, low:Int);

	TFloatLiteral(value:Float);
	TStringLiteral(value:String);
	TRuntimeDataAddress(bytes:Array<Int>);
	TBoolLiteral(value:Bool);
	TEnumLiteral(name:String, index:Int);
	TEnumConstruct(name:String, index:Int, arguments:Array<TypedExpression>);
	TEnumIndex(value:TypedExpression);
	TEnumField(value:TypedExpression, constructor:Int, field:Int);
	TNullLiteral;
	TUnreachable;
	TVoidLiteral;
	TNullableWrap(value:TypedExpression);

	/** A value class instance bound to a new storage location: a distinct copy, so the two never alias. */
	TCopy(value:TypedExpression, layout:ValueCopyLayout);

	TIntToFloat(value:TypedExpression);
	TIntToInt64(value:TypedExpression);
	TFloatToInt(value:TypedExpression);
	TToDynamic(value:TypedExpression);

	/** Whether `value`, held as `Dynamic`, is at run time of the runtime type `target` (`RuntimeTypes`), as `kind` tests. */
	TTypeTest(value:TypedExpression, target:CompilerType, kind:TypeTestKind);
	/** A local; IR generation reads it through its cell when the function keeps it in one (`TypedFunction.cells`). */
	TLocal(local:TypedLocal);

	/** A capture of a lambda, through its cell when the lambda's environment holds one (`TypedFunction.cellCaptures`). */
	TCaptured(name:String);
	TClassRef(name:String);
	TStaticField(name:String, field:String);
	TFunctionRef(name:String);
	TMethodRef(object:TypedExpression, functionName:String, ?dynamicImplementation:Bool);
	TLambda(name:String, environment:Null<String>, captures:Array<TypedCapture>);
	TAdd(left:TypedExpression, right:TypedExpression);
	TSub(left:TypedExpression, right:TypedExpression);
	TMul(left:TypedExpression, right:TypedExpression);
	TDiv(left:TypedExpression, right:TypedExpression);
	TMod(left:TypedExpression, right:TypedExpression);
	TBitAnd(left:TypedExpression, right:TypedExpression);
	TBitXor(left:TypedExpression, right:TypedExpression);
	TBitOr(left:TypedExpression, right:TypedExpression);
	TShiftLeft(left:TypedExpression, right:TypedExpression);
	TShiftRight(left:TypedExpression, right:TypedExpression);
	TUnsignedShiftRight(left:TypedExpression, right:TypedExpression);
	TNegate(value:TypedExpression);
	TLess(left:TypedExpression, right:TypedExpression);
	TLessEqual(left:TypedExpression, right:TypedExpression);
	TEqual(left:TypedExpression, right:TypedExpression);
	TNot(value:TypedExpression);
	TAnd(left:TypedExpression, right:TypedExpression);
	TOr(left:TypedExpression, right:TypedExpression);
	TConditional(condition:TypedExpression, whenTrue:TypedExpression, whenFalse:TypedExpression);
	TBlockExpression(statements:Array<TypedStatement>, result:TypedExpression);
	TThrowExpression(expression:TypedExpression);

	/** `break` or `continue` where a value is expected: it leaves the innermost loop or goes on to its next round. */
	TBreakExpression;
	TContinueExpression;
	TNoReturn(expression:TypedExpression);
	TCast(expression:TypedExpression);
	TAbiCast(expression:TypedExpression);

	/**
	 * A conversion of `value` to this node's type where either mentions a type parameter of the body: what it is physically
	 * depends on the representation, so the typer records it and the elaboration pass makes it (`GenericElaboration`). No
	 * node of this kind is left after typing.
	 */
	TParameterConversion(value:TypedExpression, kind:ParameterConversionKind);

	/**
	 * An operation on values whose type mentions a type parameter of the body, whose helper depends on the representation:
	 * the elaboration pass chooses it (`GenericElaboration`). No node of this kind is left after typing.
	 */
	TParameterOperation(operation:ParameterOperation, arguments:Array<TypedExpression>);
	TSwitchExpression(expression:TypedExpression, cases:Array<TypedSwitchExpressionCase>,
		defaultExpression:Null<TypedExpression>);
	TObjectLiteral(name:String, fields:Array<TypedObjectField>, isDynamic:Bool);
	TArrayLiteral(values:Array<TypedExpression>);

	/**
	 * The subject of `switch [a, b]`, which Haxe matches element by element without building the array: each element keeps
	 * its own type, and the cases are tuple patterns over them. It is no value, so its type is Void and only a switch
	 * lowers it.
	 */
	TTuple(values:Array<TypedExpression>);

	TMapLiteral(entries:Array<TypedMapEntry>);
	/** A comprehension over `iterable`, which binds `keyLocal` and `valueLocal` as `TForIn` does. */
	TArrayComprehension(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, iterable:TypedExpression,
		condition:Null<TypedExpression>, value:TypedExpression,
		flattened:Bool);
	TMapComprehension(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, iterable:TypedExpression,
		condition:Null<TypedExpression>,
		key:TypedExpression,
		value:TypedExpression);
	TRange(start:TypedExpression, end:TypedExpression);
	TCall(name:String, arguments:Array<TypedExpression>);

	/** A call to a helper the IR does not have yet: a pass makes it from the request, which names the helper's subject and operation. */
	TCNativeCall(name:String, arguments:Array<TypedExpression>);

	TCollectionCall(receiver:TypedExpression, operation:String, arguments:Array<TypedExpression>);
	TClosureCall(callee:TypedExpression, arguments:Array<TypedExpression>);
	TToInterface(value:TypedExpression, name:String);
	TNew(typeName:String, arguments:Array<TypedExpression>, hasConstructor:Bool);
	TNewArray(element:CompilerType, length:TypedExpression);
	TNewMap(key:CompilerType, value:CompilerType);
	TField(object:TypedExpression, name:String);
	TMethodCall(object:TypedExpression, functionName:String, arguments:Array<TypedExpression>);
	TSuperCall(owner:String, arguments:Array<TypedExpression>);
	TIndex(array:TypedExpression, index:TypedExpression);
	TPostfixLocal(local:TypedLocal, delta:Int);
	TPostfixCaptured(name:String, delta:Int);
	TPostfixStaticField(owner:String, name:String, delta:Int);
	TPostfixField(object:TypedExpression, name:String, delta:Int);
	TPostfixIndex(array:TypedExpression, index:TypedExpression, delta:Int);
	TMapGet(map:TypedExpression, key:TypedExpression);
	TArrayLength(array:TypedExpression);
	TStringLength(value:TypedExpression);
	TStringIndexOf(value:TypedExpression, needle:TypedExpression);
	TStringCharAt(value:TypedExpression, index:TypedExpression);
	TStringCharCodeAt(value:TypedExpression, index:TypedExpression);
	TStringFromCharCode(code:TypedExpression);
	TStringSubstring(value:TypedExpression, start:TypedExpression, end:Null<TypedExpression>);
	TArrayPush(array:TypedExpression, value:TypedExpression);
	TArrayUnshift(array:TypedExpression, value:TypedExpression);
	TArrayPop(array:TypedExpression);
	TArraySort(array:TypedExpression, comparator:TypedExpression);
	TEnumDynamicBox(value:TypedExpression, enumType:CompilerType);
	TEnumDynamicView(array:TypedExpression, enumType:CompilerType);
}

/** Resolved field initializer in a typed object literal. */
/** How a `TTypeTest` matches its target. */
enum TypeTestKind {
	/** `value is T`: an instance of the class or a subclass, of a type implementing the interface, a value of the enum, or a
	 * number that widens to the number type without loss. */
	Instance;

	/** `Std.isExactType`: of the class itself, not a subclass. */
	Exact;
}

typedef TypedObjectField = {
	final name:String;
	final value:TypedExpression;
}

/** Resolved key/value pair in a typed map literal. */
typedef TypedMapEntry = {
	final key:TypedExpression;
	final value:TypedExpression;
}

/** Type-checked arm of a switch expression: its pattern and the value it produces. */
/** One case of a switch expression: an arm per pattern, sharing the guard, and the result typed once. */
typedef TypedSwitchExpressionCase = {
	final arms:Array<TypedSwitchArm>;
	final result:TypedExpression;
}

/** Type-checked statements with explicit storage and dispatch decisions. */
@:lifetime(typed)
enum TypedStatement {
	TDeclare(local:TypedLocal, type:CompilerType, span:SourceSpan);
	TVar(local:TypedLocal, initializer:TypedExpression, span:SourceSpan);
	TAssign(local:TypedLocal, value:TypedExpression, span:SourceSpan);
	TCapturedAssign(name:String, value:TypedExpression, span:SourceSpan);
	TFieldAssign(object:TypedExpression, name:String, value:TypedExpression, span:SourceSpan);
	TStaticFieldAssign(name:String, field:String, value:TypedExpression, span:SourceSpan);
	TIndexAssign(array:TypedExpression, index:TypedExpression, value:TypedExpression, span:SourceSpan);
	TMapAssign(map:TypedExpression, key:TypedExpression, value:TypedExpression, span:SourceSpan);
	TReturn(expression:TypedExpression, span:SourceSpan);
	TReturnVoid(span:SourceSpan);
	TThrow(expression:TypedExpression, span:SourceSpan);

	/** Cleanup registered at this point and executed on exit from the containing block. */
	TDefer(body:Array<TypedStatement>, span:SourceSpan, scopedDisposal:Bool);

	TTry(tryBranch:Array<TypedStatement>, catches:Array<TypedCatch>, span:SourceSpan);
	TIf(condition:TypedExpression, thenBranch:Array<TypedStatement>, elseBranch:Array<TypedStatement>, span:SourceSpan);
	TWhile(condition:TypedExpression, body:Array<TypedStatement>, span:SourceSpan);
	TDoWhile(body:Array<TypedStatement>, condition:TypedExpression, span:SourceSpan);
	/**
	 * A loop over `iterable`. Over an array, an iterator or a range it binds each item to `keyLocal`, and `valueLocal` is
	 * null. Over a map it walks the entries in place (ADR 0029), binding each key to `keyLocal` and each value to
	 * `valueLocal`, either of which is null when the loop does not bind it.
	 */
	TForIn(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, iterable:TypedExpression, body:Array<TypedStatement>,
		span:SourceSpan);
	TBreak(span:SourceSpan);
	TContinue(span:SourceSpan);
	TSwitch(expression:TypedExpression, cases:Array<TypedSwitchCase>, defaultBranch:Array<TypedStatement>,
		hasDefault:Bool, span:SourceSpan);
	TIncrement(local:TypedLocal, valueType:CompilerType, delta:Int, span:SourceSpan);
	TCapturedIncrement(name:String, valueType:CompilerType, delta:Int, span:SourceSpan);
	TExpression(expression:TypedExpression, span:SourceSpan);
}

/** Type-checked arm of a switch statement: its pattern and the statements it runs. */
/**
 * One case of a switch statement: an arm per pattern (`case A, B:`), sharing the guard, and the statements typed once. Every
 * pattern binds the same names to the same locals (docs/design/SWITCH_CASES.md).
 */
typedef TypedSwitchCase = {
	final arms:Array<TypedSwitchArm>;
	final statements:Array<TypedStatement>;
}

/**
 * The pattern side of a switch arm, shared by statement and expression switches: what the arm matches, what it binds and its
 * guard, with resolved enum bindings when applicable.
 */
typedef TypedSwitchArm = {
	final value:TypedExpression;

	/** The local the matched subject is bound to: `case name:` or the capture `case name = pattern:`. */
	final subjectBinding:Null<TypedLocal>;

	final arrayPattern:Null<TypedSwitchArrayPattern>;

	/** True when the arm matches every value: the wildcard `_`, or a bare name (which also sets `subjectBinding`). */
	final isCatchAll:Bool;

	final guard:Null<TypedExpression>;
	final enumName:Null<String>;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<TypedSwitchPredicate>;
	final span:SourceSpan;
}

/** Fixed-length array pattern used by a switch arm, including nested enum patterns. */
typedef TypedSwitchArrayPattern = {
	final elements:Array<TypedSwitchArrayElement>;
}

/** One typed element constraint or binding in a fixed-length array pattern. */
typedef TypedSwitchArrayElement = {
	final type:CompilerType;
	final value:Null<TypedExpression>;

	final subjectBinding:Null<TypedLocal>;
	final isCatchAll:Bool;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<TypedSwitchPredicate>;
}

/** Local binding introduced for one value an enum-constructor pattern reaches. */
typedef TypedSwitchBinding = {
	final local:TypedLocal;
	final type:CompilerType;

	/** How the matched constructor stores its payload field `index`, where `path` starts. */
	final fieldStorageType:CompilerType;

	final index:Int;

	/** The steps from payload field `index` to the bound value: none when the field itself is bound. */
	final path:Array<TypedSwitchStep>;
}

/**
 * One step from a value an enum pattern reaches to a part of it, as nested patterns write them in any order:
 * `Group([Circle({radius: 1})])` reaches the payload array, its first element, that element's payload object and its field.
 * Each step names the type of the value it reads from: the step before stores that value as its own `storageType`, which a
 * recursive generic enum erases (`Node(l:Tree<T>, ...)` keeps `l` as Dynamic), so lowering casts it back first.
 */
@:lifetime(typed)
enum TypedSwitchStep {
	/** Payload field `fieldIndex` of constructor `constructorIndex` of a value of the enum `enumType`. */
	EnumField(enumType:CompilerType, constructorIndex:Int, fieldIndex:Int, storageType:CompilerType);

	/** Field `name` of a value of the anonymous structure `objectType`. */
	ObjectField(objectType:CompilerType, name:String, storageType:CompilerType);

	/** Element `index` of a value of the array type `arrayType`, whose length an earlier predicate checked. */
	ArrayElement(arrayType:CompilerType, index:Int, storageType:CompilerType);
}

/**
 * A constraint on one value an enum-constructor pattern reaches: that it is constructor `nestedConstructorIndex`, an array
 * of `arrayLength` elements, or equal to the constant `value`.
 */
typedef TypedSwitchPredicate = {
	final value:Null<TypedExpression>;
	final arrayLength:Int;
	final type:CompilerType;

	/** How the matched constructor stores its payload field `index`, where `path` starts. */
	final fieldStorageType:CompilerType;

	final index:Int;

	/** The steps from payload field `index` to the constrained value: none when the field itself is constrained. */
	final path:Array<TypedSwitchStep>;

	final ?nestedConstructorIndex:Int;
}

/** Minimal typed information needed to prove constructor coverage across switch arms. */
typedef TypedSwitchCoverageCase = {
	final constructorIndex:Int;
	final subjectBinding:Null<TypedLocal>;
	final isCatchAll:Bool;
	final guarded:Bool;
	final predicates:Array<TypedSwitchPredicate>;
}

/** Resolved catch arm ready for IR exception lowering. */
typedef TypedCatch = {
	/** The local the arm binds the caught value to. */
	final local:TypedLocal;

	final type:CompilerType;
	final subject:TypedCatchSubject;
	final statements:Array<TypedStatement>;
	final span:SourceSpan;
}

/**
	The value a catch clause tests and binds, derived from the thrown value as Haxe's exception filter does on HashLink, where
	`throw` throws a value as it is and only the catch wraps or unwraps it.
 **/
@:lifetime(typed)
enum TypedCatchSubject {
	/** `catch (e:Dynamic)` binds the thrown value itself. */
	Thrown;

	/**
		A catch of `Exception` or a subclass tests and binds `Exception.caught(thrown)`: the thrown exception, or a
		`ValueException` wrapping any other value, so `catch (e:Exception)` catches `throw "x"`.
	 **/
	Caught;

	/**
		A catch of any other type tests and binds `Exception.caught(thrown).unwrap()`: the thrown value, or the value a
		thrown `haxe.ValueException` wraps, so `catch (e:String)` catches `throw new haxe.ValueException("x")`.
	 **/
	Unwrapped;
}

/** Resolved enum-constructor signature. */
typedef TypedEnumCase = {
	final name:String;
	final metadata:Array<compiler.syntax.Ast.AstMetadata>;
	final params:Array<CompilerType>;
	final span:SourceSpan;
}

/** Type-checked enum declaration. */
typedef TypedEnum = {
	final name:String;
	final ?specializationOrigin:String;
	final ?specializationArguments:Array<CompilerType>;
	final ?isRecursive:Bool;
	final ?equatable:Bool;
	final ?hashable:Bool;
	final metadata:Array<compiler.syntax.Ast.AstMetadata>;
	final cases:Array<TypedEnumCase>;
	final span:SourceSpan;
}

/** How a typed function relates to the function named by its `origin`. */
enum abstract FunctionOriginKind(String) {
	/** A copy of a generic function for particular type arguments; the origin is the generic function. */
	var Specialization = "specialization";

	/** A lambda; the origin is the function, or lambda, it is written in. */
	var Lambda = "lambda";

	/** A helper made on behalf of a function (an equality, wire codec or closure conversion adapter); the origin is that function. */
	var Helper = "helper";
}

/** The declared role of a typed function, independent of its generated linkage name. */
enum TypedFunctionRole {
	UserFunction;
	GenericFunction;
	LambdaFunction;
	IterationFunction;
	OtherFunction;

	/** A method's second entry, which fills the arguments a call leaves out with their defaults and calls it (`DefaultArguments`). */
	DefaultArgumentsFunction;

	/** A helper that serves `operation` for `subject`; IR generation lowers the subject to an IR type (see `IrFunctionKind.Provider`). */
	ProviderFunction(subject:CompilerType, operation:compiler.core.Provides.ProviderOperation);
}

/**
 * Fully typed function or method body.
 *
 * Cell maps record mutable storage decisions that IR generation must preserve
 * across closures and exception edges.
 */
/** A function's argument: the local the body reads it as, and its type. */
typedef TypedArgument = {
	final local:TypedLocal;
	final type:CompilerType;

	/** True when the callee's default-argument prologue replaces an incoming `null` with its default value. */
	final ?filledByCallee:Bool;
}

typedef TypedFunction = {
	final name:String;
	final role:TypedFunctionRole;

	/**
	 * The function this one is specialized from, written in, or made for. The two are typed, invalidated and kept together:
	 * when `origin` is typed again so is this function, and the module that owns `origin` owns it.
	 */
	final ?origin:String;

	/** Why `origin` is set. */
	final ?originKind:FunctionOriginKind;

	final ?typeArguments:Array<CompilerType>;
	final owner:Null<String>;

	/** Physical receiver owner for a specialized generic instance method. */
	final ?physicalOwner:String;

	final isStatic:Bool;
	final isConstructor:Bool;

	/** Declared `inline`. */
	final ?isInline:Bool;

	/** Declared `@:keep`: backends keep it even when nothing calls it. */
	final ?isKept:Bool;

	/** Declared `@:expose`: kept and exported to the host where the target has one. */
	final ?isExposed:Bool;

	/** True when the function was typed under enforced `@:nullSafety(Strict)` (ADR 0041). */
	final ?isNullSafe:Bool;

	/** Declared `@:noGc` with a body the rules hold for: its optimized IR is audited (`IrNoGcAudit`). */
	final ?isNoGc:Bool;

	final arguments:Array<TypedArgument>;
	final result:CompilerType;

	/**
	 * The function's dispatch entry, when it has one (`DefaultArguments`): its method slot and its values hold that entry.
	 * Set on every copy of a method, typed or a signature only, so the slot does not depend on the entry being typed again.
	 */
	final ?dispatchEntry:String;

	/** Compact columnar representation of the function body (null for signatures/headers or after `releaseBody`). */
	var ?body:Null<TypedBody>;

	/** The locals the function keeps in a cell, with the cell's class. */
	final cells:Map<TypedLocal, String>;

	/** The captures, by environment field, that the function's environment holds in a cell, with the cell's class. */
	final cellCaptures:Map<String, String>;
	final span:SourceSpan;

	/** Warnings from typing the body, kept with it so a body an incremental compile reuses keeps them. */
	final ?warnings:Array<compiler.core.Diagnostic>;

	/**
	 * What the body reached, once a build let go of the body (`FrontendCompilation.releaseTypedBodies`): set, the function is a unit whose IR is
	 * the database's (`ir-generation`, by its name), and the sweep of unreached bodies follows these in place of the body.
	 */
	var ?releasedReaches:TypedReaches;
}

/**
 * What a typed function's body reaches (`ReachedBodies.reachesOf`): the names it notes, then the classes it creates, kept on the
 * function once its body is let go (`TypedFunction.releasedReaches`).
 */
@:allow(compiler.modules.ModuleRecordWriter)
@:allow(compiler.modules.ModuleRecordReader)
class TypedReaches {
	final values:Array<String>;
	final createdStart:Int;

	/** What a function that reaches nothing reaches, shared. */
	@:processWide("an empty record, only ever read")
	static final NONE = new TypedReaches([], 0);

	/** The names in `values`, those created from `createdStart` on. */
	public static function of(values:Array<String>, createdStart:Int):TypedReaches
		return values.length == 0 ? NONE : new TypedReaches(values, createdStart);

	function new(values:Array<String>, createdStart:Int) {
		this.values = values;
		this.createdStart = createdStart;
	}

	public static function ofFunction(fn:TypedFunction):TypedReaches {
		var body = fn.body;
		if (body == null)
			return NONE;
		var noted:Map<String, Bool> = [], created:Map<String, Bool> = [];
		body.reaches(name -> noted.set(name, true), name -> created.set(name, true));
		var values = [for (name in noted.keys()) name], createdStart = values.length;
		for (name in created.keys())
			values.push(name);
		// The body is lowered by now, so nearly all of these are symbols.
		return of([for (name in values) compiler.core.Symbol.SymbolTable.shared(name)], createdStart);
	}

	public function follow(note:(String) -> Void, create:(String) -> Void):Void {
		for (index in 0...createdStart)
			note(values[index]);
		for (index in createdStart...values.length)
			create(values[index]);
	}
}

/** Access typed bodies and field initializers across their in-memory and stored representations. */
class TypedAstTools {
	/** An initializer can exist even when its expression was omitted from a restored header. */
	public static inline function hasInitializer(field:TypedField):Bool
		return field.initializer != null || field.hasStoredInitializer == true;

	/** The stored build had an initializer but the expression is unavailable for lowering. */
	public static inline function hasStrippedInitializer(field:TypedField):Bool
		return field.initializer == null && field.hasStoredInitializer == true;

	/** Runs `run` on `fn.body` when present. */
	public static function withBody(fn:TypedFunction, run:(TypedBody) -> Void):Void {
		var body = fn.body;
		if (body != null)
			run(body);
	}

	public static function releaseBody(fn:TypedFunction):Void {
		var body = fn.body;
		if (body != null) {
			body.release();
			fn.body = null;
		}
	}
}

/** Class field after annotation inference and initializer type checking. */
typedef TypedField = {
	final name:String;
	final metadata:Array<compiler.syntax.Ast.AstMetadata>;
	final type:CompilerType;
	final initializer:Null<TypedBody>;

	/** Evaluated constant retained for compile-time inline-field substitution. */
	final inlineValue:Null<TypedExpression>;

	final ?isDynamicMethod:Bool;

	final readAccess:Null<compiler.syntax.Ast.AstFieldAccess>;
	final writeAccess:Null<compiler.syntax.Ast.AstFieldAccess>;
	final isStatic:Bool;
	final isInline:Bool;
	final isFinal:Bool;
	final span:SourceSpan;

	/**
	 * Whether `@:nullSafety(Off)` turns the checker off for the field, so a strict class does not promise it is never null. Read
	 * from the declaration when the field is typed: `metadata` keeps only names once a one-shot build releases declaration
	 * expressions (`BuildRetentionPolicy.releaseExpressionsAfterTyping`).
	 */
	final nullSafetyOff:Bool;

	/** Warnings from typing the initializer, kept as a function body's are. */
	final ?warnings:Array<compiler.core.Diagnostic>;

	/** True on a restored source class header when this field had a static initializer in the stored build (body lives in `ir-generation`). */
	final ?hasStoredInitializer:Bool;
}

/** Class declaration with resolved field, method, and inheritance contracts. */
typedef TypedClass = {
	final name:String;

	/** Type parameter names on the source generic declaration. */
	final ?genericParameters:Array<String>;

	/** Source declaration and representation arguments for a specialized generic owner. */
	final ?specializationOrigin:String;

	final ?specializationArguments:Array<CompilerType>;
	final isValue:Bool;
	final isFlat:Bool;
	final isPortable:Bool;

	/** C-layout record with no HashLink object or value-structure representation. */
	final isNativeValue:Bool;

	/** Whether this class is checked under strict null safety without `warn` downgrade (ADR 0041). */
	final ?isNullSafe:Bool;

	/** Portable and selected-target layouts retained for compile-time layout queries. */
	final nativeLayouts:std.collections.ReadonlyArray<TypedNativeLayout>;

	final base:Null<String>;

	/** What its own type arguments, which it holds erased, say of its fields; absent when they say nothing. */
	final ?erasedStorage:TypedErasedStorage;

	final interfaces:Array<String>;
	final fields:Array<TypedField>;
	final methods:Array<TypedFunction>;
	final span:SourceSpan;
}

/**
 * What the layout of a class does not say of its array fields: a class holds a type parameter as a `Dynamic`, so an `Array<T>` field
 * is an array of any elements there, whatever `T` is of an instance. Types are in terms of the class's type parameters.
 */
typedef TypedErasedStorage = {
	final parameters:Array<String>;

	/** The fields holding arrays of a type parameter, with their declared element types. */
	final arrays:Array<{field:String, element:CompilerType}>;

	/** The type arguments of the class it extends, for the fields it inherits. */
	final baseArguments:Array<CompilerType>;
}

/** Computed layout for one portable target ABI. */
typedef TypedNativeLayout = {
	final target:String;
	final size:Int;
	final alignment:Int;
	final fields:Array<TypedNativeFieldLayout>;
}

/** Byte placement of one field in a native record. */
typedef TypedNativeFieldLayout = {
	final name:String;
	final offset:Int;
	final size:Int;
	final alignment:Int;
}

/** Resolved callable contract required by an interface. */
typedef TypedInterfaceMethod = {
	final name:String;
	final arguments:Array<CompilerType>;
	final result:CompilerType;
}

/** Interface declaration after base and method signature resolution. */
typedef TypedInterface = {
	final name:String;
	final bases:Array<String>;
	final methods:Array<TypedInterfaceMethod>;
}

/** Reason a local is represented by a shared generated cell. */
enum CellStorageKind {
	MutableCapture;
	ExceptionEdge;
}

/** Storage location read while constructing a closure environment. */
enum TypedCaptureSource {
	CaptureLocal(local:TypedLocal);
	CaptureReceiver;
	CaptureCellLocal(local:TypedLocal, cellClass:String);
	CaptureEnvironmentField(name:String);
	CaptureCellEnvironmentField(name:String, cellClass:String);
	CaptureExpression(expression:TypedExpression);

	/** No location: the closure alone uses the field, which begins as zero (`AsyncFrame`). */
	CaptureUnset;
}

/** Stored fields to copy for a value class, with the layout of nested mutable value classes that need copying too. */
typedef ValueCopyLayout = {
	final name:String;
	final fields:Array<{name:String, type:CompilerType, nested:Null<ValueCopyLayout>}>;
}

/** A closure capture tied to its resolved lexical binding and storage source. */
typedef TypedCapture = {
	final field:String;

	/**
	 * The variable captured: the local of the binding it captures, which the lambda's capture of it shares. A capture of a
	 * value the closure computes, which no binding holds, has a local of its own.
	 */
	final local:TypedLocal;

	final type:CompilerType;
	final storageType:CompilerType;
	final source:TypedCaptureSource;
}

/** Semantic storage required to preserve a binding across an exceptional edge or closure. */
typedef TypedStorageRequirement = {
	final name:String;
	final valueType:CompilerType;
	final kind:CellStorageKind;
}

/** Semantic captures shared by one generated lambda body. */
typedef TypedEnvironmentRequirement = {
	final name:String;
	final captures:Array<TypedCapture>;

	/** The class the environment extends, whose `step` the closure's function is, where it is that of an `async` body. */
	final ?task:TypedTaskEnvironment;
}

/** The task that the environment of an `async` body's step is (`std.async.AsyncTask`). */
typedef TypedTaskEnvironment = {
	final type:CompilerType;
	final step:String;
}

/** Closure and exceptional-edge requirements consumed by lowering. */
typedef TypedClosurePlan = {
	final storage:Array<TypedStorageRequirement>;
	final environments:Array<TypedEnvironmentRequirement>;
}

/** Named backend representation of a structural anonymous type. */
typedef TypedAnonymous = {
	final name:String;
	final fields:Array<compiler.types.Type.AnonymousField>;
}

/** Complete semantic module consumed by IR generation. */
typedef TypedProgram = {
	final nativeAbiTarget:String;

	/** Semantic generic instances mapped to their physical specialized owners. */
	final genericOwnerAliases:Map<String, String>;

	final nativeTypeDescriptors:Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData>;
	final enums:Array<TypedEnum>;
	final interfaces:Array<TypedInterface>;
	final classes:Array<TypedClass>;
	final functions:Array<TypedFunction>;
	final closurePlan:TypedClosurePlan;
	final anonymousTypes:Array<TypedAnonymous>;

	/** Structure shapes opened by conversions from Dynamic or another type (ADR 0040). */
	@:optional final openStructures:Null<Map<String, Bool>>;

	final natives:Array<TypedNative>;

	/** The locals of the bodies this compile typed whose type nothing fixed, so it settled to Dynamic, as in Haxe. */
	final unboundLocals:Array<UnboundLocal>;

	/** The `throw`s of the bodies this compile typed whose value is not statically an `Exception`. */
	final nonExceptionThrows:Array<NonExceptionThrow>;

	/**
	 * The lambdas of the bodies this compile typed whose block ends in an expression (`LambdaTrailingValue`), when
	 * `CompileOptions.lambdaTrailingValues` asks for them; empty otherwise.
	 */
	final lambdaTrailingValues:Array<LambdaTrailingValue>;

	/** In-place field mutations on anonymous structural types (`TypedProgram.typedefMutations`). */
	final typedefMutations:Array<TypedefMutation>;

	/** Discarded `std.Result` values in statement or contextual-void position (`TypedProgram.discardedResults`). */
	final discardedResults:Array<DiscardedResult>;

	/** Local `std.Disposable` values created fresh and neither disposed nor escaped (`TypedProgram.unclosedDisposables`). */
	final unclosedDisposables:Array<UnclosedDisposable>;

	/** `std.thread.Mutex.acquire()` calls without a matching `.release()` in the same body (`TypedProgram.mutexDeferReleases`). */
	final mutexDeferReleases:Array<MutexDeferRelease>;
}

/**
 * A local whose type, or part of it, nothing fixed (`var x;` never assigned, `var list = []` never used with a type), so it settled
 * to Dynamic (`BodyTyper.settleFrame`). Haxe gives no warning, and neither does the compiler: `haxeon lint --only unbound-local`
 * names them.
 */
typedef UnboundLocal = {
	final name:String;

	/** The local's declaration. */
	final span:SourceSpan;

	/** What settled: `the type of local "x"`, `the element type of this empty array`. */
	final what:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A `throw` whose value's static type is not `Exception` or a subclass of it (a String, Dynamic, an enum), so a catch of
 * `Exception` sees it wrapped in a `ValueException`. Haxe accepts it, and so does the compiler: `haxeon lint --only
 * throw-non-exception` names them, for code that keeps to throwing exceptions.
 */
typedef NonExceptionThrow = {
	/** The `throw`. */
	final span:SourceSpan;

	/** The thrown value's static type, as a diagnostic writes it. */
	final thrown:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A lambda whose block ends in an expression, typed once: an arrow's block returns that value, where a `function` lambda's drops
 * it. The two forms agree when the lambda's type returns Void, which drops it either way, or when the value is itself Void.
 * `haxeon lint --fix` writes a `function` lambda as an arrow on this evidence (FunctionLambdas), when every typing of it agrees.
 */
typedef LambdaTrailingValue = {
	/** The lambda, from its `function` or its parameters. */
	final span:SourceSpan;

	/** Whether the arrow form means the same in this typing: its type returns Void, or the last expression is Void. */
	final arrowAgrees:Bool;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A use of String's integer positions and sizes (`length`, `charCodeAt`, `charAt`, `substr`, `substring`, integer `indexOf` and
 * `lastIndexOf`, `StringBuf.addSub`), which ADR 0012 moves to the compatibility package: once a lint named
 * them (`compiler.types.analysis.IntegerTextUses`, which now finds none).
 */
typedef IntegerTextUse = {
	final span:SourceSpan;

	/** The operation, as the lint names it: `length`, `indexOf`, `substr/substring`. */
	final operation:String;

	/** The function or checked body it is written in (`LintFact`). */
	final unit:String;
}

/**
 * An in-place field mutation (`x.field = ...`, `x.field += ...`, `x.field++`, `--x.field`) on an anonymous structural type
 * (`TAnonymous`), which emits structural field dispatch (`$structure:set` / `__reflect_set_field*`) on HashLink.
 * `haxeon lint --only no-typedef-mutation` reports these so callers can convert the `typedef` to a `class` or `struct`,
 * or return a new value instead of mutating in place.
 */
typedef TypedefMutation = {
	/** The assignment or increment expression/statement. */
	final span:SourceSpan;

	/** The anonymous structural type name (`TAnonymous.name`). */
	final typeName:String;

	/** The mutated field name. */
	final field:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A `std.Result` (or `Null<std.Result>`) value discarded in statement position or as a contextual-void lambda body.
 * `haxeon lint --only discarded-result` reports these so callers handle the result or discard it explicitly with `_ = value;`.
 */
typedef DiscardedResult = {
	/** The discarded expression statement or lambda expression. */
	final span:SourceSpan;

	/** The result type as formatted for diagnostics. */
	final typeName:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A local initialized from a freshly constructed/owned `std.Disposable` value that is never disposed (`dispose()` / `close()`)
 * and never escapes (returned, stored, passed as an argument, aliased, thrown, or captured).
 * `haxeon lint --only unclosed-disposable` reports these so callers add `defer x.dispose();` or transfer ownership.
 */
typedef UnclosedDisposable = {
	/** The local variable declaration statement. */
	final span:SourceSpan;

	/** The local's source name. */
	final name:String;

	/** The disposable type name as formatted for diagnostics. */
	final typeName:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * A zero-argument `<receiver>.acquire()` call on a `std.thread.Mutex` instance with no matching `<receiver>.release()`
 * in the same function or lambda body (including inside `defer`).
 * `haxeon lint --only mutex-defer-release` reports these so callers add `defer <receiver>.release();`.
 */
typedef MutexDeferRelease = {
	/** The `.acquire()` call expression. */
	final span:SourceSpan;

	/** The receiver path as displayed in diagnostics. */
	final receiver:String;

	/** The body that recorded it (`LintFact`). */
	final unit:String;
}

/**
 * What a typed body tells lint, kept with the unit that recorded it (`ModuleUnit.lintFacts`): a build that keeps a session keeps
 * each unit's with its module, so an analysis reports those of the units it did not type again as a fresh one would
 * (`AnalysisResult.unboundLocals`).
 */
enum LintFact {
	Unbound(local:UnboundLocal);
	NonExceptionThrown(thrown:NonExceptionThrow);
	TrailingValue(lambda:LambdaTrailingValue);
	IntegerText(use:IntegerTextUse);
	TypedefMutated(mutation:TypedefMutation);
	ResultDiscarded(result:DiscardedResult);
	DisposableUnclosed(disposable:UnclosedDisposable);
	MutexWithoutDefer(release:MutexDeferRelease);
}

/** A source-declared target function with no generated body. */
typedef TypedNative = {
	final name:String;
	final library:String;
	final symbol:String;
	final arguments:Array<CompilerType>;
	final result:CompilerType;
	final convention:NativeConvention;
}

enum NativeConvention {
	HashLinkNative;
	/** A C function, called by the ABI signature; `blocking` unless it is declared `@:nonBlocking`. */
	CNative(signature:String, blocking:Bool);
}
