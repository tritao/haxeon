package compiler.compilation;

import compiler.abi.PositionalName;
import compiler.compilation.BuildRetries;
import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.FrontendCompilation.KeptObject;
import compiler.compilation.FrontendCompilation.ObjectInputs;
import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.AllocationMeter;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.pipeline.IrProgramInitializers;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedProgram;
import runtime.ValueText;

/**
 * The objects `publishObjects` gives the typed program, and what besides queries they were made of, which a later build compares:
 * its classes, by identity, its structures and the objects its typing made for closures.
 */
class PublishedObjects {
	public final classes:Array<compiler.types.TypedAst.TypedClass>;
	public final anonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous>;
	public final closurePlan:compiler.types.TypedAst.TypedClosurePlan;
	public final closureObjects:Map<String, IrObject>;
	public final specializedOwners:Map<String, Bool>;
	public final declaredObjects:Array<IrObject>;
	public final typedObjects:Array<IrObject>;
	public final canonicalObjects:Map<String, IrObject>;
	public final inlineValueObjects:compiler.core.Symbol.SymbolMap<IrObject>;
	public final flatValueObjects:compiler.core.Symbol.SymbolMap<IrObject>;
	public final inlineValueTable:compiler.ir.IrObjectTable;

	public function new(classes:Array<compiler.types.TypedAst.TypedClass>,
			anonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous>,
			closurePlan:compiler.types.TypedAst.TypedClosurePlan, closureObjects:Map<String, IrObject>,
			specializedOwners:Map<String, Bool>, declaredObjects:Array<IrObject>, typedObjects:Array<IrObject>,
			canonicalObjects:Map<String, IrObject>) {
		this.classes = classes;
		this.anonymousTypes = anonymousTypes;
		this.closurePlan = closurePlan;
		this.closureObjects = closureObjects;
		this.specializedOwners = specializedOwners;
		this.declaredObjects = declaredObjects;
		this.typedObjects = typedObjects;
		this.canonicalObjects = canonicalObjects;
		var indexed = IrGenerator.indexObjects(typedObjects);
		inlineValueObjects = indexed.inlineValueObjects;
		flatValueObjects = indexed.flatValueObjects;
		inlineValueTable = indexed.inlineValueTable;
	}
}

/**
 * The structures only kept units met and their objects (`publishKeptStructures`), and what besides queries they were found from,
 * which a later build compares: the program's modules, each module's structures and canonical classes, and the typed program's
 * structures.
 */
class KeptStructureObjects {
	public final names:Array<String>;
	public final structures:Array<Null<ModuleStructures>>;
	public final classes:Array<Null<Array<compiler.syntax.Ast.AstClass>>>;
	public final anonymousNames:Array<String>;
	public final kept:Array<compiler.types.TypedAst.TypedAnonymous>;
	public final objects:Array<IrObject>;

	public function new(names:Array<String>, structures:Array<Null<ModuleStructures>>,
			classes:Array<Null<Array<compiler.syntax.Ast.AstClass>>>, anonymousNames:Array<String>,
			kept:Array<compiler.types.TypedAst.TypedAnonymous>, objects:Array<IrObject>) {
		this.names = names;
		this.structures = structures;
		this.classes = classes;
		this.anonymousNames = anonymousNames;
		this.kept = kept;
		this.objects = objects;
	}
}

/**
 * The program's objects as wholes, each a memo at key 0 in the session's database, so a build that changes none of them takes
 * them without visiting every class: what objects are made under (`ObjectInputs`), a fact kept as last build's instance while it
 * is the same; the typed program's objects (`publishObjects`) and those of the structures kept units met
 * (`publishKeptStructures`), each read of the inputs and of the objects and printers it holds (`SessionState.irObjects`,
 * `SessionState.irGeneration`). A whole holds while nothing it read changed: an object or a printer made again different, which
 * a lowering fact that changed makes (`LoweringFacts`), or one a rollback dropped. What it was made of besides queries, the typed
 * program, it compares itself.
 */
class ObjectPublication {
	public final inputs:ComputedQueryKind<ObjectInputs>;
	public final published:ComputedQueryKind<PublishedObjects>;
	public final kept:ComputedQueryKind<KeptStructureObjects>;

	public function new(queries:QueryDatabase) {
		inputs =
			queries.register(new ComputedQueryKind<ObjectInputs>("object-inputs",
			(left, right) -> left.same(right)), Decides);
		published = queries.register(new ComputedQueryKind<PublishedObjects>("published-objects",
			(left, right) -> left == right), Recomputable);
		kept = queries.register(new ComputedQueryKind<KeptStructureObjects>("kept-structure-objects",
			(left, right) -> left == right), Recomputable);
	}

	/** Drops every memo, as `SessionState.irObjects` is dropped: the values hold the typed program and its objects. */
	public function clear():Void {
		inputs.clear();
		published.clear();
		kept.clear();
	}

	/** The read of the inputs (`QueryRead`), which `publishObjects` put in this build. */
	public inline function inputsRead():Int
		return QueryRead.of(inputs.index, inputs.slotOf(0));

}

/**
 * IR assembly phase of the frontend: publishing objects and kept structures, collecting cached IR,
 * assembling declaration tables and boot initializers, running the target IR pipeline, and
 * verifying pipeline reuse.
 */
class FrontendIrAssemblyPhase {
	/**
	 * The last build's type descriptors a build that did not load every declaration still has, by name: not those of a class or
	 * enum whose module is typed again, which may have members the last build did not (a restart stays lazy when methods are added).
	 */
	static function heldDescriptors(build:FrontendBuild,
			declarations:compiler.types.DeclarationIndex):Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor> {
		var again = FrontendTypingPhase.declarationsTypedAgain(build),
			classes = declarations.classes.loadedEntries(),
			enums = declarations.enums.loadedEntries(),
			held:Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor> = [];
		for (entry in build.context.state.lastBuild.typeDescriptors) {
			var classDecl = classes.get(entry.name),
				enumDecl = enums.get(entry.name),
				edited = classDecl != null ? again.exists(classDecl.span.file.path)
					: enumDecl != null && again.exists(enumDecl.span.file.path);
			if (!edited)
				held.set(entry.name, entry);
		}
		return held;
	}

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
			if (prev == null || !compiler.ir.IrDeclarationEquality.sameObject(prev, obj))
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
	 * Also the generator that lowers against them. A session keeps them as a whole (`ObjectPublication.published`), which a build
	 * takes while it holds and the typed program is the one it was made of (`heldPublishedObjects`); `--check-reuse` makes them
	 * again and compares.
	 */
	public static function publishObjects(build:FrontendBuild):Void {
		var context = build.context,
			state = context.state,
			queries = state.queries,
			session = context.session,
			typedNew = build.typed();
		build.retyped = [];
		build.regenerated = [];
		var semantic = state.semanticProgram;
		if (semantic == null)
			throw new InternalError("the objects are made before the program is typed");
		var current = new ObjectInputs(semantic.declarations, typedNew.genericOwnerAliases, typedNew.nativeAbiTarget,
			printsStructures(context)),
			objects:PublishedObjects;
		if (session == null) {
			// Nothing reads what this build publishes but itself: the objects are its own.
			build.objectInputs = current;
			objects = makePublishedObjects(build, current, []);
		} else {
			// Last build's inputs while these are the same, so what was made under them holds by identity.
			var publication = session.objectPublication, inputs = publication.inputs.put(queries, 0, current);
			build.objectInputs = inputs;
			var held = heldPublishedObjects(build, session, inputs);
			if (held != null && !context.options.checkReuse)
				objects = held;
			else {
				var reads = [publication.inputsRead()], made = makePublishedObjects(build, inputs, reads);
				if (held != null) {
					checkPublishedObjects(held, made);
					objects = held;
				} else
					objects = publication.published.put(queries, 0, made, reads);
			}
		}
		build.currentSpecializedOwners = objects.specializedOwners;
		build.declaredObjects = objects.declaredObjects.copy();
		build.closureObjects = objects.closureObjects;
		build.canonicalObjects = objects.canonicalObjects;
		build.generator = build.generator.withPreindexedObjects(objects.inlineValueObjects, objects.flatValueObjects,
			objects.inlineValueTable);
		build.allocationAfterObjects = AllocationMeter.sample();
	}

