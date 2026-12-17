package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import std.bytes.Bytes;

/** Where a plugin slot is in its lifecycle. */
enum PluginSlotStatus {
	/** No generation runs. */
	Inactive;

	/** A generation runs. */
	Active;

	/** A lifecycle step failed and left the slot needing `deactivate`; the message says which. */
	Failed(message:String);
}

/** Best-known activation state while recovering from lifecycle failures. */
private enum GenerationActivation {
	GenerationInactive;
	GenerationActive;
	GenerationUnknown;
}

/** Plugin generation paired with its optional owned native module handle. */
private class OwnedGeneration {
	public final plugin:Plugin;
	public final module:Dynamic;
	public var activation:GenerationActivation;

	public function new(plugin:Plugin, module:Dynamic) {
		this.plugin = plugin;
		this.module = module;
		activation = GenerationInactive;
	}
}

/**
 * Runs one generation of a plugin at a time and replaces it (`reload`), handing state from the old generation to the new one
 * when it is a `ReloadablePlugin` and going back to the old one when the new one fails to start. A generation may own a
 * module, which the slot gives to its `disposeModule` once the generation is retired.
 */
class PluginSlot {
	/** The name the slot reports in its errors. */
	public final name:String;

	/** How many generations have started: 1 after the first `activate`, one more each `reload`. */
	public var generation(default, null):Int = 0;

	/** Where the slot is in its lifecycle. */
	public var status(default, null):PluginSlotStatus = Inactive;

	/** Why retiring a generation last failed, or null. */
	public var lastCleanupError(default, null):Null<String>;

	var current:Null<OwnedGeneration>;
	final retirementBacklog:Array<OwnedGeneration> = [];
	final disposeModule:Null<Dynamic->Void>;

	/** A slot named `name`; `disposeModule` retires the modules the generations own. */
	public function new(name:String, ?disposeModule:Dynamic->Void) {
		if (name == "")
			throw new Exception("a plugin slot needs a name");
		this.name = name;
		this.disposeModule = disposeModule;
	}

	/** Whether a generation runs. */
	public var active(get, never):Bool;

	/** Retired generations whose modules could not be disposed yet. */
	public var retainedModuleCount(get, never):Int;

	function get_active():Bool
		return status == Active && current != null && current.activation == GenerationActive;

	function get_retainedModuleCount():Int
		return retirementBacklog.length;

	/** Starts `plugin`, which owns `module` when one is given, as the first generation. */
	public function activate(plugin:Plugin, ?module:Dynamic):Void {
		validateCandidate(plugin, module);
		if (status != Inactive || current != null)
			throw new Exception('plugin slot "$name" is not inactive');
		var candidate = new OwnedGeneration(plugin, module);
		try {
			plugin.activate();
			candidate.activation = GenerationActive;
		} catch (error:Exception) {
			if (!tryDisposeInactive(candidate))
				fail('Initial candidate disposal failed after ${Std.string(error)}: $lastCleanupError');
			throw error;
		}
		current = candidate;
		status = Active;
		generation++;
	}

