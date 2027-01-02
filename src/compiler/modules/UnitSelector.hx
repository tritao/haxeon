package compiler.modules;

import compiler.core.QualifiedName;
import compiler.compilation.ModuleFunctionEdges;
import compiler.compilation.ModuleFunctionEdges.UnitIrFacts;
import compiler.compilation.SessionState;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.query.QueryKind.QueryRead;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.UnitReads;
import compiler.semantic.GeneratedNames;
import compiler.semantic.UnitKind;

/** The functions of one module that a unit's code uses and the unit does not hold. */
typedef RequiredFunctions = {
	final module:String;
	final functions:Array<String>;
}

/** What a compilation unit holds of a session (`UnitSelector.select`). */
class UnitSelection {
	/** The unit's modules, by name. */
	public final modules:Map<String, ModuleState>;

	/** The symbols of the functions the unit holds with their IR. */
	public final functions:Map<Int, Bool>;

	/**
	 * The functions of its modules it leaves out, by name: those generated for code of a package the unit does not depend on, and
	 * the shared helpers (`SharedHelperModule`) its code does not reach.
	 */
	public final leftOut:Map<String, Bool>;

	/** What its code uses of other modules, by module name: the build that restores the unit needs each typed (`StoredModules`). */
	public final required:Array<RequiredFunctions>;

	/**
	 * The modules outside the unit whose declarations it keeps the prints of, by name: a build that restores the unit compares
	 * them with the declarations it reads, and takes every one of a module no loaded unit has the prints of as new.
	 */
	public final compared:Map<String, Bool>;

	/** The generated classes and enums its code names (`ModuleFunctionEdges.generatedTypeName`), by name. */
	public final generatedTypes:Map<String, Bool>;

	public function new(modules:Map<String, ModuleState>, functions:Map<Int, Bool>, leftOut:Map<String, Bool>,
			required:Array<RequiredFunctions>, compared:Map<String, Bool>, generatedTypes:Map<String, Bool>) {
		this.modules = modules;
		this.functions = functions;
		this.leftOut = leftOut;
		this.required = required;
		this.compared = compared;
		this.generatedTypes = generatedTypes;
	}
}

/**
 * Chooses what each compilation unit of a session holds (ADR 0005 §2): its own modules, whole but for the generated functions
 * made for packages it does not depend on. A specialization lives with its declaration, so a session's standard library modules
 * hold those of every package's types; saved with the library they would tie its unit to one program.
 *
 * The shared helpers of the types no declaration owns are every unit's: each holds those its own code reaches, and the build that
 * loads several takes them together.
 *
 * What the unit's code uses of other units is named (`UnitSelection.required`) and not copied. It is what the reachability walk
 * follows from a body: the functions it calls, and every function of a class it constructs or calls a method through, and of the
 * classes that one extends.
 *
 * One selector serves every unit of a save: it indexes the session once.
 */
class UnitSelector {
	final state:SessionState;

	/** By symbol, the name of each function with IR, and the module holding it. */
	final owners:Map<Int, {module:ModuleState, name:String}> = [];

	/** By symbol, each class's functions with IR. */
	final members:Map<Int, Array<Int>> = [];

	/** By symbol, the class each class extends. */
	final bases:Map<Int, Int> = [];

	/** By source path, each module in the session (for span-based ownership of deferred generated units). */
	final moduleByPath:Map<String, ModuleState> = [];

	public function new(state:SessionState) {
		this.state = state;
		for (module in state.modules) {
			if (module.source.path != "")
				moduleByPath.set(module.source.path, module);
			var classes:Map<String, Int> = [], outline = module.outline;
			if (outline != null)
				for (name in outline.classes)
					classes.set(name, IrSymbol.of(name).id);
			for (name => unit in module.units.all) {
				if (!saved(unit) && !deferred(unit))
					continue;
				var id = IrSymbol.of(name).id, ownerName = QualifiedName.parent(name);
				owners.set(id, {module: module, name: name});
				var owner = ownerName == null ? null : classes.get(ownerName);
				if (owner != null) {
					var list = members.get(owner);
					if (list == null)
						members.set(owner, [id]);
					else
						list.push(id);
				}
			}
		}
		var declarations = state.typedDeclarations;
		if (declarations != null)
			for (declared in declarations.classes) {
				var base = declared.base;
				if (base != null)
					bases.set(IrSymbol.of(declared.name).id, IrSymbol.of(base).id);
			}
	}

