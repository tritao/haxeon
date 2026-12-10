package compiler.ir.pipeline;

import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.model.IrFunction;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeTools;
import compiler.core.InternalError;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.runtime.RuntimeType;
import compiler.types.Type.NominalKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.Ir.IrCNativeArgumentMode;
import compiler.types.TypedAst.NativeConvention;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.Ir.IrObjectFieldNativeLayout;
import compiler.ir.model.Ir.IrObjectMethod;
import compiler.ir.model.Ir.IrInterface;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrStaticField;
import compiler.core.StdlibNames;
import compiler.ir.passes.nullability.IrNullableScalarFlow;

/** What an assembly is for, which decides what it may drop and how it lays classes out. */
enum abstract IrAssemblyMode(Int) {
	/** A build that keeps no running module: it prunes what its entry does not reach. */
	var Plain;

	/** A live build: its module is patched in place, and it can be handed another load's objects. */
	var Live;

	/** The whole program, every function kept (`generate`): for a test or a tool that reads the IR the typer made. */
	var Whole;
}

/** Builds complete IR programs and selects their required runtime surface. */
class IrProgramAssembler {
	/** What each function needs of the runtime surface (`IrRuntimeNeeds`). */
	@:processWide("a contribution's declaration, only ever read")
	/** The enums each function names, read at the runtime surface (`IrEnumRuntimeSpecializations.mentionsAt`). */
	@:processWide("a step's declaration, only ever read")
	public static final RUNTIME_MENTIONS = IrEnumRuntimeSpecializations.mentionsAt("runtime-surface");

	public static final RUNTIME_NEEDS =
		new compiler.ir.reuse.IrStageMemos.IrContributionKey<IrRuntimeNeeds>("ir-runtime-needs",
		IrRuntimeNeeds.same, IrRuntimeNeeds.write, IrRuntimeNeeds.readStored);

	/** The function a live build adds to initialize an object's added fields on existing instances. */
	public static inline final LIVE_INITIALIZER:String = "__liveinit";

