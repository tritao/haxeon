package compiler.modules;

import compiler.compilation.ModuleFunctionEdges;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.Ir.IrObject;
import compiler.ir.IrFunction;
import compiler.semantic.GeneratedNames;
import compiler.semantic.LambdaName;
import compiler.semantic.UnitKind;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.LintFact;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.typing.HelperRequests;

/**
 * A function a module holds, and what typing and IR generation made of it. A module keeps one of these per unit
 * (`ModuleUnits`) in place of one map per product, so that what a unit is can be kept, copied and stored as one record.
 */
@:allow(compiler.modules.ModuleUnits)
class ModuleUnit {
	/** The typed function, while the module holds it. */
	public var typed(default, null):Null<TypedFunction> = null;

	/** The module's revision when `typed` was typed; 0 while the module holds no typed function of this name. */
	public var typedAt(get, never):Int;

	/**
	 * Whether a build typed the body since it last changed, whether the program kept it or pruned it: demand typing selects it
	 * again only once it changes, and walks past it (docs/design/DEMAND_TYPING.md).
	 */
	public var typedBody(get, never):Bool;

	/** The structure shapes this typed unit opens (ADR 0040), or null for none. */
	public var openedStructures(default, null):Null<Map<String, Bool>> = null;

	/**
	 * The enum specializations typing the unit made, while it waits for its IR (`irPending`), or null for none: what it names until
	 * IR names them (`ModuleFunctionEdges.retention`). A stored unit waiting for its IR is restored without its typed function, and
	 * typed again, so these are not stored.
	 */
	public var enumSpecializations(default, null):Null<Map<String, Bool>> = null;

	/**
	 * What the unit's typing told lint (`LintFact`), or null for nothing: a function's, or a body's checked alone or a field
	 * initializer's, which no function holds. Kept while the unit is, for the analyses that do not type it again.
	 */
	public var lintFacts(default, null):Null<Array<LintFact>> = null;

	/** The IR the function was lowered to. A build that typed it again without lowering leaves the old one, `irPending`. */
	public var ir(default, null):Null<IrFunction> = null;

	/** Typed by a build that did not lower it: the next build that lowers generates its IR. */
	public var irPending(get, never):Bool;

	/** Typed by a lowering build, whose on-demand reachability walk did not reach it yet (IR generated lazily if reached). */
	public var irDeferred(get, never):Bool;

	/** Generated classes and enum specializations named by a deferred unit restored without its typed body. */
	public var deferredMentions(default, null):Null<compiler.compilation.FrontendCompilation.TypeMentions> = null;

	/**
	 * The objects the function made when it was typed (its closures' environments, its captured locals' cells), or null for
	 * none: they are the program's while the function is, and go with it (`FrontendIrAssemblyPhase.programObjects`).
	 */
	public var made(default, null):Null<Array<IrObject>> = null;

	/** `typedAt` above the three flags, `typedBody`, `irPending` and `irDeferred`: one word for all four. */
	var bits = 0;

	function new() {}

	inline function get_typedAt():Int
		return bits >>> 3;

	inline function get_typedBody():Bool
		return (bits & TYPED_BODY) != 0;

	inline function get_irPending():Bool
		return (bits & IR_PENDING) != 0;

	inline function get_irDeferred():Bool
		return (bits & IR_DEFERRED) != 0;

	inline function setTypedAt(revision:Int):Void
		bits = (revision << 3) | (bits & (TYPED_BODY | IR_PENDING | IR_DEFERRED));

	inline function setTypedBody(typed:Bool):Void
		bits = typed ? bits | TYPED_BODY : bits & ~TYPED_BODY;

	inline function setIrPending(pending:Bool):Void
		bits = pending ? bits | IR_PENDING : bits & ~IR_PENDING;

	inline function setIrDeferred(deferred:Bool):Void
		bits = deferred ? bits | IR_DEFERRED : bits & ~IR_DEFERRED;

	static inline final TYPED_BODY = 1;
	static inline final IR_PENDING = 2;
	static inline final IR_DEFERRED = 4;

