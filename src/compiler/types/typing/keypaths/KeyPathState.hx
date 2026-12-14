package compiler.types.typing.keypaths;

/** The key paths typed code uses: resolved definitions, the constant arguments of specialized bodies and compositions made. */
@:nullSafety(Strict)
class KeyPathState {
	/** Resolved field sequences used by path operations and descriptor generation. */
	public final definitions:Map<String, KeyPathTyping.KeyPathDefinition> = [];

	/** The key path constants each generic specialization was made for, by specialization name. */
	final parameters:Map<String, KeyPathConstants> = [];

	var addedDefinitions:Null<Array<{name:String, definition:KeyPathTyping.KeyPathDefinition}>> = null;
	var addedParameters:Null<Array<{specialization:String, constants:Map<String, String>}>> = null;

	public function new() {}

	/** Creates a worker-local copy seeded with this state and tracking per-class additions. */
	public function workerCopy():KeyPathState {
		var copy = new KeyPathState();
		for (name => definition in definitions)
			copy.definitions.set(name, definition);
		for (specialization => constants in parameters)
			copy.parameters.set(specialization, constants);
		copy.addedDefinitions = [];
		copy.addedParameters = [];
		return copy;
	}

	/** Records a resolved key path definition. */
	public function setDefinition(name:String, definition:KeyPathTyping.KeyPathDefinition):Void {
		if (!definitions.exists(name) && addedDefinitions != null)
			addedDefinitions.push({name: name, definition: definition});
		definitions.set(name, definition);
	}

	/** The key path literal each of `specialization`'s parameters is bound to, by parameter name, or null. */
	public function constantsOf(specialization:String):Null<Map<String, String>> {
		var constants = parameters.get(specialization);
		return constants == null ? null : constants.byParameter;
	}

	/** Records the constants `specialization` was made for, which the session keeps. */
	public function setConstants(specialization:String, constants:Map<String, String>):Void {
		if (addedParameters != null)
			addedParameters.push({specialization: specialization, constants: constants});
		parameters.set(specialization, new KeyPathConstants(constants));
	}

	/** Drains the definitions and parameter bindings added since the last drain. */
	public function drainDelta():Null<{
		definitions:Array<{name:String, definition:KeyPathTyping.KeyPathDefinition}>,
		parameters:Array<{specialization:String, constants:Map<String, String>}>
	}> {
		var defs = addedDefinitions, params = addedParameters;
		if ((defs == null || defs.length == 0) && (params == null || params.length == 0))
			return null;
		var takenDefs = defs == null ? [] : defs.copy();
		var takenParams = params == null ? [] : params.copy();
		if (defs != null)
			defs.truncate(0);
		if (params != null)
			params.truncate(0);
		return {definitions: takenDefs, parameters: takenParams};
	}

	/** Merges a drained worker delta into this state in declaration order. */
	public function mergeDelta(delta:Null<{
		definitions:Array<{name:String, definition:KeyPathTyping.KeyPathDefinition}>,
		parameters:Array<{specialization:String, constants:Map<String, String>}>
	}>):Void {
		if (delta == null)
			return;
		for (entry in delta.definitions)
			if (!definitions.exists(entry.name))
				definitions.set(entry.name, entry.definition);
		for (entry in delta.parameters)
			if (!parameters.exists(entry.specialization))
				parameters.set(entry.specialization, new KeyPathConstants(entry.constants));
	}
}

/** One specialization's key path constants. */
@:nullSafety(Strict)
class KeyPathConstants {
	public final byParameter:Map<String, String>;

	public function new(byParameter:Map<String, String>)
		this.byParameter = byParameter;
}
