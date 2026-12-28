package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedTypeMap;

/** Boot functions required to restore the stripped initializers of a set of modules. */
class UnitInitializers {
	final probes:Map<String, Bool> = [];
	final outside:Map<String, Bool> = [];
	var parts = false;
	var methods = false;

	public function new(declarations:Null<compiler.types.TypedDeclarations>) {
		if (declarations != null)
			for (cls in declarations.classes)
				for (field in cls.fields)
					if (initialized(field)) {
						outside.set(cls.name, true);
						break;
					}
	}

	static inline function initialized(field:compiler.types.TypedAst.TypedField):Bool
		return field.isStatic && !field.isInline && TypedAstTools.hasInitializer(field);

	public function include(classes:Array<compiler.types.TypedAst.TypedClass>):Void {
		for (cls in classes) {
			outside.remove(cls.name);
			for (field in cls.fields)
				if (initialized(field)) {
					if (field.isDynamicMethod == true)
						methods = true;
					else {
						parts = true;
						probes.set(IrProgramInitializers.PROBE + cls.name + "." + field.name, true);
					}
				}
		}
	}

	/** Field probes have stable names. Parts and method bindings use program-wide positions, so
	 * omit them when another module contributes initializers. The frontend then regenerates them. */
	public function needs(symbol:compiler.ir.IrSymbol):Bool {
		if (!symbol.hasFlag(compiler.ir.IrSymbol.FLAG_BOOT_INIT))
			return false;
		var name = symbol.name;
		if (probes.exists(name))
			return true;
		return compiler.core.Maps.isEmpty(outside)
			&& ((parts && StringTools.startsWith(name, IrProgramInitializers.PART))
			|| (methods && StringTools.startsWith(name, IrProgramInitializers.METHOD)));
	}
}

/**
 * Synthesizes compiler-generated IR functions for static initialization (`__init`), live field
 * migration (`__liveinit`), and anonymous structure printing (`__string`).
 */
class IrProgramInitializers {
	public static inline final PROBE = "__init$probe:";
	public static inline final PART = "__init$part";
	public static inline final METHOD = "__init$method";

	/** Where the generated `__string` methods are: one file for all, as the table of files keeps every file a span names. */
	static final generatedSpan = new SourceSpan(new SourceFile("<generated>", ""), 0, 0);

	/**
	 * The boot functions: `__init` runs every class's `__init__`, then the static field initializers, in bounded parts, in the
	 * order Haxe runs them (`StaticInitializationOrder`). `classOrder` names the classes in module order; without it the typed
	 * program's order is used. Each class the order reaches in a loop is Haxe's warning, added to `warnings` when given.
	 *
	 * With `generated`, a function made from typed fields is asked for by its key, with the fields it initializes, so a session can
	 * give the one it made from the same fields (`FrontendCompilation.bootFunction`): a typed field is the same object while its
	 * initializer's unit is current, and a field belongs to one class. With `kept`, the session's, the boot functions are kept as a
	 * whole while what they were made of holds (`StaticInitializationKept.heldBoot`); `checks` makes them again and compares.
	 */
	/**
	 * In place of the probe `name`, once its field's initializer was typed again without making IR: no boot function made from
	 * the field holds. A probe returns nothing, and this one a value, so a store needs no other mark of it.
	 */
	public static function staleProbe(name:String):IrFunction {
		var builder = new IrBuilder();
		builder.returnValue(builder.constBool(true));
		return builder.finish(name, Bool, Ordinary);
	}

	public static inline function isStaleProbe(fn:IrFunction):Bool
		return fn.result == Bool;

