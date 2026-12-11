package compiler.compilation;

import compiler.abi.PositionalName;
import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.FrontendCompilation.KeptObject;
import compiler.compilation.FrontendCompilation.ObjectInputs;
import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.AllocationMeter;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.types.TypedAst.TypedProgram;

typedef PublishedObjectsCache = {
	final inputs:ObjectInputs;
	final classes:Array<compiler.types.TypedAst.TypedClass>;
	final anonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous>;
	final specializedOwners:Map<String, Bool>;
	final declaredObjects:Array<IrObject>;
	final typedObjects:Array<IrObject>;
	final closureObjects:Map<String, IrObject>;
	final canonicalObjects:Map<String, IrObject>;
	final objectSlots:Array<Int>;
	final printerSlots:Array<Int>;
}

typedef KeptStructuresCache = {
	final names:Array<String>;
	final structures:Array<Null<ModuleStructures>>;
	final classes:Array<Null<Array<compiler.syntax.Ast.AstClass>>>;
	final anonymousNames:Array<String>;
	final inputs:ObjectInputs;
	final kept:Array<compiler.types.TypedAst.TypedAnonymous>;
	final objects:Array<IrObject>;
	final objectSlots:Array<Int>;
	final printerSlots:Array<Int>;
}

typedef ProgramObjectsCache = {
	final published:PublishedObjectsCache;
	final kept:KeptStructuresCache;
	final sorted:Array<IrObject>;
	var canonicalList:Null<Array<IrObject>>;
	var printers:Null<Array<IrFunction>>;
	var printsStructures:Bool;
	var printerRollbacks:Int;
}

/**
 * IR assembly phase of the frontend: publishing objects and kept structures, collecting cached IR,
 * assembling declaration tables and boot initializers, running the target IR pipeline, and
 * verifying pipeline reuse.
 */
class FrontendIrAssemblyPhase {
	public static function skipObjects(build:FrontendBuild):Void {
		var typedNew = build.typed();
		build.retyped = [];
		build.regenerated = [];
		build.currentSpecializedOwners = [
			for (classDecl in typedNew.classes)
				if (classDecl.specializationOrigin != null) classDecl.name => true
		];
		build.declaredObjects = [];
		build.objectInputs = null;
		build.closureObjects = [];
		build.canonicalObjects = [];
		build.allocationAfterObjects = AllocationMeter.sample();
	}