	/** Whether a store writes the unit's typed function and IR (`StoredModules.writeModule`). */
	static function saved(unit:ModuleUnits.ModuleUnit):Bool
		return unit.ir != null && !unit.irPending && unit.typed != null;

	/** Whether a store writes the unit's deferred typed header without IR (`StoredModules.writeModule`). */
	static function deferred(unit:ModuleUnits.ModuleUnit):Bool
		return unit.ir == null && unit.irDeferred && !unit.irPending && unit.typed != null;

	/** Whether function `name` is made on demand for the code that uses it, wherever its module is (`StoredModules.restore`). */
	public static function generated(name:String):Bool
		return (GeneratedNames.isSpecialization(name) && !GeneratedNames.inOwnerSpecialization(name))
			|| UnitKind.sharedHelper(name);

	/**
	 * What the unit of the modules `include` takes holds. `dependsOn` tells whether the unit depends on the package of another
	 * module; without it every module counts as one it does. `compares` tells the other modules it keeps the prints of; all without
	 * it.
	 */
	public function select(include:(ModuleState) -> Bool, ?dependsOn:(ModuleState) -> Bool,
			?compares:(ModuleState) -> Bool):UnitSelection {
		var modules:Map<String, ModuleState> = [], functions:Map<Int, Bool> = [], leftOut:Map<String, Bool> = [];
		var compared:Map<String, Bool> = [], generatedTypes:Map<String, Bool> = [];
		for (module in state.modules)
			if (include(module))
				modules.set(module.name, module);
			else if (compares == null || compares(module))
				compared.set(module.name, true);
		var session = state.sessionScope, irFacts = session == null ? null : session.unitIrFacts;
		var uses:Map<Int, Bool> = [], required:Map<String, Map<String, Bool>> = [];
		var shared = modules.get(SharedHelperModule.NAME), reached:Map<String, Bool> = [], pending:Array<String> = [];
		var generatedDeps:Map<String, Array<String>> = [];
		function reach(name:String):Void
			if (!reached.exists(name) && shared?.units?.get(name) != null) {
				reached.set(name, true);
				pending.push(name);
			}
		var facts = state.declarationFacts;
		// The helpers typing asked for: a value boxed to `Dynamic` reaches its operations by its runtime type, with no call.
		function reachRead(record:Null<UnitReads>):Void
			if (record != null)
				for (i in 0...record.readCount) {
					var read = record.readAt(i);
					if (QueryRead.kind(read) == facts.index && facts.aspect(QueryRead.key(read)) == FactAspect.Unit)
						reach(facts.name(QueryRead.key(read)));
				}
		function isForeignDeclaration(factName:String):Bool {
			if (dependsOn == null)
				return false;
			var ownerMod = state.declarationOwners.get(factName);
			if (ownerMod == null) {
				var factOwner = QualifiedName.parent(factName);
				if (factOwner != null && factOwner != "")
					ownerMod = state.declarationOwners.get(factOwner);
			}
			if (ownerMod == null || modules.exists(ownerMod))
				return false;
			var depMod = state.modules.get(ownerMod);
			return depMod != null && !dependsOn(depMod);
		}
		// Takes a function the session has with its IR (or deferred typed header), and reaches the shared helpers it uses.
		function take(name:String, unit:ModuleUnits.ModuleUnit, ir:Null<IrFunction>):Void {
			uses.clear();
			var outside:Array<{module:ModuleState, name:String}> = [],
				helpers:Array<String> = [],
				genCallees:Null<Array<String>> = null,
				isForeign = false,
				isGen = generated(name);
			if (ir != null) {
				usesOf(ir, uses);
			} else {
				var typed = unit.typed;
				if (typed == null)
					return;
				usesOfDeferred(typed, uses);
				if (isGen && dependsOn != null) {
					var spanModule = moduleByPath.get(typed.span.file.path);
					if (spanModule != null && !modules.exists(spanModule.name) && !dependsOn(spanModule))
						isForeign = true;
				}
				var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
				if (record != null)
					for (i in 0...record.readCount) {
						var read = record.readAt(i);
						if (QueryRead.kind(read) == facts.index) {
							var key = QueryRead.key(read), aspect = facts.aspect(key);
							if (aspect == FactAspect.Unit) {
								var target = facts.name(key);
								if (target != name) {
									uses.set(IrSymbol.of(target).id, true);
									if (isGen && dependsOn != null) {
										var depRecord = facts.unitRecord(key);
										if (depRecord != null && !modules.exists(depRecord.module)) {
											var depMod = state.modules.get(depRecord.module);
											if (depMod != null && !dependsOn(depMod))
												isForeign = true;
										}
									}
								}
							} else if (isGen && !isForeign && isDeclarationAspect(aspect)
								&& isForeignDeclaration(facts.name(key)))
								isForeign = true;
						}
					}
			}
			for (id in uses.keys()) {
				var used = owners.get(id);
				if (used == null) {
					if (isGen && shared?.units?.get(IrSymbol.at(id).name) != null)
						isForeign = true;
					continue;
				}
				if (used.module == shared)
					helpers.push(used.name);
				if (modules.exists(used.module.name)) {
					if (isGen && used.name != name && generated(used.name)) {
						if (genCallees == null)
							genCallees = [];
						genCallees.push(used.name);
					}
					continue;
				}
				if (dependsOn != null && !dependsOn(used.module))
					isForeign = true;
				outside.push(used);
			}
			if (isForeign && isGen) {
				leftOut.set(name, true);
				return;
			}
			if (ir != null)
				functions.set(IrSymbol.of(name).id, true);
			if (genCallees != null)
				generatedDeps.set(name, genCallees);
			for (helper in helpers)
				reach(helper);
			var typed = unit.typed,
				owner = typed?.physicalOwner,
				mentions = ir != null ? UnitIrFacts.within(irFacts, ir).mentions
					: typed == null ? null : typed.releasedReaches == null
					? ModuleFunctionEdges.deferredMentionsOf(typed, unit.enumSpecializations,
					state.typedDeclarations == null ? null : state.typedDeclarations.genericOwnerAliases)
					: unit.deferredMentions;
			if (owner != null)
				generatedTypes.set(owner, true);
			if (mentions != null)
				for (names in [mentions.classes, mentions.enums])
					for (named in names)
						if (ModuleFunctionEdges.generatedTypeName(named))
							generatedTypes.set(named, true);
			for (used in outside) {
				// Its readers ask for a generated function again where no unit holds it.
				if (generated(used.name))
					continue;
				var names = required.get(used.module.name);
				if (names == null)
					required.set(used.module.name, names = new Map<String, Bool>());
				names.set(used.name, true);
			}
		}
		for (module in modules)
			if (module != shared)
				for (name => unit in module.units.all) {
					var ir = unit.ir;
					if (ir != null && saved(unit))
						take(name, unit, ir);
					else if (deferred(unit))
						take(name, unit, null);
				}
		if (shared != null) {
			// Records tell of code without a function too, such as a field's initializer.
			for (id in 0...facts.resultLimit) {
				var record = facts.unitRecord(id);
				if (record != null && record.module != shared.name && modules.exists(record.module)
					&& !leftOut.exists(facts.name(id)))
					reachRead(record);
			}
			// A function made with a helper goes with it, and one of a generated class with the class.
			var made:Map<String, Array<String>> = [], ofClass:Map<String, Array<String>> = [];
			for (name => unit in shared.units.all) {
				var typed = unit.typed;
				if (typed != null) {
					addTo(made, typed.origin, name);
					addTo(ofClass, typed.physicalOwner, name);
				}
			}
			do {
				var next = pending.pop();
				while (next != null) {
					var unit = shared.units.get(next), ir = unit?.ir;
					if (unit != null && ir != null && saved(unit))
						take(next, unit, ir);
					else if (unit != null && deferred(unit))
						take(next, unit, null);
					else
						leftOut.set(next, true);
					if (!leftOut.exists(next)) {
						reachRead(facts.unitRecord(facts.existing(FactAspect.Unit, next)));
						for (name in made.get(next) ?? [])
							reach(name);
					}
					next = pending.pop();
				}
				for (type => names in ofClass)
					if (generatedTypes.exists(type))
						for (name in names)
							reach(name);
			} while (pending.length > 0);
			for (name in shared.units.all.keys())
				if (!reached.exists(name))
					leftOut.set(name, true);
		}
		// Any generated function (e.g. an array wire codec) whose generated callee was left out of this unit must be left out too,
		// so the saved unit never retains a helper with a dangling call to an omitted callee.
		var changed = true;
		while (changed) {
			changed = false;
			for (caller => callees in generatedDeps) {
				if (leftOut.exists(caller))
					continue;
				for (callee in callees)
					if (leftOut.exists(callee)) {
						leftOut.set(caller, true);
						functions.remove(IrSymbol.of(caller).id);
						changed = true;
						break;
					}
			}
		}
		return new UnitSelection(modules, functions, leftOut, [
			for (module => names in required)
				{module: module, functions: [for (name in names.keys()) name]}
		], compared, generatedTypes);
	}

