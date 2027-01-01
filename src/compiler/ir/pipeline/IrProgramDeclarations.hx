package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrGenerator;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import compiler.ir.Ir.IrObjectMethod;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.types.TypedAst.TypedProgram;

/**
 * Lowers typed declarations into IR program tables: objects, interfaces, enums, natives, C natives,
 * static fields, reflection lists, and native field layouts.
 */
class IrProgramDeclarations {
	/**
	 * The objects of `typed`'s classes, by name, each to its declaration's name: a specialization's is its generic's. A class of
	 * the `runtime` package is how a value is represented (a structure on Wasm, a class value), never the class of a value.
	 */
	public static function classDeclarations(typed:TypedProgram):Map<String, String>
		return [
			for (classDecl in typed.classes)
				if (!classDecl.isNativeValue && !classDecl.isValue
				&& !(classDecl.specializationOrigin ?? classDecl.name).startsWith("runtime."))
				classDecl.name => classDecl.specializationOrigin ?? classDecl.name
		];

	/** `typed`'s enums, by name, each to its declaration's name: a specialization's is its generic's. */
	public static function enumDeclarations(typed:TypedProgram):Map<String, String>
		return [for (enumDecl in typed.enums) enumDecl.name => enumDecl.specializationOrigin ?? enumDecl.name];

	/**
	 * Objects `Reflect` may inspect by field name: classes and anonymous records, not closure storage. `kept` are the structures the
	 * program has besides the typed program's: those only units a warm build did not type met.
	 */
	public static function reflectableObjectsFrom(typed:TypedProgram,
			?kept:Array<compiler.types.TypedAst.TypedAnonymous>):Array<String> {
		var names = [for (classDecl in typed.classes) if (!classDecl.isNativeValue) classDecl.name];
		for (anonymous in typed.anonymousTypes)
			names.push(anonymous.name);
		if (kept != null)
			for (anonymous in kept)
				names.push(anonymous.name);
		// The order reaches the generated reflection functions, and a typed program lists its classes in the order they were typed in:
		// a warm build and a fresh one must see the same list.
		std.Comparison.sort(names);
		return names;
	}

	public static function nativesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrNative>
		return [for (native in typed.natives)
			if ((switch (native.convention) {
				case HashLinkNative: true;
				default: false;
			})) {
				name: native.name,
				library: native.library,
				symbol: native.symbol,
				arguments: [for (argument in native.arguments) generator.lowerType(argument)],
				result: generator.lowerType(native.result)
			}];

	public static function cNativesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrCNative> {
		var result:Array<IrCNative> = [];
		for (native in typed.natives)
			switch native.convention {
				case CNative(signature, blocking):
					result.push({
						name: native.name,
						library: native.library,
						symbol: native.symbol,
						signature: signature,
						pointerOwnership: "unspecified",
						pointerRelease: null,
						pointerLength: null,
						pointerNullable: false,
						arguments: [for (argument in native.arguments) generator.lowerType(argument)],
						argumentModes: [for (_ in native.arguments) Value],
						result: generator.lowerType(native.result),
						blocking: blocking
					});
				case HashLinkNative:
			}
		return result;
	}

	/**
	 * Sorted by name: the typed program lists specialized enums in the order they were first made, which depends on which functions a
	 * session typed (a warm session types fewer than a fresh compiler), and the order is the order of the module's type table.
	 */
	public static function enumsFrom(generator:IrGenerator, typed:TypedProgram):Array<IrEnum> {
		// A payload of type `Void` has no storage (`ProgramFacts.enumVoidPayloads`); a sized one keeps its width, as a result
		// does, and is constructed from and read as its compute type (`IrTypeTools.valueType`).
		var result:Array<IrEnum> = [for (enumDecl in typed.enums) lowerEnum(generator, enumDecl)];
		result.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return result;
	}

	public static function lowerEnum(generator:IrGenerator, enumDecl:compiler.types.TypedAst.TypedEnum):IrEnum
		return {
			name: enumDecl.name,
			isRecursive: enumDecl.isRecursive,
			declaration: enumDecl.specializationOrigin,
			cases: [for (caseDecl in enumDecl.cases)
				{
					name: caseDecl.name,
					params: [for (param in caseDecl.params) if (!param.match(TVoid)) generator.lowerResult(param)]
				}]
		};

