package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.semantic.GeneratedNames;
import compiler.semantic.ImplicitConstructors;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.ParameterOperation;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedBody;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.TypingSession;

/**
 * The functions declared `@:noGc` (docs/design/NO_GC_ISLANDS.md): each is checked to allocate nothing on the collector's heap,
 * and to call only functions that are declared so too. The mark goes on a function, a method or a constructor, or on a class, a
 * struct, an abstract or an interface for all of its methods.
 *
 * What a call needs to know of its callee is the mark, which is part of the callee's signature and its type's header, so a body is
 * checked by itself and again when a mark it read changes. A function without the mark is asked only for its metadata.
 */
class NoGcIslands {
	/** The metadata name, as `@:noGc` is parsed. */
	public static inline final METADATA = "noGc";

	/**
	 * The runtime operations the typer calls by name that allocate nothing, as their C, JIT and Wasm definitions have it. Any
	 * other operation of the runtime's is rejected.
	 */
	static final OPERATIONS:Map<String, Bool> = [
		"__bytes_length" => true,
		"__bytes_get" => true,
		"__bytes_get_i32" => true,
		"__bytes_get_float" => true,
		"__bytes_get_double" => true,
		"__bytes_try_set" => true,
		"__bytes_try_set_i32" => true,
		"__bytes_try_set_float" => true,
		"__bytes_try_set_double" => true,
		"__bytes_try_blit" => true,
		"__bytes_compare" => true,
		"__math_ceil" => true,
		"__math_floor" => true,
		"__math_fmod" => true,
		"__math_sqrt" => true,
		"__std_int_f64" => true,
		"$value.place" => true,
		"$rawptr.isNull" => true,
		"$rawptr.offset" => true,
		"$rawptr.byteOffset" => true,
		"$rawptr.frameBytes" => true,
		"$rawptr.load" => true,
		"$rawptr.store" => true,
		"$rawptr.load.flat" => true,
		"$rawptr.store.flat" => true,
		"$rawptr.ref.flat" => true
	];

	final session:TypingSession;

	public function new(session:TypingSession)
		this.session = session;

