package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrProviders;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrReferenceIdentity;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.IrProgramDeclarations;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;
import compiler.ir.pipeline.TargetProfile;
import compiler.types.DeclarationIndex;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeDescriptorContents;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedProgram;

/**
 * Type descriptors (docs/design/TYPE_VALUES.md): `TypeDescriptor(declaration)` is the declaration's one runtime descriptor, a
 * `Class<T>` or `Enum<T>` value. Until descriptors are provider rows, each is a static field named here, set by boot
 * functions that run before any other initializer, and each backend lowers the instruction to a read of that field. Which
 * descriptors a program has is read from its functions, with the bases of their classes, whose descriptors a class's names;
 * what each holds is read from its declaration (`TypeDescriptorContents`). So a warm build has the ones a fresh build has.
 */
class IrTypeDescriptors {
	/** The boot functions that make the descriptors, before any static initializer reads one, are named this and a number. */
	public static inline final INITIALIZER = "__init$type-descriptors";

	/** The most descriptors one boot function makes, or sets the bases of. */
	static inline final PART = 128;

	static inline final FIELD_PREFIX = "$of:";

	/** What separates the names of a list the descriptor holds as one string: no name contains it. */
	static inline final SEPARATOR = ",";

	/** The native `Type.getClass` reads a value's class through (`runtime.ClassOf.classOf`), made here per program. */
	public static inline final CLASS_OF = "__type_class_of";

	/** The native `Type.getEnum` reads a value's enum through (`runtime.EnumOf.enumOf`), made here per program. */
	public static inline final ENUM_OF = "__type_enum_of";

	/** The native `Type.enumIndex` reads an enum value's case through when its enum is known only at run time (`runtime.EnumOf`). */
	public static inline final ENUM_INDEX = "__type_enum_index";

	/** The native `Type.enumParameters` reads them through when the enum is known only at run time (`runtime.EnumOf`). */
	public static inline final ENUM_PARAMETERS = "__type_enum_parameters";

	/** The native a test against a held type value runs (`runtime.TypeTest`), made here per program. */
	public static inline final IS_INSTANCE = "__type_is_instance";

	/** The native that makes a value of an enum held as a value (`runtime.EnumOf.create`), made here per program. */
	public static inline final ENUM_CREATE = "__type_enum_create";

	/** The native `Type.resolveClass` finds a class or interface by its path through (`runtime.ClassOf.resolve`). */
	public static inline final RESOLVE_CLASS = "__type_resolve_class";

	/** The native `Type.resolveEnum` finds an enum by its path through (`runtime.EnumOf.resolve`). */
	public static inline final RESOLVE_ENUM = "__type_resolve_enum";

	/** The native that makes an object of a class held as a value (`runtime.ClassOf.create`), made here per program. */
	public static inline final CLASS_CREATE = "__type_class_create";

	/** The native that makes one without running its constructor (`runtime.ClassOf.createEmpty`). */
	public static inline final CLASS_CREATE_EMPTY = "__type_class_create_empty";

	static final GENERATED_SYMBOLS:Array<String> = [
		CLASS_OF,
		ENUM_OF,
		ENUM_INDEX,
		ENUM_PARAMETERS,
		IS_INSTANCE,
		ENUM_CREATE,
		RESOLVE_CLASS,
		RESOLVE_ENUM,
		CLASS_CREATE,
		CLASS_CREATE_EMPTY
	];

	/** What each native that calls generated reflection helpers calls, so a program without the native drops them. */
	static inline final READS_PARAMETERS = 1;

	static inline final CREATES_ENUMS = 2;
	static inline final CREATES_OBJECTS = 4;
	static inline final CREATES_EMPTY_OBJECTS = 8;
	public static inline final USES_ALL_REFLECTION = READS_PARAMETERS | CREATES_ENUMS | CREATES_OBJECTS
		| CREATES_EMPTY_OBJECTS;

	/** The natives std declares that the compiler makes per program, before any backend sees them. */
	public static function generatedSymbols():Array<String>
		return GENERATED_SYMBOLS;

	public static inline function isGeneratedSymbol(symbol:String):Bool
		return symbol == CLASS_OF || symbol == ENUM_OF || symbol == ENUM_INDEX || symbol == ENUM_PARAMETERS
			|| symbol == IS_INSTANCE || symbol == ENUM_CREATE || symbol == RESOLVE_CLASS || symbol == RESOLVE_ENUM
			|| symbol == CLASS_CREATE || symbol == CLASS_CREATE_EMPTY;

	/**
	 * The function that implements `IS_INSTANCE` when `natives` declare it, with the natives left; null when no code tests
	 * against a held type. It compares the held descriptor with each of `descriptors`, the types the program has as values,
	 * which are the only ones a variable can hold, so they are few; the one it is runs `test` (`IrGenerator.typeTest`) of the
	 * type's runtime type (`typeOf`), so the answer is the one `value is T` gives. Only a class is a value's exact type.
	 */
	public static function isInstance(natives:Array<IrNative>, descriptors:Array<TypeDescriptorContents>,
			typeOf:(String) -> Null<CompilerType>,
			test:(compiler.ir.IrBuilder, IrValue, CompilerType, TypeTestKind) -> IrValue):Null<{
				natives:Array<IrNative>,
				fn:IrFunction
			}> {
		var native = nativeOf(natives, IS_INSTANCE);
		if (native == null)
			return null;
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			type = builder.argument("type", Obj(SymbolTable.intern(StdlibNames.TYPE_DESCRIPTOR))),
			exact = builder.argument("exact", Bool),
			notExact:Null<compiler.ir.IrBlockId> = null;
		for (descriptor in descriptors) {
			var target = typeOf(descriptor.name);
			if (target == null)
				continue;
			var isClass = target.match(TInstance(NominalKind.Class, _, _)),
				matched = builder.createBlock(),
				next = builder.createBlock(),
				instance = builder.createBlock();
			builder.branch(builder.callSymbol(IrReferenceIdentity.symbol(), [
				type,
				builder.typeDescriptor(descriptor.name)
			],
				Bool),
				matched, next);
			builder.select(matched);
			if (isClass) {
				var exactly = builder.createBlock();
				builder.branch(exact, exactly, instance);
				builder.select(exactly);
				builder.returnValue(test(builder, value, target, Exact));
			} else {
				var sharedNotExact = notExact;
				if (sharedNotExact == null)
					notExact = sharedNotExact = builder.createBlock();
				builder.branch(exact, sharedNotExact, instance);
			}
			builder.select(instance);
			builder.returnValue(test(builder, value, target, Instance));
			builder.select(next);
		}
		builder.returnValue(builder.constBool(false));
		var sharedNotExact = notExact;
		if (sharedNotExact != null) {
			builder.select(sharedNotExact);
			builder.returnValue(builder.constBool(false));
		}
		return {
			natives: [for (other in natives) if (other != native) other],
			fn: builder.finish(native.name, native.result, Ordinary)
		};
	}