	static function sameAnonymousList(left:Array<compiler.types.TypedAst.TypedAnonymous>,
			right:Array<compiler.types.TypedAst.TypedAnonymous>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i].name != right[i].name || left[i].fields != right[i].fields)
				return false;
		return true;
	}

	static function sameClosureMap(left:Map<String, IrObject>, rightList:Array<IrObject>):Bool {
		var count = 0;
		for (obj in rightList) {
			var prev = left.get(obj.name);
			if (prev == null || !compiler.ir.model.IrDeclarationEquality.sameObject(prev, obj))
				return false;
			count++;
		}
		for (_ in left.keys())
			count--;
		return count == 0;
	}

	/**
	 * The objects of the typed program: those of its classes and structures, each made again only when what it is made from changed
	 * (`KeptObject`) and otherwise the one the session keeps, with each structure's printer; and those its typing made for closures.
	 * Also the generator that lowers against them.
	 */
	public static function publishObjects(build:FrontendBuild):Void {
		var context = build.context,
			state = context.state,
			kept = state.irObjects,
			typedNew = build.typed(),
			generator = build.generator,
			prints = printsStructures(context),
			abiTarget = typedNew.nativeAbiTarget;
		build.retyped = [];
		build.regenerated = [];
		var semantic = state.semanticProgram;
		if (semantic == null)
			throw new InternalError("the objects are made before the program is typed");
		// A kept object takes this build's inputs, so last build's go with it.
		var inputs = new ObjectInputs(semantic.declarations, typedNew.genericOwnerAliases, abiTarget, prints);
		build.objectInputs = inputs;
		var flipped = build.structuresFlipped;
		var cached = context.options.keepSession && !context.options.checkReuse
			&& !flipped ? state.publishedObjectsCache : null;
		if (cached != null && cached.inputs.holds(inputs)
			&& cached.classes.length == typedNew.classes.length
			&& sameAnonymousList(cached.anonymousTypes, typedNew.anonymousTypes)) {
			var nextClosureList = IrProgramAssembler.closureObjectsFrom(generator, typedNew.closurePlan);
			if (sameClosureMap(cached.closureObjects, nextClosureList)) {
				var dirtyClasses:Array<Int> = [];
				for (i in 0...typedNew.classes.length)
					if (typedNew.classes[i] != cached.classes[i]) {
						dirtyClasses.push(i);
						if (dirtyClasses.length > 8)
							break;
					}
				if (dirtyClasses.length <= 8) {
					var objectsMatch = true;
					if (dirtyClasses.length > 0) {
						var classesByName = IrProgramAssembler.classesByName(typedNew);
						var byName:Null<Map<String, IrObject>> = null;
						for (idx in dirtyClasses) {
							var classDecl = typedNew.classes[idx], prevClass = cached.classes[idx];
							if (classDecl.name != prevClass.name || classDecl.isNativeValue != prevClass.isNativeValue
								|| classDecl.specializationOrigin != prevClass.specializationOrigin) {
								objectsMatch = false;
								break;
							}
							if (!classDecl.isNativeValue) {
								var madeObj = IrProgramAssembler.classObject(generator, classDecl, classesByName,
									abiTarget);
								if (byName == null)
									byName = [for (o in cached.declaredObjects) o.name => o];
								var prevObj = byName.get(classDecl.name);
								if (prevObj == null
									|| !compiler.ir.model.IrDeclarationEquality.sameObject(prevObj, madeObj)) {
									objectsMatch = false;
									break;
								}
							}
						}
					}
					if (objectsMatch) {
						var queries = state.queries;
						for (slot in cached.objectSlots)
							if (slot >= 0)
								kept.hold(queries, slot);
						if (prints) {
							var gen = state.irGeneration;
							for (slot in cached.printerSlots)
								if (slot >= 0)
									gen.hold(queries, slot);
						}
						build.currentSpecializedOwners = cached.specializedOwners;
						build.reusedPublishedObjects = cached;
						build.declaredObjects = cached.declaredObjects.copy();
						build.closureObjects = cached.closureObjects;
						build.canonicalObjects = cached.canonicalObjects;
						build.generator = generator.withObjects(cached.typedObjects);
						build.allocationAfterObjects = AllocationMeter.sample();
						return;
					}
				}
			}
		}
		build.currentSpecializedOwners = [
			for (classDecl in typedNew.classes)
				if (classDecl.specializationOrigin != null) classDecl.name => true
		];
		var declaredObjects:Array<IrObject> = [],
			classesByName:Null<Map<String, compiler.types.TypedAst.TypedClass>> = null,
			objectSlots:Array<Int> = [];
		for (classDecl in typedNew.classes)
			if (!classDecl.isNativeValue) {
				var key = IrSymbol.of(classDecl.name).id, entry = kept.kept(key);
				if (entry != null && entry.declaration == classDecl && inputs.holds(entry.inputs)
					&& kept.current(state.queries, kept.slotOf(key)))
					keepAgain(state, key, entry, inputs);
				else {
					if (classesByName == null)
						classesByName = IrProgramAssembler.classesByName(typedNew);
					generator.takeStructureReads();
					entry = keepObject(state, generator, key,
						IrProgramAssembler.classObject(generator, classDecl, classesByName, abiTarget), classDecl,
						inputs);
				}
				objectSlots.push(kept.slotOf(key));
				declaredObjects.push(entry.object);
			}
		for (anonymous in typedNew.anonymousTypes) {
			var obj = structureObject(state, generator, anonymous, inputs);
			objectSlots.push(kept.slotOf(IrSymbol.of(anonymous.name).id));
			declaredObjects.push(obj);
		}
		// A closure's objects are kept with the function that made them (`keepMadeObjects`).
		var closureObjects:Map<String, IrObject> = [], typedObjects = declaredObjects.copy();
		for (object in IrProgramAssembler.closureObjectsFrom(generator, typedNew.closurePlan)) {
			closureObjects.set(object.name, object);
			typedObjects.push(object);
		}
		if (context.options.checkReuse)
			for (object in IrProgramAssembler.objectsFrom(generator, typedNew, null, false, prints)) {
				if (closureObjects.exists(object.name))
					continue;
				var entry = kept.kept(IrSymbol.of(object.name).id);
				if (entry == null || !compiler.ir.model.IrDeclarationEquality.sameObject(entry.object, object))
					throw new InternalError('the object kept for "${object.name}" is not the one its declaration makes');
			}
		build.declaredObjects = declaredObjects;
		build.closureObjects = closureObjects;
		var printerSlots:Array<Int> = [];
		if (prints) {
			var gen = state.irGeneration;
			for (anonymous in typedNew.anonymousTypes) {
				var fn = structurePrinter(build, generator, anonymous);
				printerSlots.push(gen.slotOf(fn.symbol.id));
			}
		}
		var canonicalAbi = compiler.ir.passes.enums.IrInlineEnumLayout.CANONICAL_ABI,
			canonicalObjects:Map<String, IrObject> = [];
		if (abiTarget == canonicalAbi) {
			for (object in declaredObjects)
				if (object.isValue && object.nativeLayout != null)
					canonicalObjects.set(object.name, object);
		} else {
			var sameLayout:Map<String, Bool> = [
				for (classDecl in typedNew.classes)
					if (classDecl.isValue
					&& IrProgramAssembler.matchesCanonicalLayout(classDecl, abiTarget))
					classDecl.name => true
			];
			var hasDifferingCanonical = false;
			for (object in declaredObjects)
				if (object.isValue && object.nativeLayout != null)
					if (sameLayout.exists(object.name))
						canonicalObjects.set(object.name, {
							name: object.name,
							isValue: object.isValue,
							base: object.base,
							interfaces: object.interfaces,
							fields: object.fields,
							methods: object.methods,
							nativeLayout: {
								target: canonicalAbi,
								size: object.nativeLayout.size,
								alignment: object.nativeLayout.alignment
							}
						});
					else
						hasDifferingCanonical = true;
			if (hasDifferingCanonical)
				for (object in IrProgramAssembler.objectsFrom(generator, typedNew, canonicalAbi, true))
					canonicalObjects.set(object.name, object);
		}
		build.canonicalObjects = canonicalObjects;
		build.generator = generator.withObjects(typedObjects);
		if (context.options.keepSession && !context.options.checkReuse)
			state.publishedObjectsCache = {
				inputs: inputs,
				classes: typedNew.classes.copy(),
				anonymousTypes: typedNew.anonymousTypes,
				specializedOwners: build.currentSpecializedOwners,
				declaredObjects: declaredObjects.copy(),
				typedObjects: typedObjects,
				closureObjects: closureObjects,
				canonicalObjects: canonicalObjects,
				objectSlots: objectSlots,
				printerSlots: printerSlots
			};
		build.allocationAfterObjects = AllocationMeter.sample();
	}

	/**
	 * Keeps `object`, made by `generator` from `declaration` under `inputs`, as the session's object of `key`: one made again the
	 * same is the one the program had, which now holds for what this one was made from. It reads the openness of the structures
	 * its fields' types name (`StructureOpenness`), so a flip of one makes it again.
	 */
	static function keepObject(state:SessionState, generator:IrGenerator, key:Int, object:IrObject,
			declaration:Null<compiler.types.TypedAst.TypedClass>, inputs:ObjectInputs):KeptObject {
		var queries = state.queries,
			reads = state.structureOpenness.readsOf(queries, generator.takeStructureReads(), generator.facts),
			entry = state.irObjects.put(queries, key, new KeptObject(object, declaration, inputs), reads);
		entry.declaration = declaration;
		entry.inputs = inputs;
		return entry;
	}

	/** Keeps `entry`, which holds under `inputs`, as the session's object of `key` in this build. */
	static inline function keepAgain(state:SessionState, key:Int, entry:KeptObject, inputs:ObjectInputs):Void {
		entry.inputs = inputs;
		state.irObjects.put(state.queries, key, entry);
	}

	/**
	 * The object of structure `anonymous`, kept by the session: last build's while it holds under `inputs` and has the structure's
	 * field order, which its name does not tell (a structure's name is made from its fields' names and types).
	 */
	public static function structureObject(state:SessionState, generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous, inputs:ObjectInputs):IrObject {
		var key = IrSymbol.of(anonymous.name).id, entry = state.irObjects.kept(key);
		if (entry != null && entry.declaration == null && inputs.holds(entry.inputs)
			&& sameFieldOrder(entry.object, anonymous)
			&& state.irObjects.current(state.queries, state.irObjects.slotOf(key)))
			keepAgain(state, key, entry, inputs);
		else {
			generator.takeStructureReads();
			entry = keepObject(state, generator, key,
				IrProgramAssembler.structureObject(generator, anonymous, inputs.printsStructures, inputs.abiTarget),
				null,
				inputs);
		}
		return entry.object;
	}

	/**
	 * The structures only units this build did not type met, given the units the prune kept: the program has each while a unit that
	 * met it stays, as a fresh build, which types every unit, lists them (`ModuleStructures.listed`). Makes their objects and
	 * printers beside the typed program's (`publishObjects`), and gives the generator their objects for the functions lowered from
	 * here on (`generatePendingIr`).
	 */
	public static function publishKeptStructures(build:FrontendBuild):Void {
		var inputs = build.objectInputs;
		build.keptStructures = [];
		if (inputs == null || !build.context.options.keepSession)
			return;
		var state = build.context.state,
			typedNew = build.typed(),
			owners = build.semanticAssembly.owners,
			checkReuse = build.context.options.checkReuse,
			flipped = build.structuresFlipped,
			cached = !checkReuse && !flipped ? state.keptStructuresCache : null;
		if (cached != null && cached.inputs.holds(inputs) && cached.names.length == build.names.length
			&& cached.anonymousNames.length == typedNew.anonymousTypes.length) {
			var ok = true;
			for (i in 0...typedNew.anonymousTypes.length)
				if (cached.anonymousNames[i] != typedNew.anonymousTypes[i].name) {
					ok = false;
					break;
				}
			if (ok)
				for (i in 0...build.names.length) {
					var name = build.names[i];
					if (name != cached.names[i]) {
						ok = false;
						break;
					}
					var moduleState = state.modules.get(name);
					var ms = moduleState == null ? null : moduleState.structures;
					if (ms != cached.structures[i]
						|| (ms != null && moduleState != null && moduleState.canonicalClasses != cached.classes[i])) {
						ok = false;
						break;
					}
				}
			if (ok) {
				build.reusedKeptStructures = cached;
				if (cached.kept.length == 0)
					return;
				var queries = state.queries;
				for (slot in cached.objectSlots)
					if (slot >= 0)
						state.irObjects.hold(queries, slot);
				if (inputs.printsStructures)
					for (slot in cached.printerSlots)
						if (slot >= 0)
							state.irGeneration.hold(queries, slot);
				build.keptStructures = cached.kept;
				for (object in cached.objects)
					build.declaredObjects.push(object);
				build.generator = build.generator.withObjectsAdded(cached.objects);
				return;
			}
		}
		var modules = state.modules,
			cachedStructures:Array<Null<ModuleStructures>> = [],
			cachedClasses:Array<Null<Array<compiler.syntax.Ast.AstClass>>> = [],
			anyStructures = false;
		for (module in build.names) {
			var moduleState = modules.get(module);
			var ms = moduleState == null ? null : moduleState.structures;
			cachedStructures.push(ms);
			cachedClasses.push(ms != null && moduleState != null ? moduleState.canonicalClasses : null);
			if (ms != null)
				anyStructures = true;
		}
		var anonNames = [for (anonymous in typedNew.anonymousTypes) anonymous.name];
		if (!anyStructures) {
			if (!checkReuse)
				state.keptStructuresCache = {
					names: build.names.copy(),
					structures: cachedStructures,
					classes: cachedClasses,
					anonymousNames: anonNames,
					inputs: inputs,
					kept: [],
					objects: [],
					objectSlots: [],
					printerSlots: []
				};
			return;
		}
		var listed:Map<String, Bool> = [for (name in anonNames) name => true],
			kept:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (i in 0...build.names.length)
			if (cachedStructures[i] != null) {
				var moduleState = modules.get(build.names[i]);
				if (moduleState != null)
					for (structure in ModuleStructures.listed(moduleState, owners))
						if (!listed.exists(structure.name)) {
							listed.set(structure.name, true);
							kept.push(structure);
						}
			}
		if (kept.length == 0) {
			if (!checkReuse)
				state.keptStructuresCache = {
					names: build.names.copy(),
					structures: cachedStructures,
					classes: cachedClasses,
					anonymousNames: anonNames,
					inputs: inputs,
					kept: [],
					objects: [],
					objectSlots: [],
					printerSlots: []
				};
			return;
		}
		kept.sort((left, right) -> Reflect.compare(left.name, right.name));
		build.keptStructures = kept;
		// Objects and printers are made by a generator that has no objects yet, as `publishObjects` makes them.
		var generator = build.generator.withObjects([]),
			objects = [for (structure in kept) structureObject(state, generator, structure, inputs)],
			objectSlots = [for (structure in kept) state.irObjects.slotOf(IrSymbol.of(structure.name).id)],
			printerSlots:Array<Int> = [];
		for (object in objects)
			build.declaredObjects.push(object);
		if (inputs.printsStructures)
			for (structure in kept) {
				var fn = structurePrinter(build, generator, structure);
				printerSlots.push(state.irGeneration.slotOf(fn.symbol.id));
			}
		build.generator = build.generator.withObjectsAdded(objects);
		if (!checkReuse)
			state.keptStructuresCache = {
				names: build.names.copy(),
				structures: cachedStructures,
				classes: cachedClasses,
				anonymousNames: anonNames,
				inputs: inputs,
				kept: kept,
				objects: objects,
				objectSlots: objectSlots,
				printerSlots: printerSlots
			};
	}

	/** Whether `object` has the fields of structure `anonymous` in its order. */
	static function sameFieldOrder(object:IrObject, anonymous:compiler.types.TypedAst.TypedAnonymous):Bool {
		var fields = anonymous.fields;
		if (object.fields.length != fields.length)
			return false;
		for (index in 0...fields.length)
			if (object.fields[index].name != fields[index].name)
				return false;
		return true;
	}

	/**
	 * The printer of structure `anonymous` (`IrProgramAssembler.anonymousString`), a result in the session's database: it reads
	 * nothing of the structure but its object (its fields' names and lowered types, in order) and the openness of the structures
	 * it lowers (`StructureOpenness`), so last build's is kept while those are. A later build may take the object without typing
	 * the structure again, and its printer with it (`assembleTables`).
	 */
	public static function structurePrinter(build:FrontendBuild, generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous):IrFunction {
		var state = build.context.state,
			queries = state.queries,
			generation = state.irGeneration,
			slot = generation.slotFor(IrSymbol.of(IrProgramAssembler.anonymousStringName(anonymous.name)).id),
			object = IrSymbol.of(anonymous.name).id;
		if (generation.current(queries, slot)) {
			if (queries.checkReuse) {
				generation.begin(queries, slot);
				state.irObjects.get(queries, object);
				generation.check(queries, slot, IrProgramAssembler.anonymousString(generator, anonymous));
			}
			return generation.value(slot);
		}
		generation.begin(queries, slot);
		state.irObjects.get(queries, object);
		generator.takeStructureReads();
		var printer = IrProgramAssembler.anonymousString(generator, anonymous);
		state.structureOpenness.read(queries, generator.takeStructureReads(), generator.facts);
		return generation.end(queries, slot, printer);
	}

	/** What `fn` references for the static initialization order, kept by the session while `fn` is the same. */
	public static function staticReferencesOf(state:SessionState,
			fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences
		return state.staticReferences.get(state.queries, generated(state, fn));

	/**
	 * The key of `fn` in the generation kind (`SessionState.irGeneration`), which holds `fn` or an equal function once this returns:
	 * a module's function is put, which costs a comparison of identity when the kind holds that very object, as it does unless an
	 * edit or a rollback replaced it.
	 */
	static inline function generated(state:SessionState, fn:IrFunction):Int {
		var key = fn.symbol.id;
		state.irGeneration.put(state.queries, key, fn);
		return key;
	}

	/**
	 * The boot function `name` made from `from` (`IrProgramAssembler.staticInitializersFrom`), a result in the session's database:
	 * last build's while it is made from the same typed fields (`SessionState.initializerInputs`) and the structures it lowers
	 * kept their openness (`StructureOpenness`), else made now.
	 */
	public static function bootFunction(build:FrontendBuild, name:String,
			from:Array<compiler.types.TypedAst.TypedField>,
			make:() -> IrFunction, settledLazy:Bool = false):IrFunction {
		var state = build.context.state,
			queries = state.queries,
			generation = state.irGeneration,
			generator = build.generator,
			openness = state.structureOpenness,
			key = IrSymbol.of(name).id,
			slot = generation.slotFor(key);
		var storedInit = settledLazy;
		if (!storedInit)
			for (field in from)
				if (field.initializer == null && field.hasStoredInitializer == true) {
					storedInit = true;
					break;
				}
		// Fields restored without their initializers make no boot function again: last build's holds while its structures do.
		if (storedInit) {
			var kept = generation.kept(key);
			if (kept != null && !openness.staleIr(queries, generation, key, kept))
				return kept;
		}
		state.initializerInputs.put(queries, key, from);
		if (generation.current(queries, slot)) {
			if (queries.checkReuse) {
				generation.begin(queries, slot);
				state.initializerInputs.get(queries, key);
				generation.check(queries, slot, make());
			}
			return generation.value(slot);
		}
		generation.begin(queries, slot);
		state.initializerInputs.get(queries, key);
		generator.takeStructureReads();
		var made = make();
		openness.read(queries, generator.takeStructureReads(), generator.facts);
		return generation.end(queries, slot, made);
	}

	/**
	 * The IR bodies the program is assembled from, one per cached function name, in name order: the order of the last build's
	 * when the program has the same names (`AssemblyOrder`).
	 */
	public static function collectCachedIr(build:FrontendBuild):Void {
		var context = build.context,
			modules = context.state.modules,
			names = build.names,
			order = context.state.assemblyOrder;
		var held:Array<IrFunction> = [];
		for (moduleName in names) {
			var state = modules.get(moduleName);
			if (state != null)
				for (_ => unit in state.units.all) {
					var fn = unit.ir;
					if (fn == null)
						continue;
					held.push(fn);
				}
		}
		var arranged = order.arranged(held, name -> ownedFunction(build, name));
		if (arranged != null) {
			build.cachedNames = order.names;
			build.cached = arranged;
			dropUnusedKeyPathFields(build.typed(), arranged);
			return;
		}
		var cachedNames = [for (fn in held) fn.name];
		cachedNames.sort(Reflect.compare);
		cachedNames = FrontendCompilation.uniqueSorted(cachedNames);
		build.cachedNames = cachedNames;
		var cached = [for (functionName in cachedNames) ownedFunction(build, functionName)];
		order.keep(cached);
		build.cached = cached;
		dropUnusedKeyPathFields(build.typed(), cached);
	}

	/** The IR of function `name` in the module that owns it. */
	static function ownedFunction(build:FrontendBuild, name:String):IrFunction {
		var owner = build.semanticAssembly.owners.get(name);
		if (owner == null)
			throw new InternalError('Cached function "$name" has no source owner');
		var state = build.context.state.modules.get(owner);
		if (state == null)
			throw new InternalError('Cached function "$name" has no source module');
		var fn = state.units.ir(name);
		if (fn == null)
			throw new InternalError('Cached function "$name" has no IR body');
		return fn;
	}

	/**
	 * Whether this compile prints anonymous structures through generated `__string` methods (IrProgramAssembler.anonymousString):
	 * when it has the `__std_string` intrinsic that string conversion lowers to, as every compile configured with the compiler's
	 * intrinsics does.
	 */
	static function printsStructures(context:CompilationContext):Bool
		return context.natives.signatures().exists("__std_string");

	/** The declaration tables, natives and initializers the IR pipeline assembles the program from. */
	public static function assembleTables(build:FrontendBuild):Void {
		var context = build.context,
			generator = build.generator,
			typedNew = build.typed(),
			keptTables = context.options.keepSession ? context.state.stageMemos.declarationTables : null,
			checkReuse = context.options.checkReuse;
		var irNatives = context.natives.irNatives(),
			nativeNames:Map<String, Bool> = [for (native in irNatives) native.name => true];
		var typedNatives = keptTables != null ? keptTables.nativesOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.nativesFrom(generator, typedNew);
		for (native in typedNatives) {
			if (nativeNames.exists(native.name))
				throw new InternalError('Native "${native.name}" is declared more than once');
			nativeNames.set(native.name, true);
			irNatives.push(native);
		}
		build.irNatives = irNatives;
		var instrumentScope = context.instrumentScope();
		build.instrumentScope = instrumentScope;
		if (instrumentScope != null)
			for (native in compiler.ir.tools.IrInstrumentation.natives())
				if (!nativeNames.exists(native.name)) {
					nativeNames.set(native.name, true);
					irNatives.push(native);
				}
		var irCNatives = context.ffi.cNatives(),
			cNativeNames:Map<String, Bool> = [for (native in irCNatives) native.name => true];
		var typedCNatives = keptTables != null ? keptTables.cNativesOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.cNativesFrom(generator, typedNew);
		for (native in typedCNatives)
			if (!cNativeNames.exists(native.name)) {
				cNativeNames.set(native.name, true);
				irCNatives.push(native);
			}
		build.irCNatives = irCNatives;
		// A live HashLink build initializes the fields it adds to running objects (see `IrProgramAssembler.liveInitializersFrom`).
		var hashLink = context.state.backend.hashLink(),
			published = hashLink == null ? null : hashLink.assembler,
			liveInitializers = context.livePatching
				&& !context.isWasmTarget()
				&& published != null
				&& published.isPublished() ? IrProgramAssembler.liveInitializersFrom(generator, typedNew,
				name -> published.publishedObject(name),
				(name, field) -> published.publishedField(name, field)) : [];
		build.objects = programObjects(build);
		build.interfaces = keptTables != null ? keptTables.interfacesOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.interfacesFrom(generator, typedNew);
		build.enums = keptTables != null ? keptTables.enumsOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.enumsFrom(generator, typedNew);
		var generationWarnings:Array<compiler.core.Diagnostic> = [];
		var state = context.state, queries = state.queries, generation = state.irGeneration;
		var semantic = state.semanticProgram;
		if (semantic == null)
			throw new compiler.core.InternalError("IR assembly runs after typing, which leaves the semantic program");
		var settledLazy = compiler.semantic.SemanticAssembly.isSettledLazy(build.semanticAssembly);
		function reuseOrPut(fn:IrFunction):IrFunction {
			if (settledLazy) {
				var kept = generation.kept(fn.symbol.id);
				if (kept != null)
					return kept;
			}
			return generation.put(queries, fn.symbol.id, fn);
		}
		var oneShotStaticRefs:Null<Map<Int, compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences>> =
			context.options.keepSession ? null : [];
		function refsOf(fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences {
			if (oneShotStaticRefs == null)
				return staticReferencesOf(state, fn);
			var key = fn.symbol.id, cached = oneShotStaticRefs.get(key);
			if (cached == null) {
				cached = compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences.of(fn);
				oneShotStaticRefs.set(key, cached);
			}
			return cached;
		}
		var keptDescriptors = context.options.keepSession ? state.stageMemos.typeDescriptors : null;
		build.irNatives = keptDescriptors != null ? keptDescriptors.withoutUncalled(build.irNatives, build.cached,
			refsOf, checkReuse) : compiler.ir.passes.objects.IrTypeDescriptors.withoutUncalled(build.irNatives,
			build.cached, refsOf);
		build.cached = keptDescriptors != null ? keptDescriptors.withoutUnreadParameters(build.irNatives, build.cached,
			checkReuse) : compiler.ir.passes.objects.IrTypeDescriptors.withoutUnreadParameters(build.irNatives,
			build.cached);
		// `Type.getClass`'s and `Type.getEnum`'s natives, when the program calls them: kept while their inputs hold.
		var classOf:Null<compiler.ir.passes.objects.IrTypeDescriptors.ClassOf>;
		if (keptDescriptors != null
			&& keptDescriptors.ofValuesHolds(build.irNatives, build.objects, typedNew, build.cached, build.enums)) {
			if (context.options.checkReuse)
				keptDescriptors.checkOfValues(compiler.ir.passes.objects.IrTypeDescriptors.ofValues(build.irNatives,
					build.objects, () -> IrProgramAssembler.classDeclarations(typedNew),
					() -> IrProgramAssembler.enumDeclarations(typedNew), build.cached, () -> build.enums));
			classOf = keptDescriptors.ofValuesResult(build.irNatives);
			if (classOf != null) {
				build.irNatives = classOf.natives;
				for (fn in classOf.functions)
					build.cached.push(generation.put(queries, fn.symbol.id, fn));
			}
		} else {
			var cachedBeforeClassOf = keptDescriptors == null ? null : build.cached.copy(),
				nativesBeforeClassOf = build.irNatives;
			classOf = compiler.ir.passes.objects.IrTypeDescriptors.ofValues(nativesBeforeClassOf, build.objects,
				() -> IrProgramAssembler.classDeclarations(typedNew),
				() -> IrProgramAssembler.enumDeclarations(typedNew),
				build.cached, () -> build.enums);
			if (classOf != null) {
				build.irNatives = classOf.natives;
				// Made from the program's classes and enums: one made the same is last build's, so its stage memos hold.
				var keptFunctions = [for (fn in classOf.functions) reuseOrPut(fn)];
				for (fn in keptFunctions)
					build.cached.push(fn);
				classOf = {
					natives: classOf.natives,
					functions: keptFunctions,
					declarations: classOf.declarations
				};
			}
			if (keptDescriptors != null && cachedBeforeClassOf != null)
				keptDescriptors.keepOfValues(nativesBeforeClassOf, build.objects, typedNew, cachedBeforeClassOf,
					build.enums, classOf);
		}
		var declarations = semantic.declarations,
			lazySemantic = semantic.isLazy,
			alsoDescribed = classOf == null ? null : classOf.declarations,
			storedDescriptors:Null<Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor>> =
				lazySemantic && state.lastBuildTypeDescriptors.length > 0 ? [
					for (entry in state.lastBuildTypeDescriptors) entry.name => entry
				] : null,
			descriptors:Array<compiler.types.TypeDescriptorContents>;
		var describedReused = false;
		if (!lazySemantic && keptDescriptors != null
			&& keptDescriptors.describedHolds(declarations, build.cached, refsOf,
			alsoDescribed)) {
			if (context.options.checkReuse)
				keptDescriptors.checkDescribed(compiler.ir.passes.objects.IrTypeDescriptors.described(build.cached,
					name -> compiler.types.TypeDescriptorContents.of(declarations, name),
					refsOf, alsoDescribed));
			descriptors = keptDescriptors.descriptors;
			describedReused = true;
		} else {
			descriptors = compiler.ir.passes.objects.IrTypeDescriptors.described(build.cached,
				!lazySemantic
				? name -> compiler.types.TypeDescriptorContents.of(declarations, name) : name -> {
					var stored = storedDescriptors == null ? null : storedDescriptors.get(name);
					stored != null ? compiler.types.TypeDescriptorContents.ofStored(stored)
						: compiler.types.TypeDescriptorContents.of(declarations, name);
				},
					refsOf, alsoDescribed);
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepDescribed(declarations, build.cached, refsOf,
					alsoDescribed, descriptors);
		}
		if (describedReused && keptDescriptors != null && keptDescriptors.storedDescriptors != null) {
			state.lastBuildTypeDescriptors = keptDescriptors.storedDescriptors;
		} else {
			var builtStored = [for (desc in descriptors) {
				var stored = lazySemantic && storedDescriptors != null ? storedDescriptors.get(desc.name) : null;
				stored != null ? stored : compiler.ir.passes.objects.IrTypeDescriptors.storedDescriptorOf(declarations,
					desc);
			}];
			state.lastBuildTypeDescriptors = builtStored;
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepStoredDescriptors(builtStored);
		}
		// A held type's test has an arm per descriptor the program has: kept while its inputs hold.
		var isInstance:Null<{natives:Array<compiler.ir.model.Ir.IrNative>, fn:IrFunction}>;
		if (!lazySemantic && keptDescriptors != null
			&& keptDescriptors.isInstanceHolds(build.irNatives, descriptors, declarations, generator.profile,
			generator.facts)) {
			if (context.options.checkReuse)
				keptDescriptors.checkIsInstance(compiler.ir.passes.objects.IrTypeDescriptors.isInstance(build.irNatives,
					descriptors, name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name),
					generator.typeTest));
			isInstance = keptDescriptors.isInstanceResult(build.irNatives);
			if (isInstance != null) {
				build.irNatives = isInstance.natives;
				build.cached.push(generation.put(queries, isInstance.fn.symbol.id, isInstance.fn));
			}
		} else {
			var nativesBeforeIsInstance = build.irNatives;
			isInstance = compiler.ir.passes.objects.IrTypeDescriptors.isInstance(nativesBeforeIsInstance, descriptors,
				!lazySemantic
				? name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations,
				name) : name -> storedDescriptors != null && storedDescriptors.exists(name)
				? compiler.ir.passes.objects.IrTypeDescriptors.runtimeTypeFromStored(storedDescriptors, name)
				: compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name),
				generator.typeTest);
			if (isInstance != null) {
				build.irNatives = isInstance.natives;
				var keptFn = reuseOrPut(isInstance.fn);
				build.cached.push(keptFn);
				isInstance = {natives: isInstance.natives, fn: keptFn};
			}
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepIsInstance(nativesBeforeIsInstance, descriptors, declarations, generator.profile,
					generator.facts, isInstance);
		}
		build.staticFields = keptTables != null ? keptTables.staticFieldsOf(generator, typedNew, descriptors,
			checkReuse) : IrProgramAssembler.staticFieldsFrom(generator, typedNew, descriptors);
		var initializers = IrProgramAssembler.staticInitializersFrom(generator, typedNew, build.initializationClasses,
			build.cached, descriptors, generationWarnings, refsOf,
			(name, from, make) -> bootFunction(build, name, from, make, settledLazy),
			context.options.keepSession ? state.stageMemos.functions : null,
			context.options.keepSession ? state.stageMemos.staticInitialization : null,
			context.options.checkReuse, keptDescriptors, build.structuresFlipped).concat(liveInitializers);
		// `__init`, made from names alone, and the live initializers are made every build: one made the same is last build's.
		for (index in 0...initializers.length)
			initializers[index] = reuseOrPut(initializers[index]);
		build.initializers = initializers;
		TypingWarnings.publishGeneration(context, build.names, generationWarnings, build.rollbackModules);
		// The printers made with the objects (`structurePrinter`), for every structure the program has.
		var printsAnon = printsStructures(context);
		if (printsAnon) {
			var objCache = !checkReuse && build.reusedPublishedObjects != null && build.reusedKeptStructures != null
				? state.programObjectsCache : null;
			if (objCache != null && objCache.published == build.reusedPublishedObjects
				&& objCache.kept == build.reusedKeptStructures && objCache.printers != null
				&& objCache.printsStructures && objCache.printerRollbacks == queries.rollbacks) {
				for (fn in objCache.printers)
					build.cached.push(fn);
			} else {
				var collectedPrinters:Array<IrFunction> = [];
				// Every object whose `__string` structureObject pointed at a generated printer.
				for (object in build.objects)
					if (object.methods.length == 1 && object.methods[0].name == "__string"
						&& compiler.semantic.SemanticSignature.isAnonymousName(object.name)
						&& object.methods[0].functionName.name == IrProgramAssembler.anonymousStringName(object.name)) {
						var printer = generation.slotOf(object.methods[0].functionName.id);
						if (!generation.current(queries, printer))
							throw new InternalError('Anonymous structure "${object.name}" has no generated __string');
						var fn = generation.value(printer);
						build.cached.push(fn);
						collectedPrinters.push(fn);
					}
				if (objCache != null && objCache.published == build.reusedPublishedObjects
					&& objCache.kept == build.reusedKeptStructures) {
					objCache.printers = collectedPrinters;
					objCache.printsStructures = true;
					objCache.printerRollbacks = queries.rollbacks;
				}
			}
		}
		build.reflectable = keptTables != null ? keptTables.reflectableOf(typedNew, build.keptStructures,
			checkReuse) : IrProgramAssembler.reflectableObjectsFrom(typedNew, build.keptStructures);
	}

	/**
	 * The final IR: assembled and run through `IrPipeline.target`, or the last build's when every pipeline input is equal (see
	 * `PipelineSnapshot`).
	 */
	public static function runIrPipeline(build:FrontendBuild):Void {
		build.context.state.storedFunctions.readBy("ir-assembly");
		var context = build.context,
			generator = build.generator,
			cached = build.cached,
			irNatives = build.irNatives,
			irCNatives = build.irCNatives,
			objects = build.objects,
			entryPoint = build.semanticAssembly.entryPoint;
		// A plain build whose pipeline inputs equal the last build's gets that build's final IR: no pass runs. With `--check-reuse`
		// the passes run anyway and the result is compared with the reused one.
		// A live build never matches a `PipelineSnapshot` and skips `checkFrontendReuse`, so it needs no `PipelineInputs`.
		var inputs = context.options.keepSession && !context.livePatching ? inputsOf(build) : null,
			previousPipeline = context.state.pipelineSnapshot,
			reuseMiss:Null<String>;
		if (context.livePatching)
			reuseMiss = "live patching";
		else if (inputs == null)
			reuseMiss = "no earlier build";
		else if (previousPipeline != null)
			reuseMiss = previousPipeline.mismatch(inputs, generator.profile);
		else {
			var matched = context.state.storedPipelineSnapshot.match(inputs, generator.profile);
			previousPipeline = matched.snapshot;
			reuseMiss = matched.mismatch;
		}
		var matchesPrevious = reuseMiss == null,
			checkingReuse = context.options.checkReuse,
			reusedPipeline:Null<PipelineSnapshot> = matchesPrevious ? previousPipeline : null,
			ir:IrProgram,
			inlinerChanged:Array<String>;
		if (checkingReuse && inputs != null && context.state.compiledOnce && !context.livePatching)
			checkFrontendReuse(build, inputs);
		if (checkingReuse && reusedPipeline != null && inputs != null)
			PipelineSnapshot.checkEqualInputs(reusedPipeline.inputs, inputs, generator.profile);
		build.reuseMiss = reuseMiss;
		build.matchesPrevious = matchesPrevious;
		build.checkingReuse = checkingReuse;
		build.reusedPipeline = reusedPipeline;
		if (reusedPipeline != null && !checkingReuse) {
			ir = reusedPipeline.ir;
			inlinerChanged = [];
			if (context.state.pipelineSnapshot == null && inputs != null && !context.livePatching)
				context.state.pipelineSnapshot = new PipelineSnapshot(inputs, ir, generator.profile);
		} else {
			var canonicalObjects = build.canonicalObjects;
			var meter = context.meterPasses ? new compiler.core.IrPassMeter() : null;
			var assembleInput = cached;
			var retention = context.retentionPolicy(build.lowerToIr, build.indexSemantics);
			// On a one-shot plain build, nothing reads the pre-pipeline generated IR after `assemble` consumes it:
			// release `build.cached`, `cached`, and `state.irFunctions` before running the 30 assembly stages so
			// two full copies of the IR are never live at once.
			if (retention.releaseGeneratedIrBeforePipeline) {
				build.cached = [];
				cached = [];
				context.state.releaseGeneratedIr();
			}
			var canonicalList:Array<IrObject>;
			var objCache = !checkingReuse && build.reusedPublishedObjects != null && build.reusedKeptStructures != null
				? context.state.programObjectsCache : null;
			if (objCache != null && objCache.published == build.reusedPublishedObjects
				&& objCache.kept == build.reusedKeptStructures && objCache.canonicalList != null) {
				canonicalList = objCache.canonicalList;
			} else {
				canonicalList = [for (object in objects) {
					if (object.isValue && object.nativeLayout != null) {
						var canonical = canonicalObjects.get(object.name);
						if (canonical == null)
							throw new InternalError('Missing canonical layout for "${object.name}"');
						canonical;
					} else object;
				}];
				if (objCache != null && objCache.published == build.reusedPublishedObjects
					&& objCache.kept == build.reusedKeptStructures)
					objCache.canonicalList = canonicalList;
			}
			ir = IrProgramAssembler.assemble(generator, assembleInput, irNatives, objects, build.interfaces,
				build.enums, build.staticFields,
				build.initializers, entryPoint, irCNatives, build.reflectable,
				context.state.inlineCache, context.valueArrayTarget(),
				context.exportedFunctions(), context.livePatching ? Live : Plain,
				canonicalList, context.options, meter, context.options.keepSession ? context.state.stageMemos : null,
				context.state.classIds);
			assembleInput = [];
			if (retention.releasePipelineTablesAfterAssemble) {
				build.objects = [];
				objects = [];
				build.initializers = [];
				build.canonicalObjects = [];
				canonicalObjects = [];
				build.interfaces = [];
				build.enums = [];
				build.staticFields = [];
				build.irNatives = [];
				irNatives = [];
				build.irCNatives = [];
				irCNatives = [];
			}
			// The fingerprints go into the runtime ABI only.
			if (context.describesRuntimeAbi()) {
				var cNativeNames = [for (native in irCNatives) native.name].join(","),
					ownPrints:Map<String, String> = [];
				var memos = context.options.keepSession ? context.state.stageMemos : null;
				for (fn in cached)
					if (PositionalName.is(fn.name))
						ownPrints.set(fn.name, PositionalName.fingerprint(fn, cNativeNames, memos));
				ir.positionalFingerprints = PositionalName.nested(ownPrints);
			}
			if (context.livePatching) {
				var texts:Map<String, String> =
					[for (state in context.state.modules) state.source.path => state.source.text],
					sources = context.sourceAnchors(),
					abi = context.options.keepSession ? context.state.hlFunctions.abi : null,
					found:Map<String, compiler.abi.PositionalName.PositionalPlace> = [];
				for (fn in cached)
					if (PositionalName.is(fn.name)) {
						var place = PositionalName.placeOf(fn, sources, abi == null ? null : abi.places, found),
							parsed = PositionalName.parsePlace(place);
						if (place == null || parsed == null || !texts.exists(parsed.path))
							continue;
						ir.positionalPlaces.set(fn.name, place);
						ir.positionalSources.set(parsed.path, texts.get(parsed.path));
					}
				if (abi != null)
					abi.places = found;
			}
			var semantic = context.state.semanticProgram;
			if (context.livePatching && !context.isWasmTarget() && semantic != null)
				ir.parameterDefaults = name -> parameterDefaults(semantic.signatures.get(name));
			// The passes and their order are `IrPipeline.target`, from the closed enum tag ABI to the frontend verifier.
			var passes = new compiler.ir.pipeline.IrPipelineContext(context.targetProfile(),
				context.valueArrayTarget());
			passes.livePatching = context.livePatching;
			passes.developmentMetadata = context.developmentMetadata;
			passes.sources = context.sourceAnchors();
			passes.reflectable = build.reflectable;
			passes.inlineCache = context.state.inlineCache;
			passes.options = context.options;
			passes.meter = meter;
			passes.instrumentScope = build.instrumentScope;
			// The stages over bodies keep their memos in the session too.
			passes.stageMemos = context.options.keepSession ? context.state.stageMemos : null;
			// The generator's functions are the pipeline's input and only a next build reads them again: a build that keeps no
			// session lets them go while the passes run, which then hold the only copy of the program.
			if (retention.releaseCachedBeforeTargetPasses) {
				build.cached = [];
				cached = [];
				context.state.releaseGeneratedIr();
			}
			ir = compiler.ir.pipeline.IrPipeline.target.run(ir, passes);
			if (passes.stageMemos != null) {
				var memos = passes.stageMemos;
				if (ir.functions == memos.runOutputsA || ir.functions == memos.runOutputsB)
					ir.functions = ir.functions.copy();
				memos.releaseRunBuffers();
			}
			if (meter != null)
				for (entry in meter.entries())
					context.irPassCosts.push(entry);
			inlinerChanged = passes.inlinerChanged;
			if (reusedPipeline != null) {
				var difference = PipelineSnapshot.irDifference(reusedPipeline.ir, ir);
				if (difference != null)
					throw new InternalError('--check-reuse: the final IR reused for equal pipeline inputs differs from a fresh run ($difference)');
			}
			// The prune ran early: after the last pass nothing may call what it removed (`IrEntryPrune`).
			if (checkingReuse)
				compiler.ir.analysis.IrEntryPrune.checkRemoved("the pipeline", ir.functions, ir.prunedFunctions);
			if (checkingReuse && context.livePatching && context.state.compiledOnce && !context.isWasmTarget())
				checkLiveAfresh(build, ir);
			context.state.pipelineSnapshot = context.livePatching
				|| inputs == null ? null : new PipelineSnapshot(inputs, ir, generator.profile);
		}
		build.ir = ir;
		build.inlinerChanged = inlinerChanged;
	}

	/**
	 * Regenerating a function's IR does not change it when the typed function is the same: a semantic invalidation regenerates every
	 * function of a module whose declarations moved. Only functions whose final IR differs from the published one, or that were typed
	 * again, need lowering and patching; the rest keep their lowered form.
	 */
	public static function selectChangedFunctions(build:FrontendBuild):Void {
		var inlinerChanged = build.inlinerChanged;
		var changedIr:Null<Map<String, Bool>> = null,
			retypedNow:Map<String, Bool> = [for (name in build.retyped) name => true],
			present:Null<Map<String, Bool>> = null;
		var regenerated:Array<String> = [];
		for (name in build.regenerated) {
			if (retypedNow.exists(name)) {
				regenerated.push(name);
				continue;
			}
			if (changedIr == null)
				changedIr = [for (changedName in inlinerChanged) changedName => true];
			if (changedIr.exists(name))
				regenerated.push(name);
			else {
				if (present == null)
					present = [for (fn in build.ir.functions) fn.name => true];
				if (!present.exists(name))
					regenerated.push(name);
			}
		}
		var listed:Map<String, Bool> = [for (name in regenerated) name => true];
		for (name in inlinerChanged)
			if (!listed.exists(name)) {
				listed.set(name, true);
				regenerated.push(name);
			}
		regenerated.sort(Reflect.compare);
		build.regenerated = regenerated;
	}

	/** What the build gives the IR pipeline (see `PipelineInputs`), with `objects` and `functions` in place of the build's when given. */
	static function inputsOf(build:FrontendBuild, ?objects:Array<IrObject>, ?functions:Array<IrFunction>):PipelineInputs
		return pipelineInputs(build.context, build.generator, build.instrumentScope, functions ?? build.cached,
			build.initializers, build.irNatives, build.irCNatives, objects ?? build.objects, build.interfaces,
			build.enums, build.staticFields, build.semanticAssembly.entryPoint, build.reflectable);

	/**
	 * `--check-reuse` of what the frontend kept from earlier builds (typed bodies, their IR, objects): the frontend run again on the
	 * same sources from a fresh state (`SessionState.freshFromSources`) must give the IR pipeline the same inputs, positions
	 * included. The IR and backend checks recompute from these inputs, so a body kept typed against a declaration's old position
	 * passes them. A live build is not checked: it keeps the layouts and identities of the module it patches, which a fresh state
	 * has not.
	 */
	static function checkFrontendReuse(build:FrontendBuild, inputs:PipelineInputs):Void {
		var fresh = build.context.over(build.context.state.freshFromSources()), freshBuild:Null<FrontendBuild> = null;
		try
			freshBuild = FrontendCompilation.throughTables(fresh, build.entryModule, build.token, [], true, false).build
		catch (error:CompileError)
			throw new InternalError('--check-reuse: the frontend run afresh fails where the warm build passed (${error.message})');
		if (freshBuild == null)
			throw new InternalError("--check-reuse: the frontend run afresh produced no IR tables");
		var factsDiff = freshBuild.generator.facts.difference(build.generator.facts);
		if (factsDiff != null)
			throw new InternalError('--check-reuse: warm ProgramFacts differs from fresh ($factsDiff)');
		var freshInputs = inputsOf(freshBuild),
			keptInputs = inputsOf(build),
			difference = PipelineSnapshot.inputsDifference(freshInputs, keptInputs);
		if (difference != null)
			throw new InternalError('--check-reuse: what the frontend kept from earlier builds differs from a fresh frontend run ($difference)');
		PipelineSnapshot.checkEqualInputs(freshInputs, keptInputs, build.generator.profile);
	}

	/**
	 * `--check-reuse` of a live build (docs/design/LIVE_PRUNING.md, "Live `--check-reuse`"): the same tree built from a fresh
	 * state, with the same options and roots, reaches the same functions, each with the same final IR, and stubs the same methods,
	 * whatever the session's memos held. A function first reached many edits after it was generated is then lowered from what a
	 * fresh build makes of it; the backend checks the lowering (`HashLinkBackendSession`). The fresh state starts from the session's
	 * class ids: they are the running module's identity, as its stable function ids are, and the dispatch entries order their
	 * arms by them, so a class added late in the session keeps the id it was given.
	 */
	static function checkLiveAfresh(build:FrontendBuild, ir:IrProgram):Void {
		var state = build.context.state.freshFromSources();
		state.classIds = build.context.state.classIds;
		var fresh = build.context.over(state), freshBuild:Null<FrontendBuild> = null;
		try
			freshBuild = FrontendCompilation.throughTables(fresh, build.entryModule, build.token, [], true, false).build
		catch (error:CompileError)
			throw new InternalError('--check-reuse: the live build run afresh fails where the warm build passed (${error.message})');
		if (freshBuild == null)
			throw new InternalError("--check-reuse: the live build run afresh produced no IR tables");
		runIrPipeline(freshBuild);
		var freshIr = freshBuild.ir;
		var difference = PipelineSnapshot.irDifference(freshIr, ir);
		if (difference == null)
			for (name in ir.stubbedFunctions.keys())
				if (!freshIr.stubbedFunctions.exists(name))
					difference = 'function $name is a stub';
		if (difference != null)
			throw new InternalError('--check-reuse: the live program differs from the one a fresh build of the same tree makes ($difference)');
	}

	static function sameObjectRefs(left:Array<IrObject>, right:Array<IrObject>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	/** Everything the IR pipeline reads for this build (see `PipelineInputs`). */
	static function pipelineInputs(context:CompilationContext, generator:IrGenerator,
			instrumentScope:Null<compiler.ir.tools.IrInstrumentation.IrInstrumentationScope>,
			functions:Array<IrFunction>,
			initializers:Array<IrFunction>,
			natives:Array<compiler.ir.model.Ir.IrNative>, cNatives:Array<compiler.ir.model.Ir.IrCNative>,
			objects:Array<IrObject>,
			interfaces:Array<compiler.ir.model.Ir.IrInterface>, enums:Array<compiler.ir.model.Ir.IrEnum>,
			staticFields:Array<compiler.ir.model.Ir.IrStaticField>,
			entryPoint:Null<String>, reflectable:Null<Array<String>>):PipelineInputs {
		// Copies: the passes add to the arrays they are given, and the root compares a next build's tables with these.
		var tables = new IrProgram(entryPoint == null ? "" : entryPoint);
		tables.natives = natives.copy();
		tables.cNatives = cNatives.copy();
		tables.objects = objects.copy();
		tables.interfaces = interfaces.copy();
		tables.enums = enums.copy();
		tables.staticFields = staticFields.copy();
		var state = context.state, cache = context.options.keepSession ? state.pipelineInputsCache : null;
		var nextReflCache:Null<SessionState.PipelineReflectableCache> = cache == null ? null : cache.reflectable;
		var rPart:String;
		if (reflectable == null)
			rPart = "-";
		else if (reflectable.length == 0)
			rPart = "";
		else if (nextReflCache != null && sameObjectRefs(nextReflCache.objects, objects)
			&& compiler.ir.model.IrDeclarationEquality.sameStringArrays(nextReflCache.reflectable, reflectable))
			rPart = nextReflCache.part;
		else {
			var objectNames:Map<String, Bool> = [for (object in objects) object.name => true];
			// Reflection ignores a name that has no object (a typed program can list an empty anonymous type no function uses), and no
			// pass gives such a name an object later.
			rPart = [for (name in reflectable) if (objectNames.exists(name)) name].join(";");
			if (context.options.keepSession)
				nextReflCache = {
					objects: objects.copy(),
					reflectable: reflectable.copy(),
					part: rPart
				};
		}
		var defines = context.rawDefines(),
			valueTarget = context.valueArrayTarget(),
			wasm = context.isWasmTarget(),
			live = context.livePatching,
			development = context.developmentMetadata,
			options = context.options,
			instrument = instrumentScope == null ? "-" : Std.string(instrumentScope),
			exported = context.rawExportedFunctions(),
			profile = generator.profile;
		var nextStaticCache:Null<SessionState.PipelineStaticEnvCache> = cache == null ? null : cache.staticEnv;
		var prefix:String, profileLine:String;
		if (nextStaticCache != null && nextStaticCache.defines == defines && nextStaticCache.valueTarget == valueTarget
			&& nextStaticCache.wasm == wasm && nextStaticCache.live == live
			&& nextStaticCache.development == development && nextStaticCache.options == options
			&& nextStaticCache.instrument == instrument && nextStaticCache.exported == exported
			&& nextStaticCache.profile == profile) {
			prefix = nextStaticCache.prefix;
			profileLine = nextStaticCache.profileLine;
		} else {
			prefix = [
				"defines:" + context.definesKey(),
				"target:" + Std.string(valueTarget),
				"wasm:" + wasm,
				"live:" + live,
				"development:" + development,
				"options:" + options.key(),
				"instrument:" + instrument,
				"exports:" + exported.join(",")
			].join("\n");
			profileLine = "profile:" + profile.key();
			if (context.options.keepSession)
				nextStaticCache = {
					defines: defines,
					valueTarget: valueTarget,
					wasm: wasm,
					live: live,
					development: development,
					options: options,
					instrument: instrument,
					exported: exported,
					profile: profile,
					prefix: prefix,
					profileLine: profileLine
				};
		}
		if (context.options.keepSession
			&& (cache == null || cache.reflectable != nextReflCache || cache.staticEnv != nextStaticCache))
			state.pipelineInputsCache = {
				reflectable: nextReflCache,
				staticEnv: nextStaticCache
			};
		var environment = prefix + "\nreflectable:" + rPart + "\nentry:" + entryPoint + "\n" + profileLine;
		return {
			functions: functions,
			initializers: initializers,
			tables: tables,
			facts: generator.facts,
			environment: environment
		};
	}

	/**
	 * A key path cache holds one static field for each key path literal that is in the program. Which literals stay is known
	 * only once the unused helpers are pruned, so the fields are settled here and a cache carried from the previous program
	 * does not keep a field for a path nothing reads any more.
	 */
	public static function dropUnusedKeyPathFields(typed:TypedProgram, functions:Array<IrFunction>):Void {
		var hasCacheClass = false;
		for (entry in typed.classes)
			if (entry.name.indexOf(compiler.types.typing.keypaths.KeyPathRuntime.CACHE_SEPARATOR) >= 0) {
				hasCacheClass = true;
				break;
			}
		if (!hasCacheClass)
			return;
		var read:Map<String, Bool> = [];
		for (fn in functions)
			if (StringTools.startsWith(fn.name, compiler.types.typing.keypaths.KeyPathTyping.LITERAL_PREFIX))
				{
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == compiler.ir.model.IrOpcode.GlobalGet)
						read.set(body.symbol(row).name, true);
			}
		var kept:Array<compiler.types.TypedAst.TypedClass> = [];
		for (entry in typed.classes) {
			if (entry.name.indexOf(compiler.types.typing.keypaths.KeyPathRuntime.CACHE_SEPARATOR) < 0) {
				kept.push(entry);
				continue;
			}
			var fields = [
				for (field in entry.fields)
					if (!field.isStatic || read.exists(entry.name + "." + field.name)) field
			];
			if (fields.length == 0)
				continue;
			kept.push(fields.length == entry.fields.length ? entry : {
				name: entry.name,
				genericParameters: entry.genericParameters,
				isValue: entry.isValue,
				isFlat: entry.isFlat,
				isPortable: entry.isPortable,
				isNativeValue: entry.isNativeValue,
				nativeLayouts: entry.nativeLayouts,
				base: entry.base,
				interfaces: entry.interfaces,
				fields: fields,
				methods: entry.methods,
				span: entry.span
			});
		}
		typed.classes.splice(0, typed.classes.length);
		for (entry in kept)
			typed.classes.push(entry);
	}

	/**
	 * The program's objects, by name: every object has an owner, and is the program's while its owner is. A class or structure of
	 * the typed program gives its own, made this build (`publishObjects`), and so does a structure a kept unit met
	 * (`publishKeptStructures`); a function of the program's modules gives those its typing
	 * made, kept with it in its module while it is held (`ModuleUnit.made`), and gone with it.
	 */
	static function programObjects(build:FrontendBuild):Array<IrObject> {
		var declared = build.declaredObjects,
			modules = build.context.state.modules,
			closureObjects = build.closureObjects,
			checkReuse = build.context.options.checkReuse,
			state = build.context.state,
			order = build.context.options.keepSession ? state.programObjectOrder : null,
			reusedPublished = build.reusedPublishedObjects,
			reusedKept = build.reusedKeptStructures;
		build.declaredObjects = null;
		build.closureObjects = null;
		if (!checkReuse && reusedPublished != null && reusedKept != null) {
			var objCache = state.programObjectsCache;
			if (objCache != null && objCache.published == reusedPublished && objCache.kept == reusedKept)
				return objCache.sorted.copy();
		}
		var fast:Null<Array<IrObject>> = order != null ? order.arranged(declared, closureObjects, build.names,
			modules) : null;
		if (fast != null && !checkReuse) {
			if (reusedPublished != null && reusedKept != null)
				state.programObjectsCache = {
					published: reusedPublished,
					kept: reusedKept,
					sorted: fast.copy(),
					canonicalList: null,
					printers: null,
					printsStructures: false,
					printerRollbacks: -1
				};
			return fast;
		}
		var byName:Map<String, IrObject> = [for (object in declared) object.name => object];
		if (closureObjects != null) {
			for (object in closureObjects)
				byName.set(object.name, object);
		} else {
			for (name in build.names) {
				var state = modules.get(name);
				if (state != null && state.units.anyMade())
					for (_ => unit in state.units.all) {
						var made = unit.made;
						if (made != null)
							for (object in made)
								byName.set(object.name, object);
					}
			}
		}
		var names = [for (name in byName.keys()) name];
		names.sort(Reflect.compare);
		var result = [for (name in names) byName.get(name)];
		if (fast != null && checkReuse) {
			if (fast.length != result.length)
				throw new InternalError("--check-reuse: the kept program objects order differs in count");
			for (i in 0...result.length)
				if (fast[i] != result[i])
					throw new InternalError('--check-reuse: the kept program object "${fast[i].name}" differs at $i');
		}
		if (order != null && !checkReuse)
			order.keep(names);
		return result;
	}

	/** The literal defaults of the optional parameters of a function declared as `signature` (`IrProgram.parameterDefaults`). */
	static function parameterDefaults(signature:Null<compiler.syntax.Ast.AstFunction>):Null<Map<String, compiler.ir.model.Ir.IrDefault>> {
		if (signature == null)
			return null;
		var defaults:Map<String, compiler.ir.model.Ir.IrDefault> = [];
		for (argument in signature.arguments) {
			var value = argument.defaultValue;
			var literal:Null<compiler.ir.model.Ir.IrDefault> = value == null
				? (argument.optional ? NullDefault : null) : switch value {
					case IntegerLiteral(number, _) | HexBitsLiteral(number, _): IntDefault(number);
					case FloatLiteral(number, _): FloatDefault(number);
					case BoolLiteral(flag, _): BoolDefault(flag);
					case NullLiteral(_): NullDefault;
					default: null;
				};
			if (literal != null)
				defaults.set(argument.name, literal);
		}
		return !Maps.isEmpty(defaults) ? defaults : null;
	}
}