	function empty():Bool
		return typed == null && (bits & (TYPED_BODY | IR_PENDING | IR_DEFERRED)) == 0 && ir == null && made == null
			&& openedStructures == null && enumSpecializations == null && deferredMentions == null && lintFacts == null;

	function copy():ModuleUnit {
		var result = new ModuleUnit();
		result.typed = typed;
		result.bits = bits;
		result.openedStructures = openedStructures == null ? null : openedStructures.copy();
		result.enumSpecializations = enumSpecializations;
		result.deferredMentions = deferredMentions;
		result.lintFacts = lintFacts;
		result.ir = ir;
		result.made = made;
		return result;
	}
}

/** Identifies one version across copies without keeping the module or its typed bodies alive. */
final class UnitVersion {
	public final number:Int;
	public function new(number:Int)
		this.number = number;
}

/**
 * The units of a module, by name: each the record of a function the module holds (`ModuleUnit`). A unit is listed while any of
 * its parts is set, and every change goes through here, so that a copy of a module's state (`ModuleState.copy`) is a copy of
 * its units.
 */
class ModuleUnits {
	final units:Map<String, ModuleUnit>;

	/** How many units wait for their IR (`ModuleUnit.irPending`). */
	var pendingCount = 0;

	/** How many units have deferred IR (`ModuleUnit.irDeferred`). */
	var deferredCount = 0;

	/** How many units made objects (`ModuleUnit.made`): few do, and a build reads them all. */
	var madeCount = 0;

	/**
	 * Another object whenever the objects some unit made change, which leaves `version` as it is; null while none ever did. Two
	 * copies with the very stamp have the very objects.
	 */
	public var madeStamp(default, null):Null<UnitVersion> = null;

	var openedStructuresCount = 0;

	/** How many units hold lint facts (`ModuleUnit.lintFacts`): few do, and every analysis of a session reads them. */
	var lintFactsCount = 0;

	/** How many units are generated helpers (`FunctionOriginKind.Helper`), and how many shared provider helpers. */
	var helperCount = 0;

	var sharedHelperCount = 0;

	/** Incremented whenever a unit's typed function or IR is added, replaced or removed. */
	public var version(default, null) = 0;

	var stamp:Null<UnitVersion>;

	/** Two copies can reach the same version number through different edits. */
	public function versionStamp():UnitVersion {
		var held = stamp;
		if (held == null || held.number != version)
			stamp = held = new UnitVersion(version);
		return held;
	}

	public function new()
		units = [];

	public inline function get(name:String):Null<ModuleUnit>
		return units.get(name);

	/** Every unit, by name, to read: a unit changes only through the methods here. */
	public var all(get, never):compiler.core.ReadOnlyMap<String, ModuleUnit>;

	inline function get_all():compiler.core.ReadOnlyMap<String, ModuleUnit>
		return units;

	public function typed(name:String):Null<TypedFunction> {
		var unit = units.get(name);
		return unit == null ? null : unit.typed;
	}

	public function hasTyped(name:String):Bool {
		var unit = units.get(name);
		return unit != null && unit.typed != null;
	}

	/** The module revision the unit's function was typed at, or 0 when the module holds none of its name. */
	public function typedAt(name:String):Int {
		var unit = units.get(name);
		return unit == null ? 0 : unit.typedAt;
	}

	public function ir(name:String):Null<IrFunction> {
		var unit = units.get(name);
		return unit == null ? null : unit.ir;
	}

	public function hasIr(name:String):Bool {
		var unit = units.get(name);
		return unit != null && unit.ir != null;
	}

	public function irPending(name:String):Bool {
		var unit = units.get(name);
		return unit != null && unit.irPending;
	}

	public function irDeferred(name:String):Bool {
		var unit = units.get(name);
		return unit != null && unit.irDeferred;
	}

	public function typedBody(name:String):Bool {
		var unit = units.get(name);
		return unit != null && unit.typedBody;
	}

	/** Whether a unit made objects. */
	public inline function anyMade():Bool
		return madeCount > 0;

	/** Whether a unit opens any structure shape. */
	public inline function anyOpenedStructures():Bool
		return openedStructuresCount > 0;

	/** Whether a unit holds lint facts. */
	public inline function anyLintFacts():Bool
		return lintFactsCount > 0;