	/**
	 * Last build's objects of the typed program (`ObjectPublication.published`), when the program has the same structures and
	 * closure objects, and the same classes but a few typed again, whose objects are kept again here (`classObject`): the memo
	 * holds when none of the objects and printers it read changed, so a class typed again that makes the same object keeps it.
	 */
	static function heldPublishedObjects(build:FrontendBuild, session:SessionScope,
			inputs:ObjectInputs):Null<PublishedObjects> {
		var state = build.context.state,
			kind = session.objectPublication.published,
			held = kind.kept(0),
			typedNew = build.typed(),
			generator = build.generator;
		if (held == null || held.classes.length != typedNew.classes.length
			|| !sameAnonymousList(held.anonymousTypes, typedNew.anonymousTypes)
			|| (!sameClosurePlan(held.closurePlan, typedNew.closurePlan)
			&& !sameClosureMap(held.closureObjects,
			IrProgramAssembler.closureObjectsFrom(generator, typedNew.closurePlan))))
			return null;
		var typedAgain = 0, classNamed:Null<(String) -> Null<compiler.types.TypedAst.TypedClass>> = null;
		for (index in 0...typedNew.classes.length) {
			var classDecl = typedNew.classes[index], before = held.classes[index];
			if (classDecl == before)
				continue;
			if (++typedAgain > 32 || classDecl.name != before.name
				|| (classDecl.isNullSafe == true) != (before.isNullSafe == true)
				|| classDecl.specializationOrigin != before.specializationOrigin)
				return null;
			if (keptClassObject(state, classDecl, inputs) == null) {
				if (classNamed == null)
					classNamed = IrProgramAssembler.classLookup(typedNew);
				makeClassObject(state, generator, classDecl, classNamed, inputs);
			}
		}
		return kind.current(state.queries, kind.slotOf(0)) ? held : null;
	}