	public static function interfacesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrInterface> {
		return [for (interfaceDecl in typed.interfaces)
			{
				name: interfaceDecl.name,
				bases: interfaceDecl.bases,
				methods: [for (method in interfaceDecl.methods)
					{
						name: method.name,
						arguments: [for (argument in method.arguments) generator.lowerType(argument)],
						result: generator.lowerResult(method.result)
					}]
			}];
	}

	/**
	 * The objects of `typed`: its classes' (`classObject`), its closures' cells and environments (`closureObjectsFrom`) and its
	 * structures' (`structureObject`). With `canonicalValuesOnly`, only the value classes whose layout on the canonical ABI differs.
	 */
	public static function objectsFrom(generator:IrGenerator, typed:TypedProgram, ?layoutTarget:String,
			canonicalValuesOnly:Bool = false, printsStructures:Bool = false):Array<IrObject> {
		var abiTarget = layoutTarget == null ? typed.nativeAbiTarget : layoutTarget;
		var objects:Array<IrObject> = [],
			byName = classesByName(typed);
		for (classDecl in typed.classes)
			if (!classDecl.isNativeValue
				&& (!canonicalValuesOnly
				|| (classDecl.isValue
				&& selectedNativeLayout(classDecl.nativeLayouts, typed.nativeAbiTarget) != null
				&& !matchesCanonicalLayout(classDecl, typed.nativeAbiTarget))))
				objects.push(classObject(generator, classDecl, byName.get, abiTarget));
		if (canonicalValuesOnly)
			return objects;
		for (object in closureObjectsFrom(generator, typed.closurePlan))
			objects.push(object);
		for (anonymous in typed.anonymousTypes)
			objects.push(structureObject(generator, anonymous, printsStructures, abiTarget));
		return objects;
	}

	/** The classes of `typed` by name, which `classObject` reads its class's bases and its fields' classes from. */
	public static function classesByName(typed:TypedProgram):Map<String, compiler.types.TypedAst.TypedClass>
		return [for (classDecl in typed.classes) classDecl.name => classDecl];

	/** How many classes `classLookup` looks for one by one before it maps them all. */
	static inline final CLASS_SCANS = 8;

	/**
	 * Gives `typed`'s class of a name, for a caller that looks up a few: the first are found by scanning, as a build that makes a
	 * few classes' objects again costs less that way than with a map of them all.
	 */
	public static function classLookup(typed:TypedProgram):(String) -> Null<compiler.types.TypedAst.TypedClass> {
		var scans = 0, byName:Null<Map<String, compiler.types.TypedAst.TypedClass>> = null;
		return name -> {
			var map = byName;
			if (map == null) {
				if (scans++ < CLASS_SCANS) {
					for (classDecl in typed.classes)
						if (classDecl.name == name)
							return classDecl;
					return null;
				}
				byName = map = classesByName(typed);
			}
			return map.get(name);
		};
	}