	/** Whether a unit waits for its IR. */
	public inline function anyPending():Bool
		return pendingCount > 0;

	/** Whether a unit has deferred IR. */
	public inline function anyDeferred():Bool
		return deferredCount > 0;

	/** Whether a unit is a generated helper (`FunctionOriginKind.Helper`). */
	public inline function anyHelpers():Bool
		return helperCount > 0;

	/** Whether a unit is a shared provider helper (`ProviderOperations.sharedAcrossModules`). */
	public inline function anySharedHelpers():Bool
		return sharedHelperCount > 0;

	/** The names of the units that wait for their IR, sorted. */
	public function pendingNames():Array<String> {
		if (pendingCount == 0)
			return [];
		var result:Array<String> = [];
		for (name => unit in units)
			if (unit.irPending)
				result.push(name);
		std.Comparison.sort(result);
		return result;
	}

	/** The names of the units with a typed function. */
	public function typedNames():Array<String>
		return [for (name => unit in units) if (unit.typed != null) name];

	/**
	 * Adds opened structure shapes of every unit not in `skip` into `target`. With `reach`, a function that is declared, or made for
	 * a declared one, counts only when `reach` has its declaration.
	 */
	public function collectOpenedStructures(typedUnits:Map<String, Bool>, skip:Map<String, Bool>,
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction>, target:Map<String, Bool>,
			settled:Bool, ?reach:Map<String, Bool>):Void {
		if (openedStructuresCount == 0)
			return;
		for (name => unit in units) {
			var opened = unit.openedStructures;
			if (opened == null)
				continue;
			var typed = unit.typed,
				current = typedByName.get(name);
			if (current != null && current != typed)
				continue;
			if (current != null && typedUnits.exists(name))
				continue;
			// A settled restart emits no typed functions. Its restored helpers still belong to the
			// program. After typing, only helpers requested by the current program contribute.
			if (current == null
				&& (skip.exists(name)
				|| (typed != null && typed.origin != null && typed.originKind != FunctionOriginKind.Specialization
				&& (skip.exists(typed.origin) || (!settled && HelperRequests.originSubject(typed.origin) != null)))))
				continue;
			if (current == null && reach != null && unreached(name, typed, reach))
				continue;
			for (shape in opened.keys())
				target.set(shape, true);
		}
	}

	/**
	 * Whether function `name` of a library module is one `reach` leaves out of the program: a declared function, or one made for
	 * one, that `reach` does not have. Specializations, initializers and shared helpers are not reached by name.
	 */
	public static function unreached(name:String, typed:Null<compiler.types.TypedAst.TypedFunction>,
			reach:Map<String, Bool>):Bool
		return !GeneratedNames.isSpecialization(name) && UnitKind.initializedClass(name) == null
			&& typed?.originKind != FunctionOriginKind.Specialization
			&& (typed == null || !ModuleFunctionEdges.shared(typed))
			&& !reach.exists(LambdaName.outermost(typed?.origin ?? name));

	/** Gives `name` its opened structure shapes, or none when null. */
	public function setOpenedStructures(name:String, opened:Null<Map<String, Bool>>):Void {
		var unit = opened != null ? writable(name) : units.get(name);
		if (unit == null)
			return;
		openedStructuresCount += (opened != null ? 1 : 0) - (unit.openedStructures != null ? 1 : 0);
		unit.openedStructures = opened;
		if (opened == null)
			release(name, unit);
	}
	/** Gives `name` the lint facts its typing recorded, or none when null (an array the unit owns from here on). */
	public function setLintFacts(name:String, facts:Null<Array<LintFact>>):Void {
		var unit = facts != null ? writable(name) : units.get(name);
		if (unit == null)
			return;
		lintFactsCount += (facts != null ? 1 : 0) - (unit.lintFacts != null ? 1 : 0);
		unit.lintFacts = facts;
		if (facts == null)
			release(name, unit);
	}

	/** Calls `each` with every unit that holds lint facts, by name. */
	public function forEachLintFacts(each:(name:String, unit:ModuleUnit) -> Void):Void {
		if (lintFactsCount == 0)
			return;
		for (name => unit in units)
			if (unit.lintFacts != null)
				each(name, unit);
	}