	/**
	 * The function that implements `ENUM_CREATE` when `natives` declare it, with the natives left; null when no code makes a
	 * value of a held enum. It compares the held descriptor with each enum of `descriptors`, the types the program has as values,
	 * and calls the creator of the one it is (`EnumEqualityGenerator.creatorName` of its `typeOf`), which `functions` has for
	 * every enum of a program whose code calls the native (`EnumEqualityGenerator.requestCreators`). Any other descriptor throws.
	 */
	public static function enumCreate(natives:Array<IrNative>, descriptors:Array<TypeDescriptorContents>,
			typeOf:(String) -> Null<CompilerType>, functions:Array<IrFunction>):Null<{
				natives:Array<IrNative>,
				fn:IrFunction
			}> {
		var native = nativeOf(natives, ENUM_CREATE);
		if (native == null)
			return null;
		var made = new SymbolMap<Bool>();
		for (fn in functions)
			if (isCreator(fn))
				made.set(SymbolTable.intern(fn.name), true);
		var builder = new IrBuilder(),
			type = builder.argument("type", native.arguments[0]),
			index = builder.argument("index", native.arguments[1]),
			given = builder.argument("arguments", native.arguments[2]);
		for (descriptor in descriptors) {
			var target = typeOf(descriptor.name);
			if (target == null || !target.match(TInstance(NominalKind.Enum, _, _)))
				continue;
			var creator = compiler.types.typing.enums.EnumEqualityGenerator.creatorName(target);
			var creatorId = SymbolTable.known(creator);
			if (creatorId.isNone() || !made.exists(creatorId))
				continue;
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.callSymbol(IrReferenceIdentity.symbol(), [
				type,
				builder.typeDescriptor(descriptor.name)
			], Bool), matched,
				next);
			builder.select(matched);
			builder.returnValue(builder.call(creator, [index, given], native.result));
			builder.select(next);
		}
		builder.throwValue(builder.toDyn(builder.constString("Not an enum the program makes values of")));
		return {
			natives: [for (other in natives) if (other != native) other],
			fn: builder.finish(native.name, native.result, Ordinary)
		};
	}

	/**
	 * The functions that implement `CLASS_CREATE` and `CLASS_CREATE_EMPTY` when `natives` declare them, with the natives left;
	 * null when no code makes an object of a held class. Each compares the held descriptor with each class of `descriptors`, the
	 * types the program has as values, and calls the creator of the one it is (`TypeReflection.creatorName` of its `typeOf`),
	 * which `functions` has for every class that makes objects of a program whose code calls the native
	 * (`TypeReflection.requestCreators`). Any other descriptor throws.
	 */
	public static function classCreate(natives:Array<IrNative>, descriptors:Array<TypeDescriptorContents>,
			typeOf:(String) -> Null<CompilerType>, functions:Array<IrFunction>):Null<{
				natives:Array<IrNative>,
				functions:Array<IrFunction>
			}> {
		var create = nativeOf(natives, CLASS_CREATE), createEmpty = nativeOf(natives, CLASS_CREATE_EMPTY);
		if (create == null && createEmpty == null)
			return null;
		var made = new SymbolMap<Bool>();
		for (fn in functions)
			switch fn.provides {
				case Serves(_, operation) if (IrProviders.base(operation) == ReflectConstruct
					|| IrProviders.base(operation) == ReflectConstructEmpty):
					made.set(SymbolTable.intern(fn.name), true);
				default:
			}
		function dispatch(native:IrNative, empty:Bool):IrFunction {
			var builder = new IrBuilder(),
				type = builder.argument("type", native.arguments[0]),
				given = empty ? [] : [builder.argument("arguments", native.arguments[1])];
			for (descriptor in descriptors) {
				var target = typeOf(descriptor.name);
				if (target == null || !target.match(TInstance(NominalKind.Class, _, _)))
					continue;
				var creator = compiler.types.typing.TypeReflection.creatorName(target, empty);
				var creatorId = SymbolTable.known(creator);
				if (creatorId.isNone() || !made.exists(creatorId))
					continue;
				var matched = builder.createBlock(), next = builder.createBlock();
				builder.branch(builder.callSymbol(IrReferenceIdentity.symbol(), [
					type,
					builder.typeDescriptor(descriptor.name)
				], Bool), matched,
					next);
				builder.select(matched);
				builder.returnValue(builder.call(creator, given, native.result));
				builder.select(next);
			}
			builder.throwValue(builder.toDyn(builder.constString("Not a class the program makes objects of")));
			return builder.finish(native.name, native.result, Ordinary);
		}
		var dispatchers:Array<IrFunction> = [];
		if (create != null)
			dispatchers.push(dispatch(create, false));
		if (createEmpty != null)
			dispatchers.push(dispatch(createEmpty, true));
		return {
			natives: [for (other in natives) if (other != create && other != createEmpty) other],
			functions: dispatchers
		};
	}

	/** Implement the path lookups used by the program, before collecting the descriptors their bodies reference. */
	public static function resolvers(natives:Array<IrNative>, namesFor:(Bool) -> Array<String>,
			?kept:IrTypeDescriptorsKept, checkReuse = false):Null<{
				natives:Array<IrNative>,
				functions:Array<IrFunction>
			}> {
		var classNative = nativeOf(natives, RESOLVE_CLASS), enumNative = nativeOf(natives, RESOLVE_ENUM);
		if (classNative == null && enumNative == null)
			return null;
		var functions:Array<IrFunction> = [];
		function add(native:IrNative, names:Array<String>, cache:Null<IrTypeDescriptorsKept>):Void
			functions.push(cache == null ? resolver(native, names) : cache.resolver(native, names, checkReuse));
		if (classNative != null)
			add(classNative, namesFor(false), kept);
		if (enumNative != null)
			add(enumNative, namesFor(true), kept);
		return {
			natives: [for (native in natives) if (native != classNative && native != enumNative) native],
			functions: functions
		};
	}

	/** Compare each declaration path in order and return its descriptor, or null if none matches. */
	public static function resolver(native:IrNative, names:Array<String>):IrFunction {
		var builder = new IrBuilder(), name = builder.argument("name", native.arguments[0]);
		for (declaration in names) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call("__string_equal", [name, builder.constString(declaration)], Bool), matched,
				next);
			builder.select(matched);
			builder.returnValue(builder.typeDescriptor(declaration));
			builder.select(next);
		}
		builder.returnValue(builder.constNull(native.result));
		return builder.finish(native.name, native.result, Ordinary);
	}

	/**
	 * The declarations `Type.resolveClass` (or, for `enums`, `Type.resolveEnum`) finds, sorted: Haxe's `-dce std` rule
	 * (docs/design/TYPE_VALUES.md, decision 4), every class and interface (enum) of the program's own modules, which are not the
	 * standard library's, and every one of the standard library declared `@:keep`. A representation of the `runtime` package is
	 * no type a program names.
	 */
	public static function resolvable(declarations:DeclarationIndex, enums:Bool):Array<String> {
		var names:Array<String> = [];
		function add(name:String, span:compiler.core.Source.SourceSpan,
				metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Void
			if (compiler.types.TypeDescriptorContents.resolvable(name, span, metadata))
				names.push(name);
		if (enums)
			for (name => declaration in declarations.enums.readAll())
				add(name, declaration.span, declaration.metadata);
		else {
			for (name => declaration in declarations.classes.readAll())
				add(name, declaration.span, declaration.metadata);
			for (name => declaration in declarations.interfaces.readAll())
				add(name, declaration.span, declaration.documentationMetadata);
		}
		names.sort(Reflect.compare);
		return names;
	}

	/**
	 * The runtime function that answers an object's stable type hash (`IrTypeIdentity.id`): 0 for null and, on HashLink and Wasm
	 * GC, for a value of no object; wasm32 answers the hash of any boxed value's header, so only the exact test that confirms a
	 * match tells an object.
	 */
	static inline final OBJECT_TYPE_HASH = "__dynamic_object_type_id";

	/**
	 * The functions that implement `CLASS_OF`, `ENUM_OF`, `ENUM_INDEX` and `ENUM_PARAMETERS` when `natives` declare them, with
	 * what they need; `classes` and `enums` give each object's or enum's declaration (a specialization's is its generic's),
	 * asked for only then; `programFunctions` are the program's, whose enum parameters helpers the last calls, and `layouts` its
	 * enums' layouts, which say the enums with no argument to read. Null when no code reads a value's class or enum.
	 */
	public static function ofValues(natives:Array<IrNative>, objects:Array<IrObject>, classes:() -> Map<String, String>,
			enums:() -> Map<String, String>, programFunctions:Array<IrFunction>,
			layouts:() -> Array<IrEnum>):Null<ClassOf> {
		var classNative = nativeOf(natives, CLASS_OF),
			enumNative = nativeOf(natives, ENUM_OF),
			indexNative = nativeOf(natives, ENUM_INDEX),
			parametersNative = nativeOf(natives, ENUM_PARAMETERS);
		if (classNative == null && enumNative == null && indexNative == null && parametersNative == null)
			return null;
		var functions:Array<IrFunction> = [], declared = new SymbolMap<Bool>();
		if (classNative != null)
			functions.push(classOf(classNative, objects, classes(), declared));
		if (enumNative != null)
			functions.push(enumOf(enumNative, enums(), declared));
		if (indexNative != null) {
			var arms = new SymbolMap<(IrBuilder, IrValue) -> IrValue>();
			for (name in enums().keys())
				arms.set(SymbolTable.intern(name), (builder, value) -> builder.enumIndex(value));
			functions.push(byEnum(indexNative, enums(), arms));
		}
		if (parametersNative != null) {
			// An enum with no argument has none to read: null, which `runtime.EnumOf` gives as `[]`.
			var arms = new SymbolMap<(IrBuilder, IrValue) -> IrValue>(), result = parametersNative.result;
			for (layout in layouts())
				if (!Lambda.exists(layout.cases, constructor -> constructor.params.length != 0))
					arms.set(SymbolTable.intern(layout.name), (builder, value) -> builder.constNull(result));
			for (fn in programFunctions)
				switch [fn.provides, fn.arguments.length == 1 ? fn.arguments[0].type : null] {
					case [Serves(_, operation),
						Enum(nameSym)] if (IrProviders.base(operation) == ReflectParameters): var name = nameSym.name();
						var helper = fn.name, result = fn.result;
						arms.set(SymbolTable.intern(name), (builder, value) -> builder.call(helper, [value], result));
					default:
				}
			functions.push(byEnum(parametersNative, enums(), arms));
		}
		var declarations = [for (id in declared.keys()) id.name()];
		declarations.sort(Reflect.compare);
		return {
			natives: [
				for (native in natives) if (native != classNative && native != enumNative && native != indexNative
					&& native != parametersNative) native
			],
			functions: functions,
			declarations: declarations
		};
	}

	/**
	 * The function that implements `native` (`ENUM_INDEX`, `ENUM_PARAMETERS`) on the enum value `value`: an exact test against
	 * each enum of `enums` in turn, and that enum's arm on the value as one of it. A specialization has a layout of its own, and
	 * the test against its generic declaration accepts it too, so the specializations are tested first. A value of no enum, null
	 * included, throws; so does one of an enum without an arm, naming it, as the typer missed a reader it should have requested.
	 */
	static function byEnum(native:IrNative, enums:Map<String, String>,
			arms:SymbolMap<(IrBuilder, IrValue) -> IrValue>):IrFunction {
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			names = [for (name in enums.keys()) name];
		names.sort((left, right) -> {
			var leftGeneric = (enums.get(left) ?? left) == left, rightGeneric = (enums.get(right) ?? right) == right;
			return leftGeneric == rightGeneric ? Reflect.compare(left, right) : leftGeneric ? 1 : -1;
		});
		for (name in names) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call("__std_is_exact_type", [
				value,
				builder.typeValue(Enum(SymbolTable.intern(name)))
			], Bool), matched,
				next);
			builder.select(matched);
			var armId = SymbolTable.known(name);
			var arm = armId.isNone() ? null : arms.get(armId);
			if (arm == null)
				builder.throwValue(builder.toDyn(builder.constString('No reader of the enum "${enums.get(name) ?? name}"')));
			else
				builder.returnValue(arm(builder, builder.safeCast(value, Enum(SymbolTable.intern(name)))));
			builder.select(next);
		}
		builder.throwValue(builder.toDyn(builder.constString("Not an enum value")));
		return builder.finish(native.name, native.result, Ordinary);
	}

	/**
	 * `natives` without the ones made per program (`generatedSymbols`) that no function of `functions` calls. Loading their module
	 * declares them, but a program that never reaches the functions calling them has nothing to make: making them anyway builds a
	 * test against every class or enum, and a descriptor of each, on every build. Each is `internal` to its module, so only that
	 * module's functions are read. `references` gives a function's references, kept by the session where it has them.
	 */
	public static function withoutUncalled(natives:Array<IrNative>, functions:Array<IrFunction>,
			?references:(IrFunction) -> IrStaticReferences):Array<IrNative>
		return references == null ? withoutUncalledWith(natives, functions, IrStaticReferences.of)
			: withoutUncalledWith(natives, functions, references);

	public static function withoutUncalledWith(natives:Array<IrNative>, functions:Array<IrFunction>,
			references:(IrFunction) -> IrStaticReferences):Array<IrNative> {
		var owners:Array<String> = [], called = new SymbolMap<Bool>();
		for (native in natives)
			if (isGeneratedSymbol(native.symbol)) {
				var dot = native.name.findLast("."),
					owner = dot == null ? "" : native.name.slice(native.name.startIndex(), native.name.indexAfter(dot));
				if (owners.indexOf(owner) < 0)
					owners.push(owner);
			}
		if (owners.length == 0)
			return natives;
		for (fn in functions)
			for (owner in owners)
				if (StringTools.startsWith(fn.name, owner)) {
					var made = references(fn);
					for (index in 0...made.kinds.length)
						if (made.kinds[index] == IrStaticReferences.CALLED)
							called.set(SymbolTable.intern(made.names[index]), true);
					break;
				}
		var dropped = false;
		for (native in natives)
			if (isGeneratedSymbol(native.symbol)) {
				var id = SymbolTable.known(native.name);
				if (id.isNone() || !called.exists(id)) {
					dropped = true;
					break;
				}
			}
		if (!dropped)
			return natives;
		return [for (native in natives)
			if (!isGeneratedSymbol(native.symbol) || {
				var id = SymbolTable.known(native.name);
				!id.isNone() && called.exists(id);
			}) native];
	}

	/**
	 * `functions` without the readers of enum arguments when `natives` do not declare `ENUM_PARAMETERS`, without the enum
	 * creators when they do not declare `ENUM_CREATE`, and without the class creators of a kind when they do not declare its
	 * native (`CLASS_CREATE`, `CLASS_CREATE_EMPTY`), as each native's function alone calls them: typed for every enum whose
	 * values reach `Dynamic`, or for every enum or class of a program whose code calls the native that makes them, they are part
	 * of a program that reads or makes such values, and of no other.
	 */
	public static function withoutUnusedReflection(natives:Array<IrNative>,
			functions:Array<IrFunction>):Array<IrFunction> {
		var used = usedReflection(natives);
		if (used == USES_ALL_REFLECTION)
			return functions;
		var filtered:Null<Array<IrFunction>> = null;
		for (index in 0...functions.length) {
			var fn = functions[index], drop = isUnusedReflection(fn, used);
			if (drop) {
				if (filtered == null)
					filtered = functions.slice(0, index);
			} else if (filtered != null)
				filtered.push(fn);
		}
		return filtered == null ? functions : filtered;
	}

	/** Which generated reflection helpers `natives` call: a mask of `READS_PARAMETERS`, `CREATES_ENUMS` and the object creators. */
	public static function usedReflection(natives:Array<IrNative>):Int {
		var used = 0;
		for (native in natives)
			used |= switch native.symbol {
				case ENUM_PARAMETERS: READS_PARAMETERS;
				case ENUM_CREATE: CREATES_ENUMS;
				case CLASS_CREATE: CREATES_OBJECTS;
				case CLASS_CREATE_EMPTY: CREATES_EMPTY_OBJECTS;
				default: 0;
			};
		return used;
	}

	/** Whether `fn` is a generated reflection helper that no native of the `used` mask (`usedReflection`) calls. */
	public static inline function isUnusedReflection(fn:IrFunction, used:Int):Bool
		return switch fn.provides {
			case Serves(_, operation):
				var needs = switch IrProviders.base(operation) {
					case ReflectParameters: READS_PARAMETERS;
					case ReflectCreate: CREATES_ENUMS;
					case ReflectConstruct: CREATES_OBJECTS;
					case ReflectConstructEmpty: CREATES_EMPTY_OBJECTS;
					default: 0;
				}
				needs != 0 && used & needs == 0;
			default: false;
		};

	static inline function isCreator(fn:IrFunction):Bool
		return switch fn.provides {
			case Serves(_, operation): IrProviders.base(operation) == ReflectCreate;
			default: false;
		};

	public static function hasGeneratedNatives(natives:Array<IrNative>):Bool {
		for (native in natives)
			if (isGeneratedSymbol(native.symbol))
				return true;
		return false;
	}

	static function nativeOf(natives:Array<IrNative>, symbol:String):Null<IrNative> {
		for (native in natives)
			if (native.symbol == symbol)
				return native;
		return null;
	}

	/**
	 * The function that implements `native` (`ENUM_OF`): the descriptor of the enum `value` is a value of, tested against each
	 * enum in turn (the enum Dynamic dispatch lowers each test), null for any other value. Adds the enums' declarations to
	 * `declarations`.
	 */
	static function enumOf(native:IrNative, enums:Map<String, String>, declarations:SymbolMap<Bool>):IrFunction {
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			tested = [for (name => declaration in enums) {name: name, declaration: declaration}];
		tested.sort((left, right) -> Reflect.compare(left.name, right.name));
		for (entry in tested) {
			var matched = builder.createBlock(), next = builder.createBlock();
			declarations.set(SymbolTable.intern(entry.declaration), true);
			builder.branch(builder.call("__std_is_of_type", [
				value,
				builder.typeValue(Enum(SymbolTable.intern(entry.name)))
			], Bool),
				matched,
				next);
			builder.select(matched);
			builder.returnValue(builder.typeDescriptor(entry.declaration));
			builder.select(next);
		}
		builder.returnValue(builder.constNull(native.result));
		return builder.finish(native.name, native.result, Ordinary);
	}

	/**
	 * The function that implements `native` (`CLASS_OF`): the descriptor of the class `value` is an object of, null for a value
	 * of no class of `classes` (an object's name to its declaration's, a specialization's to its generic's). It reads the
	 * object's stable type hash (`OBJECT_TYPE_HASH`), finds it by binary search, and confirms the class by an exact type test,
	 * as hashes may collide. So the lookup grows with the logarithm of the classes, and a class needs nothing of its own to be
	 * found. A value class (`isValue`) is no class here: its values have no identity, so `getClass` of one is null. Adds the
	 * classes' declarations to `declarations`.
	 */
	static function classOf(native:IrNative, objects:Array<IrObject>, classes:Map<String, String>,
			declarations:SymbolMap<Bool>):IrFunction {
		var byHash:Map<Int, Array<{name:String, declaration:String}>> = [];
		for (object in objects) {
			var declaration = object.isValue ? null : classes.get(object.name);
			if (declaration != null) {
				var hash = IrTypeIdentity.id(Obj(SymbolTable.intern(object.name))), group = byHash.get(hash);
				if (group == null) {
					group = [];
					byHash.set(hash, group);
				}
				group.push({name: object.name, declaration: declaration});
				declarations.set(SymbolTable.intern(declaration), true);
			}
		}
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			missing = builder.createBlock(),
			hash = builder.call(OBJECT_TYPE_HASH, [value], I32);
		IrTypeHashDispatch.emit(builder, hash, [for (key in byHash.keys()) key], key -> {
			var group = byHash.get(key) ?? [];
			group.sort((left, right) -> Reflect.compare(left.name, right.name));
			for (entry in group) {
				var matched = builder.createBlock(), next = builder.createBlock();
				builder.branch(builder.call("__std_is_exact_type", [
					value,
					builder.typeValue(Obj(SymbolTable.intern(entry.name)))
				], Bool),
					matched,
					next);
				builder.select(matched);
				builder.returnValue(builder.typeDescriptor(entry.declaration));
				builder.select(next);
			}
			builder.jump(missing);
		}, missing);
		builder.select(missing);
		builder.returnValue(builder.constNull(native.result));
		return builder.finish(native.name, native.result, Ordinary);
	}

	/**
	 * The runtime type a held descriptor of `declaration` tests for, as `RuntimeTypes` reads its name: a core type, or a class,
	 * interface or enum at `Dynamic` arguments. Null for a declaration no held type can be.
	 */
	public static function runtimeType(declarations:compiler.types.DeclarationIndex,
			declaration:String):Null<CompilerType> {
		switch declaration {
			case "Int": return TInt;
			case "Float": return TFloat;
			case "Bool": return TBool;
			case "Array": return TArray(TDynamic);
			case "String": return TString;
			case StdlibNames.INT64, "Int64": return TInt64;
			case StdlibNames.BYTES: return TBytes;
			default:
		}
		var id = compiler.types.DeclarationIndex.DeclarationId.of(declaration);
		if (declarations.classes.exists(declaration))
			return TInstance(NominalKind.Class, id,
				[for (_ in declarations.classes.get(declaration).typeParameters) TDynamic]);
		if (declarations.interfaces.exists(declaration))
			return TInstance(NominalKind.Interface, id,
				[for (_ in declarations.interfaces.get(declaration).typeParameters) TDynamic]);
		if (declarations.enums.exists(declaration))
			return TInstance(NominalKind.Enum, id,
				[for (_ in declarations.enums.get(declaration).typeParameters) TDynamic]);
		return null;
	}

	/** Captures `contents` and its `runtimeType` nominal kind/arity for store persistence (`StoredTypeDescriptor`). */
	public static function storedDescriptorOf(declarations:compiler.types.DeclarationIndex,
			contents:TypeDescriptorContents):compiler.types.TypeDescriptorContents.StoredTypeDescriptor {
		var kind = 0, arity = 0;
		if (declarations.classes.exists(contents.name)) {
			kind = 1;
			arity = declarations.classes.get(contents.name).typeParameters.length;
		} else if (declarations.interfaces.exists(contents.name)) {
			kind = 2;
			arity = declarations.interfaces.get(contents.name).typeParameters.length;
		} else if (declarations.enums.exists(contents.name)) {
			kind = 3;
			arity = declarations.enums.get(contents.name).typeParameters.length;
		}
		return {
			name: contents.name,
			base: contents.base,
			ownInstanceFields: contents.ownInstanceFields,
			classFields: contents.classFields,
			cases: contents.cases,
			runtimeKind: kind,
			runtimeArity: arity
		};
	}

	/** Restores `runtimeType` from persisted `StoredTypeDescriptor` records without `DeclarationIndex`. */
	public static function runtimeTypeFromStored(stored:Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor>,
			declaration:String):Null<CompilerType> {
		switch declaration {
			case "Int": return TInt;
			case "Float": return TFloat;
			case "Bool": return TBool;
			case "Array": return TArray(TDynamic);
			case "String": return TString;
			case StdlibNames.INT64, "Int64": return TInt64;
			case StdlibNames.BYTES: return TBytes;
			default:
		}
		var entry = stored.get(declaration);
		if (entry == null || entry.runtimeKind == 0)
			return null;
		var id = compiler.types.DeclarationIndex.DeclarationId.of(declaration);
		var args:Array<CompilerType> = [for (_ in 0...entry.runtimeArity) TDynamic];
		return switch entry.runtimeKind {
			case 1: TInstance(NominalKind.Class, id, args);
			case 2: TInstance(NominalKind.Interface, id, args);
			case 3: TInstance(NominalKind.Enum, id, args);
			default: null;
		};
	}

	/** The static field that holds `declaration`'s descriptor; the dots of its path would read as an owner, so they are colons. */
	public static function global(declaration:String):String
		return StdlibNames.TYPE_DESCRIPTOR + "." + FIELD_PREFIX + declaration.split(".").join(":");

	/** The descriptors `functions` read, and `also`, with the bases they name, sorted by declaration. */
	public static function described(functions:Array<IrFunction>, contentsOf:(String) -> TypeDescriptorContents,
			?references:(IrFunction) -> IrStaticReferences, ?also:Array<String>):Array<TypeDescriptorContents> {
		var referencesOf = references ?? IrStaticReferences.of,
			seen = new SymbolMap<Bool>(),
			result:Array<TypeDescriptorContents> = [];
		function add(start:String):Void {
			var declaration:Null<String> = start;
			while (declaration != null) {
				var id = SymbolTable.intern(declaration);
				if (seen.exists(id))
					break;
				seen.set(id, true);
				var contents = contentsOf(declaration);
				result.push(contents);
				declaration = contents.base;
			}
		}
		if (also != null)
			for (declaration in also)
				add(declaration);
		for (fn in functions) {
			var made = referencesOf(fn);
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED)
					add(made.names[index]);
		}
		result.sort((left, right) -> Reflect.compare(left.name, right.name));
		return result;
	}

	/** The static fields of the descriptors. */
	public static function staticFields(descriptors:Array<TypeDescriptorContents>):Array<IrStaticField>
		return [
			for (descriptor in descriptors)
				{name: global(descriptor.name), type: Obj(SymbolTable.intern(StdlibNames.TYPE_DESCRIPTOR))}
		];

	/**
	 * The boot functions that make the descriptors, in the order they run: each makes up to `PART` descriptors, then each sets
	 * the bases of up to `PART`, read from the globals, as a base may be made by a later part. They set the fields directly: no
	 * program constructs a descriptor, so the class's constructor need not exist. A list is one string, split when a program
	 * asks for it. One function for thousands of descriptors cost HashLink's JIT more than a gigabyte to compile.
	 */
	public static function initializers(descriptors:Array<TypeDescriptorContents>):Array<IrFunction> {
		var parts:Array<IrFunction> = [];
		var createCount = Std.int((descriptors.length + PART - 1) / PART);
		for (index in 0...createCount)
			parts.push(buildCreatePart(descriptors.slice(index * PART, (index + 1) * PART),
				INITIALIZER + parts.length));
		var withBase = descriptors.filter(descriptor -> descriptor.base != null);
		var baseCount = Std.int((withBase.length + PART - 1) / PART);
		for (index in 0...baseCount)
			parts.push(buildBasePart(withBase.slice(index * PART, (index + 1) * PART), INITIALIZER + parts.length));
		return parts;
	}

	public static function buildCreatePart(chunk:Array<TypeDescriptorContents>, name:String):IrFunction {
		var builder = new IrBuilder();
		for (descriptor in chunk) {
			var value = builder.newObject(StdlibNames.TYPE_DESCRIPTOR);
			builder.fieldSet(value, "name", builder.constString(descriptor.name));
			builder.fieldSet(value, "ownInstanceFieldList",
				builder.constString(descriptor.ownInstanceFields.join(SEPARATOR)));
			builder.fieldSet(value, "classFieldList", builder.constString(descriptor.classFields.join(SEPARATOR)));
			builder.fieldSet(value, "caseList", builder.constString(descriptor.cases.join(SEPARATOR)));
			builder.globalSet(global(descriptor.name), value);
		}
		builder.returnValue(builder.constVoid());
		return builder.finish(name, Void, Ordinary);
	}

	public static function buildBasePart(chunk:Array<TypeDescriptorContents>, name:String):IrFunction {
		var builder = new IrBuilder();
		for (descriptor in chunk) {
			var base = descriptor.base;
			if (base != null)
				builder.fieldSet(builder.globalGet(global(descriptor.name),
					Obj(SymbolTable.intern(StdlibNames.TYPE_DESCRIPTOR))), "base",
					builder.globalGet(global(base), Obj(SymbolTable.intern(StdlibNames.TYPE_DESCRIPTOR))));
		}
		builder.returnValue(builder.constVoid());
		return builder.finish(name, Void, Ordinary);
	}
}