	/**
	 * The object of `classDecl`, not a native value, with its layout on `abiTarget`: what it reads besides the class is its bases'
	 * dynamic methods and its fields' classes, which `classNamed` gives, and the generator's facts.
	 */
	public static function classObject(generator:IrGenerator, classDecl:compiler.types.TypedAst.TypedClass,
			classNamed:(String) -> Null<compiler.types.TypedAst.TypedClass>, abiTarget:String):IrObject {
		var nativeLayout = selectedNativeLayout(classDecl.nativeLayouts, abiTarget),
			planner = new IrObjectLayout(!classDecl.isValue && nativeLayout == null, classDecl.base != null);
		for (field in classDecl.fields)
			if (!field.isStatic && hasPhysicalStorage(field)) {
				var layout = nativeFieldLayout(nativeLayout, field.name),
					fieldLayout:Null<IrObjectFieldNativeLayout> = layout == null ? null : {
						offset: layout.offset,
						size: layout.size,
						alignment: layout.alignment,
						signed: isSignedField(field.type, abiTarget),
						inlineRecord: isFlatRecordField(field.type, classNamed, abiTarget)
					};
				var type = declaredType(generator, field.type, abiTarget);
				var nonNull = classDecl.isNullSafe == true
					&& !compiler.types.typing.NullSafety.acceptsNull(field.type)
					&& !field.nullSafetyOff
					&& isNonNullReferenceIrType(type);
				planner.add(field.name, type, fieldLayout, nonNull);
			}
		var fields = planner.finish();
		if (generator.facts.observableStateOwner(classDecl.name) == classDecl.name)
			fields.push({
				name: "$haxeonObservableState",
				type: generator.lowerType(TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.OBSERVABLE_SOURCE),
					[]))
			});
		var erasedArrays = generator.erasedArraysOf(classDecl.name);
		if (erasedArrays != null)
			for (field in erasedArrays.fields)
				if (field.owner == classDecl.name)
					fields.push({name: ProgramFacts.elementsField(field.name), type: TypeRef});
		var dynamicSlots:Map<String, Bool> = [];
		var current:Null<compiler.types.TypedAst.TypedClass> = classDecl;
		while (current != null) {
			for (field in current.fields)
				if (!field.isStatic && field.isDynamicMethod == true)
					dynamicSlots.set(field.name, true);
			final base = current.base;
			current = base == null ? null : classNamed(base);
		}
		var methods:Array<IrObjectMethod> = [];
		for (methodDecl in classDecl.methods)
			if (!methodDecl.isStatic && !methodDecl.isConstructor) {
				var functionName = methodDecl.name;
				var dot = functionName.findLast(".");
				var methodName = dot == null ? functionName : functionName.slice(functionName.indexAfter(dot));
				// A method slot holds the method's dispatch entry when it has one (`DefaultArguments`).
				methods.push({
					name: dynamicSlots.exists(methodName)
						? compiler.ir.gen.IrMethodReferences.dynamicSlot(methodName) : methodName,
					functionName: compiler.ir.IrSymbol.of(methodDecl.dispatchEntry == null
						? functionName : methodDecl.dispatchEntry)
				});
				// HashLink string conversion calls a proto method named `__string`; the runtime reads the
				// String object it returns.
				if (methodName == "toString" && methodDecl.arguments.length == 0
					&& (switch (methodDecl.result) {
						case TString: true;
						default: false;
					}))
						methods.push({
							name: "__string",
							functionName: compiler.ir.IrSymbol.of(functionName)
						});
			}
		if (generator.facts.observableClassFieldCount(classDecl.name) != null)
			methods.push({
				name: compiler.ir.gen.IrValueAndArrayLowering.ObservableReadMethod,
				functionName: compiler.ir.IrSymbol.of(classDecl.name + "."
					+ compiler.ir.gen.IrValueAndArrayLowering.ObservableReadMethod)
			});
		return {
			name: classDecl.name,
			isValue: classDecl.isValue,
			nativeLayout: nativeLayout == null ? null : {
				target: nativeLayout.target,
				size: nativeLayout.size,
				alignment: nativeLayout.alignment
			},
			base: classDecl.base,
			interfaces: classDecl.interfaces,
			fields: fields,
			methods: methods
		};
	}

	public static function isNonNullReferenceIrType(type:IrType):Bool
		return switch type {
			case Obj(_), Array(_), Virtual(_), Structure(_), Function(_, _), Enum(_), Bytes, ManagedBytes,
				Iterator(_): true;
			default: false;
		};

	/**
	 * The objects of the cells and environments of `plan`'s closures. A captured nullable scalar is stored as a class field is,
	 * a flag and a payload (ADR 0023): the generator's builder reads and writes it split.
	 */
	public static function closureObjectsFrom(generator:IrGenerator,
			plan:compiler.types.TypedAst.TypedClosurePlan):Array<IrObject> {
		var objects:Array<IrObject> = [];
		for (cell in plan.storage)
			objects.push({
				name: cell.name,
				isValue: false,
				base: null,
				interfaces: [],
				fields: captureFields([{name: "value", type: generator.lowerType(cell.valueType)}], false),
				methods: []
			});
		for (environment in plan.environments) {
			var task = environment.task;
			objects.push({name: environment.name,
				isValue: false,
				base: task == null ? null : taskBase(generator, task.type),
				interfaces: [],
				fields: captureFields([for (capture in environment.captures)
				{name: capture.field,
				type: generator.lowerType(switch capture.source {
					case CaptureCellLocal(_, cellClass), CaptureCellEnvironmentField(_, cellClass):
						TInstance(NominalKind.Class, DeclarationId.of(cellClass), []);
					default: capture.storageType;
				})}], task != null),
					methods: task == null ? [] : [
						{name: "step", functionName: compiler.ir.IrSymbol.of(task.step)}
					]});
		}
		return objects;
	}

	/** `fields` of a cell or an environment as it stores them: `fields` itself unless one holds a nullable scalar. */
	static function captureFields(fields:Array<IrObjectField>, hasBase:Bool):Array<IrObjectField> {
		if (!fields.any(field -> IrNullableScalarFlow.inner(IrTypeTools.valueType(field.type)) != null))
			return fields;
		var layout = new IrObjectLayout(true, hasBase);
		for (field in fields)
			layout.add(field.name, field.type, null);
		return layout.finish();
	}

	/** The name of the class that a task of type `type` extends: the declared one, which is erased, where its result type is. */
	static function taskBase(generator:IrGenerator, type:CompilerType):String
		return switch generator.lowerType(type) {
			case Obj(name): name.name();
			case Dyn if (type.match(TInstance(NominalKind.Class, _, _))): compiler.core.StdlibNames.ASYNC_TASK;
			case other: throw new compiler.core.InternalError('An async body runs as $other, which is no class');
		};

	/**
	 * The object of structure `anonymous`, its fields in its order. With `printsStructures` (a compile that has the `__std_string`
	 * intrinsic) it has the `__string` method `anonymousString` generates. Its optional fields are listed, for reflection to hide
	 * one that holds null.
	 */
	public static function structureObject(generator:IrGenerator, anonymous:compiler.types.TypedAst.TypedAnonymous,
			printsStructures:Bool, abiTarget:String):IrObject {
		var optional = [for (field in anonymous.fields) if (field.optional) field.name];
		return {
			name: anonymous.name,
			isValue: false,
			base: null,
			interfaces: [],
			// A sized scalar keeps its width, as a class field's does.
			fields: [for (field in anonymous.fields)
				{name: field.name, type: declaredType(generator, field.type, abiTarget)}],
			methods: printsStructures
				? [{
					name: "__string",
					functionName: compiler.ir.IrSymbol
						.of(IrProgramInitializers.anonymousStringName(anonymous.name))
				}] : [],
			optionalFields: optional.length == 0 ? null : optional
		};
	}

	/** Reuse field data when the target and canonical layouts have the same physical representation. */
	public static function matchesCanonicalLayout(classDecl:compiler.types.TypedAst.TypedClass, target:String):Bool {
		var current = selectedNativeLayout(classDecl.nativeLayouts, target),
			canonical = selectedNativeLayout(classDecl.nativeLayouts, IrInlineEnumLayout.CANONICAL_ABI);
		if (current == null
			|| canonical == null
			|| current.size != canonical.size
			|| current.alignment != canonical.alignment
			|| current.fields.length != canonical.fields.length)
			return false;
		for (i in 0...current.fields.length) {
			var left = current.fields[i], right = canonical.fields[i];
			if (left.name != right.name || left.offset != right.offset || left.size != right.size
				|| left.alignment != right.alignment)
				return false;
		}
		for (field in classDecl.fields)
			if (!field.isStatic
				&& hasPhysicalStorage(field)
				&& isSignedField(field.type, target) != isSignedField(field.type, IrInlineEnumLayout.CANONICAL_ABI))
				return false;
		return true;
	}

	public static function selectedNativeLayout(layouts:std.collections.ReadonlyArray<TypedNativeLayout>,
			target:String):Null<TypedNativeLayout> {
		for (layout in layouts)
			if (layout.target == target)
				return layout;
		return null;
	}

	static function nativeFieldLayout(layout:Null<TypedNativeLayout>,
			fieldName:String):Null<compiler.types.TypedAst.TypedNativeFieldLayout> {
		if (layout == null)
			return null;
		for (field in layout.fields)
			if (field.name == fieldName)
				return field;
		throw new InternalError('Missing Flat field layout "${layout.target}:$fieldName"');
	}

	static function isFlatRecordField(type:CompilerType,
			classNamed:(String) -> Null<compiler.types.TypedAst.TypedClass>,
			target:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): var declaration = classNamed(name.name);
				declaration != null && declaration.isFlat && selectedNativeLayout(declaration.nativeLayouts,
					target) != null;
			case _: false;
		};

	static function isSignedField(type:CompilerType, target:String):Bool
		return switch type {
			case TInt | TInt64: true;
			case TNativeScalar("c_wchar"): compiler.ffi.hxi.HxiAbi.forTarget(target).wcharBits != 16;
			case TNativeScalar(name):
				name == "i8"
					|| name == "i16"
					|| name == "i64"
					|| name == "c_schar"
					|| name == "c_short"
					|| name == "c_int"
					|| name == "c_long"
					|| name == "c_long_long";
			case TAbstract(_, _, representation): isSignedField(representation, target);
			case _: false;
		};

	/**
	 * The IR type a field of `type` is declared with on `target`: a sized integer, or a C scalar narrower than the register it
	 * computes in, keeps its width, and a `Null` one its payload's (docs/design/DECLARED_WIDTHS.md). A C scalar whose width no
	 * type held in its compute type says (a 4-byte `c_long`, computed in I64) is held register-wide; a C record's layout still
	 * stores it at its width.
	 */
	public static function declaredType(generator:IrGenerator, type:CompilerType, target:String):IrType {
		var width = switch TypeRelations.abstractRepresentation(type) {
			case TNullable(inner):
				var payload = scalarWidth(inner, target);
				payload == null ? null : Nullable(payload);
			default: scalarWidth(type, target);
		};
		return width ?? generator.lowerType(type);
	}

	/** The width type of the scalar `type` on `target`, or null when it is held at its register's width. */
	static function scalarWidth(type:CompilerType, target:String):Null<IrType>
		return switch TypeRelations.abstractRepresentation(type) {
			case TNativeScalar("i8" | "c_schar"): I8;
			case TNativeScalar("u8" | "c_uchar" | "c_char"): U8;
			case TNativeScalar("i16" | "c_short"): I16;
			case TNativeScalar("u16" | "c_ushort"): U16;
			case TNativeScalar("u32"): U32;
			case TNativeScalar("u64"): U64;
			case TNativeScalar("c_wchar"): compiler.ffi.hxi.HxiAbi.forTarget(target).wcharBits == 16 ? U16 : null;
			default: null;
		};

	/** A property is stored when either side accesses it directly, or when `@:isVar` asks accessors to keep a backing field. */
	public static function hasPhysicalStorage(field:compiler.types.TypedAst.TypedField):Bool {
		if (hasDirectFieldAccess(field.readAccess) || hasDirectFieldAccess(field.writeAccess))
			return true;
		for (metadata in field.metadata)
			if (metadata.name == "isVar")
				return true;
		return false;
	}

	static function hasDirectFieldAccess(access:Null<compiler.syntax.Ast.AstFieldAccess>):Bool
		return switch access {
			case GetAccess, SetAccess, NeverAccess: false;
			default: true;
		};

	/** The static fields of `typed`'s classes, and of the program's type descriptors (`IrTypeDescriptors.described`). */
	public static function staticFieldsFrom(generator:IrGenerator, typed:TypedProgram,
			descriptors:Array<compiler.types.TypeDescriptorContents>):Array<IrStaticField> {
		var result = compiler.ir.passes.objects.IrTypeDescriptors.staticFields(descriptors);
		for (classDecl in typed.classes)
			for (field in classDecl.fields) {
				if (field.isStatic && !field.isInline) {
					var type = generator.lowerType(field.type);
					var nonNull = classDecl.isNullSafe == true
						&& TypedAstTools.hasInitializer(field)
						&& !compiler.types.typing.NullSafety.acceptsNull(field.type)
						&& !field.nullSafetyOff
						&& isNonNullReferenceIrType(type);
					result.push(nonNull ? {
						name: classDecl.name + "." + field.name,
						type: type,
						nonNull: true
					} : {
						name: classDecl.name + "." + field.name,
						type: type
					});
				}
			}
		result.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		return result;
	}
}