	/**
	 * The typed function of `name`, typed at module revision `revision`, with the structure shapes it opens and, while it waits
	 * for its IR, the enum specializations its typing made.
	 */
	public function setTyped(name:String, fn:TypedFunction, revision:Int, ?openedStructures:Map<String, Bool>,
			?enumSpecializations:Map<String, Bool>):Void {
		var unit = writable(name);
		var previous = unit.typed;
		if (previous != fn) {
			helperCount += (isHelper(fn) ? 1 : 0) - (isHelper(previous) ? 1 : 0);
			sharedHelperCount += (isSharedHelper(fn) ? 1 : 0) - (isSharedHelper(previous) ? 1 : 0);
			version++;
		}
		unit.typed = fn;
		unit.setTypedAt(revision);
		openedStructuresCount += (openedStructures != null ? 1 : 0) - (unit.openedStructures != null ? 1 : 0);
		unit.openedStructures = openedStructures;
		if (unit.enumSpecializations != enumSpecializations)
			version++;
		unit.enumSpecializations = enumSpecializations;
	}

	/** Gives the unit its IR, or none when null. */
	public function setIr(name:String, ir:Null<IrFunction>):Void {
		var unit = ir != null ? writable(name) : units.get(name);
		if (unit == null)
			return;
		if (unit.ir != ir)
			version++;
		unit.ir = ir;
		if (ir != null) {
			if (unit.irDeferred) {
				unit.setIrDeferred(false);
				deferredCount--;
			}
			unit.deferredMentions = null;
			if (!unit.irPending && unit.enumSpecializations != null) {
				version++;
				unit.enumSpecializations = null;
			}
		} else
			release(name, unit);
	}

	public function setIrPending(name:String, pending:Bool):Void {
		var unit = pending ? writable(name) : units.get(name);
		if (unit == null || unit.irPending == pending)
			return;
		unit.setIrPending(pending);
		pendingCount += pending ? 1 : -1;
		if (!pending) {
			if (!unit.irDeferred && unit.enumSpecializations != null) {
				version++;
				unit.enumSpecializations = null;
			}
			release(name, unit);
		}
	}

	public function setIrDeferred(name:String, deferred:Bool):Void {
		var unit = deferred ? writable(name) : units.get(name);
		if (unit == null || unit.irDeferred == deferred)
			return;
		unit.setIrDeferred(deferred);
		deferredCount += deferred ? 1 : -1;
		if (!deferred) {
			unit.deferredMentions = null;
			if (!unit.irPending && unit.enumSpecializations != null) {
				version++;
				unit.enumSpecializations = null;
			}
			release(name, unit);
		}
	}

	public function setDeferredMentions(name:String,
			mentions:Null<compiler.compilation.FrontendCompilation.TypeMentions>):Void {
		var unit = mentions != null ? writable(name) : units.get(name);
		if (unit == null)
			return;
		if (unit.deferredMentions != mentions)
			version++;
		unit.deferredMentions = mentions;
		if (mentions == null)
			release(name, unit);
	}

	public function setTypedBody(name:String, typed:Bool):Void {
		var unit = typed ? writable(name) : units.get(name);
		if (unit == null)
			return;
		unit.setTypedBody(typed);
		if (!typed)
			release(name, unit);
	}

	public function setMade(name:String, made:Null<Array<IrObject>>):Void {
		var unit = made != null ? writable(name) : units.get(name);
		if (unit == null)
			return;
		madeCount += (made != null ? 1 : 0) - (unit.made != null ? 1 : 0);
		if (!sameMade(unit.made, made))
			madeStamp = new UnitVersion(0);
		unit.made = made;
		if (made == null)
			release(name, unit);
	}