/** What `IrTypeDescriptors.ofValues` made: the program's natives without the ones it implements, and the functions that do. */
typedef ClassOf = {
	final natives:Array<IrNative>;
	final functions:Array<IrFunction>;

	/** The declarations it reads the descriptors of. */
	final declarations:Array<String>;
}

/**
 * The per-program type-descriptor functions, contents and boot initializers of the last build (`FrontendCompilation.assembleTables`,
 * `IrProgramAssembler.staticInitializersFrom`), kept in `IrStageMemos` while what each was made from holds: a no-op rebuild or a body
 * edit that changes no declaration or descriptor reference reuses them instead of building the lookup trees and boot chunks again.
 */
class IrTypeDescriptorsKept {
	// One lookup function per resolver native. A body edit usually leaves every path unchanged.
	final resolvers = new SymbolMap<{names:Array<String>, fn:IrFunction}>();

	public function resolver(native:IrNative, names:Array<String>, checkReuse:Bool):IrFunction {
		var symId = SymbolTable.intern(native.symbol);
		var previous = resolvers.get(symId);
		if (previous != null && previous.fn.name == native.name
			&& IrTypeIdentity.same(previous.fn.arguments[0].type, native.arguments[0])
			&& IrTypeIdentity.same(previous.fn.result, native.result) && sameStrings(previous.names, names)) {
			if (checkReuse && !IrFunctionStateEquality.same(previous.fn, IrTypeDescriptors.resolver(native, names)))
				throw new InternalError('--check-reuse: kept resolver "${native.name}" differs from the fresh one');
			return previous.fn;
		}
		var fn = IrTypeDescriptors.resolver(native, names);
		resolvers.set(symId, {names: names.copy(), fn: fn});
		return fn;
	}

