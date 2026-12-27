package compiler.modules;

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

	public function new(state:SessionState) {
		this.state = state;
		for (module in state.modules) {
			var classes:Map<String, Int> = [], outline = module.outline;
			if (outline != null)
				for (name in outline.classes)
					classes.set(name, IrSymbol.of(name).id);
			for (name => unit in module.units.all) {
				if (!saved(unit))
					continue;
				var id = IrSymbol.of(name).id, dot = name.lastIndexOf(".");
				owners.set(id, {module: module, name: name});
				var owner = dot < 0 ? null : classes.get(name.substr(0, dot));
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
				for (read in record.reads)
					if (QueryRead.kind(read) == facts.index && facts.aspect(QueryRead.key(read)) == FactAspect.Unit)
						reach(facts.name(QueryRead.key(read)));
		// Takes a function the session has with its IR, and reaches the shared helpers it uses.
		function take(name:String, unit:ModuleUnits.ModuleUnit, ir:IrFunction):Void {
			uses.clear();
			usesOf(ir, uses);
			var outside:Array<{module:ModuleState, name:String}> = [],
				helpers:Array<String> = [],
				genCallees:Null<Array<String>> = null,
				isForeign = false,
				isGen = generated(name);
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
					if (isGen && generated(used.name)) {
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
			functions.set(IrSymbol.of(name).id, true);
			if (genCallees != null)
				generatedDeps.set(name, genCallees);
			for (helper in helpers)
				reach(helper);
			var owner = unit.typed?.physicalOwner, mentions = UnitIrFacts.within(irFacts, ir).mentions;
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
					else if (unit.irDeferred && unit.typed != null)
						leftOut.set(name, true);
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