	/**
	 * Replaces the running generation with `plugin`, which owns `module` when one is given: saves the old state, deactivates the
	 * old generation, activates the new one and restores the state into it. When the new one fails, the old one runs again and
	 * its error is thrown. Activates `plugin` when nothing runs.
	 */
	public function reload(plugin:Plugin, ?module:Dynamic):Void {
		validateCandidate(plugin, module);
		if (status == Inactive) {
			activate(plugin, module);
			return;
		}
		var previous = current;
		if (!active || previous == null)
			throw new Exception('plugin slot "$name" needs deactivate after a failure');
		var candidate = new OwnedGeneration(plugin, module),
			state:Null<Bytes> = null;
		try {
			if (previous.plugin is ReloadablePlugin)
				state = copyState(cast(previous.plugin, ReloadablePlugin).saveState());
		} catch (error:Exception) {
			tryDisposeInactive(candidate);
			throw error;
		}
		try {
			previous.plugin.deactivate();
			previous.activation = GenerationInactive;
		} catch (error:Exception) {
			previous.activation = GenerationUnknown;
			tryDisposeInactive(candidate);
			fail('Previous generation deactivation failed: ${Std.string(error)}');
		}
		try {
			plugin.activate();
			candidate.activation = GenerationActive;
			if (state != null && (plugin is ReloadablePlugin))
				cast(plugin, ReloadablePlugin).restoreState(state);
		} catch (error:Exception) {
			if (!deactivateForRetirement(candidate)) {
				retirementBacklog.push(candidate);
				fail('Candidate cleanup failed after ${Std.string(error)}: $lastCleanupError');
			}
			tryDisposeInactive(candidate);
			recover(previous, error);
			throw error;
		}

		current = candidate;
		status = Active;
		generation++;
		lastCleanupError = null;
		try
			dispose(previous.module)
		catch (error:Exception) {
			retirementBacklog.push(previous);
			lastCleanupError = Std.string(error);
			throw new Exception('plugin slot "$name" started generation $generation but retiring the previous one failed: $lastCleanupError');
		}
	}

	static function copyState(state:Bytes):Bytes {
		if (state == null)
			throw new Exception("a reloadable plugin saved null state");
		return state.sub(0, state.length);
	}

	/** Stops the running generation and retires every generation the slot holds. */
	public function deactivate():Void {
		if (status == Inactive)
			return;
		var owned = current;
		if (owned != null) {
			if (!deactivateForRetirement(owned))
				fail('Active generation deactivation failed: $lastCleanupError');
			try
				dispose(owned.module)
			catch (error:Exception) {
				lastCleanupError = Std.string(error);
				fail('Module disposal failed: $lastCleanupError');
			}
			current = null;
		}
		while (retirementBacklog.length > 0) {
			var retired = retirementBacklog[0];
			if (!deactivateForRetirement(retired))
				fail('Retired generation deactivation failed: $lastCleanupError');
			try
				dispose(retired.module)
			catch (error:Exception) {
				lastCleanupError = Std.string(error);
				fail('Retired module disposal failed: $lastCleanupError');
			}
			retirementBacklog.shift();
		}
		status = Inactive;
		lastCleanupError = null;
	}

	function recover(previous:OwnedGeneration, cause:Dynamic):Void {
		try {
			previous.plugin.activate();
			previous.activation = GenerationActive;
			status = Active;
		} catch (recovery:Exception) {
			previous.activation = GenerationUnknown;
			fail('Recovery failed after ${Std.string(cause)}: ${Std.string(recovery)}');
		}
	}

	function deactivateForRetirement(owned:OwnedGeneration):Bool {
		if (owned.activation == GenerationInactive)
			return true;
		try {
			owned.plugin.deactivate();
			owned.activation = GenerationInactive;
			return true;
		} catch (error:Exception) {
			owned.activation = GenerationUnknown;
			lastCleanupError = Std.string(error);
			return false;
		}
	}

	function tryDisposeInactive(owned:OwnedGeneration):Bool {
		try
			dispose(owned.module)
		catch (error:Exception) {
			retirementBacklog.push(owned);
			lastCleanupError = Std.string(error);
			return false;
		}
		return true;
	}

	function fail(message:String):Dynamic {
		status = Failed(message);
		throw new Exception('plugin slot "$name": $message');
	}

	function validateCandidate(plugin:Plugin, module:Dynamic):Void {
		if (plugin == null)
			throw new Exception("cannot activate a null plugin");
		if (module != null && disposeModule == null)
			throw new Exception('plugin slot "$name" has no module disposer');
	}

	function dispose(module:Dynamic):Void {
		if (module == null)
			return;
		if (disposeModule == null)
			throw new Exception('plugin slot "$name" has no module disposer');
		disposeModule(module);
	}
}