	static function sameMade(left:Null<Array<IrObject>>, right:Null<Array<IrObject>>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** Drops the function `name` with what it was typed and lowered to and the objects it made; whether its body was typed stays. */
	public function removeFunction(name:String):Void {
		var unit = units.get(name);
		if (unit == null)
			return;
		var previous = unit.typed;
		if (previous != null) {
			if (isHelper(previous))
				helperCount--;
			if (isSharedHelper(previous))
				sharedHelperCount--;
		}
		if (previous != null || unit.ir != null)
			version++;
		unit.typed = null;
		unit.setTypedAt(0);
		if (unit.openedStructures != null)
			openedStructuresCount--;
		unit.openedStructures = null;
		unit.enumSpecializations = null;
		if (unit.lintFacts != null)
			lintFactsCount--;
		unit.lintFacts = null;
		unit.ir = null;
		if (unit.irPending) {
			unit.setIrPending(false);
			pendingCount--;
		}
		if (unit.irDeferred) {
			unit.setIrDeferred(false);
			deferredCount--;
		}
		unit.deferredMentions = null;
		if (unit.made != null) {
			madeCount--;
			madeStamp = new UnitVersion(0);
		}
		unit.made = null;
		release(name, unit);
	}

	/**
	 * Lets go of every unit's typed function and the objects it made, for a compile that keeps no session: what the module
	 * records of its units (typed bodies, revisions) stays.
	 */
	public function releaseTyped():Void {
		if (anyMade())
			madeStamp = new UnitVersion(0);
		each(unit -> {
			unit.typed = null;
			unit.made = null;
			unit.enumSpecializations = null;
		});
	}

	/** Lets go of the objects every unit made. */
	public function releaseMade():Void
		each(unit -> unit.made = null);

	/** Forgets which bodies were typed: the next build types every body it reaches. */
	public function clearTypedBodies():Void
		each(unit -> unit.setTypedBody(false));

	/** Lets go of every unit's IR. Which units wait for theirs stays. */
	public function releaseIr():Void
		each(unit -> unit.ir = null);

	public function clearPending():Void
		each(unit -> {
			unit.setIrPending(false);
			unit.enumSpecializations = null;
		});

	/** Applies `change` to every unit, then drops the units it left empty and counts the parts again. */
	function each(change:(ModuleUnit) -> Void):Void {
		var emptied:Array<String> = [];
		pendingCount = 0;
		deferredCount = 0;
		madeCount = 0;
		openedStructuresCount = 0;
		lintFactsCount = 0;
		helperCount = 0;
		sharedHelperCount = 0;
		version++;
		for (name => unit in units) {
			change(unit);
			if (unit.empty())
				emptied.push(name);
			else
				count(name, unit);
		}
		for (name in emptied)
			units.remove(name);
	}

	function count(name:String, unit:ModuleUnit):Void {
		if (unit.irPending)
			pendingCount++;
		if (unit.irDeferred)
			deferredCount++;
		if (unit.made != null)
			madeCount++;
		if (unit.openedStructures != null)
			openedStructuresCount++;
		if (unit.lintFacts != null)
			lintFactsCount++;
		var fn = unit.typed;
		if (fn != null) {
			if (isHelper(fn))
				helperCount++;
			if (isSharedHelper(fn))
				sharedHelperCount++;
		}
	}

	static function isHelper(fn:Null<TypedFunction>):Bool
		return fn != null && fn.originKind == FunctionOriginKind.Helper;

	static function isSharedHelper(fn:Null<TypedFunction>):Bool
		return fn != null && switch fn.role {
			case ProviderFunction(_, operation): ProviderOperations.sharedAcrossModules(operation);
			default: false;
		};

	public function copy():ModuleUnits {
		var result = new ModuleUnits();
		for (name => unit in units)
			result.units.set(name, unit.copy());
		result.pendingCount = pendingCount;
		result.deferredCount = deferredCount;
		result.madeCount = madeCount;
		result.madeStamp = madeStamp;
		result.openedStructuresCount = openedStructuresCount;
		result.lintFactsCount = lintFactsCount;
		result.helperCount = helperCount;
		result.sharedHelperCount = sharedHelperCount;
		result.version = version;
		result.stamp = stamp;
		return result;
	}

	function writable(name:String):ModuleUnit {
		var unit = units.get(name);
		if (unit == null) {
			unit = new ModuleUnit();
			units.set(name, unit);
		}
		return unit;
	}

	inline function release(name:String, unit:ModuleUnit):Void
		if (unit.empty())
			units.remove(name);
}