/**
 * The lowered declaration tables of the last build (`FrontendIrAssemblyPhase.assembleTables`), kept in `IrStageMemos` while
 * what each was lowered from (`ProgramFacts` and the typed declarations) holds: a warm body-only edit reuses `natives`,
 * `cNatives`, `interfaces`, `enums`, `staticFields`, and `reflectable` instead of re-lowering and re-sorting them.
 */
class IrDeclarationTablesKept {
	var nativesFacts:Null<ProgramFacts> = null;
	var nativesInput:Null<Array<compiler.types.TypedAst.TypedNative>> = null;
	var keptNatives:Array<IrNative> = [];
	var cNativesFacts:Null<ProgramFacts> = null;
	var cNativesInput:Null<Array<compiler.types.TypedAst.TypedNative>> = null;
	var keptCNatives:Array<IrCNative> = [];

	var interfacesFacts:Null<ProgramFacts> = null;
	var interfacesInput:Null<Array<compiler.types.TypedAst.TypedInterface>> = null;
	var keptInterfaces:Array<IrInterface> = [];
	var keptInterfacesByName:Map<String, IrInterface> = [];

	var enumsFacts:Null<ProgramFacts> = null;
	var enumsInput:Null<Array<compiler.types.TypedAst.TypedEnum>> = null;
	var keptEnums:Array<IrEnum> = [];
	var keptEnumsByName:Map<String, IrEnum> = [];