	// `ofValues` cache.
	var ofValuesKept = false;
	var hasClassNative = false;
	var classNativeName = "";
	var classNativeResult = "";
	var hasEnumNative = false;
	var enumNativeName = "";
	var enumNativeResult = "";
	var hasIndexNative = false;
	var indexNativeName = "";
	var indexNativeResult = "";
	var hasParametersNative = false;
	var parametersNativeName = "";
	var parametersNativeResult = "";
	var nonValueObjectNames:Array<String> = [];
	var classOrigins = new SymbolMap<String>();
	var enumNames:Array<String> = [];
	var enumOrigins:Array<String> = [];
	var enumLayoutNames:Array<String> = [];
	var enumLayoutHasParams:Array<Bool> = [];
	var reflectParamFns:Array<IrFunction> = [];
	var keptClassOfFunctions:Array<IrFunction> = [];
	var keptClassOfDeclarations:Array<String> = [];
	var keptClassOfPresent = false;

	// `described` cache.
	var describedKept = false;
	var describedDeclarations:Null<DeclarationIndex> = null;
	var describedDeclarationsRevision = -1;
	var describedAlso:Array<String> = [];
	var describedFunctions:Array<IrFunction> = [];
	var describedPerFn:Array<Null<Array<String>>> = [];
	var describedRoots = new SymbolMap<Bool>();
	var describedRootCount = 0;

