package compiler.ir.passes.objects;

import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrStaticField;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrProviders;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeDescriptorContents;
import compiler.types.TypedAst.TypeTestKind;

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

	/** The natives std declares that the compiler makes per program, before any backend sees them. */
	public static function generatedSymbols():Array<String>
		return [CLASS_OF, ENUM_OF, ENUM_INDEX, ENUM_PARAMETERS, IS_INSTANCE];

	/**
	 * The function that implements `IS_INSTANCE` when `natives` declare it, with the natives left; null when no code tests
	 * against a held type. It compares the held descriptor with each of `descriptors`, the types the program has as values,
	 * which are the only ones a variable can hold, so they are few; the one it is runs `test` (`IrGenerator.typeTest`) of the
	 * type's runtime type (`typeOf`), so the answer is the one `value is T` gives. Only a class is a value's exact type.
	 */
	public static function isInstance(natives:Array<IrNative>, descriptors:Array<TypeDescriptorContents>,
			typeOf:String->Null<CompilerType>,
			test:(compiler.ir.model.IrInstructionBuilder, IrValue, CompilerType, TypeTestKind) -> IrValue):Null<{
				natives:Array<IrNative>,
				fn:IrFunction
			}> {
		var native = nativeOf(natives, IS_INSTANCE);
		if (native == null)
			return null;
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			type = builder.argument("type", Obj(StdlibNames.TYPE_DESCRIPTOR)),
			exact = builder.argument("exact", Bool);
		for (descriptor in descriptors) {
			var target = typeOf(descriptor.name);
			if (target == null)
				continue;
			var matched = builder.createBlock(),
				next = builder.createBlock(),
				exactly = builder.createBlock(),
				instance = builder.createBlock();
			builder.branch(builder.call(IrReferenceIdentity.NAME, [type, builder.typeDescriptor(descriptor.name)],
				Bool),
				matched, next);
			builder.select(matched);
			builder.branch(exact, exactly, instance);
			builder.select(exactly);
			builder.returnValue(target.match(TInstance(NominalKind.Class, _, _)) ? test(builder, value, target,
				Exact) : builder.constBool(false));
			builder.select(instance);
			builder.returnValue(test(builder, value, target, Instance));
			builder.select(next);
		}
		builder.returnValue(builder.constBool(false));
		return {
			natives: [for (other in natives) if (other != native) other],
			fn: builder.finish(native.name, native.result, Ordinary)
		};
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
	public static function ofValues(natives:Array<IrNative>, objects:Array<IrObject>, classes:Void->Map<String, String>,
			enums:Void->Map<String, String>, programFunctions:Array<IrFunction>,
			layouts:Void->Array<IrEnum>):Null<ClassOf> {
		var classNative = nativeOf(natives, CLASS_OF),
			enumNative = nativeOf(natives, ENUM_OF),
			indexNative = nativeOf(natives, ENUM_INDEX),
			parametersNative = nativeOf(natives, ENUM_PARAMETERS);
		if (classNative == null && enumNative == null && indexNative == null && parametersNative == null)
			return null;
		var functions:Array<IrFunction> = [], declared:Map<String, Bool> = [];
		if (classNative != null)
			functions.push(classOf(classNative, objects, classes(), declared));
		if (enumNative != null)
			functions.push(enumOf(enumNative, enums(), declared));
		if (indexNative != null) {
			var arms:Map<String, (IrBuilder, IrValue) -> IrValue> = [];
			for (name in enums().keys())
				arms.set(name, (builder, value) -> builder.enumIndex(value));
			functions.push(byEnum(indexNative, enums(), arms));
		}
		if (parametersNative != null) {
			// An enum with no argument has none to read: null, which `runtime.EnumOf` gives as `[]`.
			var arms:Map<String, (IrBuilder, IrValue) -> IrValue> = [], result = parametersNative.result;
			for (layout in layouts())
				if (!Lambda.exists(layout.cases, constructor -> constructor.params.length != 0))
					arms.set(layout.name, (builder, value) -> builder.constNull(result));
			for (fn in programFunctions)
				switch [fn.provides, fn.arguments.length == 1 ? fn.arguments[0].type : null] {
					case [Serves(_, operation), Enum(name)] if (IrProviders.base(operation) == ReflectParameters):
						var helper = fn.name, result = fn.result;
						arms.set(name, (builder, value) -> builder.call(helper, [value], result));
					default:
				}
			functions.push(byEnum(parametersNative, enums(), arms));
		}
		var declarations = [for (declaration in declared.keys()) declaration];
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
			arms:Map<String, (IrBuilder, IrValue) -> IrValue>):IrFunction {
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			names = [for (name in enums.keys()) name];
		names.sort((left, right) -> {
			var leftGeneric = (enums.get(left) ?? left) == left, rightGeneric = (enums.get(right) ?? right) == right;
			return leftGeneric == rightGeneric ? Reflect.compare(left, right) : leftGeneric ? 1 : -1;
		});
		for (name in names) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call("__std_is_exact_type", [value, builder.typeValue(Enum(name))], Bool), matched,
				next);
			builder.select(matched);
			var arm = arms.get(name);
			if (arm == null)
				builder.throwValue(builder.toDyn(builder.constString('No reader of the enum "${enums.get(name) ?? name}"')));
			else
				builder.returnValue(arm(builder, builder.safeCast(value, Enum(name))));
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
			?references:IrFunction->IrStaticReferences):Array<IrNative> {
		var generated = generatedSymbols(), owners:Array<String> = [], called:Map<String, Bool> = [];
		for (native in natives)
			if (generated.indexOf(native.symbol) >= 0) {
				var owner = native.name.substr(0, native.name.lastIndexOf(".") + 1);
				if (owners.indexOf(owner) < 0)
					owners.push(owner);
			}
		if (owners.length == 0)
			return natives;
		var referencesOf = references ?? IrStaticReferences.of;
		for (fn in functions)
			for (owner in owners)
				if (StringTools.startsWith(fn.name, owner)) {
					var made = referencesOf(fn);
					for (index in 0...made.kinds.length)
						if (made.kinds[index] == IrStaticReferences.CALLED)
							called.set(made.names[index], true);
					break;
				}
		return [
			for (native in natives)
				if (generated.indexOf(native.symbol) < 0 || called.exists(native.name)) native
		];
	}

	/**
	 * `functions` without the readers of enum arguments when `natives` do not declare `ENUM_PARAMETERS`, whose function alone
	 * calls them: typed for every enum with arguments whose values reach `Dynamic`, they are part of a program that reads
	 * them, and of no other.
	 */
	public static function withoutUnreadParameters(natives:Array<IrNative>,
			functions:Array<IrFunction>):Array<IrFunction> {
		if (nativeOf(natives, ENUM_PARAMETERS) != null)
			return functions;
		return [for (fn in functions)
			switch fn.provides {
				case Serves(_, operation) if (IrProviders.base(operation) == ReflectParameters): continue;
				default: fn;
			}];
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
	static function enumOf(native:IrNative, enums:Map<String, String>, declarations:Map<String, Bool>):IrFunction {
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			names = [for (name in enums.keys()) name];
		names.sort(Reflect.compare);
		for (name in names) {
			var declaration = enums.get(name), matched = builder.createBlock(), next = builder.createBlock();
			declarations.set(declaration, true);
			builder.branch(builder.call("__std_is_of_type", [value, builder.typeValue(Enum(name))], Bool), matched,
				next);
			builder.select(matched);
			builder.returnValue(builder.typeDescriptor(declaration));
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
			declarations:Map<String, Bool>):IrFunction {
		var byHash:Map<Int, Array<String>> = [];
		for (object in objects)
			if (!object.isValue && classes.exists(object.name)) {
				var hash = IrTypeIdentity.id(Obj(object.name)), group = byHash.get(hash);
				if (group == null)
					byHash.set(hash, group = []);
				group.push(object.name);
				declarations.set(classes.get(object.name), true);
			}
		var builder = new IrBuilder(),
			value = builder.argument("value", Dyn),
			missing = builder.createBlock(),
			hash = builder.call(OBJECT_TYPE_HASH, [value], I32);
		IrTypeHashDispatch.emit(builder, hash, [for (key in byHash.keys()) key], key -> {
			var group = byHash.get(key) ?? [];
			group.sort(Reflect.compare);
			for (name in group) {
				var matched = builder.createBlock(), next = builder.createBlock();
				builder.branch(builder.call("__std_is_exact_type", [value, builder.typeValue(Obj(name))], Bool),
					matched,
					next);
				builder.select(matched);
				builder.returnValue(builder.typeDescriptor(classes.get(name)));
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
			case StdlibNames.INT64: return TInt64;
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

	/** The static field that holds `declaration`'s descriptor; the dots of its path would read as an owner, so they are colons. */
	public static function global(declaration:String):String
		return StdlibNames.TYPE_DESCRIPTOR + "." + FIELD_PREFIX + declaration.split(".").join(":");

	/** The descriptors `functions` read, and `also`, with the bases they name, sorted by declaration. */
	public static function described(functions:Array<IrFunction>, contentsOf:String->TypeDescriptorContents,
			?references:IrFunction->IrStaticReferences, ?also:Array<String>):Array<TypeDescriptorContents> {
		var referencesOf = references ?? IrStaticReferences.of,
			seen:Map<String, Bool> = [],
			result:Array<TypeDescriptorContents> = [];
		function add(declaration:String):Void
			while (declaration != null && !seen.exists(declaration)) {
				seen.set(declaration, true);
				var contents = contentsOf(declaration);
				result.push(contents);
				declaration = contents.base;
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
				{name: global(descriptor.name), type: Obj(StdlibNames.TYPE_DESCRIPTOR)}
		];

	/**
	 * The boot functions that make the descriptors, in the order they run: each makes up to `PART` descriptors, then each sets
	 * the bases of up to `PART`, read from the globals, as a base may be made by a later part. They set the fields directly: no
	 * program constructs a descriptor, so the class's constructor need not exist. A list is one string, split when a program
	 * asks for it. One function for thousands of descriptors cost HashLink's JIT more than a gigabyte to compile.
	 */
	public static function initializers(descriptors:Array<TypeDescriptorContents>):Array<IrFunction> {
		var parts:Array<IrFunction> = [];
		function part(all:Array<TypeDescriptorContents>, fill:IrBuilder->Array<TypeDescriptorContents>->Void):Void
			for (index in 0...Std.int((all.length + PART - 1) / PART)) {
				var builder = new IrBuilder();
				fill(builder, all.slice(index * PART, (index + 1) * PART));
				builder.returnValue(builder.constVoid());
				parts.push(builder.finish(INITIALIZER + parts.length, Void, Ordinary));
			}
		part(descriptors, (builder, chunk) -> for (descriptor in chunk) {
			var value = builder.newObject(StdlibNames.TYPE_DESCRIPTOR);
			builder.fieldSet(value, "name", builder.constString(descriptor.name));
			builder.fieldSet(value, "ownInstanceFieldList",
				builder.constString(descriptor.ownInstanceFields.join(SEPARATOR)));
			builder.fieldSet(value, "classFieldList", builder.constString(descriptor.classFields.join(SEPARATOR)));
			builder.fieldSet(value, "caseList", builder.constString(descriptor.cases.join(SEPARATOR)));
			builder.globalSet(global(descriptor.name), value);
		});
		part(descriptors.filter(descriptor -> descriptor.base != null), (builder, chunk) -> for (descriptor in chunk)
			builder.fieldSet(builder.globalGet(global(descriptor.name), Obj(StdlibNames.TYPE_DESCRIPTOR)), "base",
			builder.globalGet(global(descriptor.base), Obj(StdlibNames.TYPE_DESCRIPTOR))));
		return parts;
	}
}

/** What `IrTypeDescriptors.ofValues` made: the program's natives without the ones it implements, and the functions that do. */
typedef ClassOf = {
	final natives:Array<IrNative>;
	final functions:Array<IrFunction>;

	/** The declarations it reads the descriptors of. */
	final declarations:Array<String>;
}