	/**
	 * The IR of `typed` for `profile`, with none of the IR passes run. `registered` are the natives the compiler was configured
	 * with (`NativeRegistry.irNatives`), which a build assembles beside the program's own.
	 */
	public static function generate(typed:TypedProgram, declarations:compiler.types.DeclarationIndex,
			profile:TargetProfile,
			?registered:Array<IrNative>):IrProgram {
		var bare = new IrGenerator(ProgramFacts.of(typed), profile),
			objects = objectsFrom(bare, typed),
			generator = bare.withObjects(objects);
		var functions = [for (fn in typed.functions) generator.generateFunction(fn)];
		// A class only named as a type (an unread static's) keeps its methods as signatures; with no prune here to drop its
		// object, the object names only the methods this program typed. A constructed class has all of them.
		var typedNames = [for (fn in functions) fn.name => true];
		objects = [
			for (object in objects)
				object.methods.length == 0 ? object : compiler.ir.model.Ir.IrObjectTools.withMethods(object,
				[for (method in object.methods) if (typedNames.exists(method.functionName.name)) method])
		];
		var natives = registered == null ? [] : registered.copy();
		for (native in nativesFrom(generator, typed)) {
			for (existing in natives)
				if (existing.name == native.name)
					throw new InternalError('Native "${native.name}" is declared more than once');
			natives.push(native);
		}
		natives = compiler.ir.passes.objects.IrTypeDescriptors.withoutUncalled(natives, functions);
		functions = compiler.ir.passes.objects.IrTypeDescriptors.withoutUnreadParameters(natives, functions);
		var classOf = compiler.ir.passes.objects.IrTypeDescriptors.ofValues(natives, objects,
			() -> classDeclarations(typed), () -> enumDeclarations(typed), functions,
			() -> enumsFrom(generator, typed));
		if (classOf != null) {
			natives = classOf.natives;
			functions = functions.concat(classOf.functions);
		}
		var descriptors = compiler.ir.passes.objects.IrTypeDescriptors.described(functions,
			name -> compiler.types.TypeDescriptorContents.of(declarations, name), null,
			classOf == null ? null : classOf.declarations);
		// Its arms are the descriptors the program has: made after them, it reads only those.
		var isInstance = compiler.ir.passes.objects.IrTypeDescriptors.isInstance(natives, descriptors,
			name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name), generator.typeTest);
		if (isInstance != null) {
			natives = isInstance.natives;
			functions = functions.concat([isInstance.fn]);
		}
		return assemble(generator, functions, natives, objects, interfacesFrom(generator, typed),
			enumsFrom(generator, typed),
			staticFieldsFrom(generator, typed, descriptors),
			staticInitializersFrom(generator, typed, null, functions, descriptors),
			null,
			cNativesFrom(generator, typed),
			reflectableObjectsFrom(typed), new IrInlineCache(), null, null, Whole);
	}

	/**
	 * The objects of `typed`'s classes, by name, each to its declaration's name: a specialization's is its generic's. A class of
	 * the `runtime` package is how a value is represented (a structure on Wasm, a class value), never the class of a value.
	 */
	public static function classDeclarations(typed:TypedProgram):Map<String, String>
		return [
			for (classDecl in typed.classes)
				if (!classDecl.isNativeValue && !classDecl.isValue
				&& !StringTools.startsWith(classDecl.specializationOrigin ?? classDecl.name, "runtime."))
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
		names.sort(Reflect.compare);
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
	 * The boot functions: `__init` runs every class's `__init__`, then the static field initializers, in bounded parts, in the
	 * order Haxe runs them (`StaticInitializationOrder`). `classOrder` names the classes in module order; without it the typed
	 * program's order is used. Each class the order reaches in a loop is Haxe's warning, added to `warnings` when given.
	 *
	 * With `generated`, a function made from typed fields is asked for by its key, with the fields it initializes, so a session can
	 * give the one it made from the same fields (`FrontendCompilation.bootFunction`): a typed field is the same object while its
	 * initializer's unit is current, and a field belongs to one class.
	 */
	public static function staticInitializersFrom(generator:IrGenerator, typed:TypedProgram,
			classOrder:Null<Array<String>>,
			program:Array<IrFunction>, descriptors:Array<compiler.types.TypeDescriptorContents>,
			?warnings:Array<compiler.core.Diagnostic>,
			?references:IrFunction->StaticInitializationOrder.IrStaticReferences,
			?generated:(String, Array<compiler.types.TypedAst.TypedField>,
		() -> IrFunction) -> IrFunction,
			?column:IrFunctionIndex.IrFunctionColumn, ?kept:StaticInitializationOrder.StaticInitializationKept,
			checks:Bool = false,
			?typeDescriptors:compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept):Array<IrFunction> {
		function made(key:String, from:Array<compiler.types.TypedAst.TypedField>, make:() -> IrFunction):IrFunction
			return generated == null ? make() : generated(key, from, make);
		function assign(classDecl:compiler.types.TypedAst.TypedClass,
				field:compiler.types.TypedAst.TypedField):TypedStatement
			return TStaticFieldAssign(classDecl.name, field.name, field.initializer, field.span);
		function hasInit(field:compiler.types.TypedAst.TypedField):Bool
			return field.initializer != null || field.hasStoredInitializer == true;
		var probes:Map<String, IrFunction> = [];
		for (classDecl in typed.classes)
			for (field in classDecl.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod != true && hasInit(field)) {
					var global = classDecl.name + "." + field.name;
					// Named for its field: a probe is never emitted, and a session keeps each by its name.
					var probe = "__init$probe:" + global;
					probes.set(global, made(probe, [field],
						() -> initializerFunction(generator, probe, [assign(classDecl, field)], field.span)));
				}
		var ordered = orderedClasses(typed.classes, classOrder),
			classes:Array<compiler.types.TypedAst.TypedClass> = [],
			loops:Array<compiler.types.TypedAst.TypedClass> = [],
			inits:Array<IrFunction> = [];
		function work():Void {
			var defined = new IrFunctionIndex("static-initialization", program, column),
				initialization = StaticInitializationOrder.of(ordered, probes, defined, references);
			classes = initialization.order;
			loops = initialization.loops;
			inits = [];
			for (classDecl in classes) {
				var init = defined.get(StaticInitializationOrder.initFunction(classDecl.name));
				if (init != null)
					inits.push(init);
			}
		}
		if (kept != null && kept.holds(ordered, probes, program)) {
			if (checks) {
				work();
				kept.check(ordered, classes, loops, inits);
			}
			classes = kept.orderOf(ordered);
			loops = kept.loopsOf(ordered);
			inits = kept.inits;
		} else {
			work();
			if (kept != null)
				kept.keep(ordered, probes, program, classes, loops, inits);
		}
		if (warnings != null)
			for (classDecl in loops)
				warnings.push(StaticInitializationOrder.loopWarning(classDecl));
		var functions:Array<IrFunction> = [],
			statements:Array<TypedStatement> = [],
			fields:Array<compiler.types.TypedAst.TypedField> = [],
			spans:Array<compiler.core.Source.SourceSpan> = [];
		// Static method closures must exist when class initialization begins, including calls from __init__.
		for (classDecl in classes)
			for (field in classDecl.fields)
				if (field.isStatic && field.isDynamicMethod == true && hasInit(field)) {
					var name = "__init$method" + functions.length;
					functions.push(made(name, [field],
						() -> initializerFunction(generator, name, [assign(classDecl, field)], field.span)));
				}
		for (classDecl in classes)
			for (field in classDecl.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod != true && hasInit(field)) {
					spans.push(field.span);
					fields.push(field);
					statements.push(assign(classDecl, field));
				}
		// The type descriptors the program reads come first: a static initializer can read one.
		if (descriptors.length > 0) {
			var descriptorInits = typeDescriptors != null ? typeDescriptors.initializersOf(descriptors,
				checks) : compiler.ir.passes.objects.IrTypeDescriptors.initializers(descriptors);
			functions = descriptorInits.concat(functions);
		}
		if (statements.length == 0 && inits.length == 0 && functions.length == 0)
			return [];
		var bindingCount = functions.length;
		for (offset in 0...Std.int((statements.length + 7) / 8)) {
			var start = offset * 8, name = "__init$part" + offset;
			functions.push(made(name, fields.slice(start, start + 8),
				() -> initializerFunction(generator, name, statements.slice(start, start + 8), spans[start])));
		}
		var calls =
			[for (fn in functions.slice(0, bindingCount).concat(inits).concat(functions.slice(bindingCount))) fn.name];
		// Made from names alone, it is made every build: a session keeps last build's while it is the same.
		// Returns no call's value, so a call the prune finds does nothing can go (`IrEntryPrune.run`).
		var bindings = new IrBuilder();
		for (name in calls)
			bindings.call(name, [], Void);
		bindings.returnValue(bindings.constVoid());
		functions.unshift(bindings.finish("__init", Void, Ordinary));
		return functions;
	}

	/**
	 * For a live build: a function per class that runs the declaration initializers of the class's fields the running module
	 * does not have yet, on an instance made before they existed. A patch that adds those fields runs it on every live
	 * instance of the class and its subclasses (`hl_module_patch_migrate`); instances made later run the initializers in
	 * their constructor as usual. Existing instances get the initializer, never a constructor rerun:
	 * a field a constructor assigns keeps its zero value. `published(class)` tells whether the running module has the class,
	 * `publishedField(class, field)` whether it has the field; a class it lacks needs no migration.
	 */
	public static function liveInitializersFrom(generator:IrGenerator, typed:TypedProgram, published:String->Bool,
			publishedField:(String, String) -> Bool):Array<IrFunction> {
		var functions:Array<IrFunction> = [],
			values:Map<String, Bool> = [for (entry in typed.classes) if (entry.isValue) entry.name => true];
		for (classDecl in typed.classes) {
			if (classDecl.isValue || classDecl.isNativeValue || !published(classDecl.name))
				continue;
			var statements:Array<TypedStatement> = [];
			for (field in classDecl.fields) {
				var initializer = field.initializer;
				var publishedName = switch generator.lowerType(field.type) {
					case Nullable(Obj(name)) if (values.exists(name)):
						IrInlineValueLayout.slotName(field.name, [], true);
					case type if (IrNullableScalarFlow.inner(type) != null
						&& selectedNativeLayout(classDecl.nativeLayouts, typed.nativeAbiTarget) == null):
						IrInlineValueLayout.fieldSlot(field.name, true);
					default: field.name;
				};
				if (field.isStatic || initializer == null || !hasPhysicalStorage(field)
					|| publishedField(classDecl.name, publishedName))
					continue;
				statements.push(TFieldAssign(new TypedExpression(TLocal(TypedLocal.RECEIVER),
					TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), []), field.span), field.name,
					initializer, field.span));
			}
			if (statements.length > 0)
				functions.push(generator.generateFunction({
					name: classDecl.name + "."
						+ LIVE_INITIALIZER,
					// Made by the compiler, so it says what it is (`IrProviders.check`).
					role: OtherFunction,
					owner: classDecl.name,
					isStatic: false,
					// Gives it a receiver without a prototype slot, as a constructor has.
					isConstructor: true,
					arguments: [],
					result: TVoid,
					statements: statements,
					cells: [],
					cellCaptures: [],
					span: classDecl.span
				}));
		}
		return functions;
	}

	/** The function that prints a value of the anonymous structure type `name` (see `anonymousString`). */
	public static inline function anonymousStringName(name:String):String
		return name + ".__string";

	/**
	 * The `__string` method of an anonymous structure type: `{a : 1, b : x}`, its fields in layout order (as Reflect.fields lists
	 * them), each as Std.string converts it, as Haxe prints a structure. It is a runtime method only, with no `toString` field, so
	 * Haxe code and Reflect do not see it; every backend's printer calls it as it calls a class's toString, and reachability keeps
	 * it only for structures that are created while something converts values to strings. Only for a compile with the
	 * `__std_string` intrinsic, as `structureObject` gives them (see `FrontendCompilation.printsStructures`).
	 */
	public static function anonymousString(generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous):IrFunction {
		var span = new compiler.core.Source.SourceSpan(new compiler.core.Source.SourceFile("<generated>", ""), 0, 0),
			self = new TypedExpression(TLocal(TypedLocal.RECEIVER), TAnonymous(anonymous.name, anonymous.fields),
				span);
		function text(value:String):TypedExpression
			return new TypedExpression(TStringLiteral(value), TString, span);
		function join(left:TypedExpression, right:TypedExpression):TypedExpression
			return new TypedExpression(TAdd(left, right), TString, span);
		var line = text("{");
		for (index in 0...anonymous.fields.length) {
			var field = anonymous.fields[index],
				value = new TypedExpression(TField(self, field.name), field.type, span);
			line = join(line, text((index > 0 ? ", " : "") + field.name + " : "));
			line = join(line, new TypedExpression(TCall("__std_string", [
				new TypedExpression(TToDynamic(value), TDynamic, span)
			]), TString, span));
		}
		return generator.generateFunction({
			name: anonymousStringName(anonymous.name),
			role: ProviderFunction(TAnonymous(anonymous.name, anonymous.fields),
				compiler.core.Provides.ProviderOperation.StructureString),
			owner: anonymous.name,
			isStatic: false,
			isConstructor: false,
			arguments: [],
			result: TString,
			statements: [TReturn(join(line, text("}")), span)],
			cells: [],
			cellCaptures: [],
			span: span
		});
	}

	static function initializerFunction(generator:IrGenerator, name:String, statements:Array<TypedStatement>,
			span:compiler.core.Source.SourceSpan):IrFunction
		return generator.generateFunction({
			name: name,
			role: UserFunction,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [],
			result: TVoid,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		});

	static function orderedClasses(classes:Array<compiler.types.TypedAst.TypedClass>,
			?order:Array<String>):Array<compiler.types.TypedAst.TypedClass> {
		if (order == null)
			return classes;
		var byName:Map<String, compiler.types.TypedAst.TypedClass> = [];
		for (classDecl in classes)
			byName.set(classDecl.name, classDecl);
		var result:Array<compiler.types.TypedAst.TypedClass> = [],
			seen:Map<String, Bool> = [];
		for (name in order) {
			if (byName.exists(name)) {
				var classDecl = byName.get(name);
				result.push(classDecl);
				seen.set(name, true);
			}
		}
		for (classDecl in classes)
			if (!seen.exists(classDecl.name))
				result.push(classDecl);
		return result;
	}

	/**
	 * Sorted by name: the typed program lists specialized enums in the order they were first made, which depends on which functions a
	 * session typed (a warm session types fewer than a fresh compiler), and the order is the order of the module's type table.
	 */
	public static function enumsFrom(generator:IrGenerator, typed:TypedProgram):Array<IrEnum> {
		// A payload of type `Void` has no storage (`ProgramFacts.enumVoidPayloads`); a sized one keeps its width, as a result
		// does, and is constructed from and read as its compute type (`IrTypeTools.valueType`).
		var result:Array<IrEnum> = [for (enumDecl in typed.enums)
			{
				name: enumDecl.name,
				isRecursive: enumDecl.isRecursive,
				cases: [for (caseDecl in enumDecl.cases)
					{
						name: caseDecl.name,
						params: [for (param in caseDecl.params) if (!param.match(TVoid)) generator.lowerResult(param)]
					}]
			}];
		result.sort((left, right) -> Reflect.compare(left.name, right.name));
		return result;
	}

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
				|| classDecl.isValue
				&& selectedNativeLayout(classDecl.nativeLayouts, typed.nativeAbiTarget) != null
				&& !matchesCanonicalLayout(classDecl, typed.nativeAbiTarget)))
				objects.push(classObject(generator, classDecl, byName, abiTarget));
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

	/**
	 * The object of `classDecl`, not a native value, with its layout on `abiTarget`: what it reads besides the class is its bases'
	 * dynamic methods and its fields' classes, in `classesByName`, and the generator's facts.
	 */
	public static function classObject(generator:IrGenerator, classDecl:compiler.types.TypedAst.TypedClass,
			classesByName:Map<String, compiler.types.TypedAst.TypedClass>, abiTarget:String):IrObject {
		var nativeLayout = selectedNativeLayout(classDecl.nativeLayouts, abiTarget),
			fields:Array<IrObjectField> = [];
		for (field in classDecl.fields)
			if (!field.isStatic && hasPhysicalStorage(field)) {
				var layout = nativeFieldLayout(nativeLayout, field.name),
					fieldLayout:Null<IrObjectFieldNativeLayout> = layout == null ? null : {
						offset: layout.offset,
						size: layout.size,
						alignment: layout.alignment,
						signed: isSignedField(field.type, abiTarget),
						inlineRecord: isFlatRecordField(field.type, classesByName, abiTarget)
					};
				var type = declaredType(generator, field.type, abiTarget);
				// A nullable scalar field of a class is a flag and a payload (ADR 0023); a value's or a native layout's keeps one field.
				if (IrNullableScalarFlow.inner(IrTypeTools.valueType(type)) != null && !classDecl.isValue
					&& nativeLayout == null)
					for (slot in IrNullableScalarFlow.splitFields(field.name, type))
						fields.push(slot);
				else
					fields.push({name: field.name, type: type, nativeLayout: fieldLayout});
			}
		if (generator.facts.observableStateOwner(classDecl.name) == classDecl.name)
			fields.push({
				name: "$haxeonObservableState",
				type: generator.lowerType(TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.OBSERVABLE_SOURCE),
					[]))
			});
		var dynamicSlots:Map<String, Bool> = [];
		var current = classDecl;
		while (current != null) {
			for (field in current.fields)
				if (!field.isStatic && field.isDynamicMethod == true)
					dynamicSlots.set(field.name, true);
			current = current.base == null ? null : classesByName.get(current.base);
		}
		var methods:Array<IrObjectMethod> = [];
		for (methodDecl in classDecl.methods)
			if (!methodDecl.isStatic && !methodDecl.isConstructor) {
				var functionName = methodDecl.name;
				var separator = lastSeparator(functionName);
				var methodName = functionName.substring(separator + 1, functionName.length);
				// A method slot holds the method's dispatch entry when it has one (`DefaultArguments`).
				methods.push({
					name: dynamicSlots.exists(methodName)
						? compiler.ir.gen.IrMethodReferences.dynamicSlot(methodName) : methodName,
					functionName: compiler.ir.model.IrSymbol.of(methodDecl.dispatchEntry == null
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
							functionName: compiler.ir.model.IrSymbol.of(functionName)
						});
			}
		if (generator.facts.observableClassFieldCount(classDecl.name) != null)
			methods.push({
				name: "$haxeonObservableFieldCount",
				functionName: compiler.ir.model.IrSymbol.of(classDecl.name + ".$haxeonObservableFieldCount")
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

	/** The objects of the cells and environments of `plan`'s closures. */
	public static function closureObjectsFrom(generator:IrGenerator,
			plan:compiler.types.TypedAst.TypedClosurePlan):Array<IrObject> {
		var objects:Array<IrObject> = [];
		for (cell in plan.storage)
			objects.push({
				name: cell.name,
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "value", type: generator.lowerType(cell.valueType)}],
				methods: []
			});
		for (environment in plan.environments)
			objects.push({name: environment.name,
				isValue: false,
				base: null,
				interfaces: [],
				fields: [for (capture in environment.captures)
				{name: capture.field,
				type: generator.lowerType(switch capture.source {
					case CaptureCellLocal(_, cellClass), CaptureCellEnvironmentField(_, cellClass):
						TInstance(NominalKind.Class, DeclarationId.of(cellClass), []);
					default: capture.storageType;
				})}],
					methods: []});
		return objects;
	}

	/**
	 * The object of structure `anonymous`, its fields in its order. With `printsStructures` (a compile that has the `__std_string`
	 * intrinsic) it has the `__string` method `anonymousString` generates.
	 */
	public static function structureObject(generator:IrGenerator, anonymous:compiler.types.TypedAst.TypedAnonymous,
			printsStructures:Bool, abiTarget:String):IrObject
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
					functionName: compiler.ir.model.IrSymbol.of(anonymousStringName(anonymous.name))
				}] : []
		};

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

	static function selectedNativeLayout(layouts:haxe.ds.ReadOnlyArray<TypedNativeLayout>,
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

	static function isFlatRecordField(type:CompilerType, classes:Map<String, compiler.types.TypedAst.TypedClass>,
			target:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): var declaration = classes.get(name.name);
				declaration != null && declaration.isFlat && selectedNativeLayout(declaration.nativeLayouts,
					target) != null;
			case _: false;
		};

	static function isSignedField(type:CompilerType, target:String):Bool
		return switch type {
			case TInt | TInt64: true;
			case TNativeScalar("c_wchar"): compiler.ffi.HxiAbi.forTarget(target).wcharBits != 16;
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
			case TNativeScalar("c_wchar"): compiler.ffi.HxiAbi.forTarget(target).wcharBits == 16 ? U16 : null;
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

	static function lastSeparator(value:String):Int {
		return lastSeparatorCode(value, 46);
	}

	/** The index of the last `_` in `value`, or -1. */
	public static inline function lastUnderscore(value:String):Int
		return lastSeparatorCode(value, 95);

	static function lastSeparatorCode(value:String, separator:Int):Int {
		var index = value.length - 1;
		while (index >= 0 && value.charCodeAt(index) != separator)
			index--;
		return index;
	}

	/** The static fields of `typed`'s classes, and of the program's type descriptors (`IrTypeDescriptors.described`). */
	public static function staticFieldsFrom(generator:IrGenerator, typed:TypedProgram,
			descriptors:Array<compiler.types.TypeDescriptorContents>):Array<IrStaticField> {
		var result = compiler.ir.passes.objects.IrTypeDescriptors.staticFields(descriptors);
		for (classDecl in typed.classes)
			for (field in classDecl.fields) {
				if (field.isStatic && !field.isInline)
					result.push({name: classDecl.name + "." + field.name, type: generator.lowerType(field.type)});
			}
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		return result;
	}

	public static function assemble(generator:IrGenerator, functions:Array<IrFunction>, ?natives:Array<IrNative>,
			?objects:Array<IrObject>,
			?interfaces:Array<IrInterface>, ?enums:Array<IrEnum>, ?staticFields:Array<IrStaticField>,
			?staticInitializers:Array<IrFunction>,
			?entryPoint:String, ?cNatives:Array<IrCNative>, ?reflectableObjects:Array<String>,
			?inlineCache:IrInlineCache,
			?valueTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget,
			?exportedFunctions:Array<String>,
			mode:IrAssemblyMode,
			?canonicalObjects:Array<IrObject>, ?options:compiler.CompileOptions,
			?meter:compiler.core.IrPassMeter, ?stageMemos:compiler.ir.reuse.IrStageMemos,
			?classIds:compiler.ir.model.Ir.IrClassIdState):IrProgram {
		var allFunctions:Array<IrFunction> = [];
		if (staticInitializers != null)
			for (initializer in staticInitializers)
				allFunctions.push(initializer);
		for (fn in functions)
			allFunctions.push(fn);
		if (objects != null)
			for (object in objects) {
				var count = generator.facts.observableClassFieldCount(object.name);
				if (count == null)
					continue;
				var builder = new IrBuilder();
				builder.argument("this", Obj(object.name));
				builder.returnValue(builder.constInt(count));
				allFunctions.push(builder.finish(object.name + ".$haxeonObservableFieldCount", I32, Ordinary));
			}
		if (objects != null) {
			for (helper in IrNullableScalarFlow.fieldHelpers(objects, stageMemos))
				allFunctions.push(helper);
			// Wasm returns a split nullable scalar result as a pair value (`IrNullableScalarFlow.ValuePair`), a value without a
			// native layout: its own canonical layout.
			if (generator.profile.kind == compiler.ir.pipeline.TargetProfile.TargetKind.Wasm) {
				objects = objects.concat(IrNullableScalarFlow.RESULT_OBJECTS);
				if (canonicalObjects != null)
					canonicalObjects = canonicalObjects.concat(IrNullableScalarFlow.RESULT_OBJECTS);
			}
		}
		var context = new IrPipelineContext(generator.profile, valueTarget);
		if (options != null)
			context.options = options;
		context.meter = meter;
		context.stageMemos = stageMemos;
		context.classIds = classIds;
		context.entryPoint = entryPoint;
		context.staticInitializers = staticInitializers;
		context.inlineCache = inlineCache;
		context.exportedFunctions = exportedFunctions;
		context.canonicalObjects = canonicalObjects;
		// A build's HashLink prunes from the entry, and so walks; Wasm walks always, as a build that keeps no running objects does. A
		// live HashLink layout keeps the methods the classes declare (`declaredMethods`). A whole program keeps every function.
		var wasm = generator.profile.kind == compiler.ir.pipeline.TargetProfile.TargetKind.Wasm,
			livePatching = mode == Live,
			walkFromEntry = mode != Whole && (wasm || !livePatching),
			pruneFromEntry = mode != Whole && !wasm,
			declaredMethods = livePatching && !wasm;
		context.livePatching = livePatching;
		context.walkFromEntry = walkFromEntry || pruneFromEntry;
		context.pruneFromEntry = pruneFromEntry;
		context.declaredMethods = declaredMethods;
		// What a plain build's prune keeps (docs/design/REACHABILITY_WALK.md): the roots are the entry function, the initializers `__init` runs and the
		// exported functions.
		var pruneRoots = entryPoint == null ? ["main", "Main.main"] : [entryPoint];
		if (staticInitializers != null)
			for (initializer in staticInitializers)
				pruneRoots.push(initializer.name);
		if (exportedFunctions != null)
			for (name in exportedFunctions)
				pruneRoots.push(name);
		context.pruneRoots = pruneRoots;
		// The passes and their order are `IrPipeline.assembly`; its `runtime-surface` stage is `finish`.
		var input = new IrAssembly(generator, allFunctions, natives, objects, interfaces, enums, staticFields, cNatives,
			reflectableObjects);
		// Clear local references so this frame does not pin the pre-assembly function list across all assembly stages.
		allFunctions = [];
		functions = [];
		staticInitializers = null;
		var assembled = IrPipeline.assembly.run(input, context).program;
		if (assembled == null)
			throw new InternalError("IR assembly did not finish the program");
		return assembled;
	}

	/**
	 * The runtime surface of an assembled program: the runtime natives its calls need, the C native calls, the concrete enums, the
	 * entry function that runs the static initializers and main, and the program itself (the `runtime-surface` stage of
	 * `IrPipeline.assembly`).
	 */
	public static function finish(assembly:IrAssembly, context:IrPipelineContext):IrProgram {
		var generator = assembly.generator,
			allFunctions = assembly.functions,
			natives = assembly.natives,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			cNatives = assembly.cNatives,
			entryPoint = context.entryPoint,
			staticInitializers = context.staticInitializers,
			removedByPrune = context.pruned,
			reachedNativesAfterPrune = assembly.reachedNatives;
		var program = new IrProgram("__entry");
		var needsArrayRuntime = false,
			needsTypedRefArrayRuntime = false,
			needsArrayCastRuntime = false,
			needsAnyArrayRuntime = false,
			needsStringRuntime = false,
			stringFastPathNames:Map<String, Bool> = [],
			needsExceptionRuntime = false,
			needsTypeTestRuntime = false,
			needsClosureTypeTestRuntime = false,
			needsExactTypeTestRuntime = false,
			needsObjectExactTypeTest = false,
			needsDynamicEquality = false,
			needsMapWalk = false,
			needsSizedBoxes = false,
			needsDynamicObjectTypeId = false,
			mapRuntimeNames:Map<String, Bool> = [];
		program.prunedFunctions = removedByPrune;
		program.stubbedFunctions = context.stubbed;
		program.uninitializedGlobals = context.uninitialized;
		program.reachedNatives = reachedNativesAfterPrune;
		program.createdClasses = assembly.dispatchWalk == null ? null : assembly.dispatchWalk.createdClasses;
		program.objects = objects == null ? [] : objects;
		var classIds = context.classIds;
		if (classIds != null)
			program.classIds = classIds;
		program.cNatives = cNatives == null ? [] : cNatives;
		var cNativeNames:Map<String, Bool> = [for (native in program.cNatives) native.name => true],
			needsUnreachable = false;
		// A call reaches a runtime native by its symbol, whatever it was declared as (a std extern has its own name).
		var runtimeSymbols:Map<String, String> = [
			for (native in program.natives)
				if (native.symbol != native.name)
				native.name => native.symbol
		];
		var builder = context.passScratch.bodyBuilder, stageMemos = context.stageMemos;
		// What a call of each name needs in this program, worked out once.
		var callNeeds:Map<String, IrRuntimeNeeds> = [];
		function callOf(declared:String):IrRuntimeNeeds {
			var call = callNeeds.get(declared);
			if (call == null) {
				call = IrRuntimeNeeds.ofCall(cNativeNames.exists(declared), runtimeSymbols.get(declared) ?? declared);
				callNeeds.set(declared, call);
			}
			return call;
		}
		// The natives a call is read against, by generation: a function's needs are read again only when they change.
		var bindings = [for (name => symbol in runtimeSymbols) name + "=" + symbol];
		bindings.sort(Reflect.compare);
		var nativesGeneration = stageMemos == null
			? -1 : stageMemos.runtimeNatives([for (native in program.cNatives) native.name]
			.concat(bindings)
			.join("\n"));
		// What a function needs of the runtime surface.
		var needFlags = 0;
		inline function take(needs:IrRuntimeNeeds):Void {
			needFlags |= needs.flags;
			if (needs.fastPaths.length > 0)
				for (name in needs.fastPaths)
					stringFastPathNames.set(name, true);
			if (needs.maps.length > 0)
				for (name in needs.maps)
					mapRuntimeNames.set(name, true);
		}
		// What a function needs: its own and its calls', read as this program's natives; the flags of all of them.
		function takeFunction(fn:IrFunction):Int {
			var whole = IrRuntimeNeeds.of(fn, stageMemos).resolve(nativesGeneration, callOf);
			take(whole);
			return whole.flags;
		}
		var cNativeHelpers:Null<compiler.ir.pipeline.IrDerivedHelpers> = null;
		for (index in 0...allFunctions.length) {
			var fn = allFunctions[index], flags = takeFunction(fn);
			if (flags & IrRuntimeNeeds.C_NATIVES != 0 && program.cNatives.length > 0) {
				// The function stops being the one the assembly holds, whose array may be a cache's.
				if (allFunctions == assembly.functions)
					allFunctions = allFunctions.copy();
				if (stageMemos == null)
					allFunctions[index] = cNativeCalls(fn.encodedBody(), cNativeNames, builder);
				else {
					if (cNativeHelpers == null) {
						cNativeHelpers = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
						cNativeHelpers.print = (_, name) -> cNativeNames.exists(name) ? "c-native" : "";
					}
					var calls = IrRuntimeNeeds.of(fn, stageMemos).calls;
					allFunctions[index] = cNativeHelpers.make(fn.name, reader -> {
						for (callee in calls)
							reader.read(0, callee);
						return cNativeCalls(fn.encodedBody(), cNativeNames, builder);
					}, fn.version);
				}
			}
		}
		// A live layout's natives come before every function slot, so its runtime surface is what the declared program needs: a
		// function a later edit reaches then calls only natives the running module has. What C natives a body calls is its own.
		for (fn in context.unreachedBodies)
			takeFunction(fn);
		if (needFlags & IrRuntimeNeeds.EXCEPTION != 0)
			needsExceptionRuntime = true;
		if (needFlags & IrRuntimeNeeds.TYPE_TEST != 0)
			needsTypeTestRuntime = true;
		if (needFlags & IrRuntimeNeeds.CLOSURE_TYPE_TEST != 0)
			needsClosureTypeTestRuntime = true;
		if (needFlags & IrRuntimeNeeds.DYNAMIC_EQUALITY != 0)
			needsDynamicEquality = true;
		if (needFlags & IrRuntimeNeeds.MAP_WALK != 0)
			needsMapWalk = true;
		if (needFlags & IrRuntimeNeeds.SIZED_BOX != 0)
			needsSizedBoxes = true;
		if (needFlags & IrRuntimeNeeds.DYNAMIC_OBJECT_TYPE_ID != 0)
			needsDynamicObjectTypeId = true;
		if (needFlags & IrRuntimeNeeds.EXACT_TYPE_TEST != 0)
			needsExactTypeTestRuntime = true;
		if (needFlags & IrRuntimeNeeds.OBJECT_EXACT_TYPE_TEST != 0)
			needsObjectExactTypeTest = true;
		if (needFlags & IrRuntimeNeeds.ARRAY != 0)
			needsArrayRuntime = true;
		if (needFlags & IrRuntimeNeeds.TYPED_REF_ARRAY != 0)
			needsTypedRefArrayRuntime = true;
		if (needFlags & IrRuntimeNeeds.ARRAY_CAST != 0)
			needsArrayCastRuntime = true;
		if (needFlags & IrRuntimeNeeds.ANY_ARRAY != 0)
			needsAnyArrayRuntime = true;
		if (needFlags & IrRuntimeNeeds.STRING != 0)
			needsStringRuntime = true;
		if (needFlags & IrRuntimeNeeds.UNREACHABLE != 0)
			needsUnreachable = true;
		program.interfaces = interfaces == null ? [] : interfaces;
		compiler.ir.model.IrProgramIndex.of(program).adopt(assembly.index);
		program.enums = IrEnumRuntimeSpecializations.materialize(enums == null ? [] : enums, allFunctions,
			objects == null ? [] : objects,
			staticFields == null ? [] : staticFields, natives == null ? [] : natives,
			interfaces == null ? [] : interfaces, cNatives == null ? [] : cNatives, RUNTIME_MENTIONS, stageMemos);
		program.staticFields = staticFields == null ? [] : staticFields;
		program.natives.push({
			name: "__exit",
			library: "std",
			symbol: "sys_exit",
			arguments: [I32],
			result: Void
		});
		// A loop over a map whose entries moved translates its position and end through its walk record (ADR 0029).
		if (needsMapWalk && !hasNative(natives, RuntimeType.WALK_TRANSLATE)) {
			program.natives.push({
				name: RuntimeType.WALK_TRANSLATE,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_TRANSLATE,
				arguments: [Abstract(RuntimeType.MAP_WALK), I32],
				result: I32
			});
			program.natives.push({
				name: RuntimeType.WALK_SUCCESSOR,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_SUCCESSOR,
				arguments: [Abstract(RuntimeType.MAP_WALK)],
				result: Abstract(RuntimeType.MAP_WALK)
			});
		}
		if (needsUnreachable && !hasNative(natives, "__unreachable"))
			program.natives.push({
				name: "__unreachable",
				library: "haxeon_runtime",
				symbol: "__unreachable",
				arguments: [],
				result: Void
			});
		// IR passes emit dynamic equality (`IrValueDynamicDispatch`, `IrEnumDynamicDispatch`) where no typed code declared it.
		if (needsDynamicEquality && !hasNative(natives, "__dynamic_equal"))
			program.natives.push({
				name: "__dynamic_equal",
				library: "haxeon_runtime",
				symbol: "__dynamic_equal",
				arguments: [Dyn, Dyn],
				result: Bool
			});
		// A sized integer boxes with its width (`IrInstructions.toDynSized`).
		if (needsSizedBoxes)
			IrInstructions.declareSizedBoxes(program.natives);
		if (needsDynamicObjectTypeId && !hasNative(natives, "__dynamic_object_type_id"))
			program.natives.push({
				name: "__dynamic_object_type_id",
				library: "haxeon_runtime",
				symbol: "__dynamic_object_type_id",
				arguments: [Dyn],
				result: I32
			});
		if (needsExceptionRuntime)
			program.natives.push({
				name: "__exception_matches",
				library: "haxeon_runtime",
				symbol: "__exception_matches",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needsTypeTestRuntime)
			program.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needsClosureTypeTestRuntime)
			program.natives.push({
				name: "__closure_is_of_type",
				library: "haxeon_runtime",
				symbol: "__closure_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needsExactTypeTestRuntime && !hasNative(natives, "__std_is_exact_type"))
			program.natives.push({
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		// HashLink lowers the exact object test inline; the Wasm targets, which have no virtuals, call __std_is_exact_type.
		if (needsObjectExactTypeTest && !hasNative(natives, IrExactTypeFacts.TEST))
			program.natives.push({
				name: IrExactTypeFacts.TEST,
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needsArrayRuntime)
			ensureArrayRuntime(program, needsTypedRefArrayRuntime, needsArrayCastRuntime, needsAnyArrayRuntime);
		var fastPathNames = [for (name in stringFastPathNames.keys()) name];
		fastPathNames.sort(Reflect.compare);
		for (name in fastPathNames)
			if (!hasNative(natives, name)) {
				var operands = name == "__string_from_int" ? [I32] : name == "__string_from_f64"
					? [F64] : [
						for (_ in 0...(Std.parseInt(name.substr("__string_concat".length))
							?? throw new InternalError('No arity in $name'))) Bytes
					];
				program.natives.push({
					name: name,
					library: "haxeon_runtime",
					symbol: name,
					arguments: operands,
					result: Bytes
				});
			}
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_concat",
				library: "haxeon_runtime",
				symbol: "__string_concat",
				arguments: [Bytes, Bytes],
				result: Bytes
			});
		var mapNames = [for (name in mapRuntimeNames.keys()) name];
		mapNames.sort(Reflect.compare);
		for (mapName in mapNames) {
			var valueType = RuntimeType.mapValueType(mapName);
			var isReferenceMap = StringTools.endsWith(mapName, "_ref");
			if (valueType == null && !isReferenceMap)
				throw new InternalError('Unknown compiler map ABI "$mapName"');
			var keyType = RuntimeType.mapKeyType(mapName);
			if (keyType == null)
				throw new InternalError('Unknown compiler map key ABI "$mapName"');
			var mapType:IrType = Abstract(mapName);
			var keyIrType = generator.lowerType(keyType);
			var valueIrType:IrType = Dyn;
			if (!isReferenceMap) {
				if (valueType == null)
					throw new InternalError('Unknown compiler map ABI "$mapName"');
				valueIrType = generator.lowerType(valueType);
			}
			program.natives.push({
				name: '__${mapName}_alloc',
				library: "haxeon_runtime",
				symbol: '__${mapName}_alloc',
				arguments: [],
				result: mapType
			});
			program.natives.push({
				name: '__${mapName}_set',
				library: "haxeon_runtime",
				symbol: '__${mapName}_set',
				arguments: [mapType, keyIrType, valueIrType],
				result: Void
			});
			program.natives.push({
				name: '__${mapName}_exists',
				library: "haxeon_runtime",
				symbol: '__${mapName}_exists',
				arguments: [mapType, keyIrType],
				result: Bool
			});
			// The value at an entry's position: one `index` found, or one a walk's `next` gave.
			program.natives.push({
				name: '__${mapName}_value',
				library: "haxeon_runtime",
				symbol: '__${mapName}_value',
				arguments: [mapType, I32],
				result: valueIrType
			});
			if (RuntimeType.hasScalarValues(mapName))
				program.natives.push({
					name: '__${mapName}_index',
					library: "haxeon_runtime",
					symbol: '__${mapName}_index',
					arguments: [mapType, keyIrType],
					result: I32
				});
			else
				program.natives.push({
					name: '__${mapName}_get',
					library: "haxeon_runtime",
					symbol: '__${mapName}_get',
					arguments: [mapType, keyIrType],
					result: Dyn
				});
			program.natives.push({
				name: '__${mapName}_keys',
				library: "haxeon_runtime",
				symbol: '__${mapName}_keys',
				arguments: [mapType],
				result: Array(keyIrType)
			});
			program.natives.push({
				name: '__${mapName}_values',
				library: "haxeon_runtime",
				symbol: '__${mapName}_values',
				arguments: [mapType],
				result: Array(valueIrType)
			});
			program.natives.push({
				name: '__${mapName}_remove',
				library: "haxeon_runtime",
				symbol: '__${mapName}_remove',
				arguments: [mapType, keyIrType],
				result: Bool
			});
			program.natives.push({
				name: '__${mapName}_clear',
				library: "haxeon_runtime",
				symbol: '__${mapName}_clear',
				arguments: [mapType],
				result: Void
			});
			program.natives.push({
				name: '__${mapName}_copy',
				library: "haxeon_runtime",
				symbol: '__${mapName}_copy',
				arguments: [mapType],
				result: mapType
			});
			program.natives.push({
				name: '__${mapName}_size',
				library: "haxeon_runtime",
				symbol: '__${mapName}_size',
				arguments: [mapType],
				result: I32
			});
			// A loop's walk over the entries in place: the walk record and the end once, then each next position and the key
			// there.
			program.natives.push({
				name: '__${mapName}_walk',
				library: "haxeon_runtime",
				symbol: '__${mapName}_walk',
				arguments: [mapType],
				result: Abstract(RuntimeType.MAP_WALK)
			});
			program.natives.push({
				name: '__${mapName}_end',
				library: "haxeon_runtime",
				symbol: '__${mapName}_end',
				arguments: [mapType],
				result: I32
			});
			program.natives.push({
				name: '__${mapName}_next',
				library: "haxeon_runtime",
				symbol: '__${mapName}_next',
				arguments: [mapType, Abstract(RuntimeType.MAP_WALK), I32, I32],
				result: I32
			});
			program.natives.push({
				name: '__${mapName}_key',
				library: "haxeon_runtime",
				symbol: '__${mapName}_key',
				arguments: [mapType, I32],
				result: keyIrType
			});
		}
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_length",
				library: "haxeon_runtime",
				symbol: "__string_length",
				arguments: [Bytes],
				result: I32
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_equal",
				library: "haxeon_runtime",
				symbol: "__string_equal",
				arguments: [Bytes, Bytes],
				result: Bool
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_index_of",
				library: "haxeon_runtime",
				symbol: "__string_index_of",
				arguments: [Bytes, Bytes],
				result: I32
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_substring",
				library: "haxeon_runtime",
				symbol: "__string_substring",
				arguments: [Bytes, I32, I32],
				result: Bytes
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_from_char_code",
				library: "haxeon_runtime",
				symbol: "__string_from_char_code",
				arguments: [I32],
				result: Bytes
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_char_at",
				library: "haxeon_runtime",
				symbol: "__string_char_at",
				arguments: [Bytes, I32],
				result: Bytes
			});
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_char_code_at",
				library: "haxeon_runtime",
				symbol: "__string_char_code_at",
				arguments: [Bytes, I32],
				result: I32
			});
		if (natives != null)
			for (native in natives)
				program.natives.push(native);
		for (fn in allFunctions)
			program.functions.push(fn);
		var mainFunction:Null<IrFunction> = null;
		for (fn in allFunctions)
			if (entryPoint == null ? (fn.name == "main" || fn.name == "Main.main") : fn.name == entryPoint)
				mainFunction = fn;
		if (mainFunction == null)
			throw new InternalError('IR program has no executable entry point "${entryPoint == null ? "main" : entryPoint}"');
		var hasInit = staticInitializers != null && Lambda.exists(staticInitializers, fn -> fn.name == "__init");
		function makeEntry():IrFunction {
			var entry = new IrBuilder();
			// The initializers can be a live build's field migrations alone, with no static initialization to run (`__init`).
			if (hasInit)
				entry.call("__init", [], Void);
			var result = entry.call(mainFunction.name, [], mainFunction.result);
			if ((switch (mainFunction.result) {
				case I32: true;
				default: false;
			}))
				result = entry.call("__exit", [result], Void);
			entry.returnValue(result);
			return entry.finish("__entry", Void, Ordinary);
		}
		var entryFn:IrFunction;
		if (stageMemos == null)
			entryFn = makeEntry();
		else {
			var entryHelper = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
			var entrySpec = (hasInit ? "1:" : "0:") + mainFunction.name + ":"
				+ compiler.ir.model.IrTypeIdentity.text(mainFunction.result);
			entryHelper.print = (_, _) -> entrySpec;
			entryFn = entryHelper.make("__entry", reader -> {
				reader.read(1, "__entry");
				return makeEntry();
			});
		}
		program.functions.push(entryFn);
		return program;
	}

	/** `body`'s function with its calls of C natives (`names`) made C native calls: in place, or on a copy when a cache holds the body. */
	static function cNativeCalls(body:IrBody, names:Map<String, Bool>, builder:IrBodyBuilder):IrFunction {
		var edited = body.forEditing(builder);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				if (edited.opcode(row) == IrOpcode.Call && names.exists(edited.symbol(row).name))
					edited.setOperation(row, IrOpcode.CNativeCall, edited.aux(row));
				row = edited.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(edited);
	}

	/** Add the concrete storage operations required by dynamic array views. */
	public static function ensureArrayRuntime(program:IrProgram, needsTypedRefArrayRuntime:Bool,
			needsArrayCastRuntime:Bool, needsAnyArrayRuntime:Bool):Void {
		var existing:Map<String, Bool> = [for (native in program.natives) native.name => true],
			before = program.natives.length;
		for (kind in IrArrayNatives.KINDS) {
			var name = "__array_alloc_" + kind.name;
			program.natives.push({
				name: name,
				library: "haxeon_runtime",
				symbol: name,
				arguments: [I32],
				result: Array(kind.type)
			});
		}
		if (needsTypedRefArrayRuntime)
			program.natives.push({
				name: "__array_alloc_typed_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_typed_ref",
				arguments: [I32, TypeRef],
				result: Array(Dyn)
			});
		if (needsArrayCastRuntime)
			program.natives.push({
				name: "__array_check_cast",
				library: "haxeon_runtime",
				symbol: "__array_check_cast",
				arguments: [Array(Dyn), TypeRef],
				result: Array(Dyn)
			});
		var arrayKinds = IrArrayNatives.KINDS.copy();
		// Array<Dynamic> views may alias any storage; emitted for targets with exact array storage.
		if (needsAnyArrayRuntime) {
			arrayKinds.push({name: "any", type: Dyn});
			program.natives.push({
				name: "__array_get_any",
				library: "haxeon_runtime",
				symbol: "__array_get_any",
				arguments: [Array(Dyn), I32],
				result: Dyn
			});
			program.natives.push({
				name: "__array_remove_at_any",
				library: "haxeon_runtime",
				symbol: "__array_remove_at_any",
				arguments: [Array(Dyn), I32],
				result: Void
			});
			program.natives.push({
				name: "__array_set_any",
				library: "haxeon_runtime",
				symbol: "__array_set_any",
				arguments: [Array(Dyn), I32, Dyn],
				result: Void
			});
		}
		for (entry in arrayKinds) {
			// A value passes in its compute type; a sized integer element is stored at its own width.
			var arrayType:IrType = Array(entry.type), value = IrTypeTools.valueType(entry.type);
			program.natives.push({
				name: '__array_copy_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_copy_${entry.name}',
				arguments: [arrayType],
				result: arrayType
			});
			if (entry.name == "bytes")
				program.natives.push({
					name: "__array_join_bytes",
					library: "haxeon_runtime",
					symbol: "__array_join_bytes",
					arguments: [arrayType, Bytes],
					result: Bytes
				});
			program.natives.push({
				name: '__array_concat_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_concat_${entry.name}',
				arguments: [arrayType, arrayType],
				result: arrayType
			});
			program.natives.push({
				name: '__array_slice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_slice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			program.natives.push({
				name: '__array_splice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_splice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_index_of_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_index_of_${entry.name}',
					arguments: [arrayType, value],
					result: I32
				});
			program.natives.push({
				name: '__array_push_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_push_${entry.name}',
				arguments: [arrayType, value],
				result: I32
			});
			program.natives.push({
				name: '__array_unshift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_unshift_${entry.name}',
				arguments: [arrayType, value],
				result: I32
			});
			program.natives.push({
				name: '__array_insert_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_insert_${entry.name}',
				arguments: [arrayType, I32, value],
				result: Void
			});
			program.natives.push({
				name: '__array_pop_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_pop_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_shift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_shift_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_resize_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_resize_${entry.name}',
				arguments: [arrayType, I32],
				result: Void
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_remove_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_remove_${entry.name}',
					arguments: [arrayType, value],
					result: Bool
				});
			program.natives.push({
				name: '__array_reverse_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_reverse_${entry.name}',
				arguments: [arrayType],
				result: Void
			});
		}
		var added = program.natives.splice(before, program.natives.length - before);
		for (native in added)
			if (!existing.exists(native.name)) {
				existing.set(native.name, true);
				program.natives.push(native);
			}
	}

	static function hasNative(natives:Null<Array<IrNative>>, name:String):Bool {
		if (natives == null)
			return false;
		for (native in natives)
			if (native.name == name)
				return true;
		return false;
	}
}