	public var descriptors(default, null):Array<TypeDescriptorContents> = [];
	public var storedDescriptors(default,
		null):Null<Array<compiler.types.TypeDescriptorContents.StoredTypeDescriptor>> = null;

	// `isInstance` cache.
	var isInstanceKept = false;
	var hasIsInstanceNative = false;
	var isInstanceNativeName = "";
	var isInstanceNativeResult = "";
	var isInstanceDescriptors:Null<Array<TypeDescriptorContents>> = null;
	var isInstanceDeclarations:Null<DeclarationIndex> = null;
	var isInstanceProfile:Null<TargetProfile> = null;
	var isInstanceGenericClasses:Array<compiler.core.Symbol.SymbolId> = [];
	var isInstanceValueClasses:Array<compiler.core.Symbol.SymbolId> = [];
	var isInstanceOwnerAliasKeys:Array<String> = [];
	var isInstanceOwnerAliasValues:Array<String> = [];
	var keptIsInstanceFn:Null<IrFunction> = null;

	// `initializers` cache.
	var initializersKept = false;
	var initializersDescriptors:Null<Array<TypeDescriptorContents>> = null;
	var keptInitializers:Array<IrFunction> = [];

	// `withoutUncalled` cache.
	var uncalledKept = false;
	var uncalledOwners:Array<String> = [];
	var uncalledNativesIn:Array<IrNative> = [];
	var uncalledFunctionsIn:Array<IrFunction> = [];
	var uncalledNativesOut:Array<IrNative> = [];

	// `withoutUnusedReflection` cache.
	var unreadKept = false;
	var unreadUsed = 0;
	var unreadHadDrops = false;
	var unreadFunctionsIn:Array<IrFunction> = [];
	var unreadOutIndex:Array<Int> = [];
	var unreadOut:Array<IrFunction> = [];

	public function new() {}

	public function clear():Void {
		resolvers.clear();
		ofValuesKept = false;
		nonValueObjectNames = [];
		classOrigins = new SymbolMap<String>();
		enumNames = [];
		enumOrigins = [];
		enumLayoutNames = [];
		enumLayoutHasParams = [];
		reflectParamFns = [];
		keptClassOfFunctions = [];
		keptClassOfDeclarations = [];
		keptClassOfPresent = false;
		describedKept = false;
		describedDeclarations = null;
		describedDeclarationsRevision = -1;
		describedAlso = [];
		describedFunctions = [];
		describedPerFn = [];
		describedRoots = new SymbolMap<Bool>();
		describedRootCount = 0;
		descriptors = [];
		storedDescriptors = null;
		isInstanceKept = false;
		isInstanceDescriptors = null;
		isInstanceDeclarations = null;
		isInstanceProfile = null;
		isInstanceGenericClasses = [];
		isInstanceValueClasses = [];
		isInstanceOwnerAliasKeys = [];
		isInstanceOwnerAliasValues = [];
		keptIsInstanceFn = null;
		initializersKept = false;
		initializersDescriptors = null;
		keptInitializers = [];
		uncalledKept = false;
		uncalledOwners = [];
		uncalledNativesIn = [];
		uncalledFunctionsIn = [];
		uncalledNativesOut = [];
		unreadKept = false;
		unreadUsed = 0;
		unreadHadDrops = false;
		unreadFunctionsIn = [];
		unreadOutIndex = [];
		unreadOut = [];
	}