	/** The objects of the typed program made from its classes and structures (`publishObjects`), with what they read in `reads`. */
	static function makePublishedObjects(build:FrontendBuild, inputs:ObjectInputs, reads:Array<Int>):PublishedObjects {
		var context = build.context,
			state = context.state,
			kept = state.irObjects,
			typedNew = build.typed(),
			generator = build.generator,
			prints = inputs.printsStructures,
			abiTarget = inputs.abiTarget,
			specializedOwners = [
				for (classDecl in typedNew.classes)
					if (classDecl.specializationOrigin != null) classDecl.name => true
			];
		var declaredObjects:Array<IrObject> = [],
			classesByName:Null<Map<String, compiler.types.TypedAst.TypedClass>> = null;
		for (classDecl in typedNew.classes) {
			var object = keptClassObject(state, classDecl, inputs);
			if (object == null) {
				if (classesByName == null)
					classesByName = IrProgramAssembler.classesByName(typedNew);
				object = makeClassObject(state, generator, classDecl, classesByName.get, inputs);
			}
			declaredObjects.push(object);
			reads.push(QueryRead.of(kept.index, kept.slotOf(IrSymbol.of(classDecl.name).id)));
		}
		for (anonymous in typedNew.anonymousTypes) {
			declaredObjects.push(structureObject(state, generator, anonymous, inputs));
			reads.push(QueryRead.of(kept.index, kept.slotOf(IrSymbol.of(anonymous.name).id)));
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
				if (entry == null || !compiler.ir.IrDeclarationEquality.sameObject(entry.object, object))
					throw new InternalError('the object kept for "${object.name}" is not the one its declaration makes');
			}
		if (prints) {
			var generation = state.irGeneration;
			for (anonymous in typedNew.anonymousTypes) {
				var fn = structurePrinter(build, generator, anonymous);
				reads.push(QueryRead.of(generation.index, generation.slotOf(fn.symbol.id)));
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
			for (object in declaredObjects) {
				var layout = object.nativeLayout;
				if (object.isValue && layout != null)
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
								size: layout.size,
								alignment: layout.alignment
							}
						});
					else
						hasDifferingCanonical = true;
			}
			if (hasDifferingCanonical)
				for (object in IrProgramAssembler.objectsFrom(generator, typedNew, canonicalAbi, true))
					canonicalObjects.set(object.name, object);
		}
		return new PublishedObjects(typedNew.classes.copy(), typedNew.anonymousTypes, typedNew.closurePlan,
			closureObjects, specializedOwners,
			declaredObjects, typedObjects, canonicalObjects);
	}

	static function sameClosurePlan(left:compiler.types.TypedAst.TypedClosurePlan,
			right:compiler.types.TypedAst.TypedClosurePlan):Bool {
		if (left == right)
			return true;
		if (left.storage.length != right.storage.length || left.environments.length != right.environments.length)
			return false;
		for (i in 0...left.storage.length)
			if (left.storage[i] != right.storage[i])
				return false;
		for (i in 0...left.environments.length)
			if (left.environments[i] != right.environments[i])
				return false;
		return true;
	}

	/** `--check-reuse`: the objects of the typed program kept as a whole (`held`) are the ones made again (`made`). */
	static function checkPublishedObjects(held:PublishedObjects, made:PublishedObjects):Void {
		checkSameObjects("declared object", held.declaredObjects, made.declaredObjects);
		checkSameObjects("typed object", held.typedObjects, made.typedObjects);
		checkSameObjectMap("closure object", held.closureObjects, made.closureObjects);
		checkSameObjectMap("canonical object", held.canonicalObjects, made.canonicalObjects);
		var owners = [for (name in held.specializedOwners.keys()) name],
			madeOwners = [for (name in made.specializedOwners.keys()) name];
		std.Comparison.sort(owners);
		std.Comparison.sort(madeOwners);
		if (owners.join(",") != madeOwners.join(","))
			throw new InternalError("--check-reuse: the kept specialized owners differ from the ones the typed program has");
	}

	/** `--check-reuse`: each of `held`, kept by the session, is the object of `made`, made again, at its index. */
	static function checkSameObjects(what:String, held:Array<IrObject>, made:Array<IrObject>):Void {
		if (held.length != made.length)
			throw new InternalError('--check-reuse: the kept ${what}s are ${held.length}, made again ${made.length}');
		for (index in 0...held.length)
			if (!compiler.ir.IrDeclarationEquality.sameObject(held[index], made[index]))
				throw new InternalError('--check-reuse: the kept $what "${held[index].name}" differs from the one made again');
	}

	/** `--check-reuse`: `held`, kept by the session, holds the very objects of `made`, in its order. */
	static function checkSameOrder(what:String, held:Array<IrObject>, made:Array<IrObject>):Void {
		if (held.length != made.length)
			throw new InternalError('--check-reuse: $what differ in count');
		for (index in 0...held.length)
			if (held[index] != made[index])
				throw new InternalError('--check-reuse: $what differ at "${held[index].name}" ($index)');
	}

	/** `--check-reuse`: `held` and `made` have the same objects by name. */
	static function checkSameObjectMap(what:String, held:Map<String, IrObject>, made:Map<String, IrObject>):Void {
		var count = 0;
		for (name => object in made) {
			var kept = held.get(name);
			if (kept == null || !compiler.ir.IrDeclarationEquality.sameObject(kept, object))
				throw new InternalError('--check-reuse: the kept $what "$name" differs from the one made again');
			count++;
		}
		for (_ in held)
			count--;
		if (count != 0)
			throw new InternalError('--check-reuse: the session keeps ${what}s the program no longer has');
	}

	/**
	 * The session's object of class `classDecl`, kept again (`keepObject`) when it was made from this declaration under `inputs` and
	 * nothing it read changed; else null.
	 */
	static function keptClassObject(state:SessionState, classDecl:compiler.types.TypedAst.TypedClass,
			inputs:ObjectInputs):Null<IrObject> {
		var kept = state.irObjects, key = IrSymbol.of(classDecl.name).id, entry = kept.kept(key);
		if (entry == null || entry.declaration != classDecl || entry.inputs != inputs
			|| !kept.current(state.queries, kept.slotOf(key)))
			return null;
		kept.put(state.queries, key, entry);
		return entry.object;
	}

	/**
	 * Makes the object of `classDecl` again in place of the one `publishObjects` made: a specialization the prune took members out
	 * of (`FrontendPrunePhase.dropUnaskedMembers`), which no code calls.
	 */
	public static function replaceClassObject(build:FrontendBuild, classDecl:compiler.types.TypedAst.TypedClass):Void {
		var inputs = build.objectInputs;
		if (inputs == null)
			return;
		var object = makeClassObject(build.context.state, build.generator, classDecl,
			IrProgramAssembler.classLookup(build.typed()), inputs);
		for (index in 0...build.declaredObjects.length)
			if (build.declaredObjects[index].name == object.name)
				build.declaredObjects[index] = object;
	}

	/** The object of class `classDecl` made now, of the typed program's classes (`classNamed`), and kept (`keepObject`). */
	static function makeClassObject(state:SessionState, generator:IrGenerator,
			classDecl:compiler.types.TypedAst.TypedClass,
			classNamed:(String) -> Null<compiler.types.TypedAst.TypedClass>, inputs:ObjectInputs):IrObject {
		generator.takeReads();
		return keepObject(state, generator, IrSymbol.of(classDecl.name).id,
			IrProgramAssembler.classObject(generator, classDecl, classNamed, inputs.abiTarget), classDecl,
			inputs).object;
	}

	/**
	 * Keeps `object`, made by `generator` from `declaration` under `inputs`, as the session's object of `key`: one made again the
	 * same is the one the program had, which now holds for what this one was made from. It reads the facts its fields' types
	 * lower by (`LoweringFacts`), so a change of one makes it again.
	 */
	static function keepObject(state:SessionState, generator:IrGenerator, key:Int, object:IrObject,
			declaration:Null<compiler.types.TypedAst.TypedClass>, inputs:ObjectInputs):KeptObject {
		var queries = state.queries,
			reads = state.loweringFacts.readsOf(queries, generator.takeReads(), generator.facts),
			entry = state.irObjects.put(queries, key, new KeptObject(object, declaration, inputs), reads);
		entry.declaration = declaration;
		entry.inputs = inputs;
		return entry;
	}

	/**
	 * The object of structure `anonymous`, kept by the session: last build's while it was made under `inputs` and has the
	 * structure's field order, which its name does not tell (a structure's name is made from its fields' names and types).
	 */
	public static function structureObject(state:SessionState, generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous, inputs:ObjectInputs):IrObject {
		var kept = state.irObjects, key = IrSymbol.of(anonymous.name).id, entry = kept.kept(key);
		if (entry != null && entry.declaration == null && entry.inputs == inputs
			&& sameFieldOrder(entry.object, anonymous)
			&& kept.current(state.queries, kept.slotOf(key)))
			kept.put(state.queries, key, entry);
		else {
			generator.takeReads();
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
	 * here on (`generatePendingIr`). A session keeps them as a whole (`ObjectPublication.kept`), which a build takes while it holds
	 * and the modules met the same structures (`heldKeptStructures`); `--check-reuse` makes them again and compares.
	 */
	public static function publishKeptStructures(build:FrontendBuild):Void {
		var inputs = build.objectInputs, session = build.context.session;
		build.keptStructures = [];
		if (inputs == null || session == null)
			return;
		var state = build.context.state,
			publication = session.objectPublication,
			held = heldKeptStructures(build, session),
			structures:KeptStructureObjects;
		if (held != null && !build.context.options.checkReuse)
			structures = held;
		else {
			var reads = [publication.inputsRead()], made = makeKeptStructures(build, inputs, reads);
			if (held != null) {
				checkSameObjects("kept structure object", held.objects, made.objects);
				structures = held;
			} else
				structures = publication.kept.put(state.queries, 0, made, reads);
		}
		build.keptStructures = structures.kept;
		if (structures.objects.length == 0)
			return;
		for (object in structures.objects)
			build.declaredObjects.push(object);
		build.generator = build.generator.withObjectsAdded(structures.objects);
	}

	/**
	 * Last build's structures of the kept units (`ObjectPublication.kept`), when the program has the same modules, each with the
	 * same structures and canonical classes, and the typed program the same structures: the memo holds when none of the objects
	 * and printers it read changed.
	 */
	static function heldKeptStructures(build:FrontendBuild, session:SessionScope):Null<KeptStructureObjects> {
		var state = build.context.state,
			kind = session.objectPublication.kept,
			held = kind.kept(0),
			anonymousTypes = build.typed().anonymousTypes,
			names = build.names;
		if (held == null || held.names.length != names.length || held.anonymousNames.length != anonymousTypes.length)
			return null;
		for (index in 0...anonymousTypes.length)
			if (held.anonymousNames[index] != anonymousTypes[index].name)
				return null;
		var modules = state.modules;
		for (index in 0...names.length) {
			var name = names[index];
			if (name != held.names[index])
				return null;
			var moduleState = modules.get(name),
				structures = moduleState == null ? null : moduleState.structures(),
				canonicalClasses = structures != null && moduleState != null ? state.canonicalClassesOf(name) : null;
			if (structures != held.structures[index]
				|| (structures != null && moduleState != null && canonicalClasses != held.classes[index]))
				return null;
		}
		return kind.current(state.queries, kind.slotOf(0)) ? held : null;
	}

	/** The structures of the kept units, their objects and printers made (`publishKeptStructures`), with what they read in `reads`. */
	static function makeKeptStructures(build:FrontendBuild, inputs:ObjectInputs,
			reads:Array<Int>):KeptStructureObjects {
		var state = build.context.state,
			typedNew = build.typed(),
			owners = build.semanticAssembly.owners,
			modules = state.modules,
			names = build.names.copy(),
			structures:Array<Null<ModuleStructures>> = [],
			classes:Array<Null<Array<compiler.syntax.Ast.AstClass>>> = [],
			anonymousNames = [for (anonymous in typedNew.anonymousTypes) anonymous.name],
			listed:Map<String, Bool> = [for (name in anonymousNames) name => true],
			kept:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (module in names) {
			var moduleState = modules.get(module),
				moduleStructures = moduleState == null ? null : moduleState.structures(),
				canonicalClasses = moduleStructures != null && moduleState != null ? state.canonicalClassesOf(module)
					: null;
			structures.push(moduleStructures);
			classes.push(canonicalClasses);
			if (moduleStructures != null && moduleState != null)
				for (structure in ModuleStructures.listed(moduleState, owners, canonicalClasses))
					if (!listed.exists(structure.name)) {
						listed.set(structure.name, true);
						kept.push(structure);
					}
		}
		var objects:Array<IrObject> = [];
		if (kept.length == 0)
			return new KeptStructureObjects(names, structures, classes, anonymousNames, kept, objects);
		kept.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		// Objects and printers are made by a generator that has no objects yet, as `publishObjects` makes them.
		var generator = build.generator.withObjects([]), irObjects = state.irObjects;
		for (structure in kept) {
			objects.push(structureObject(state, generator, structure, inputs));
			reads.push(QueryRead.of(irObjects.index, irObjects.slotOf(IrSymbol.of(structure.name).id)));
		}
		if (inputs.printsStructures) {
			var generation = state.irGeneration;
			for (structure in kept) {
				var fn = structurePrinter(build, generator, structure);
				reads.push(QueryRead.of(generation.index, generation.slotOf(fn.symbol.id)));
			}
		}
		return new KeptStructureObjects(names, structures, classes, anonymousNames, kept, objects);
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
	 * nothing of the structure but its object (its fields' names and lowered types, in order) and the facts the types it lowers
	 * read (`LoweringFacts`), so last build's is kept while those are. A later build may take the object without typing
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
		generator.takeReads();
		var printer = IrProgramAssembler.anonymousString(generator, anonymous);
		state.loweringFacts.read(queries, generator.takeReads(), generator.facts);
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
	 * last build's while it is made from the same typed fields (`SessionState.initializerInputs`) and the facts the types it lowers
	 * read stay (`LoweringFacts`), else made now.
	 *
	 * A field a store restored without its initializer makes no boot function: last build's is taken while it initializes `from`
	 * and nothing else (`initializesOnly`), else the build is made again with every initializer typed (`StaticInitializersNeeded`).
	 * A part is named for its position, so another program's part of the same name can initialize other fields.
	 */
	public static function bootFunction(build:FrontendBuild, name:String,
			owners:Array<compiler.types.TypedAst.TypedClass>,
			from:Array<compiler.types.TypedAst.TypedField>,
			make:() -> IrFunction, settledLazy:Bool = false):IrFunction {
		var state = build.context.state,
			queries = state.queries,
			generation = state.irGeneration,
			generator = build.generator,
			lowering = state.loweringFacts,
			key = IrSymbol.of(name).id,
			slot = generation.slotFor(key);
		var stripped = 0;
		for (field in from)
			if (TypedAstTools.hasStrippedInitializer(field))
				stripped++;
		if (settledLazy || stripped > 0) {
			var kept = generation.kept(key);
			if (kept != null && !lowering.staleIr(queries, generation, key, kept)
				&& initializesOnly(state, kept, slot, owners, from)) {
				holdReferences(state, kept);
				return kept;
			}
			if (stripped > 0)
				throw new BuildRetries.StaticInitializersNeeded(name);
		}
		state.initializerInputs.put(queries, key, from);
		if (generation.current(queries, slot)
			&& !IrProgramInitializers.isStaleProbe(generation.value(slot))) {
			if (queries.checkReuse) {
				generation.begin(queries, slot);
				state.initializerInputs.get(queries, key);
				generation.check(queries, slot, make());
			}
			var current = generation.value(slot);
			keepReferences(build, current);
			return current;
		}
		generation.begin(queries, slot);
		state.initializerInputs.get(queries, key);
		generator.takeReads();
		var made = make();
		lowering.read(queries, generator.takeReads(), generator.facts);
		var kept = generation.end(queries, slot, made);
		keepReferences(build, kept);
		return kept;
	}

	/**
	 * Has the session keep what the boot function `fn` references, for a restart to tell what it initializes (`initializesOnly`). The
	 * walk of the static initialization order asks for a probe's alone.
	 */
	static function keepReferences(build:FrontendBuild, fn:IrFunction):Void {
		if (build.context.session == null)
			return;
		var state = build.context.state;
		if (fn.name.startsWith(IrProgramInitializers.PROBE))
			holdReferences(state, fn);
		else
			_ = state.staticReferences.get(state.queries, IrSymbol.of(fn.name).id);
	}

	/**
	 * Takes the session's memo of what the boot function `fn` references as used by this build, which keeps `fn` without asking for
	 * it. Otherwise the sweep of a build that adds a function drops the memo, the store lacks it, and each restart from that store
	 * decodes the body for it (`keptReferences`). `fn` must be the build's: a memo held is not made again in this revision.
	 */
	static function holdReferences(state:SessionState, fn:IrFunction):Void {
		var references = state.staticReferences, key = IrSymbol.of(fn.name).id;
		if (referencesHold(state, key))
			references.hold(state.queries, references.slotOf(key));
	}

	/** Whether the session has a memo of what the function the generation kind holds by `key` references, made since that changed. */
	static function referencesHold(state:SessionState, key:Int):Bool {
		var references = state.staticReferences,
			slot = references.slotOf(key),
			generation = state.irGeneration,
			generated = generation.slotOf(key);
		return slot >= 0
			&& generated >= 0
			&& references.verifiedIn(slot) != 0
			&& references.computedIn(slot) >= generation.valueChangedRevision(generated);
	}

	/**
	 * Whether the boot function `kept` initializes `from`, fields of `owners`, in that order and nothing else: it writes the statics
	 * their probes write, each of which is named for its field. A field that has its initializer (one the build generates again, or
	 * typed again since) was made a probe of in this build, which has to be the one `kept`, the memo in `slot`, was made with. No
	 * probe is made of a `static dynamic` method in every build, and its binding writes the method's static alone.
	 */
	static function initializesOnly(state:SessionState, kept:IrFunction, slot:Int,
			owners:Array<compiler.types.TypedAst.TypedClass>, from:Array<compiler.types.TypedAst.TypedField>):Bool {
		var generation = state.irGeneration;
		if (IrProgramInitializers.isStaleProbe(kept))
			return false;
		if (kept.name.startsWith(IrProgramInitializers.PROBE))
			return true;
		var expected:Array<String> = [];
		for (index in 0...from.length) {
			var field = from[index],
				global = owners[index].name + "." + field.name,
				probe = generation.kept(IrSymbol.of(IrProgramInitializers.PROBE + global).id);
			if (probe != null && (IrProgramInitializers.isStaleProbe(probe)
				|| field.initializer != null
				&& generation.valueChangedRevision(generation.slotOf(IrSymbol.of(probe.name).id))
				> generation.computedIn(slot)))
				return false;
			if (field.isDynamicMethod == true)
				expected.push(global);
			else if (probe == null)
				return false;
			else
				keptReferences(state, probe).written(expected);
		}
		var written:Array<String> = [];
		keptReferences(state, kept).written(written);
		return compiler.ir.Ir.IrObjectTools.sameNames(written, expected);
	}

	/**
	 * What `fn`, the function the generation kind holds by its name, references: the session's memo of it, which a store keeps, when it
	 * was made since the function last changed, so that a restart does not decode the body for it, else read from the body. Unlike
	 * `staticReferencesOf` this brings no memo up to date, as `fn` may not hold.
	 */
	static function keptReferences(state:SessionState,
			fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences {
		var key = IrSymbol.of(fn.name).id,
			held = referencesHold(state, key) ? state.staticReferences.kept(key) : null;
		return held ?? compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences.of(fn);
	}

	/**
	 * After a build that makes no IR: a static initializer it typed again leaves the boot functions the session holds behind. Its
	 * probe is replaced by one that says so (`IrProgramInitializers.staleProbe`), which a store keeps, so that a build after a
	 * restart, which has no initializer to compare, does not take them for this one's.
	 */
	public static function markStaleInitializers(build:FrontendBuild):Void {
		var typed = build.typedNew, state = build.context.state, generation = state.irGeneration;
		// A session that never made boot functions holds none to leave behind.
		if (typed == null || build.context.session == null
			|| generation.kept(IrSymbol.of(IrProgramInitializers.PART + "0").id) == null
			&& generation.kept(IrSymbol.of(IrProgramInitializers.METHOD + "0").id) == null)
			return;
		for (classDecl in typed.classes)
			for (field in classDecl.fields)
				if (field.isStatic && field.initializer != null
					&& (field.isDynamicMethod == true || !field.isInline)) {
					var name = IrProgramInitializers.PROBE + classDecl.name + "." + field.name,
						key = IrSymbol.of(name).id,
						made = state.initializerInputs.kept(key);
					if (made == null || made.length != 1 || made[0] != field)
						generation.put(state.queries, key, IrProgramInitializers.staleProbe(name));
				}
	}

	/**
	 * The IR bodies the program is assembled from, one per cached function name, in name order: the order of the last build's
	 * when the program has the same names (`AssemblyOrder`). When on-demand IR generation ran (`build.demandReached != null`),
	 * collects only reached functions' IR plus lightweight declaration stubs (`build.demandStubs`).
	 */
	public static function collectCachedIr(build:FrontendBuild):Void {
		var context = build.context,
			modules = context.state.modules,
			names = build.names,
			order = context.state.assemblyOrder,
			demandReached = build.demandReached,
			demandStubs = build.demandStubs;
		if (demandReached != null) {
			var stubsByName = build.demandStubsByName;
			var cachedNames = build.demandSortedNames;
			// A body edit reaches the same functions: only those of the modules it changed are looked up again.
			var again = cachedNames == null ? null : order.reachedAgain(cachedNames, demandStubs, modules, names);
			if (cachedNames != null && again != null && !context.options.checkReuse) {
				build.cachedNames = cachedNames;
				build.cached = again;
				dropUnusedKeyPathFields(build.typed(), again, modules, names);
				return;
			}
			var reachedNames = cachedNames;
			if (cachedNames == null) {
				stubsByName = demandStubs.length == 0 ? null : [
					for (stub in demandStubs) stub.name => stub
				];
				cachedNames = [];
				for (symId in demandReached.keys())
					cachedNames.push(symId.name());
				for (stub in demandStubs)
					cachedNames.push(stub.name);
				std.Comparison.sort(cachedNames);
				cachedNames = FrontendCompilation.uniqueSorted(cachedNames);
			}
			build.cachedNames = cachedNames;
			var cached:Array<IrFunction> = [];
			cached.reserve(cachedNames.length);
			for (functionName in cachedNames) {
				var stub = stubsByName == null ? null : stubsByName.get(functionName);
				cached.push(stub != null ? stub : ownedFunction(build, functionName));
			}
			if (again != null) {
				if (again.length != cached.length)
					throw new InternalError("--check-reuse: the kept on-demand assembly has another length");
				for (index in 0...cached.length)
					if (again[index] != cached[index])
						throw new InternalError('--check-reuse: the kept on-demand assembly holds another ${cached[index].name}');
			}
			order.keep(cached);
			if (reachedNames != null)
				order.keepReached(cached, reachedNames, demandStubs, modules, names);
			build.cached = cached;
			dropUnusedKeyPathFields(build.typed(), cached, modules, names);
			return;
		}
		var arranged = demandStubs.length == 0 ? order.arranged(modules, names,
			name -> ownedFunction(build, name)) : null;
		if (arranged != null) {
			build.cachedNames = order.names;
			build.cached = arranged;
			dropUnusedKeyPathFields(build.typed(), arranged);
			return;
		}
		var cachedNames:Array<String> = [];
		for (moduleName in names) {
			var state = modules.get(moduleName);
			if (state != null)
				for (_ => unit in state.units.all) {
					var fn = unit.ir;
					if (fn != null)
						cachedNames.push(fn.name);
				}
		}
		var stubsByName:Null<Map<String, IrFunction>> = null;
		if (demandStubs.length > 0) {
			stubsByName = [];
			for (stub in demandStubs) {
				stubsByName.set(stub.name, stub);
				cachedNames.push(stub.name);
			}
		}
		std.Comparison.sort(cachedNames);
		cachedNames = FrontendCompilation.uniqueSorted(cachedNames);
		build.cachedNames = cachedNames;
		var cached = [for (functionName in cachedNames) {
			var stub = stubsByName == null ? null : stubsByName.get(functionName);
			stub != null ? stub : ownedFunction(build, functionName);
		}];
		order.keep(cached);
		build.cached = cached;
		dropUnusedKeyPathFields(build.typed(), cached);
	}

	/** The IR of function `name` in the module that owns it. */
	static function ownedFunction(build:FrontendBuild, name:String):IrFunction {
		var owner = build.ownerOf(name);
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

	/**
	 * Adds the anonymous structure `__string` printers already prepared by `publishObjects` into `readyIr` for `IrDemandWalk`,
	 * returning their symbol ids so the caller excludes them from module-owned `cached` (since `assembleTables` appends them).
	 */
	public static function seedStructurePrinters(build:FrontendBuild,
			readyIr:compiler.core.Symbol.SymbolMap<IrFunction>):Null<compiler.core.Symbol.SymbolMap<Bool>> {
		if (!printsStructures(build.context))
			return null;
		var state = build.context.state,
			queries = state.queries,
			generation = state.irGeneration,
			seeded:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;
		for (object in build.objects)
			if (object.methods.length == 1 && object.methods[0].name == "__string"
				&& compiler.semantic.SemanticSignature.isAnonymousName(object.name)
				&& object.methods[0].functionName.name == IrProgramAssembler.anonymousStringName(object.name)) {
				var sym = object.methods[0].functionName,
					printer = generation.slotOf(sym.id);
				if (generation.current(queries, printer)) {
					var fn = generation.value(printer), symId = sym.symbolId();
					readyIr.set(symId, fn);
					if (seeded == null)
						seeded = new compiler.core.Symbol.SymbolMap<Bool>();
					seeded.set(symId, true);
				}
			}
		return seeded;
	}

	/**
	 * Prepares the declaration tables (`irNatives`, `irCNatives`, `objects`, `interfaces`, `enums`, `liveInitializers`) needed
	 * before on-demand IR generation; `assembleTables` reuses them directly when `build.tablesPrepared` is true.
	 */
	public static function prepareDemandTables(build:FrontendBuild):Void {
		if (build.tablesPrepared)
			return;
		var context = build.context,
			generator = build.generator,
			typedNew = build.typed(),
			session = context.session,
			keptTables = session == null ? null : session.stageMemos.declarationTables,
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
			for (native in compiler.ir.inspect.IrInstrumentation.natives())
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
		build.liveInitializers = context.livePatching && !context.isWasmTarget()
			? context.state.backend.liveInitializers(generator, typedNew) : [];
		build.objects = programObjects(build);
		build.interfaces = keptTables != null ? keptTables.interfacesOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.interfacesFrom(generator, typedNew);
		build.enums = keptTables != null ? keptTables.enumsOf(generator, typedNew,
			checkReuse) : IrProgramAssembler.enumsFrom(generator, typedNew);
		build.tablesPrepared = true;
	}

	/** The declaration tables, natives and initializers the IR pipeline assembles the program from. */
	public static function assembleTables(build:FrontendBuild):Void {
		prepareDemandTables(build);
		var context = build.context,
			generator = build.generator,
			typedNew = build.typed(),
			session = context.session,
			keptTables = session == null ? null : session.stageMemos.declarationTables,
			checkReuse = context.options.checkReuse,
			liveInitializers = build.liveInitializers;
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
		// Without a session the references are this build's alone: kept for its own reads, not in the session's kind.
		var oneShotStaticRefs:Null<Map<Int, compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences>> =
			session == null ? [] : null;
		function refsOf(fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences {
			var map = oneShotStaticRefs;
			if (map == null)
				return staticReferencesOf(state, fn);
			var key = fn.symbol.id, cached = map.get(key);
			if (cached == null) {
				cached = compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences.of(fn);
				map.set(key, cached);
			}
			return cached;
		}
		var keptDescriptors = session == null ? null : session.stageMemos.typeDescriptors;
		build.irNatives = keptDescriptors != null ? keptDescriptors.withoutUncalled(build.irNatives, build.cached,
			refsOf, checkReuse) : compiler.ir.passes.objects.IrTypeDescriptors.withoutUncalled(build.irNatives,
			build.cached, refsOf);
		build.cached = keptDescriptors != null ? keptDescriptors.withoutUnusedReflection(build.irNatives, build.cached,
			checkReuse) : compiler.ir.passes.objects.IrTypeDescriptors.withoutUnusedReflection(build.irNatives,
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
		// `Type.resolveClass`'s and `Type.resolveEnum`'s natives, when the program calls them: made from its declarations before
		// the descriptors are known, so the ones they give are the program's.
		// Reading every declaration would force a lazy restart to parse every restored module.
		var resolvedSemantic:compiler.semantic.SemanticProgram = semantic;
		function resolverNames(enums:Bool):Array<String> {
			if (!resolvedSemantic.isLazy && !checkReuse)
				return IrTypeDescriptors.resolvable(resolvedSemantic.declarations, enums);
			var names:Array<String> = [];
			for (moduleName in build.names) {
				var module = state.modules.get(moduleName);
				var outline = module == null ? null : module.outline;
				if (outline == null)
					return IrTypeDescriptors.resolvable(resolvedSemantic.declarations, enums);
				var exposed:Array<String> = enums ? outline.resolvableEnums : outline.resolvableClasses;
				for (name in exposed)
					names.push(name);
			}
			std.Comparison.sort(names);
			if (checkReuse && !SessionState.sameDependencies(names,
				IrTypeDescriptors.resolvable(resolvedSemantic.declarations, enums)))
				throw new InternalError("--check-reuse: type resolver names differ from the module outlines");
			return names;
		}
		var resolvers = IrTypeDescriptors.resolvers(build.irNatives, resolverNames, keptDescriptors, checkReuse);
		if (resolvers != null) {
			build.irNatives = resolvers.natives;
			for (fn in resolvers.functions)
				build.cached.push(reuseOrPut(fn));
		}
		var declarations = semantic.declarations,
			lazySemantic = semantic.isLazy,
			alsoDescribed = classOf == null ? null : classOf.declarations,
			storedDescriptors:Null<Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor>> =
				(lazySemantic
				&& state.lastBuild.typeDescriptors.length > 0) ? heldDescriptors(build, declarations) : null,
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
					var map = storedDescriptors;
					var stored = map == null ? null : map.get(name);
					stored != null ? compiler.types.TypeDescriptorContents.ofStored(stored)
						: compiler.types.TypeDescriptorContents.of(declarations, name);
				},
					refsOf, alsoDescribed);
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepDescribed(declarations, build.cached, refsOf,
					alsoDescribed, descriptors);
		}
		if (describedReused && keptDescriptors != null && keptDescriptors.storedDescriptors != null) {
			state.lastBuild.typeDescriptors = keptDescriptors.storedDescriptors;
		} else {
			var builtStored = [for (desc in descriptors) {
				var stored = lazySemantic && storedDescriptors != null ? storedDescriptors.get(desc.name) : null;
				stored ?? compiler.ir.passes.objects.IrTypeDescriptors.storedDescriptorOf(declarations,
					desc);
			}];
			state.lastBuild.typeDescriptors = builtStored;
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepStoredDescriptors(builtStored);
		}
		// The type a descriptor names, read from the stored descriptors a lazy build kept where it has them.
		function runtimeTypeOf(name:String):Null<compiler.types.Type.CompilerType> {
			var map = storedDescriptors;
			if (lazySemantic && map != null && map.exists(name))
				return compiler.ir.passes.objects.IrTypeDescriptors.runtimeTypeFromStored(map, name);
			return compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name);
		}
		// A held type's test has an arm per descriptor the program has: kept while its inputs hold.
		var isInstance:Null<{natives:Array<compiler.ir.Ir.IrNative>, fn:IrFunction}>;
		if (!lazySemantic && keptDescriptors != null
			&& keptDescriptors.isInstanceHolds(build.irNatives, descriptors, declarations,
			build.context.targetProfile(),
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
				runtimeTypeOf, generator.typeTest);
			if (isInstance != null) {
				build.irNatives = isInstance.natives;
				var keptFn = reuseOrPut(isInstance.fn);
				build.cached.push(keptFn);
				isInstance = {natives: isInstance.natives, fn: keptFn};
			}
			if (!lazySemantic && keptDescriptors != null)
				keptDescriptors.keepIsInstance(nativesBeforeIsInstance, descriptors, declarations,
					build.context.targetProfile(),
					generator.facts, isInstance);
		}
		// Making a value of a held enum has an arm per enum descriptor the program has: few, and only in a program that calls it.
		var enumCreate = compiler.ir.passes.objects.IrTypeDescriptors.enumCreate(build.irNatives, descriptors,
			runtimeTypeOf, build.cached);
		if (enumCreate != null) {
			build.irNatives = enumCreate.natives;
			build.cached.push(reuseOrPut(enumCreate.fn));
		}
		// Making an object of a held class has an arm per class descriptor the program has, and only in a program that calls it.
		var classCreate = compiler.ir.passes.objects.IrTypeDescriptors.classCreate(build.irNatives, descriptors,
			runtimeTypeOf, build.cached);
		if (classCreate != null) {
			build.irNatives = classCreate.natives;
			for (fn in classCreate.functions)
				build.cached.push(reuseOrPut(fn));
		}
		build.staticFields = keptTables != null ? keptTables.staticFieldsOf(generator, typedNew, descriptors,
			checkReuse) : IrProgramAssembler.staticFieldsFrom(generator, typedNew, descriptors);
		var initializers = IrProgramAssembler.staticInitializersFrom(generator, typedNew, build.initializationClasses,
			build.cached, descriptors, generationWarnings, refsOf,
			(name, owners, from, make) -> bootFunction(build, name, owners, from, make, settledLazy),
			session == null ? null : session.stageMemos.functions,
			session == null ? null : session.stageMemos.staticInitialization,
			context.options.checkReuse, keptDescriptors, build.staticInitProbes).concat(liveInitializers);
		// `__init`, made from names alone, and the live initializers are made every build: one made the same is last build's.
		for (index in 0...initializers.length)
			initializers[index] = reuseOrPut(initializers[index]);
		// The boot functions kept as a whole (`StaticInitializationKept.heldBoot`) were not asked for one by one (`bootFunction`).
		if (session != null)
			for (fn in initializers)
				holdReferences(state, fn);
		build.initializers = initializers;
		if (context.livePatching && !context.isWasmTarget())
			for (warning in compiler.ir.analysis.IrNoGcAudit.liveBoxes(build.cached, build.objects,
				() -> context.sourceAnchors()))
				generationWarnings.push(warning);
		TypingWarnings.publishGeneration(context, build.names, generationWarnings, build.rollbackModules);
		// The printers made with the objects (`structurePrinter`), for every structure the program has.
		if (printsStructures(context)) {
			// Every object whose `__string` structureObject pointed at a generated printer.
			for (object in build.objects)
				if (object.methods.length == 1 && object.methods[0].name == "__string"
					&& compiler.semantic.SemanticSignature.isAnonymousName(object.name)
					&& object.methods[0].functionName.name == IrProgramAssembler.anonymousStringName(object.name)) {
					var printer = generation.slotOf(object.methods[0].functionName.id);
					if (!generation.current(queries, printer))
						throw new InternalError('Anonymous structure "${object.name}" has no generated __string');
					build.cached.push(generation.value(printer));
				}
		}
		build.reflectable = keptTables != null ? keptTables.reflectableOf(typedNew, build.keptStructures,
			checkReuse) : IrProgramAssembler.reflectableObjectsFrom(typedNew, build.keptStructures);
	}

	/** Rebuild only bodies where cleanup unlinked a third or more of the rows. A session already
		compacts its results when publishing them. The backend still needs every final body. */
	static function compactSparseBodies(functions:Array<IrFunction>):Void {
		var builder = compiler.ir.IrBodyBuilder.worker(), sole = IrFunction.soleBodies(functions);
		for (index in 0...functions.length) {
			var fn = functions[index], body = fn.bodyToPack();
			if (body == null || !body.edited)
				continue;
			// Count a terminator for every block so even an unterminated block cannot overstate the saving.
			var linked = body.instructionCount() + body.blockCount();
			if (linked * 3 <= body.rowLimit() * 2 && sole.get(body) == true) {
				functions[index] = IrFunction.ofBody(compiler.ir.IrBodyBuilder.compact(body, builder).freeze(false),
					fn);
				body.release();
			}
		}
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
			entryPoint = build.semanticAssembly.entryPoint,
			session = context.session;
		// A plain build whose pipeline inputs equal the last build's gets that build's final IR: no pass runs. With `--check-reuse`
		// the passes run anyway and the result is compared with the reused one.
		// A live build never matches a `PipelineSnapshot` and skips `checkFrontendReuse`, so it needs no `PipelineInputs`.
		var inputs = session != null && !context.livePatching ? inputsOf(build) : null,
			previousPipeline = session == null ? null : session.pipelineSnapshot,
			reuseMiss:Null<String>;
		if (context.livePatching)
			reuseMiss = "live patching";
		else if (session == null || inputs == null)
			reuseMiss = "no earlier build";
		else if (previousPipeline != null)
			reuseMiss = previousPipeline.mismatch(inputs, build.context.targetProfile());
		else {
			var matched = session.storedPipelineSnapshot.match(inputs, build.context.targetProfile());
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
			PipelineSnapshot.checkEqualInputs(reusedPipeline.inputs, inputs, build.context.targetProfile());
		build.reuseMiss = reuseMiss;
		build.matchesPrevious = matchesPrevious;
		build.checkingReuse = checkingReuse;
		build.reusedPipeline = reusedPipeline;
		if (reusedPipeline != null && !checkingReuse) {
			ir = reusedPipeline.ir;
			inlinerChanged = [];
			if (session != null && session.pipelineSnapshot == null && inputs != null && !context.livePatching)
				session.pipelineSnapshot = new PipelineSnapshot(inputs, ir, build.context.targetProfile());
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
			var canonicalList = [for (object in objects) {
				if (object.isValue && object.nativeLayout != null) {
					var canonical = canonicalObjects.get(object.name);
					if (canonical == null)
						throw new InternalError('Missing canonical layout for "${object.name}"');
					canonical;
				} else object;
			}];
			ir = IrProgramAssembler.assemble(generator, context.targetProfile(), assembleInput, irNatives, objects,
				build.interfaces,
				build.enums, build.staticFields,
				build.initializers, entryPoint, irCNatives, build.reflectable, context.valueArrayTarget(),
				context.exportedFunctions(), context.livePatching ? Live : Plain,
				canonicalList, context.options, meter, session == null ? null : session.stageMemos,
				context.state.classIds, build.unreachedRuntimeFlags, build.unreachedFastPaths,
				build.demandSkippedIds);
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
				var memos = session == null ? null : session.stageMemos;
				for (fn in cached)
					if (PositionalName.is(fn.name))
						ownPrints.set(fn.name, PositionalName.fingerprint(fn, cNativeNames, memos));
				ir.positionalFingerprints = PositionalName.nested(ownPrints);
			}
			context.state.backend.captureLivePositions(context, cached, ir);
			var semantic = context.state.semanticProgram;
			if (context.livePatching && !context.isWasmTarget() && semantic != null) {
				var signatures = semantic.signatures;
				ir.parameterDefaults = name -> parameterDefaults(signatures.get(name));
			}
			// The passes and their order are `IrPipeline.target`, from the closed enum tag ABI to the frontend verifier.
			var passes = new compiler.ir.pipeline.IrPipelineContext(context.targetProfile(),
				context.valueArrayTarget());
			passes.livePatching = context.livePatching;
			passes.pruneFromEntry = !context.livePatching;
			passes.exportedFunctions = context.exportedFunctions();
			passes.developmentMetadata = context.developmentMetadata;
			passes.sources = context.sourceAnchors();
			passes.reflectable = build.reflectable;
			passes.options = context.options;
			passes.meter = meter;
			passes.instrumentScope = build.instrumentScope;
			// The stages over bodies keep their memos in the session too.
			passes.stageMemos = session == null ? null : session.stageMemos;
			// The generator's functions are the pipeline's input and only a next build reads them again: a build that keeps no
			// session lets them go while the passes run, which then hold the only copy of the program.
			if (retention.releaseCachedBeforeTargetPasses) {
				build.cached = [];
				cached = [];
				context.state.releaseGeneratedIr();
			}
			ir = compiler.ir.pipeline.IrPipeline.target.run(ir, passes);
			if (session == null && passes.isRelease() && !checkingReuse && !context.options.keepIr)
				compactSparseBodies(ir.functions);
			if (passes.stageMemos != null) {
				var memos = passes.stageMemos;
				if (ir.functions == memos.runOutputsA || ir.functions == memos.runOutputsB)
					ir.functions = ir.functions.copy();
				memos.releaseRunBuffers();
				if (context.state.backend.readsEveryFunction())
					memos.ended(ir.functions);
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
			if (session != null)
				session.pipelineSnapshot = (context.livePatching
					|| inputs == null) ? null : new PipelineSnapshot(inputs, ir, build.context.targetProfile());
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
		std.Comparison.sort(regenerated);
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
		var factsDiff = freshBuild.generator.facts.differenceAt(build.generator.facts, build.context.targetProfile());
		if (factsDiff != null)
			throw new InternalError('--check-reuse: warm ProgramFacts differs from fresh (fresh against warm, $factsDiff)');
		var freshInputs = inputsOf(freshBuild),
			keptInputs = inputsOf(build),
			difference = PipelineSnapshot.inputsDifference(freshInputs, keptInputs);
		if (difference != null)
			throw new InternalError('--check-reuse: what the frontend kept from earlier builds differs from a fresh frontend run ($difference)');
		PipelineSnapshot.checkEqualInputs(freshInputs, keptInputs, build.context.targetProfile());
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
			for (id in ir.stubbedFunctions.keys())
				if (!freshIr.stubbedFunctions.exists(id))
					difference = 'function ${id.name()} is a stub';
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
			instrumentScope:Null<compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope>,
			functions:Array<IrFunction>,
			initializers:Array<IrFunction>,
			natives:Array<compiler.ir.Ir.IrNative>, cNatives:Array<compiler.ir.Ir.IrCNative>,
			objects:Array<IrObject>,
			interfaces:Array<compiler.ir.Ir.IrInterface>, enums:Array<compiler.ir.Ir.IrEnum>,
			staticFields:Array<compiler.ir.Ir.IrStaticField>,
			entryPoint:Null<String>, reflectable:Null<Array<String>>):PipelineInputs {
		// Copies: the passes add to the arrays they are given, and the root compares a next build's tables with these.
		var tables = new IrProgram(entryPoint == null ? "" : entryPoint);
		tables.natives = natives.copy();
		tables.cNatives = cNatives.copy();
		tables.objects = objects.copy();
		tables.interfaces = interfaces.copy();
		tables.enums = enums.copy();
		tables.staticFields = staticFields.copy();
		var session = context.session, cache = session == null ? null : session.pipelineInputsCache;
		var nextReflCache:Null<SessionScope.PipelineReflectableCache> = cache == null ? null : cache.reflectable;
		var rPart:String;
		if (reflectable == null)
			rPart = "-";
		else if (reflectable.length == 0)
			rPart = "";
		else if (nextReflCache != null && sameObjectRefs(nextReflCache.objects, objects)
			&& compiler.ir.IrDeclarationEquality.sameStringArrays(nextReflCache.reflectable, reflectable))
			rPart = nextReflCache.part;
		else {
			var objectNames:Map<String, Bool> = [for (object in objects) object.name => true];
			// Reflection ignores a name that has no object (a typed program can list an empty anonymous type no function uses), and no
			// pass gives such a name an object later.
			rPart = [for (name in reflectable) if (objectNames.exists(name)) name].join(";");
			if (session != null)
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
			instrument = instrumentScope == null ? "-" : ValueText.of(instrumentScope),
			exported = context.rawExportedFunctions(),
			profile = context.targetProfile();
		var nextStaticCache:Null<SessionScope.PipelineStaticEnvCache> = cache == null ? null : cache.staticEnv;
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
				"target:" + ValueText.of(valueTarget),
				"wasm:" + wasm,
				"live:" + live,
				"development:" + development,
				"options:" + options.key(),
				"instrument:" + instrument,
				"exports:" + exported.join(",")
			].join("\n");
			profileLine = "profile:" + profile.key();
			if (session != null)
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
		if (session != null
			&& (cache == null || cache.reflectable != nextReflCache || cache.staticEnv != nextStaticCache))
			session.pipelineInputsCache = {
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
	public static function dropUnusedKeyPathFields(typed:TypedProgram, functions:Array<IrFunction>,
			?modules:Map<String, compiler.modules.ModuleState>, ?names:Array<String>):Void {
		var hasCacheClass = false;
		for (entry in typed.classes)
			if (entry.name.contains(compiler.types.typing.keypaths.KeyPathRuntime.CACHE_SEPARATOR)) {
				hasCacheClass = true;
				break;
			}
		if (!hasCacheClass)
			return;
		var read:Map<String, Bool> = [], deferredFields:Null<Map<String, Bool>> = null;
		for (fn in functions)
			if (fn.name.startsWith(compiler.types.typing.keypaths.KeyPathTyping.LITERAL_PREFIX))
				{
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == compiler.ir.IrOpcode.GlobalGet)
						read.set(body.symbol(row).name, true);
			}
		if (modules != null && names != null)
			for (name in names) {
				var state = modules.get(name);
				if (state == null || !state.units.anyDeferred())
					continue;
				for (fnName => unit in state.units.all)
					if (unit.irDeferred
						&& fnName.startsWith(compiler.types.typing.keypaths.KeyPathTyping.LITERAL_PREFIX))
						{
						if (deferredFields == null)
							deferredFields = [];
						var digest = compiler.core.TextDigest.sha256(fnName);
						deferredFields.set("$p$" + digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32)),
							true);
					}
			}
		var kept:Array<compiler.types.TypedAst.TypedClass> = [];
		for (entry in typed.classes) {
			if (!entry.name.contains(compiler.types.typing.keypaths.KeyPathRuntime.CACHE_SEPARATOR)) {
				kept.push(entry);
				continue;
			}
			var fields = [
				for (field in entry.fields)
					if (!field.isStatic || read.exists(entry.name + "." + field.name)
					|| (deferredFields != null && deferredFields.exists(field.name))) field
			];
			if (fields.length == 0)
				continue;
			kept.push(fields.length == entry.fields.length ? entry : {
				name: entry.name,
				genericParameters: entry.genericParameters,
				isValue: entry.isValue,
				isFlat: entry.isFlat,
				isPortable: entry.isPortable,
				isNullSafe: entry.isNullSafe,
				nativeLayouts: entry.nativeLayouts,
				base: entry.base,
				erasedStorage: entry.erasedStorage,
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
	 * made, kept with it in its module while it is held (`ModuleUnit.made`), and gone with it. A session keeps their order
	 * (`SessionState.programObjectOrder`); `--check-reuse` orders them again and compares.
	 */
	static function programObjects(build:FrontendBuild):Array<IrObject> {
		var declared = build.declaredObjects,
			modules = build.context.state.modules,
			closureObjects = build.closureObjects,
			checkReuse = build.context.options.checkReuse,
			order = build.context.session != null ? build.context.state.programObjectOrder : null;
		build.declaredObjects = [];
		build.closureObjects = null;
		var result = order != null ? order.arranged(declared, closureObjects, build.names, modules) : null;
		if (result == null || checkReuse) {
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
			std.Comparison.sort(names);
			var sorted:Array<IrObject> = [];
			for (name in names) {
				var obj = byName.get(name);
				if (obj != null)
					sorted.push(obj);
			}
			if (result != null)
				checkSameOrder("the kept program objects order", result, sorted);
			else if (order != null && !checkReuse)
				order.keep(names);
			result = sorted;
		}
		return result;
	}

	/** The literal defaults of the optional parameters of a function declared as `signature` (`IrProgram.parameterDefaults`). */
	static function parameterDefaults(signature:Null<compiler.syntax.Ast.AstFunction>):Null<Map<String, compiler.ir.Ir.IrDefault>> {
		if (signature == null)
			return null;
		var defaults:Map<String, compiler.ir.Ir.IrDefault> = [];
		for (argument in signature.arguments) {
			var value = argument.defaultValue;
			var literal:Null<compiler.ir.Ir.IrDefault> = value == null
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
