package compiler.compilation;

import compiler.modules.ModuleState;
import compiler.semantic.InitializerUnit;
import compiler.syntax.Ast.AstClass;
import compiler.types.TypedAst.TypedAnonymous;

/**
 * The structures each unit a module holds met when it was typed or registered (`UnitRecords`), by unit: the module's part of the
 * program's anonymous types, which a fresh build, typing every unit, lists. A unit typed again gives its own, and a unit the prune
 * removes takes its own with it, so after the prune a build lists the structures of the units it kept
 * (`FrontendCompilation.publishKeptStructures`). Kept with the module (`ModuleState.structures`) and copied with it, so a build that
 * is not taken leaves those of the state it copied.
 *
 * Every structure the module's units met, each once, is made the first time a build asks for it and kept until a unit's record
 * changes, for the declarations it was made under: a build that changes nothing of the module lists it without reading the units. A module has a few units with a record, so they are two arrays rather than a map.
 */
@:allow(compiler.modules.StoredModules)
@:nullSafety(Strict)
class ModuleStructures {
	final units:Array<String>;
	final types:Array<Array<TypedAnonymous>>;

	/** The structures the units the program still has met, each once, under the canonicalization that produced `classes`. */
	var all:Null<Array<TypedAnonymous>> = null;

	var classes:Null<Array<AstClass>> = null;

	function new(units:Array<String>, types:Array<Array<TypedAnonymous>>) {
		this.units = units;
		this.types = types;
	}

	/** Drops the warm union cache and its canonical-AST reference so `releaseSyntax` can reclaim syntax trees. */
	public function clearCached():Void {
		all = null;
		classes = null;
	}

	public function copy():ModuleStructures {
		var result = new ModuleStructures(units.copy(), types.copy());
		result.all = all;
		result.classes = classes;
		return result;
	}

	public function get(unit:String):Null<Array<TypedAnonymous>> {
		var index = units.indexOf(unit);
		return index < 0 ? null : types[index];
	}

	/** Gives `unit` of `state`, which a build copied for writing, the structures `met`, or none when null. */
	public static function set(session:Null<SessionScope>, state:ModuleState, unit:String,
			met:Null<Array<TypedAnonymous>>):Void {
		var record = session != null ? session.moduleRecord(state) : state.sessionRecord;
		if (record == null)
			return;
		var structures = record.structures;
		if (structures == null) {
			if (met == null)
				return;
			structures = new ModuleStructures([], []);
			record.structures = structures;
		}
		var index = structures.units.indexOf(unit);
		if (met != null) {
			if (index < 0) {
				structures.units.push(unit);
				structures.types.push(met);
			} else
				structures.types[index] = met;
		} else if (index >= 0) {
			structures.units.splice(index, 1);
			structures.types.splice(index, 1);
			if (structures.units.length == 0) {
				record.structures = null;
				return;
			}
		}
		structures.all = null;
	}

	/** The structures the units of `state` the program still has met, each once. */
	public static function listed(state:ModuleState, owners:Map<String, String>):Array<TypedAnonymous> {
		var structures = state.structures();
		if (structures == null)
			return [];
		var all = structures.all;
		if (all == null || !madeUnder(structures, state)) {
			all = union(structures, state, owners);
			structures.all = all;
			structures.classes = state.canonicalClasses;
		}
		return all;
	}

	/**
	 * Whether the program still has `unit` of `state`: a declared function, a field's initializer (`Class.__init.x`), or a function
	 * the module holds (a generated one stays while a build keeps it). Read only of the module's declarations and functions.
	 */
	static function exists(state:ModuleState, unit:String, owners:Map<String, String>):Bool
		return declared(state, unit, owners) || state.units.hasTyped(unit);

	/** Whether `state` declares `unit`: a function the program owns, or the initializer of a field one of its classes declares. */
	public static function declared(state:ModuleState, unit:String, owners:Map<String, String>):Bool {
		if (owners.exists(unit))
			return true;
		var owner = InitializerUnit.ownerClass(unit), field = InitializerUnit.field(unit);
		if (owner == null || field == null)
			return false;
		var name = field.substr(field.lastIndexOf(".") + 1);
		for (classDecl in state.canonicalClasses)
			if (classDecl.name == owner) {
				for (candidate in classDecl.fields)
					if (candidate.name == name && candidate.initializer != null)
						return true;
				return false;
			}
		return false;
	}

	static function madeUnder(structures:ModuleStructures, state:ModuleState):Bool
		return structures.classes == state.canonicalClasses;

	static function union(structures:ModuleStructures, state:ModuleState,
			owners:Map<String, String>):Array<TypedAnonymous> {
		var all:Array<TypedAnonymous> = [], seen:Map<String, Bool> = [];
		for (index in 0...structures.units.length)
			if (exists(state, structures.units[index], owners))
				for (type in structures.types[index])
					if (!seen.exists(type.name)) {
						seen.set(type.name, true);
						all.push(type);
					}
		return all;
	}

	/** Check mode: the structures kept for `state` are those of the units the program still has. */
	public static function check(state:ModuleState, owners:Map<String, String>):Void {
		var structures = state.structures();
		if (structures == null || !madeUnder(structures, state))
			return;
		var all = structures.all;
		if (all == null)
			return;
		var expected = [for (type in union(structures, state, owners)) type.name => true],
			listed = [for (type in all) type.name => true];
		for (name in expected.keys())
			if (!listed.exists(name))
				throw new compiler.core
					.InternalError('module "${state.name}" keeps no structure "$name", which a unit it has met');
		for (name in listed.keys())
			if (!expected.exists(name))
				throw new compiler.core
					.InternalError('module "${state.name}" keeps structure "$name", which no unit it has met');
	}
}