	static function startsWithAny(name:String, prefixes:Array<String>):Bool {
		for (prefix in prefixes)
			if (StringTools.startsWith(name, prefix))
				return true;
		return false;
	}

	static function sameNativeSignatures(left:Array<IrNative>, right:Array<IrNative>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (!compiler.ir.IrDeclarationEquality.sameNative(left[i], right[i]))
				return false;
		return true;
	}

	public function withoutUncalled(natives:Array<IrNative>, functions:Array<IrFunction>,
			references:(IrFunction) -> IrStaticReferences, checks:Bool):Array<IrNative> {
		if (!IrTypeDescriptors.hasGeneratedNatives(natives))
			return natives;
		if (uncalledKept && uncalledFunctionsIn.length == functions.length
			&& sameNativeSignatures(uncalledNativesIn, natives)) {
			var hit = true;
			for (i in 0...functions.length) {
				var fn = functions[i], last = uncalledFunctionsIn[i];
				if (fn != last) {
					if (startsWithAny(fn.name, uncalledOwners) || startsWithAny(last.name, uncalledOwners)) {
						hit = false;
						break;
					}
					// The filter reads neither, and the kept list follows: it holds no function of an earlier build.
					uncalledFunctionsIn[i] = fn;
				}
			}
			if (hit) {
				if (checks) {
					var fresh = IrTypeDescriptors.withoutUncalledWith(natives, functions, references);
					if (!sameNativeSignatures(fresh, uncalledNativesOut))
						throw new InternalError("--check-reuse: the kept uncalled native filter differs from fresh");
					return fresh;
				}
				return uncalledNativesOut.copy();
			}
		}
		var out = IrTypeDescriptors.withoutUncalledWith(natives, functions, references);
		if (!checks) {
			var owners:Array<String> = [];
			for (native in natives)
				if (IrTypeDescriptors.isGeneratedSymbol(native.symbol)) {
					var dot = native.name.findLast("."),
						owner = dot == null
							? "" : native.name.slice(native.name.startIndex(), native.name.indexAfter(dot));
					if (owners.indexOf(owner) < 0)
						owners.push(owner);
				}
			uncalledOwners = owners;
			uncalledNativesIn = natives;
			uncalledFunctionsIn = functions.copy();
			uncalledNativesOut = out.copy();
			uncalledKept = true;
		}
		return out;
	}

	public function withoutUnusedReflection(natives:Array<IrNative>, functions:Array<IrFunction>,
			checks:Bool):Array<IrFunction> {
		var used = IrTypeDescriptors.usedReflection(natives);
		if (used == IrTypeDescriptors.USES_ALL_REFLECTION)
			return functions;
		if (unreadKept && unreadUsed == used && unreadFunctionsIn.length == functions.length) {
			var changed:Null<Array<Int>> = null;
			var hit = true;
			for (i in 0...functions.length)
				if (functions[i] != unreadFunctionsIn[i]) {
					if (IrTypeDescriptors.isUnusedReflection(functions[i], used) != (unreadOutIndex[i] < 0)) {
						hit = false;
						break;
					}
					if (changed == null)
						changed = [i];
					else
						changed.push(i);
				}
			if (hit) {
				// The kept lists follow the functions given: they hold no function of an earlier build.
				if (changed != null)
					for (i in changed) {
						unreadFunctionsIn[i] = functions[i];
						if (unreadHadDrops && unreadOutIndex[i] >= 0)
							unreadOut[unreadOutIndex[i]] = functions[i];
					}
				var reused = unreadHadDrops ? unreadOut.copy() : functions;
				if (checks) {
					var fresh = IrTypeDescriptors.withoutUnusedReflection(natives, functions);
					if (!sameFunctions(fresh, reused))
						throw new InternalError("--check-reuse: the kept unused reflection filter differs from fresh");
					return fresh;
				}
				return reused;
			}
		}
		var out = IrTypeDescriptors.withoutUnusedReflection(natives, functions);
		if (!checks) {
			var hadDrops = out != functions;
			var map:Array<Int> = [];
			if (hadDrops) {
				map.resize(functions.length);
				var outPos = 0;
				for (i in 0...functions.length) {
					if (outPos < out.length && functions[i] == out[outPos]) {
						map[i] = outPos;
						outPos++;
					} else {
						map[i] = -1;
					}
				}
			} else {
				map.resize(functions.length);
				for (i in 0...functions.length)
					map[i] = i;
			}
			unreadUsed = used;
			unreadHadDrops = hadDrops;
			unreadFunctionsIn = functions.copy();
			unreadOutIndex = map;
			unreadOut = hadDrops ? out.copy() : [];
			unreadKept = true;
		}
		return out;
	}

	static function findNative(natives:Array<IrNative>, symbol:String):Null<IrNative> {
		for (native in natives)
			if (native.symbol == symbol)
				return native;
		return null;
	}

