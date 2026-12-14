package compiler.types.typing;

/**
 * Accumulates the modules typing made each function call although its source may name none of them. The graph has added them
 * all before typing (`RuntimeType.programModules`, `RuntimeType.companionModules`); the frontend checks that it did.
 */
@:nullSafety(Strict)
class RuntimeDependencyTracker {
	public static inline final TYPE_ORIGIN_PREFIX = "$type-dependency:";
	final dependencies:Map<String, RuntimeTargets> = [];

	public function new() {}

	public function record(functionName:String, target:String):Void {
		var targets = dependencies.get(functionName);
		if (targets == null) {
			targets = new RuntimeTargets();
			dependencies.set(functionName, targets);
		}
		targets.names.set(target, true);
	}

	public function mergeInto(target:RuntimeDependencyTracker):Void {
		for (functionName => targets in dependencies)
			for (name in targets.names.keys())
				target.record(functionName, name);
	}

	public function ordered():Array<{
		var functionName:String;
		var target:String;
	}> {
		var result:Array<{
			var functionName:String;
			var target:String;
		}> = [for (functionName => targets in dependencies)
			for (target in targets.names.keys())
			{
				functionName: functionName, target: target
			}];
		result.sort((left, right) -> {
			var functionOrder = Reflect.compare(left.functionName, right.functionName);
			return functionOrder == 0 ? Reflect.compare(left.target, right.target) : functionOrder;
		});
		return result;
	}
}

/** The runtime helpers one function asked for. */
@:nullSafety(Strict)
class RuntimeTargets {
	public final names:Map<String, Bool> = [];

	public function new() {}
}