	var staticFieldsFacts:Null<ProgramFacts> = null;
	var staticFieldsDescriptors:Null<Array<compiler.types.TypeDescriptorContents>> = null;
	var staticFieldsClasses:Null<Array<compiler.types.TypedAst.TypedClass>> = null;
	var keptStaticFields:Array<IrStaticField> = [];

	var reflectableClasses:Null<Array<compiler.types.TypedAst.TypedClass>> = null;
	var reflectableAnonymous:Null<Array<compiler.types.TypedAst.TypedAnonymous>> = null;
	var reflectableKept:Null<Array<compiler.types.TypedAst.TypedAnonymous>> = null;
	var keptReflectable:Array<String> = [];

	public function new() {}

	public function clear():Void {
		nativesFacts = null;
		nativesInput = null;
		keptNatives = [];
		cNativesFacts = null;
		cNativesInput = null;
		keptCNatives = [];
		interfacesFacts = null;
		interfacesInput = null;
		keptInterfaces = [];
		keptInterfacesByName = [];
		enumsFacts = null;
		enumsInput = null;
		keptEnums = [];
		keptEnumsByName = [];
		staticFieldsFacts = null;
		staticFieldsDescriptors = null;
		staticFieldsClasses = null;
		keptStaticFields = [];
		reflectableClasses = null;
		reflectableAnonymous = null;
		reflectableKept = null;
		keptReflectable = [];
	}