	public static function has(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == METADATA)
					return true;
		return false;
	}

	/** Whether `fn`, of the type `owner` when it is a method, is declared `@:noGc`, itself or by its type. */
	public function isIsland(fn:AstFunction, owner:Null<String>):Bool
		return has(fn.metadata) || (owner != null && ownerMarked(owner));

	function ownerMarked(owner:String):Bool {
		var classDecl = session.classDecls.header(owner);
		if (classDecl != null)
			return has(classDecl.metadata);
		var abstractDecl = session.declarations.abstracts.header(owner);
		if (abstractDecl != null)
			return has(abstractDecl.metadata);
		var interfaceDecl = session.interfaceDecls.header(owner);
		return interfaceDecl != null && has(interfaceDecl.documentationMetadata);
	}

	/** Whether a call of `name`, as a typed body names it, allocates nothing. */
	function callable(name:String):Bool {
		if (OPERATIONS.exists(name))
			return true;
		var origin = GeneratedNames.specializationOrigin(name),
			fn:Null<AstFunction> = session.signatures.get(origin);
		if (fn == null)
			return false;
		var dot = origin.lastIndexOf(".");
		return isIsland(fn, dot < 0 ? null : origin.substr(0, dot)) || isMemberwise(fn);
	}

	/**
	 * A struct's generated constructor only sets its fields to its arguments, or to the fields' initializers: with nothing but
	 * literals for those it allocates nothing, so the struct needs no mark.
	 */
	static function isMemberwise(fn:AstFunction):Bool {
		var generated = false;
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == ImplicitConstructors.MEMBERWISE)
					generated = true;
		if (generated)
			for (argument in fn.arguments)
				if (argument.defaultValue != null && !isLiteral(argument.defaultValue))
					return false;
		return generated;
	}

	static function isLiteral(value:AstExpression):Bool
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				StringLiteral(_, _),
				BoolLiteral(_, _), NullLiteral(_): true;
			case Negate(inner, _): isLiteral(inner);
			default: false;
		};

	/**
	 * Fails (`E1038`) where `fn`, if it is an island, could allocate on the collector's heap or calls what is not one. `body` is the
	 * typed body of `fn` or of one of its specializations: a generic function is checked with its type parameters as themselves, for
	 * an error at its declaration, and for each specialization, which says how its values are held.
	 *
	 * A `@:noReturn` function's body is not checked: it is how an island fails, and whatever it allocates, the island has ended.
	 */
	public function check(fn:AstFunction, owner:Null<String>, body:Null<TypedBody>, arguments:Array<TypedArgument>,
			result:CompilerType):Void {
		if (!isIsland(fn, owner) || fn.isAbstract == true || NoReturnDeclarations.has(fn))
			return;
		var walk = new NoGcWalk(this, owner == null ? fn.name : '$owner.${fn.name}');
		if (fn.isAsync == true)
			walk.fail("is `async`, whose state is kept on the heap", fn.span);
		for (argument in arguments)
			walk.declares(argument.local, argument.type);
		if (body != null)
			walk.run(body);
	}

	/** Fails as `check` does for the initializer of an instance field, which the constructor of `owner` runs, if that is an island. */
	public function checkInitializer(owner:AstClass, field:String, initializer:TypedBody):Void {
		var island = has(owner.metadata);
		for (method in owner.methods)
			if (method.name == "new" && has(method.metadata))
				island = true;
		if (island)
			new NoGcWalk(this, '${owner.name}.$field').run(initializer);
	}

	/**
	 * `Null<S>` for a scalar or a struct. Locals, arguments, results and fields hold one as a flag and a value, on no heap; the
	 * places the walk names with `inBox` hold it boxed (ADR 0023).
	 */
	public function boxes(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TNullable(element):
				switch TypeRelations.abstractRepresentation(Monomorphs.follow(element)) {
					case TInt, TInt64, TFloat, TBool, TNativeScalar(_), TQuantity(_), TTypeParameter(_, _): true;
					case held: session.relations.isValueClass(held);
				}
			default: false;
		};

	/** Whether a value of `type` is a struct, or an abstract of one. */
	public function isStruct(type:CompilerType):Bool
		return session.relations.isValueClass(TypeRelations.abstractRepresentation(Monomorphs.follow(type)));

	/**
	 * The field that makes `type`, a struct or `Null` of one, hold a `Null<Struct>`, in itself or in a struct it holds, or null when
	 * none does. Measured: the optimizer splits a `Null<Struct>`, but keeps in a box a struct with another inside it that is made or
	 * stored whole.
	 */
	public function optionalField(type:CompilerType):Null<String> {
		var held = Monomorphs.follow(type);
		held = TypeRelations.abstractRepresentation(switch held {
			case TNullable(element): Monomorphs.follow(element);
			default: held;
		});
		if (!session.relations.isValueClass(held))
			return null;
		for (entry in DiffIntrinsics.conformanceFields(session, held)) {
			var fieldType = Monomorphs.follow(entry.type);
			if (session.relations.isNullableValueClass(fieldType))
				return entry.field.name;
			var nested = optionalField(fieldType);
			if (nested != null)
				return '${entry.field.name}.$nested';
		}
		return null;
	}

	/** Whether the struct's method `name` writes a field of its receiver, itself or through a method it calls. */
	public inline function changesReceiver(name:String):Bool
		return !session.isReadOnlyReceiver(name);

	/** Whether `name` is a native function, which takes and returns a nullable value in its box. */
	public function isNative(name:String):Bool {
		var fn = session.signatures.get(GeneratedNames.specializationOrigin(name));
		return fn != null && fn.isExtern == true;
	}

	/** `callable`, for the walk. */
	public inline function mayCall(name:String):Bool
		return callable(name);

	/**
	 * The first method that overrides or implements a `@:noGc` method without being declared so itself, as the method and the
	 * base's key: a call through the base must allocate nothing whatever it reaches.
	 */
	public static function undeclaredOverride(classes:Map<String, AstClass>,
			interfaces:Map<String, AstInterface>):Null<{
				method:AstFunction,
				base:String
			}>
		return NoReturnDeclarations.undeclaredOverrideOf(classes, interfaces,
			(metadata, method) -> has(method.metadata) || has(metadata));
}