	static function sameNative(native:Null<IrNative>, had:Bool, name:String, result:String):Bool {
		if (native == null)
			return !had;
		return had && native.name == name && IrTypeIdentity.text(native.result) == result;
	}

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameFunctions(left:Array<IrFunction>, right:Array<IrFunction>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	// The type tests query these maps by name. Their iteration order can change as a warm build restores specializations.
	static function sameSymbolSet(keys:Array<compiler.core.Symbol.SymbolId>,
			map:compiler.core.Symbol.SymbolMap<Bool>):Bool {
		if (Maps.size((cast map:Map<Int, Bool>)) != keys.length)
			return false;
		for (key in keys)
			if (!map.exists(key))
				return false;
		return true;
	}

	static function sameStringMap(keys:Array<String>, values:Array<String>, map:Map<String, String>):Bool {
		if (Maps.size(map) != keys.length)
			return false;
		for (index in 0...keys.length)
			if (map.get(keys[index]) != values[index])
				return false;
		return true;
	}

	public function ofValuesHolds(natives:Array<IrNative>, objects:Array<IrObject>, typed:TypedProgram,
			programFunctions:Array<IrFunction>, layouts:Array<IrEnum>):Bool {
		if (!ofValuesKept)
			return false;
		var classNative = findNative(natives, IrTypeDescriptors.CLASS_OF),
			enumNative = findNative(natives, IrTypeDescriptors.ENUM_OF),
			indexNative = findNative(natives, IrTypeDescriptors.ENUM_INDEX),
			parametersNative = findNative(natives, IrTypeDescriptors.ENUM_PARAMETERS);
		if (!sameNative(classNative, hasClassNative, classNativeName, classNativeResult)
			|| !sameNative(enumNative, hasEnumNative, enumNativeName, enumNativeResult)
			|| !sameNative(indexNative, hasIndexNative, indexNativeName, indexNativeResult)
			|| !sameNative(parametersNative, hasParametersNative, parametersNativeName, parametersNativeResult))
			return false;
		if (classNative != null) {
			var objectIndex = 0;
			for (object in objects)
				if (!object.isValue) {
					if (objectIndex >= nonValueObjectNames.length || nonValueObjectNames[objectIndex] != object.name)
						return false;
					objectIndex++;
				}
			if (objectIndex != nonValueObjectNames.length)
				return false;
			// classOf looks up each object's declaration by name and orders its dispatch by hash.
			var classCount = 0;
			for (classDecl in typed.classes) {
				var origin = classDecl.specializationOrigin ?? classDecl.name;
				if (!classDecl.isNativeValue && !classDecl.isValue && !StringTools.startsWith(origin, "runtime.")) {
					var nameId = SymbolTable.known(classDecl.name);
					if (nameId.isNone() || classOrigins.get(nameId) != origin)
						return false;
					classCount++;
				}
			}
			if (classCount != Maps.size((cast classOrigins:Map<Int, String>)))
				return false;
		}
		if (enumNative != null || indexNative != null || parametersNative != null) {
			if (typed.enums.length != enumNames.length)
				return false;
			for (index in 0...typed.enums.length) {
				var enumDecl = typed.enums[index], origin = enumDecl.specializationOrigin ?? enumDecl.name;
				if (enumNames[index] != enumDecl.name || enumOrigins[index] != origin)
					return false;
			}
		}
		if (parametersNative != null) {
			if (layouts.length != enumLayoutNames.length)
				return false;
			for (index in 0...layouts.length) {
				var layout = layouts[index];
				if (enumLayoutNames[index] != layout.name)
					return false;
				var hasParams = false;
				for (constructor in layout.cases)
					if (constructor.params.length != 0) {
						hasParams = true;
						break;
					}
				if (enumLayoutHasParams[index] != hasParams)
					return false;
			}
			var fnIndex = 0;
			for (fn in programFunctions)
				switch fn.provides {
					case Serves(_, operation) if (fn.arguments.length == 1
						&& fn.arguments[0].type.match(Enum(_))
						&& IrProviders.base(operation) == ReflectParameters):
						if (fnIndex >= reflectParamFns.length || reflectParamFns[fnIndex] != fn)
							return false;
						fnIndex++;
					default:
				}
			if (fnIndex != reflectParamFns.length)
				return false;
		}
		return true;
	}

	public function ofValuesResult(natives:Array<IrNative>):Null<ClassOf> {
		if (!keptClassOfPresent)
			return null;
		return {
			natives: [
				for (native in natives)
					if (native.symbol != IrTypeDescriptors.CLASS_OF && native.symbol != IrTypeDescriptors.ENUM_OF
					&& native.symbol != IrTypeDescriptors.ENUM_INDEX
					&& native.symbol != IrTypeDescriptors.ENUM_PARAMETERS) native
			],
			functions: keptClassOfFunctions.copy(),
			declarations: keptClassOfDeclarations
		};
	}

	public function keepOfValues(natives:Array<IrNative>, objects:Array<IrObject>, typed:TypedProgram,
			programFunctions:Array<IrFunction>, layouts:Array<IrEnum>, result:Null<ClassOf>):Void {
		var classNative = findNative(natives, IrTypeDescriptors.CLASS_OF),
			enumNative = findNative(natives, IrTypeDescriptors.ENUM_OF),
			indexNative = findNative(natives, IrTypeDescriptors.ENUM_INDEX),
			parametersNative = findNative(natives, IrTypeDescriptors.ENUM_PARAMETERS);
		hasClassNative = classNative != null;
		classNativeName = classNative == null ? "" : classNative.name;
		classNativeResult = classNative == null ? "" : IrTypeIdentity.text(classNative.result);
		hasEnumNative = enumNative != null;
		enumNativeName = enumNative == null ? "" : enumNative.name;
		enumNativeResult = enumNative == null ? "" : IrTypeIdentity.text(enumNative.result);
		hasIndexNative = indexNative != null;
		indexNativeName = indexNative == null ? "" : indexNative.name;
		indexNativeResult = indexNative == null ? "" : IrTypeIdentity.text(indexNative.result);
		hasParametersNative = parametersNative != null;
		parametersNativeName = parametersNative == null ? "" : parametersNative.name;
		parametersNativeResult = parametersNative == null ? "" : IrTypeIdentity.text(parametersNative.result);
		nonValueObjectNames = classNative == null ? [] : [for (object in objects) if (!object.isValue) object.name];
		classOrigins = new SymbolMap<String>();
		if (classNative != null)
			for (name => origin in IrProgramDeclarations.classDeclarations(typed))
				classOrigins.set(SymbolTable.intern(name), origin);
		enumNames = [];
		enumOrigins = [];
		if (enumNative != null || indexNative != null || parametersNative != null)
			for (enumDecl in typed.enums) {
				enumNames.push(enumDecl.name);
				enumOrigins.push(enumDecl.specializationOrigin ?? enumDecl.name);
			}
		enumLayoutNames = [];
		enumLayoutHasParams = [];
		reflectParamFns = [];
		if (parametersNative != null) {
			for (layout in layouts) {
				enumLayoutNames.push(layout.name);
				var hasParams = false;
				for (constructor in layout.cases)
					if (constructor.params.length != 0) {
						hasParams = true;
						break;
					}
				enumLayoutHasParams.push(hasParams);
			}
			for (fn in programFunctions)
				switch fn.provides {
					case Serves(_, operation) if (fn.arguments.length == 1
						&& fn.arguments[0].type.match(Enum(_))
						&& IrProviders.base(operation) == ReflectParameters):
						reflectParamFns.push(fn);
					default:
				}
		}
		keptClassOfPresent = result != null;
		keptClassOfFunctions = result == null ? [] : result.functions.copy();
		keptClassOfDeclarations = result == null ? [] : result.declarations;
		ofValuesKept = true;
	}

	public function checkOfValues(fresh:Null<ClassOf>):Void {
		if ((fresh != null) != keptClassOfPresent)
			throw new InternalError("the kept type-descriptor value helpers do not match the fresh ones");
		if (fresh == null)
			return;
		if (!sameStrings(keptClassOfDeclarations, fresh.declarations)
			|| keptClassOfFunctions.length != fresh.functions.length)
			throw new InternalError("the kept type-descriptor value helpers differ from the fresh ones");
		for (index in 0...fresh.functions.length)
			if (!IrFunctionStateEquality.same(keptClassOfFunctions[index], fresh.functions[index]))
				throw new InternalError('the kept helper "${keptClassOfFunctions[index].name}" differs from the fresh one');
	}

	static function describedOf(made:IrStaticReferences):Null<Array<String>> {
		var list:Null<Array<String>> = null;
		for (index in 0...made.kinds.length)
			if (made.kinds[index] == IrStaticReferences.DESCRIBED) {
				var name = made.names[index];
				if (list == null)
					list = [name];
				else if (list.indexOf(name) < 0)
					list.push(name);
			}
		return list;
	}

	static function sameDescribedSet(previous:Null<Array<String>>, made:IrStaticReferences):Bool {
		if (previous == null) {
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED)
					return false;
			return true;
		}
		var current = describedOf(made);
		if (current == null || current.length != previous.length)
			return false;
		for (name in current)
			if (previous.indexOf(name) < 0)
				return false;
		return true;
	}