	/** Adds to `into` the name of each static `fn` writes, in order. */
	public static function writtenStatics(fn:IrFunction, into:Array<String>):Void {
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.GlobalSet)
					into.push(body.symbol(row).name);
				row = body.nextRow(row);
			}
		}
	}

	/** Lowers the static field initializer probe for `classDecl.field` (`PROBE + classDecl.name + "." + field.name`). */
	public static function staticInitializerProbe(generator:IrGenerator, classDecl:TypedClass,
			field:TypedField):IrFunction
		return staticInitializerFunction(generator, PROBE + classDecl.name + "." + field.name, [classDecl], [field],
			field.span);

	public static function staticInitializersFrom(generator:IrGenerator, typed:TypedProgram,
			classOrder:Null<Array<String>>,
			program:Array<IrFunction>, descriptors:Array<compiler.types.TypeDescriptorContents>,
			?warnings:Array<compiler.core.Diagnostic>,
			?references:(IrFunction) -> StaticInitializationOrder.IrStaticReferences,
			?generated:(String, Array<TypedClass>, Array<compiler.types.TypedAst.TypedField>,
		() -> IrFunction) -> IrFunction,
			?column:IrFunctionIndex.IrFunctionColumn, ?kept:StaticInitializationOrder.StaticInitializationKept,
			checks:Bool = false,
			?typeDescriptors:compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept,
			?prebuiltProbes:SymbolMap<IrFunction>):Array<IrFunction> {
		var ordered = kept != null ? kept.orderedClassesOf(typed.classes, classOrder,
			() -> orderedClasses(typed.classes, classOrder)) : orderedClasses(typed.classes, classOrder);
		var refFn = references ?? StaticInitializationOrder.IrStaticReferences.of;
		var held = kept != null ? kept.heldBoot(ordered, program, descriptors, refFn) : null;
		if (held != null && kept != null && !checks)
			return kept.reuseBoot(held, ordered, warnings);
		// The functions made from typed fields, whose generation memos the whole reads (`StaticInitializationKept.keepBoot`).
		var madeFunctions:Array<IrFunction> = [];
		function made(key:String, owners:Array<TypedClass>, from:Array<compiler.types.TypedAst.TypedField>,
				make:() -> IrFunction):IrFunction {
			var generate = generated;
			var fn = generate == null ? make() : generate(key, owners, from, make);
			madeFunctions.push(fn);
			return fn;
		}
		var probes = new SymbolMap<IrFunction>();
		for (classDecl in typed.classes)
			for (field in classDecl.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod != true
					&& TypedAstTools.hasInitializer(field)) {
					var global = classDecl.name + "." + field.name,
						globalId = SymbolTable.intern(global),
						existing = prebuiltProbes == null ? null : prebuiltProbes.get(globalId);
					// Named for its field: a probe is never emitted, and a session keeps each by its name.
					var probe = PROBE + global;
					probes.set(globalId, existing != null ? existing : made(probe, [classDecl], [field],
						() -> staticInitializerFunction(generator, probe, [classDecl], [field], field.span)));
				}
		var classes:Array<compiler.types.TypedAst.TypedClass> = [],
			loops:Array<compiler.types.TypedAst.TypedClass> = [],
			inits:Array<IrFunction> = [],
			walked:Map<String, Bool> = [];
		function work():Void {
			var defined = new IrFunctionIndex("static-initialization", program, column),
				initialization = StaticInitializationOrder.ofWalk(ordered, probes, defined, references);
			classes = initialization.order;
			loops = initialization.loops;
			walked = initialization.walked;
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
			owners:Array<compiler.types.TypedAst.TypedClass> = [],
			fields:Array<compiler.types.TypedAst.TypedField> = [],
			spans:Array<SourceSpan> = [];
		// Static method closures must exist when class initialization begins, including calls from __init__.
		for (classDecl in classes)
			for (field in classDecl.fields)
				if (field.isStatic && field.isDynamicMethod == true && TypedAstTools.hasInitializer(field)) {
					var name = METHOD + functions.length;
					functions.push(made(name, [classDecl], [field],
						() -> staticInitializerFunction(generator, name, [classDecl], [field], field.span)));
				}
		for (classDecl in classes)
			for (field in classDecl.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod != true
					&& TypedAstTools.hasInitializer(field)) {
					spans.push(field.span);
					owners.push(classDecl);
					fields.push(field);
				}
		// The type descriptors the program reads come first: a static initializer can read one.
		if (descriptors.length > 0) {
			var descriptorInits = typeDescriptors != null ? typeDescriptors.initializersOf(descriptors,
				checks) : compiler.ir.passes.objects.IrTypeDescriptors.initializers(descriptors);
			functions = descriptorInits.concat(functions);
		}
		// `--check-reuse` compares the whole made again with the one held, then goes on with the held one, as a plain build does.
		function finish(result:Array<IrFunction>):Array<IrFunction> {
			var checked = held, keeping = kept;
			if (checked != null) {
				StaticInitializationOrder.StaticInitializationKept.checkBoot(checked, result);
				return checked.result.copy();
			}
			if (keeping != null)
				keeping.keepBoot(ordered, program, walked, descriptors, loops, result, madeFunctions);
			return result;
		}
		if (fields.length == 0 && inits.length == 0 && functions.length == 0)
			return finish([]);
		var bindingCount = functions.length;
		for (offset in 0...Std.int((fields.length + 7) / 8)) {
			var start = offset * 8,
				end = start + 8 < fields.length ? start + 8 : fields.length,
				name = PART + offset;
			functions.push(made(name, owners.slice(start, end), fields.slice(start, end),
				() -> staticInitializerFunction(generator, name, owners.slice(start, end), fields.slice(start, end),
				spans[start])));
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
		return finish(functions);
	}

	/**
	 * For a live build: a function per class that runs the declaration initializers of the class's fields the running module
	 * does not have yet, on an instance made before they existed. A patch that adds those fields runs it on every live
	 * instance of the class and its subclasses (`hl_module_patch_migrate`); instances made later run the initializers in
	 * their constructor as usual. Existing instances get the initializer, never a constructor rerun:
	 * a field a constructor assigns keeps its zero value. `published(class)` tells whether the running module has the class,
	 * `publishedField(class, field)` whether it has the field; a class it lacks needs no migration.
	 */
	public static function liveInitializersFrom(generator:IrGenerator, typed:TypedProgram, published:(String) -> Bool,
			publishedField:(String, String) -> Bool):Array<IrFunction> {
		var functions:Array<IrFunction> = [],
			values:Map<String, Bool> = [for (entry in typed.classes) if (entry.isValue) entry.name => true];
		for (classDecl in typed.classes) {
			if (classDecl.isValue || classDecl.isNativeValue || !published(classDecl.name))
				continue;
			var migrated:Array<TypedField> = [];
			for (field in classDecl.fields) {
				var initializer = field.initializer;
				var publishedName = switch generator.lowerType(field.type) {
					case Nullable(Obj(nameSym)) if (values.exists(nameSym.name())):
						IrInlineValueLayout.slotName(field.name, [], true);
					case type if (IrNullableScalarFlow.inner(type) != null
						&& IrProgramDeclarations.selectedNativeLayout(classDecl.nativeLayouts,
						typed.nativeAbiTarget) == null):
						IrInlineValueLayout.fieldSlot(field.name, true);
					default: field.name;
				};
				if (field.isStatic || initializer == null || !IrProgramDeclarations.hasPhysicalStorage(field)
					|| publishedField(classDecl.name, publishedName))
					continue;
				migrated.push(field);
			}
			if (migrated.length > 0) {
				var b = new TypedBodyBuilder();
				b.begin();
				var rootMark = b.markStmts(),
					receiverType = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), []);
				for (field in migrated) {
					var initializer = field.initializer;
					if (initializer == null)
						continue;
					var receiverId = b.emitLocal(TypedLocal.RECEIVER, receiverType, field.span),
						valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
					b.pushStmt(b.emitFieldAssignId(receiverId, field.name, valueId, field.span));
				}
				var count = b.stmtStack.length - rootMark,
					body = b.finishDirect(b.commitStmts(rootMark), count);
				try {
					functions.push(generator.generateFunction({
						name: classDecl.name + "."
							+ IrProgramAssembler.LIVE_INITIALIZER,
						// Made by the compiler, so it says what it is (`IrProviders.check`).
						role: OtherFunction,
						owner: classDecl.name,
						isStatic: false,
						// Gives it a receiver without a prototype slot, as a constructor has.
						isConstructor: true,
						arguments: [],
						result: TVoid,
						body: body,
						cells: [],
						cellCaptures: [],
						span: classDecl.span
					}));
				} catch (error:haxe.Exception) {
					body.release();
					throw error;
				}
				body.release();
			}
		}
		return functions;
	}

	/** The function that prints a value of the anonymous structure type `name` (see `anonymousString`). */
	public static inline function anonymousStringName(name:String):String
		return name + ".__string";

	/**
	 * The `__string` method of an anonymous structure type: `{a : 1, b : x}`, its fields in layout order (as Reflect.fields lists
	 * them), each as Std.string converts it, as Haxe prints a structure. An optional field that holds null is left out, as
	 * Reflect.fields leaves it out (`IrObjectReflection.absent`). It is a runtime method only, with no `toString` field, so
	 * Haxe code and Reflect do not see it; every backend's printer calls it as it calls a class's toString, and reachability keeps
	 * it only for structures that are created while something converts values to strings. Only for a compile with the
	 * `__std_string` intrinsic, as `structureObject` gives them (see `FrontendCompilation.printsStructures`).
	 */
	public static function anonymousString(generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous):IrFunction {
		var span = generatedSpan,
			self = new TypedExpression(TLocal(TypedLocal.RECEIVER), TAnonymous(anonymous.name, anonymous.fields),
				span);
		function text(value:String):TypedExpression
			return new TypedExpression(TStringLiteral(value), TString, span);
		function join(left:TypedExpression, right:TypedExpression):TypedExpression
			return new TypedExpression(TAdd(left, right), TString, span);
		function dynamicValue(field:compiler.types.Type.AnonymousField):TypedExpression
			return new TypedExpression(TToDynamic(new TypedExpression(TField(self, field.name), field.type, span)),
				TDynamic, span);
		function present(field:compiler.types.Type.AnonymousField):TypedExpression {
			var literal = new TypedExpression(TNullLiteral, TDynamic, span),
				nothing = new TypedExpression(TToDynamic(literal), TDynamic, span),
				absent = new TypedExpression(TEqual(dynamicValue(field), nothing), TBool, span);
			return new TypedExpression(TNot(absent), TBool, span);
		}
		function either(condition:TypedExpression, whenTrue:TypedExpression, whenFalse:TypedExpression):TypedExpression
			return new TypedExpression(TConditional(condition, whenTrue, whenFalse), TString, span);
		// Whether a field before this one is always printed; else the optional fields before it, any of which may be.
		var printedBefore = false, optionalBefore:Array<compiler.types.Type.AnonymousField> = [];
		function labelled(label:String):TypedExpression {
			if (printedBefore)
				return text(", " + label);
			if (optionalBefore.length == 0)
				return text(label);
			var anyPrinted = present(optionalBefore[0]);
			for (index in 1...optionalBefore.length)
				anyPrinted = new TypedExpression(TOr(anyPrinted, present(optionalBefore[index])), TBool, span);
			return either(anyPrinted, text(", " + label), text(label));
		}
		var line = text("{");
		for (field in anonymous.fields) {
			var value = new TypedExpression(TCall("__std_string", [dynamicValue(field)]), TString, span),
				item = join(labelled(field.name + " : "), value);
			if (field.optional) {
				line = join(line, either(present(field), item, text("")));
				optionalBefore.push(field);
			} else {
				line = join(line, item);
				printedBefore = true;
			}
		}
		var body = compiler.types.TypedBody.encode([TReturn(join(line, text("}")), span)]);
		try {
			var generated = generator.generateFunction({
				name: anonymousStringName(anonymous.name),
				role: ProviderFunction(TAnonymous(anonymous.name, anonymous.fields),
					compiler.core.Provides.ProviderOperation.StructureString),
				owner: anonymous.name,
				isStatic: false,
				isConstructor: false,
				arguments: [],
				result: TString,
				body: body,
				cells: [],
				cellCaptures: [],
				span: span
			});
			body.release();
			return generated;
		} catch (error:haxe.Exception) {
			body.release();
			throw error;
		}
	}

	static function staticInitializerFunction(generator:IrGenerator, name:String, owners:Array<TypedClass>,
			fields:Array<TypedField>, span:SourceSpan):IrFunction {
		var body:Null<TypedBody> = null;
		if (fields.length > 0) {
			var b = new TypedBodyBuilder();
			b.begin();
			var rootMark = b.markStmts();
			for (index in 0...fields.length) {
				var classDecl = owners[index],
					field = fields[index],
					initializer = field.initializer;
				if (initializer == null) {
					b.abort();
					throw new InternalError('Static field "${classDecl.name}.${field.name}" has no initializer to make again');
				}
				var valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
				b.pushStmt(b.emitStaticFieldAssignId(classDecl.name, field.name, valueId, field.span));
			}
			body = b.finishDirect(b.commitStmts(rootMark), fields.length);
		}
		try {
			var generated = generator.generateFunction({
				name: name,
				role: UserFunction,
				owner: null,
				isStatic: true,
				isConstructor: false,
				arguments: [],
				result: TVoid,
				body: body,
				cells: [],
				cellCaptures: [],
				span: span
			});
			if (body != null)
				body.release();
			return generated;
		} catch (error:haxe.Exception) {
			if (body != null)
				body.release();
			throw error;
		}
	}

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
			var classDecl = byName.get(name);
			if (classDecl != null) {
				result.push(classDecl);
				seen.set(name, true);
			}
		}
		// The classes no module lists, the generic specializations, are made in the order code asks for them, which differs
		// between a fresh build and a warm one: by name, the list a session keeps its boot functions by holds across builds.
		var unlisted = [for (classDecl in classes) if (!seen.exists(classDecl.name)) classDecl];
		unlisted.sort((left, right) -> Reflect.compare(left.name, right.name));
		for (classDecl in unlisted)
			result.push(classDecl);
		return result;
	}
}