/** The walk of one island's body (`NoGcIslands.check`). */
private class NoGcWalk {
	final islands:NoGcIslands;

	/** The function, as an error names it. */
	final name:String;

	/** How many loops the walk is in. */
	var loops = 0;

	/** The locals and arguments declared as `Null` of a struct, by name: where one is known not to be null it is read as the struct. */
	final nullable:Map<String, Bool> = [];

	public function new(islands:NoGcIslands, name:String) {
		this.islands = islands;
		this.name = name;
	}

	/** Notes the declared `type` of `local` (`nullable`). */
	public function declares(local:TypedLocal, type:CompilerType):Void
		if (boxed(type) && holdsStruct(type))
			nullable.set(local.text, true);

	public function run(body:TypedBody):Void
		block(body.decode());

	public function fail(how:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.NO_GC_ALLOCATION, '"$name" is @:noGc but $how', span));

	public inline function boxed(type:CompilerType):Bool
		return islands.boxes(type);

	function block(items:Array<TypedStatement>):Void
		for (item in items)
			statement(item);

	function loop(work:() -> Void):Void {
		loops++;
		work();
		loops--;
	}

	function statement(item:TypedStatement):Void
		switch item {
			case TThrow(_, span):
				fail("throws, which allocates the exception: call a `@:noReturn @:noGc` function, or return a code",
					span);
			case TTry(_, _, span):
				fail("has a `try`, which allocates where it is entered: catch in the caller", span);
			case TMapAssign(_, _, _, span):
				fail("writes a map, which may grow", span);
			case TDeclare(local, type, _):
				declares(local, type);
			case TAssign(_, value, span) if (loops > 0 && islands.isStruct(value.type)):
				// Measured: the value a local has from one round to the next is a box where the optimizer cannot split it.
				fail('assigns a whole ${SemanticSignature.display(value.type)} to a local in a loop, which may box it:'
					+ " assign its fields, or declare a new local", span);
			case TStaticFieldAssign(owner, field, value, span) if (islands.isStruct(value.type)):
				// Measured: a static field holds its struct in a box, which a whole assignment makes anew.
				fail('assigns a whole ${SemanticSignature.display(value.type)} to static field "$owner.$field", which boxes it:'
					+ " assign its fields", span);
			case TStaticFieldAssign(owner, field, value, span) if (boxed(value.type)):
				inBox(value.type, 'static field "$owner.$field"', span);
			case TIndexAssign(_, _, value, span) if (boxed(value.type)):
				inBox(value.type, "an array's element", span);
			case TAssign(_, value, span), TFieldAssign(_, _, value, span), TIndexAssign(_, _, value, span)
				if (islands.optionalField(value.type) != null):
				nestedOptional("stores", value.type, span);
			case TFieldAssign(object, _, value, span) if (islands.isStruct(object.type)
				&& islands.optionalField(object.type) != null && boxed(value.type)):
				nestedOptional("changes", object.type, span);
			case TSwitch(_, cases, _, _, _):
				for (switchCase in cases)
					payloads(switchCase.arms);
				TypedChildren.ofStatement(item, expression, block);
			case TWhile(condition, body, _):
				loop(() -> {
					expression(condition);
					block(body);
				});
			case TDoWhile(body, condition, _):
				loop(() -> {
					block(body);
					expression(condition);
				});
			case TForIn(_, _, iterable, body, _):
				switch iterable.expression {
					case TRange(start, end):
						expression(start);
						expression(end);
					default:
						if (!Monomorphs.follow(iterable.type).match(TArray(_)))
							fail('iterates over ${SemanticSignature.display(iterable.type)}, which makes an iterator',
								iterable.span);
						expression(iterable);
				}
				loop(() -> block(body));
			case TVar(local, value, _):
				declares(local, value.type);
				expression(value);
			default:
				TypedChildren.ofStatement(item, expression, block);
		}

	function expressions(values:Array<TypedExpression>):Void
		for (value in values)
			expression(value);

	function expression(value:TypedExpression):Void {
		if (boxed(value.type))
			switch value.expression {
				case TIndex(_, _), TPostfixIndex(_, _, _): inBox(value.type, "an array's element", value.span);
				case TStaticField(owner, field): inBox(value.type, 'static field "$owner.$field"', value.span);
				case TEnumField(_, _, _): inBox(value.type, "an enum value's payload", value.span);
				default:
			}
		// Every kind is listed or rejected: a new one is rejected until it is known to allocate nothing.
		switch value.expression {
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TBoolLiteral(_),
				TNullLiteral, TUnreachable, TVoidLiteral, TLocal(_), TStaticField(_, _),
				TBreakExpression, TContinueExpression, TPostfixLocal(_, _), TPostfixStaticField(_, _, _),
				// Data of the program's image, for the runtime's tables.
				TRuntimeDataAddress(_):
			case TEnumIndex(_), TEnumField(_, _, _), TNullableWrap(_), TCopy(_, _), TIntToFloat(_), TIntToInt64(_),
				TFloatToInt(_), TNoReturn(_), TSub(_, _), TMul(_, _), TDiv(_, _), TMod(_, _), TBitAnd(_, _),
				TBitXor(_, _), TBitOr(_, _), TShiftLeft(_, _), TShiftRight(_, _), TUnsignedShiftRight(_, _),
				TNegate(_), TNot(_), TLess(_, _), TLessEqual(_, _), TEqual(_, _), TAnd(_, _), TOr(_, _),
				TConditional(_, _, _), TBlockExpression(_, _), TTuple(_),
				TArrayLength(_), TStringLength(_), TPostfixIndex(_, _, _):
				children(value);
			case TSwitchExpression(_, cases, _):
				for (switchCase in cases)
					payloads(switchCase.arms);
				children(value);
			case TAdd(_, _):
				if (Monomorphs.follow(value.type).match(TString))
					fail("concatenates strings", value.span);
				children(value);
			case TIndex(array, _):
				if (!Monomorphs.follow(array.type).match(TArray(_)))
					fail('indexes ${SemanticSignature.display(array.type)}, which is no array', value.span);
				children(value);
			case TField(object, field), TPostfixField(object, field, _):
				if (dynamicType(object.type))
					fail('reads field "$field" of ${SemanticSignature.display(object.type)}, which may box it: use a class or a struct',
						value.span);
				children(value);
			case TCast(inner), TAbiCast(inner), TParameterConversion(inner, _):
				if (dynamicType(inner.type) != dynamicType(value.type))
					fail('converts ${SemanticSignature.display(inner.type)} to ${SemanticSignature.display(value.type)}, which may box it',
						value.span);
				children(value);
			case TToDynamic(inner), TToInterface(inner, _), TEnumDynamicBox(inner, _), TEnumDynamicView(inner, _):
				fail('converts ${SemanticSignature.display(inner.type)} to ${SemanticSignature.display(value.type)}, which boxes it',
					value.span);
			case TNew(typeName, arguments, hasConstructor):
				if (!islands.isStruct(value.type))
					fail('creates a ${SemanticSignature.display(value.type)}, an object', value.span);
				nestedOptional("makes", value.type, value.span);
				if (hasConstructor && !islands.mayCall(typeName + ".new"))
					notIsland(typeName + ".new", value.span);
				expressions(arguments);
			case TCall(called, arguments), TCNativeCall(called, arguments):
				if (!islands.mayCall(called))
					notIsland(called, value.span);
				if (islands.isNative(called))
					for (passed in arguments.concat([value]))
						if (boxed(passed.type))
							fail('passes or takes ${SemanticSignature.display(passed.type)} from "$called", a native function, which boxes it',
								passed.span);
				expressions(arguments);
			case TMethodCall(object, called, arguments):
				if (!islands.mayCall(called))
					notIsland(called, value.span);
				elementCall(object, arguments, value);
				if (islands.changesReceiver(called) && isNarrowed(object))
					fail('calls "$called", which may change its receiver, on a nullable struct, which may box it:'
						+ " copy it to a local of the struct's own type first", value.span);
				expression(object);
				expressions(arguments);
			case TSuperCall(owner, arguments):
				if (!islands.mayCall(owner + ".new"))
					notIsland(owner + ".new", value.span);
				expressions(arguments);
			case TParameterOperation(operation, arguments):
				parameterOperation(operation, value.span);
				expressions(arguments);
			case TThrowExpression(_):
				fail("throws, which allocates the exception: call a `@:noReturn @:noGc` function, or return a code",
					value.span);
			case TEnumConstruct(_, _, _):
				fail('constructs a ${SemanticSignature.display(value.type)} with a payload, an object', value.span);
			case TEnumLiteral(_, _):
				// Measured: the program's first use of a case makes the object every later use shares.
				fail('uses a case of ${SemanticSignature.display(value.type)} as a value, an object its first use makes:'
					+ " take it as an argument, or use an `enum abstract`", value.span);
			case TLambda(_, _, _):
				fail("makes a closure", value.span);
			case TFunctionRef(_), TMethodRef(_, _, _):
				fail("uses a function as a value, a closure", value.span);
			case TClosureCall(_, _):
				fail("calls a function value, which may be of a function that is not @:noGc", value.span);
			case TArrayLiteral(_), TNewArray(_, _), TArrayComprehension(_, _, _, _, _, _):
				fail("creates an array", value.span);
			case TMapLiteral(_), TNewMap(_, _), TMapComprehension(_, _, _, _, _, _):
				fail("creates a map", value.span);
			case TObjectLiteral(_, _, _):
				fail("creates a structure", value.span);
			case TArrayPush(_, _), TArrayUnshift(_, _):
				fail("adds to an array, which may grow", value.span);
			case TStringCharAt(_, _), TStringFromCharCode(_), TStringSubstring(_, _, _):
				fail("makes a string", value.span);
			case TCollectionCall(_, operation, _):
				fail('calls "$operation" of a collection, which may allocate', value.span);
			case TRange(_, _):
				fail("makes a range outside a `for`", value.span);
			case TMapGet(_, _):
				fail("reads a map, whose key or value may be boxed", value.span);
			case TArrayPop(_), TArraySort(_, _):
				fail("calls an array operation that may allocate", value.span);
			case TStringIndexOf(_, _), TStringCharCodeAt(_, _):
				fail("calls a string operation that may allocate", value.span);
			case TTypeTest(_, _, _):
				fail("tests a value's type, which boxes it", value.span);
			case TCaptured(_), TPostfixCaptured(_, _), TClassRef(_):
				fail("uses an operation not known to allocate nothing", value.span);
		}
	}

	/** Fails for a `Null<S>` a pattern binds from an enum value's payload (`inBox`). */
	function payloads(arms:Array<TypedSwitchArm>):Void
		for (arm in arms)
			for (binding in arm.bindings)
				if (boxed(binding.type))
					inBox(binding.type, "an enum value's payload", arm.span);

	/** Fails for a `Null<S>` read from or written to `place`, which holds the box: a write makes one, and so may a use of a read. */
	function inBox(type:CompilerType, place:String, span:SourceSpan):Void
		fail('holds ${SemanticSignature.display(type)} in $place, which boxes it: keep it in a local or a field', span);

	/** Fails when `type` is a struct that holds a `Null<Struct>` (`NoGcIslands.optionalField`), which `how` says the island does. */
	function nestedOptional(how:String, type:CompilerType, span:SourceSpan):Void {
		var field = islands.optionalField(type);
		if (field != null)
			fail('$how a ${SemanticSignature.display(type)}, whose field "$field" is a nullable struct, which may box it:'
				+ " pass the parts as arguments", span);
	}

	function children(value:TypedExpression):Void
		TypedChildren.ofExpression(value.expression, expression, block);

	function notIsland(called:String, span:SourceSpan):Void {
		var origin = GeneratedNames.specializationOrigin(called);
		if (StringTools.startsWith(origin, "$") || StringTools.startsWith(origin, "__"))
			fail('uses an operation that may allocate ("$origin")', span);
		fail('calls "$origin", which is not @:noGc', span);
	}

	/** Measured: a struct's method called on an array's element works on a box of it when a struct is passed or returned too. */
	function elementCall(object:TypedExpression, arguments:Array<TypedExpression>, call:TypedExpression):Void {
		if (!islands.isStruct(object.type) || !isElement(object))
			return;
		var passes = holdsStruct(call.type);
		for (argument in arguments)
			if (holdsStruct(argument.type))
				passes = true;
		if (passes)
			fail("calls a method that takes or returns a struct on an array's element, which may box it: copy the element"
				+ " to a local first",
				call.span);
	}

	/** Whether `type` is a struct or `Null` of one. */
	function holdsStruct(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TNullable(element): islands.isStruct(element);
			case held: islands.isStruct(held);
		};

	/** Whether `value`, a struct, is a `Null<Struct>` known not to be null, or a part of one. */
	function isNarrowed(value:TypedExpression):Bool
		return switch value.expression {
			case TLocal(local): nullable.exists(local.text);
			case TCast(inner), TAbiCast(inner), TCopy(inner, _):
				islands.boxes(inner.type) ? holdsStruct(inner.type) : isNarrowed(inner);
			case TField(object, _) if (holdsStruct(object.type)): isNarrowed(object);
			default: false;
		};

	/** Whether `value`, a struct, is an array's element or a part of one. */
	function isElement(value:TypedExpression):Bool
		return switch value.expression {
			case TIndex(_, _): true;
			case TField(object, _) if (islands.isStruct(object.type)): isElement(object);
			case TCopy(inner, _), TCast(inner): isElement(inner);
			case TBlockExpression(_, result): isElement(result);
			default: false;
		};

	function parameterOperation(operation:ParameterOperation, span:SourceSpan):Void
		switch operation {
			case BytesStruct(_, _), LayoutQuery(_, _, _), NumericBinary(_), NumericUnary(_),
				NumericIntLiteral(_, _), NumericFloatLiteral(_, _), RawPointer(_), NullComparison:
			// The view is an ordinary call or read, which is checked as one; the specialization is checked as made.
			case GenericCall(_), Represented(_):
			case Equality(name), ArraySearch(name), EnumReflection(name):
				fail('calls "$name" of a type parameter\'s value, which may allocate', span);
			case Hash, Compare, ToString, SpanElement:
				fail("uses an operation of a type parameter's value that may allocate", span);
		}

	/** A type whose values are held with their own runtime type: converting to or from it may box, unbox or wrap. */
	static function dynamicType(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TDynamic, TAnonymous(_, _), TFunction(_, _, _), TInstance(NominalKind.Interface, _, _): true;
			case TNullable(element): dynamicType(element);
			default: false;
		};
}
