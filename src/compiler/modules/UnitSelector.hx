package compiler.modules;

import compiler.compilation.ModuleFunctionEdges;
import compiler.compilation.SessionState;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.semantic.GeneratedNames;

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

	/** The generated functions of its modules it leaves out, by name: made for code of a package the unit does not depend on. */
	public final foreign:Map<String, Bool>;

	/** What its code uses of other modules, by module name: the build that restores the unit needs each typed (`StoredModules`). */
	public final required:Array<RequiredFunctions>;

	/** The modules of packages it neither is nor depends on, by name, of which it keeps nothing. */
	public final unrelated:Map<String, Bool>;

	public function new(modules:Map<String, ModuleState>, functions:Map<Int, Bool>, foreign:Map<String, Bool>,
			required:Array<RequiredFunctions>, unrelated:Map<String, Bool>) {
		this.modules = modules;
		this.functions = functions;
		this.foreign = foreign;
		this.required = required;
		this.unrelated = unrelated;
	}
}

/**
 * Chooses what each compilation unit of a session holds (ADR 0005 §2): its own modules, whole but for the generated functions
 * made for packages it does not depend on. A specialization lives with its declaration, so a session's standard library modules
 * hold those of every package's types; saved with the library they would tie its unit to one program.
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
		return GeneratedNames.isSpecialization(name) && !GeneratedNames.inOwnerSpecialization(name)
			|| ModuleFunctionEdges.sharedName(name);

	/**
	 * What the unit of the modules `include` takes holds. `dependsOn` tells whether the unit depends on the package of another
	 * module; without it every module counts as one it does. `unrelated` tells the modules it keeps nothing of; none without it.
	 */
	public function select(include:ModuleState->Bool, ?dependsOn:ModuleState->Bool,
			?unrelated:ModuleState->Bool):UnitSelection {
		var modules:Map<String, ModuleState> = [], functions:Map<Int, Bool> = [], foreign:Map<String, Bool> = [];
		var apart:Map<String, Bool> = [];
		for (module in state.modules)
			if (include(module))
				modules.set(module.name, module);
			else if (unrelated != null && unrelated(module))
				apart.set(module.name, true);
		var uses:Map<Int, Bool> = [], required:Map<String, Map<String, Bool>> = [];
		for (module in modules)
			for (name => unit in module.units.all) {
				var ir = unit.ir;
				if (ir == null || !saved(unit))
					continue;
				uses.clear();
				usesOf(ir, uses);
				var outside:Array<{module:ModuleState, name:String}> = [], isForeign = false;
				for (id in uses.keys()) {
					var used = owners.get(id);
					if (used == null || modules.exists(used.module.name))
						continue;
					if (dependsOn != null && !dependsOn(used.module))
						isForeign = true;
					outside.push(used);
				}
				if (isForeign && generated(name)) {
					foreign.set(name, true);
					continue;
				}
				functions.set(IrSymbol.of(name).id, true);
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
		return new UnitSelection(modules, functions, foreign, [
			for (module => names in required)
				{module: module, functions: [for (name in names.keys()) name]}
		], apart);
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