/**
 * What one function needs of the runtime surface (`IrProgramAssembler.finish`): what its instructions need, and the functions it
 * calls by the names they were declared as, which `finish` reads as the program's natives (`ofCall`). It depends on the function's
 * body alone, so a session keeps it by the function, with the store (`RUNTIME_NEEDS`).
 */
class IrRuntimeNeeds {
	public static inline final EXCEPTION = 2;
	public static inline final TYPE_TEST = 4;
	public static inline final CLOSURE_TYPE_TEST = 8;
	public static inline final DYNAMIC_EQUALITY = 16;
	public static inline final DYNAMIC_OBJECT_TYPE_ID = 32;
	public static inline final EXACT_TYPE_TEST = 64;
	public static inline final OBJECT_EXACT_TYPE_TEST = 128;
	public static inline final ARRAY = 512;
	public static inline final TYPED_REF_ARRAY = 1024;
	public static inline final ARRAY_CAST = 2048;
	public static inline final ANY_ARRAY = 4096;
	public static inline final STRING = 8192;
	public static inline final UNREACHABLE = 16384;
	public static inline final C_NATIVES = 32768;
	public static inline final SIZED_BOX = 65536;
	public static inline final MAP_WALK = 131072;

	public var flags(default, null) = 0;
	public final fastPaths:Array<String> = [];
	public final maps:Array<String> = [];

