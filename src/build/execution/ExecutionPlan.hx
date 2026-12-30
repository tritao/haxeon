package build.execution;

import compiler.core.InternalError;
import std.text.StringBuilder;

class ExecutionPlan {
	public final actions:Array<ExecutionAction>;

	final byKey:Map<String, ExecutionAction>;

	public function new(actions:Array<ExecutionAction>) {
		var supplied = actions.copy();
		byKey = new Map();
		for (action in supplied) {
			if (byKey.exists(action.id.key()))
				throw new InternalError('Duplicate execution action: ${action.id}');
			byKey.set(action.id.key(), action);
		}
		for (action in supplied)
			for (dependency in action.dependencies)
				if (!byKey.exists(dependency.key()))
					throw new InternalError('Action ${action.id} depends on missing action $dependency');
		this.actions = topologicalOrder(supplied);
	}

	public function action(id:ActionId):Null<ExecutionAction>
		return byKey.get(id.key());

	public function toDebugString():String {
		var output = new StringBuilder(), index = 1;
		for (action in actions) {
			output.append('[$index] ${action.id}\n');
			output.append('    description: ${action.description}\n');
			output.append('    kind: ${kindName(action)}\n');
			if (action.dependencies.length > 0)
				for (dependency in action.dependencies)
					output.append('    after $dependency\n');
			if (action.inputs.length > 0)
				output.append('    inputs: ${action.inputs.join(", ")}\n');
			if (action.outputs.length > 0)
				output.append('    outputs: ${action.outputs.join(", ")}\n');
			index++;
		}
		return output.toString();
	}

	static function kindName(action:ExecutionAction):String
		return switch action.action {
			case Process(_, _, _, _): "process";
			case Compiler(_, _, _, _, _): "compiler";
			case InProcess(_, _): "in-process";
		};

	function topologicalOrder(supplied:Array<ExecutionAction>):Array<ExecutionAction> {
		var pending = new Map<String, ExecutionAction>(),
			emitted = new Map<String, Bool>(),
			result:Array<ExecutionAction> = [];
		for (action in supplied)
			pending.set(action.id.key(), action);
		while (pending.iterator().hasNext()) {
			var ready = [for (action in pending) if (dependenciesEmitted(action, emitted)) action];
			if (ready.length == 0)
				throw new InternalError("Execution plan contains a dependency cycle");
			ready.sort((left, right) -> std.Comparison.compare(left.id.key(), right.id.key()));
			for (action in ready) {
				result.push(action);
				emitted.set(action.id.key(), true);
				pending.remove(action.id.key());
			}
		}
		return result;
	}

	static function dependenciesEmitted(action:ExecutionAction, emitted:Map<String, Bool>):Bool {
		for (dependency in action.dependencies)
			if (!emitted.exists(dependency.key()))
				return false;
		return true;
	}
}
