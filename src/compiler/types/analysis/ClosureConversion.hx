package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedClosurePlan;
import compiler.types.TypedAst.TypedEnvironmentRequirement;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStorageRequirement;
import compiler.types.TypedAst.TypedTaskEnvironment;

/** How much closure conversion had collected at some point: what was added after it is counted from here. */
typedef ClosureConversionMark = {
	final functions:Int;
	final storage:Int;
	final environments:Int;
}

/** Collects the runtime artifacts produced by closure conversion. */
@:lifetime(typed)
class ClosureConversion {
	/** Where a conversion that collected nothing stands. */
	public static final START:ClosureConversionMark = {functions: 0, storage: 0, environments: 0};

	/** What was collected, made with the first artifact: most units convert no closure. */
	var collected:Null<ClosureArtifacts> = null;

	public function new() {}

	function artifacts():ClosureArtifacts {
		var made = collected;
		if (made == null)
			collected = made = new ClosureArtifacts();
		return made;
	}

	/** Whether nothing was collected. */
	public function isEmpty():Bool {
		var made = collected;
		return made == null
			|| (made.functions.length == 0 && made.storage.length == 0 && made.environments.length == 0);
	}

	public function addFunction(fn:TypedFunction):Void
		artifacts().functions.push(fn);

	/** Adds `fn` unless a function of its name was added this way before: a helper every user would make the same way. */
	public function addFunctionOnce(fn:TypedFunction):Void {
		var made = artifacts();
		if (made.onceNames.exists(fn.name))
			return;
		made.onceNames.set(fn.name, true);
		made.functions.push(fn);
	}

	public function addCell(name:String, valueType:CompilerType, kind:CellStorageKind):Void {
		var made = artifacts();
		if (made.cellNames.exists(name))
			return;
		made.cellNames.set(name, true);
		made.storage.push({name: name, valueType: valueType, kind: kind});
	}

	public function addEnvironment(name:String, captures:Array<TypedCapture>, ?task:TypedTaskEnvironment):Void {
		var made = artifacts();
		if (made.environmentNames.exists(name))
			return;
		made.environmentNames.set(name, true);
		made.environments.push({name: name, captures: captures.copy(), task: task});
	}

	public function generatedFunctionCount():Int {
		var made = collected;
		return made == null ? 0 : made.functions.length;
	}

	public function generatedFunction(index:Int):TypedFunction
		return artifacts().functions[index];

	public function mark():ClosureConversionMark {
		var made = collected;
		return made == null ? START : {
			functions: made.functions.length,
			storage: made.storage.length,
			environments: made.environments.length
		};
	}

	/** Passes the types of everything added since `from` through `map` (see `TypedTypeMap`). */
	public function mapTypesSince(from:ClosureConversionMark, map:compiler.types.TypedTypeMap):Void {
		var made = collected;
		if (made == null)
			return;
		var functions = made.functions, storage = made.storage, environments = made.environments;
		for (index in from.functions...functions.length)
			functions[index] = map.typedFunction(functions[index]);
		for (index in from.storage...storage.length) {
			var requirement = storage[index];
			storage[index] = {
				name: requirement.name,
				valueType: map.type(requirement.valueType),
				kind: requirement.kind
			};
		}
		for (index in from.environments...environments.length) {
			var requirement = environments[index];
			environments[index] = {
				name: requirement.name,
				captures: [for (item in requirement.captures) map.capture(item)],
				task: mapTask(requirement.task, map)
			};
		}
	}

	static function mapTask(task:Null<TypedTaskEnvironment>,
			map:compiler.types.TypedTypeMap):Null<TypedTaskEnvironment>
		return task == null ? null : {type: map.type(task.type), step: map.name(task.step)};

	/** Adds to `target` what was added here between `from` and `to`, keeping `target`'s first cell, environment and helper of a name. */
	public function appendTo(target:ClosureConversion, from:ClosureConversionMark, to:ClosureConversionMark):Void {
		var made = collected;
		if (made == null)
			return;
		for (index in from.functions...to.functions) {
			var fn = made.functions[index];
			if (made.onceNames.exists(fn.name))
				target.addFunctionOnce(fn);
			else
				target.addFunction(fn);
		}
		for (index in from.storage...to.storage) {
			var requirement = made.storage[index];
			target.addCell(requirement.name, requirement.valueType, requirement.kind);
		}
		for (index in from.environments...to.environments) {
			var requirement = made.environments[index];
			target.addEnvironment(requirement.name, requirement.captures, requirement.task);
		}
	}

	/**
	 * Adds to `target` copies of what was added here between `from` and `to`, as `copy` makes them (`TypedTypeMap.typedFunction`,
	 * `name`, `capture`), keeping `target`'s first cell, environment and helper of a name: what a body typed once made, made
	 * again for a function made from it (`TypingOutput.replayInto`).
	 */
	public function copyTo(target:ClosureConversion, from:ClosureConversionMark, to:ClosureConversionMark,
			copy:compiler.types.TypedTypeMap):Void {
		var made = collected;
		if (made == null)
			return;
		for (index in from.functions...to.functions) {
			var fn = made.functions[index];
			if (made.onceNames.exists(fn.name))
				target.addFunctionOnce(copy.typedFunction(fn));
			else
				target.addFunction(copy.typedFunction(fn));
		}
		for (index in from.storage...to.storage) {
			var requirement = made.storage[index];
			target.addCell(copy.name(requirement.name), requirement.valueType, requirement.kind);
		}
		for (index in from.environments...to.environments) {
			var requirement = made.environments[index];
			target.addEnvironment(copy.name(requirement.name), [for (item in requirement.captures) copy.capture(item)],
				mapTask(requirement.task, copy));
		}
	}

	public function plan():TypedClosurePlan {
		var made = collected;
		return made == null ? {storage: [], environments: []} : {
			storage: made.storage.copy(),
			environments: made.environments.copy()
		};
	}
}

/** The artifacts a `ClosureConversion` collected. */
@:lifetime(typed)
private class ClosureArtifacts {
	public final functions:Array<TypedFunction> = [];
	public final storage:Array<TypedStorageRequirement> = [];
	public final environments:Array<TypedEnvironmentRequirement> = [];
	public final cellNames:Map<String, Bool> = [];
	public final environmentNames:Map<String, Bool> = [];

	/** The functions added with `addFunctionOnce`, by name. */
	public final onceNames:Map<String, Bool> = [];

	public function new() {}
}