	/** The functions it calls, each once, by the names they were declared as. */
	public final calls:Array<String> = [];

	/** Its needs with its calls' (`resolve`), and the generation of the natives they were read against; -1 for none. */
	var resolved:Null<IrRuntimeNeeds> = null;

	var resolvedFor = -1;

	function new() {}

	/**
	 * Its needs with those of its calls, each read as the program's natives by `call` (`ofCall`). Worked out again only when the
	 * program's natives are another generation than they were last (`IrStageMemos.runtimeNatives`; -1, outside a session, every
	 * time), so a build reads the calls of the functions it changed, not the program's.
	 */
	public function resolve(natives:Int, call:String->IrRuntimeNeeds):IrRuntimeNeeds {
		var known = resolved;
		if (known != null && natives >= 0 && resolvedFor == natives)
			return known;
		var whole = new IrRuntimeNeeds();
		whole.flags = flags;
		for (name in fastPaths)
			once(whole.fastPaths, name);
		for (name in maps)
			once(whole.maps, name);
		for (declared in calls) {
			var needs = call(declared);
			whole.flags |= needs.flags;
			for (name in needs.fastPaths)
				once(whole.fastPaths, name);
			for (name in needs.maps)
				once(whole.maps, name);
		}
		resolved = whole;
		resolvedFor = natives;
		return whole;
	}