	static function sameTypedNatives(left:Null<Array<compiler.types.TypedAst.TypedNative>>,
			right:Array<compiler.types.TypedAst.TypedNative>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameTypedInterfaces(left:Null<Array<compiler.types.TypedAst.TypedInterface>>,
			right:Array<compiler.types.TypedAst.TypedInterface>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameTypedEnumsOrMatches(left:Null<Array<compiler.types.TypedAst.TypedEnum>>,
			right:Array<compiler.types.TypedAst.TypedEnum>, generator:IrGenerator,
			keptByName:Map<String, IrEnum>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		var dirty = 0;
		for (index in 0...left.length)
			if (left[index] != right[index]) {
				dirty++;
				if (dirty > 32)
					return false;
				var decl = right[index];
				if (decl.name != left[index].name)
					return false;
				var prev = keptByName.get(decl.name),
					lowered = IrProgramDeclarations.lowerEnum(generator, decl);
				if (prev == null || !compiler.ir.IrDeclarationEquality.sameEnum(prev, lowered))
					return false;
			}
		return true;
	}

	static function sameClassStaticFields(left:compiler.types.TypedAst.TypedClass,
			right:compiler.types.TypedAst.TypedClass, generator:IrGenerator):Bool {
		if (left == right)
			return true;
		if (left.name != right.name || (left.isNullSafe == true) != (right.isNullSafe == true))
			return false;
		if (left.fields == right.fields)
			return true;
		var lf = left.fields, rf = right.fields, li = 0, ri = 0;
		while (true) {
			while (li < lf.length && (!lf[li].isStatic || lf[li].isInline))
				li++;
			while (ri < rf.length && (!rf[ri].isStatic || rf[ri].isInline))
				ri++;
			var lDone = li >= lf.length, rDone = ri >= rf.length;
			if (lDone || rDone)
				return lDone == rDone;
			var lField = lf[li], rField = rf[ri];
			if (lField.name != rField.name
				|| TypedAstTools.hasInitializer(lField) != TypedAstTools.hasInitializer(rField)
				|| compiler.types.typing.NullSafety.acceptsNull(lField.type)
				!= compiler.types.typing.NullSafety.acceptsNull(rField.type)
				|| lField.nullSafetyOff != rField.nullSafetyOff
				|| !compiler.ir.IrTypeIdentity.same(generator.lowerType(lField.type),
				generator.lowerType(rField.type)))
				return false;
			li++;
			ri++;
		}
	}

	static function sameStaticFieldClasses(left:Null<Array<compiler.types.TypedAst.TypedClass>>,
			right:Array<compiler.types.TypedAst.TypedClass>, generator:IrGenerator):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!sameClassStaticFields(left[index], right[index], generator))
				return false;
		return true;
	}