	static function isDeclarationAspect(aspect:FactAspect):Bool
		return switch aspect {
			case Signature | Body | Shape | Members | Initializer | Purity | NoReturn | Case | WireShape | TypeKind
				| ClassField | GenericMembers | OwnerBody | Location:
				true;
			default:
				false;
		};

	static function addTo(table:Map<String, Array<String>>, key:Null<String>, name:String):Void {
		if (key == null)
			return;
		var list = table.get(key);
		if (list == null)
			table.set(key, [name]);
		else
			list.push(name);
	}

	/** Adds to `uses` the functions the body `ir` can run. */
	function usesOf(ir:IrFunction, uses:Map<Int, Bool>):Void {
		var body = ir.encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Call | IrOpcode.StaticClosure | IrOpcode.InstanceClosure:
					uses.set(body.symbol(row).id, true);
				case IrOpcode.NewObject:
					addClass(body.symbol(row).id, uses);
				case IrOpcode.MethodCall:
					addClass(body.valueSymbolId(body.operand(row, 0)).toInt(), uses);
				default:
			}
	}

	/** Adds to `uses` the functions a deferred typed body (or its released reaches) can run. */
	function usesOfDeferred(typed:compiler.types.TypedAst.TypedFunction, uses:Map<Int, Bool>):Void {
		function note(target:String):Void {
			var id = IrSymbol.of(target).id;
			uses.set(id, true);
			if (!owners.exists(id)) {
				var owner = QualifiedName.parent(target);
				if (owner != null && owner != "")
					addClass(IrSymbol.of(owner).id, uses);
			}
		}
		function create(className:String):Void
			addClass(IrSymbol.of(className).id, uses);
		if (typed.body != null)
			typed.body.reaches(note, create);
		else if (typed.releasedReaches != null)
			typed.releasedReaches.follow(note, create);
	}

	function addClass(id:Int, uses:Map<Int, Bool>):Void {
		var at:Null<Int> = id;
		while (at != null) {
			var list = members.get(at);
			if (list != null)
				for (member in list)
					uses.set(member, true);
			at = bases.get(at);
		}
	}
}