	/** What `fn` needs of the runtime: in a session kept by the function (`RUNTIME_NEEDS`), else read from its body now. */
	public static function of(fn:IrFunction, stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrRuntimeNeeds
		return stageMemos == null
			|| fn.version == 0 ? read(fn) : IrProgramAssembler.RUNTIME_NEEDS.of(stageMemos).made(fn, read);

	/**
		What a call needs that reaches the runtime native `name`, of a function that is a C native when `cNative`.
	**/
	public static function ofCall(cNative:Bool, name:String):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds(), flags = 0;
		if (cNative)
			flags |= C_NATIVES;
		if (name == "__exception_matches")
			flags |= EXCEPTION;
		if (name == "__std_is_of_type")
			flags |= TYPE_TEST;
		if (name == "__closure_is_of_type")
			flags |= CLOSURE_TYPE_TEST;
		if (name == "__dynamic_equal")
			flags |= DYNAMIC_EQUALITY;
		if (name == RuntimeType.WALK_TRANSLATE || name == RuntimeType.WALK_SUCCESSOR)
			flags |= MAP_WALK;
		if (name == "__dynamic_object_type_id")
			flags |= DYNAMIC_OBJECT_TYPE_ID;
		if (name == "__std_is_exact_type")
			flags |= EXACT_TYPE_TEST;
		if (StringTools.startsWith(name, IrInstructions.SIZED_BOX_PREFIX))
			flags |= SIZED_BOX;
		if (name == IrExactTypeFacts.TEST)
			flags |= OBJECT_EXACT_TYPE_TEST;
		if (name == IrArrayFactory.NAME || StringTools.startsWith(name, "__array_"))
			flags |= ARRAY;
		if (name == "__array_alloc_typed_ref")
			flags |= TYPED_REF_ARRAY;
		if (name == "__array_check_cast")
			flags |= ARRAY_CAST;
		if (StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_any"))
			flags |= ANY_ARRAY;
		if (name == "__string_concat" || name == "__string_length" || name == "__string_equal"
			|| name == "__string_index_of" || name == "__string_char_at"
			|| name == "__string_char_code_at"
			|| name == "__string_from_char_code" || name == "__string_substring"
			|| name == "__string_to_lower_case" || name == "__string_to_upper_case")
			flags |= STRING;
		if (name == "__string_from_int" || name == "__string_from_f64"
			|| StringTools.startsWith(name, "__string_concat") && name != "__string_concat")
			once(needs.fastPaths, name);
		if (StringTools.startsWith(name, "__map_")) {
			var operationStart = IrProgramAssembler.lastUnderscore(name);
			if (operationStart > 0)
				once(needs.maps, name.substring(2, operationStart));
		}
		needs.flags = flags;
		return needs;
	}

	public static function same(left:IrRuntimeNeeds, right:IrRuntimeNeeds):Bool
		return left.flags == right.flags && left.calls.join(",") == right.calls.join(",");

	public static function write(needs:IrRuntimeNeeds, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(needs.flags);
		output.count(needs.calls.length);
		for (name in needs.calls)
			output.text(name);
	}

	public static function readStored(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds();
		needs.flags = input.int();
		for (_ in 0...input.count())
			needs.calls.push(input.text());
		return needs;
	}

	static function once(list:Array<String>, name:String):Void
		if (list.indexOf(name) < 0)
			list.push(name);

	static function read(fn:IrFunction):IrRuntimeNeeds {
		var body = fn.encodedBody(), needs = new IrRuntimeNeeds(), flags = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						once(needs.calls, body.symbol(row).name);
					// Dynamic iterators read through the storage element type, like Array<Dynamic> reads.
					case IrOpcode.IteratorNext if (IrTypeTools.isDynamic(body.valueType(body.output(row)))):
						flags |= ARRAY | ANY_ARRAY;
					case IrOpcode.Unreachable:
						flags |= UNREACHABLE;
					default:
				}
				row = body.nextRow(row);
			}
		}
		needs.flags = flags;
		return needs;
	}
}