	public function describedHolds(declarations:DeclarationIndex, functions:Array<IrFunction>,
			references:(IrFunction) -> IrStaticReferences, also:Null<Array<String>>):Bool {
		if (!describedKept || describedDeclarations != declarations
			|| describedDeclarationsRevision != declarations.revision)
			return false;
		var alsoList = also ?? [];
		if (alsoList != describedAlso && !sameStrings(alsoList, describedAlso))
			return false;
		// Fast path: when function count matches, check only functions whose object identity changed.
		if (functions.length == describedFunctions.length && describedPerFn.length == functions.length) {
			var changed:Null<Array<Int>> = null;
			var allSame = true;
			for (index in 0...functions.length)
				if (functions[index] != describedFunctions[index]) {
					if (!sameDescribedSet(describedPerFn[index], references(functions[index]))) {
						allSame = false;
						break;
					}
					if (changed == null)
						changed = [index];
					else
						changed.push(index);
				}
			if (allSame) {
				if (changed != null)
					for (index in changed)
						describedFunctions[index] = functions[index];
				return true;
			}
		}
		// Slow path: compare the set of `DESCRIBED` references across `functions`.
		var seen = new SymbolMap<Bool>(), count = 0;
		var perFn:Array<Null<Array<String>>> = [];
		perFn.resize(functions.length);
		for (fnIndex in 0...functions.length) {
			var made = references(functions[fnIndex]);
			var fnList:Null<Array<String>> = null;
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED) {
					var name = made.names[index], nameId = SymbolTable.known(name);
					if (nameId.isNone() || !describedRoots.exists(nameId))
						return false;
					if (fnList == null)
						fnList = [name];
					else if (fnList.indexOf(name) < 0)
						fnList.push(name);
					if (!seen.exists(nameId)) {
						seen.set(nameId, true);
						count++;
					}
				}
			perFn[fnIndex] = fnList;
		}
		if (count != describedRootCount)
			return false;
		describedFunctions = functions.copy();
		describedPerFn = perFn;
		return true;
	}

	public function keepDescribed(declarations:DeclarationIndex, functions:Array<IrFunction>,
			references:(IrFunction) -> IrStaticReferences, also:Null<Array<String>>,
			result:Array<TypeDescriptorContents>):Void {
		describedDeclarations = declarations;
		describedDeclarationsRevision = declarations.revision;
		describedAlso = also ?? [];
		describedFunctions = functions.copy();
		describedPerFn = [];
		describedPerFn.resize(functions.length);
		describedRoots = new SymbolMap<Bool>();
		describedRootCount = 0;
		for (fnIndex in 0...functions.length) {
			var made = references(functions[fnIndex]);
			var fnList:Null<Array<String>> = null;
			for (index in 0...made.kinds.length)
				if (made.kinds[index] == IrStaticReferences.DESCRIBED) {
					var name = made.names[index], nameId = SymbolTable.intern(name);
					if (fnList == null)
						fnList = [name];
					else if (fnList.indexOf(name) < 0)
						fnList.push(name);
					if (!describedRoots.exists(nameId)) {
						describedRoots.set(nameId, true);
						describedRootCount++;
					}
				}
			describedPerFn[fnIndex] = fnList;
		}
		descriptors = result;
		storedDescriptors = null;
		describedKept = true;
	}

	public function keepStoredDescriptors(stored:Array<compiler.types.TypeDescriptorContents.StoredTypeDescriptor>):Void
		storedDescriptors = stored;

	public function checkDescribed(fresh:Array<TypeDescriptorContents>):Void {
		if (descriptors.length != fresh.length)
			throw new InternalError("the kept type descriptors differ in count from the fresh ones");
		for (index in 0...fresh.length) {
			var a = descriptors[index], b = fresh[index];
			if (a.name != b.name || a.base != b.base || !sameStrings(a.ownInstanceFields, b.ownInstanceFields)
				|| !sameStrings(a.classFields, b.classFields) || !sameStrings(a.cases, b.cases))
				throw new InternalError('the kept type descriptor "${a.name}" differs from the fresh one');
		}
	}

	static function sameDescriptorNames(left:Null<Array<TypeDescriptorContents>>,
			right:Array<TypeDescriptorContents>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...right.length)
			if (left[index].name != right[index].name)
				return false;
		return true;
	}

	static function sameDescriptorContents(a:TypeDescriptorContents, b:TypeDescriptorContents):Bool
		return a == b
			|| (a.name == b.name && a.base == b.base && sameStrings(a.ownInstanceFields, b.ownInstanceFields)
			&& sameStrings(a.classFields, b.classFields) && sameStrings(a.cases, b.cases));

	public function isInstanceHolds(natives:Array<IrNative>, currentDescriptors:Array<TypeDescriptorContents>,
			declarations:DeclarationIndex, profile:TargetProfile, facts:ProgramFacts):Bool {
		// `__type_is_instance` depends only on descriptor names and declaration shapes/kinds, never on class fields or
		// methods; `DeclarationIndex.patchClasses` preserves all headers and non-class declarations, so object identity
		// on `declarations` remains valid across member-only patches.
		if (!isInstanceKept || !sameDescriptorNames(isInstanceDescriptors, currentDescriptors)
			|| isInstanceDeclarations != declarations || isInstanceProfile != profile)
			return false;
		var native = findNative(natives, IrTypeDescriptors.IS_INSTANCE);
		if (!sameNative(native, hasIsInstanceNative, isInstanceNativeName, isInstanceNativeResult))
			return false;
		if (native != null) {
			if (!sameSymbolSet(isInstanceGenericClasses, facts.genericClassIds)
				|| !sameSymbolSet(isInstanceValueClasses, facts.valueClassIds)
				|| !sameStringMap(isInstanceOwnerAliasKeys, isInstanceOwnerAliasValues, facts.genericOwnerAliases))
				return false;
		}
		return true;
	}

	public function isInstanceResult(natives:Array<IrNative>):Null<{natives:Array<IrNative>, fn:IrFunction}> {
		var fn = keptIsInstanceFn;
		if (fn == null)
			return null;
		return {
			natives: [for (native in natives) if (native.symbol != IrTypeDescriptors.IS_INSTANCE) native],
			fn: fn
		};
	}

	public function keepIsInstance(natives:Array<IrNative>, currentDescriptors:Array<TypeDescriptorContents>,
			declarations:DeclarationIndex, profile:TargetProfile, facts:ProgramFacts,
			result:Null<{natives:Array<IrNative>, fn:IrFunction}>):Void {
		var native = findNative(natives, IrTypeDescriptors.IS_INSTANCE);
		hasIsInstanceNative = native != null;
		isInstanceNativeName = native == null ? "" : native.name;
		isInstanceNativeResult = native == null ? "" : IrTypeIdentity.text(native.result);
		isInstanceDescriptors = currentDescriptors;
		isInstanceDeclarations = declarations;
		isInstanceProfile = profile;
		isInstanceGenericClasses = native == null ? [] : [for (key in facts.genericClassIds.keys()) key];
		isInstanceValueClasses = native == null ? [] : [for (key in facts.valueClassIds.keys()) key];
		isInstanceOwnerAliasKeys = [];
		isInstanceOwnerAliasValues = [];
		if (native != null)
			for (key => value in facts.genericOwnerAliases) {
				isInstanceOwnerAliasKeys.push(key);
				isInstanceOwnerAliasValues.push(value);
			}
		keptIsInstanceFn = result == null ? null : result.fn;
		isInstanceKept = true;
	}

	public function checkIsInstance(fresh:Null<{natives:Array<IrNative>, fn:IrFunction}>):Void {
		var kept = keptIsInstanceFn;
		if ((kept == null) != (fresh == null))
			throw new InternalError("the kept __type_is_instance helper does not match the fresh one");
		if (kept != null && fresh != null && !IrFunctionStateEquality.same(kept, fresh.fn))
			throw new InternalError("the kept __type_is_instance helper differs from the fresh one");
	}

	public function initializersOf(currentDescriptors:Array<TypeDescriptorContents>,
			checks:Bool = false):Array<IrFunction> {
		var prevDescriptors = initializersDescriptors;
		if (initializersKept && prevDescriptors == currentDescriptors) {
			if (checks) {
				var fresh = IrTypeDescriptors.initializers(currentDescriptors);
				if (fresh.length != keptInitializers.length)
					throw new InternalError("the kept type-descriptor initializers differ in count from the fresh ones");
				for (index in 0...fresh.length)
					if (!IrFunctionStateEquality.same(keptInitializers[index], fresh[index]))
						throw new InternalError('the kept initializer "${keptInitializers[index].name}" differs from the fresh one');
			}
			return keptInitializers.copy();
		}
		var made:Array<IrFunction>;
		if (initializersKept && prevDescriptors != null && prevDescriptors.length == currentDescriptors.length) {
			var partSize = 128;
			var createCount = Std.int((currentDescriptors.length + partSize - 1) / partSize);
			var prevWithBase = prevDescriptors.filter(d -> d.base != null);
			var curWithBase = currentDescriptors.filter(d -> d.base != null);
			var baseCount = Std.int((curWithBase.length + partSize - 1) / partSize);
			if (prevWithBase.length == curWithBase.length && keptInitializers.length == createCount + baseCount) {
				made = [];
				for (p in 0...createCount) {
					var start = p * partSize,
						end = start + partSize < currentDescriptors.length
							? start + partSize : currentDescriptors.length;
					var same = true;
					for (i in start...end)
						if (!sameDescriptorContents(prevDescriptors[i], currentDescriptors[i])) {
							same = false;
							break;
						}
					made.push(same ? keptInitializers[p]
						: IrTypeDescriptors.buildCreatePart(currentDescriptors.slice(start, end),
						IrTypeDescriptors.INITIALIZER + p));
				}
				for (b in 0...baseCount) {
					var start = b * partSize,
						end = start + partSize < curWithBase.length ? start + partSize : curWithBase.length;
					var same = true;
					for (i in start...end)
						if (prevWithBase[i].name != curWithBase[i].name
							|| prevWithBase[i].base != curWithBase[i].base) {
							same = false;
							break;
						}
					var partIdx = createCount + b;
					made.push(same ? keptInitializers[partIdx]
						: IrTypeDescriptors.buildBasePart(curWithBase.slice(start, end),
						IrTypeDescriptors.INITIALIZER + partIdx));
				}
				if (checks) {
					var fresh = IrTypeDescriptors.initializers(currentDescriptors);
					if (fresh.length != made.length)
						throw new InternalError("the patched type-descriptor initializers differ in count from the fresh ones");
					for (index in 0...fresh.length)
						if (!IrFunctionStateEquality.same(made[index], fresh[index]))
							throw new InternalError('the patched initializer "${made[index].name}" differs from the fresh one');
				}
			} else
				made = IrTypeDescriptors.initializers(currentDescriptors);
		} else
			made = IrTypeDescriptors.initializers(currentDescriptors);
		initializersDescriptors = currentDescriptors;
		keptInitializers = made;
		initializersKept = true;
		return made.copy();
	}
}