	static function sameReflectableClasses(left:Null<Array<compiler.types.TypedAst.TypedClass>>,
			right:Array<compiler.types.TypedAst.TypedClass>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a != b && (a.name != b.name || a.isNativeValue != b.isNativeValue))
				return false;
		}
		return true;
	}

	static function sameAnonymousNames(left:Null<Array<compiler.types.TypedAst.TypedAnonymous>>,
			right:Array<compiler.types.TypedAst.TypedAnonymous>):Bool {
		if (left == right)
			return true;
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index] && left[index].name != right[index].name)
				return false;
		return true;
	}

	public function nativesOf(generator:IrGenerator, typed:TypedProgram, checks:Bool):Array<IrNative> {
		if (nativesFacts == generator.facts && sameTypedNatives(nativesInput, typed.natives)) {
			if (checks) {
				var fresh = IrProgramDeclarations.nativesFrom(generator, typed);
				if (fresh.length != keptNatives.length)
					throw new InternalError("--check-reuse: kept IrNatives count differs from fresh");
				for (index in 0...fresh.length)
					if (!compiler.ir.IrDeclarationEquality.sameNative(keptNatives[index], fresh[index]))
						throw new InternalError('--check-reuse: kept IrNative "${keptNatives[index].name}" differs from fresh');
			}
			nativesInput = typed.natives;
			return keptNatives;
		}
		var made = IrProgramDeclarations.nativesFrom(generator, typed);
		nativesFacts = generator.facts;
		nativesInput = typed.natives;
		keptNatives = made;
		return made;
	}

	public function cNativesOf(generator:IrGenerator, typed:TypedProgram, checks:Bool):Array<IrCNative> {
		if (cNativesFacts == generator.facts && sameTypedNatives(cNativesInput, typed.natives)) {
			if (checks) {
				var fresh = IrProgramDeclarations.cNativesFrom(generator, typed);
				if (fresh.length != keptCNatives.length)
					throw new InternalError("--check-reuse: kept IrCNatives count differs from fresh");
				for (index in 0...fresh.length)
					if (!compiler.ir.IrDeclarationEquality.sameCNative(keptCNatives[index], fresh[index]))
						throw new InternalError('--check-reuse: kept IrCNative "${keptCNatives[index].name}" differs from fresh');
			}
			cNativesInput = typed.natives;
			return keptCNatives;
		}
		var made = IrProgramDeclarations.cNativesFrom(generator, typed);
		cNativesFacts = generator.facts;
		cNativesInput = typed.natives;
		keptCNatives = made;
		return made;
	}

	public function interfacesOf(generator:IrGenerator, typed:TypedProgram, checks:Bool):Array<IrInterface> {
		if (interfacesFacts == generator.facts && sameTypedInterfaces(interfacesInput, typed.interfaces)) {
			if (checks) {
				var fresh = IrProgramDeclarations.interfacesFrom(generator, typed);
				if (fresh.length != keptInterfaces.length)
					throw new InternalError("--check-reuse: kept IrInterfaces count differs from fresh");
				for (index in 0...fresh.length)
					if (!compiler.ir.IrDeclarationEquality.sameInterface(keptInterfaces[index], fresh[index]))
						throw new InternalError('--check-reuse: kept IrInterface "${keptInterfaces[index].name}" differs from fresh');
			}
			interfacesInput = typed.interfaces;
			return keptInterfaces.copy();
		}
		var made = IrProgramDeclarations.interfacesFrom(generator, typed);
		if (!checks && keptInterfaces.length > 0)
			for (index in 0...made.length) {
				var prev = keptInterfacesByName.get(made[index].name);
				if (prev != null && compiler.ir.IrDeclarationEquality.sameInterface(prev, made[index]))
					made[index] = prev;
			}
		interfacesFacts = generator.facts;
		interfacesInput = typed.interfaces;
		keptInterfaces = made;
		keptInterfacesByName = [for (entry in made) entry.name => entry];
		return made.copy();
	}

	public function enumsOf(generator:IrGenerator, typed:TypedProgram, checks:Bool):Array<IrEnum> {
		if (enumsFacts == generator.facts
			&& sameTypedEnumsOrMatches(enumsInput, typed.enums, generator, keptEnumsByName)) {
			if (checks) {
				var fresh = IrProgramDeclarations.enumsFrom(generator, typed);
				if (fresh.length != keptEnums.length)
					throw new InternalError("--check-reuse: kept IrEnums count differs from fresh");
				for (index in 0...fresh.length)
					if (!compiler.ir.IrDeclarationEquality.sameEnum(keptEnums[index], fresh[index]))
						throw new InternalError('--check-reuse: kept IrEnum "${keptEnums[index].name}" differs from fresh');
			}
			enumsInput = typed.enums;
			return keptEnums.copy();
		}
		var made = IrProgramDeclarations.enumsFrom(generator, typed);
		if (!checks && keptEnums.length > 0)
			for (index in 0...made.length) {
				var prev = keptEnumsByName.get(made[index].name);
				if (prev != null && compiler.ir.IrDeclarationEquality.sameEnum(prev, made[index]))
					made[index] = prev;
			}
		enumsFacts = generator.facts;
		enumsInput = typed.enums;
		keptEnums = made;
		keptEnumsByName = [for (entry in made) entry.name => entry];
		return made.copy();
	}

	public function staticFieldsOf(generator:IrGenerator, typed:TypedProgram,
			descriptors:Array<compiler.types.TypeDescriptorContents>, checks:Bool):Array<IrStaticField> {
		if (staticFieldsFacts == generator.facts && staticFieldsDescriptors == descriptors
			&& sameStaticFieldClasses(staticFieldsClasses, typed.classes, generator)) {
			if (checks) {
				var fresh = IrProgramDeclarations.staticFieldsFrom(generator, typed, descriptors);
				if (fresh.length != keptStaticFields.length)
					throw new InternalError("--check-reuse: kept IrStaticFields count differs from fresh");
				for (index in 0...fresh.length)
					if (!compiler.ir.IrDeclarationEquality.sameStaticField(keptStaticFields[index], fresh[index]))
						throw new InternalError('--check-reuse: kept IrStaticField "${keptStaticFields[index].name}" differs from fresh');
			}
			staticFieldsClasses = typed.classes;
			return keptStaticFields.copy();
		}
		var made = IrProgramDeclarations.staticFieldsFrom(generator, typed, descriptors);
		staticFieldsFacts = generator.facts;
		staticFieldsDescriptors = descriptors;
		staticFieldsClasses = typed.classes;
		keptStaticFields = made;
		return made.copy();
	}

	public function reflectableOf(typed:TypedProgram, kept:Array<compiler.types.TypedAst.TypedAnonymous>,
			checks:Bool):Array<String> {
		if (sameReflectableClasses(reflectableClasses, typed.classes)
			&& sameAnonymousNames(reflectableAnonymous, typed.anonymousTypes)
			&& sameAnonymousNames(reflectableKept, kept)) {
			if (checks) {
				var fresh = IrProgramDeclarations.reflectableObjectsFrom(typed, kept);
				if (fresh.length != keptReflectable.length)
					throw new InternalError("--check-reuse: kept reflectable objects count differs from fresh");
				for (index in 0...fresh.length)
					if (keptReflectable[index] != fresh[index])
						throw new InternalError('--check-reuse: kept reflectable object "${keptReflectable[index]}" differs from fresh');
			}
			reflectableClasses = typed.classes;
			reflectableAnonymous = typed.anonymousTypes;
			reflectableKept = kept;
			return keptReflectable.copy();
		}
		var made = IrProgramDeclarations.reflectableObjectsFrom(typed, kept);
		reflectableClasses = typed.classes;
		reflectableAnonymous = typed.anonymousTypes;
		reflectableKept = kept;
		keptReflectable = made;
		return made.copy();
	}
}
