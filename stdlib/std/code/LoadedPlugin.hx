package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import std.bytes.Bytes;

/**
 * A plugin generation whose lifecycle functions live in a loaded module, called by stable id. The ids come from the
 * compiler's identity manifest, so they stay valid across compatible patches.
 */
class LoadedPlugin implements ReloadablePlugin {
	/** The module the functions live in. */
	public final module:LoadedModule;

	/** The id of the function that activates the generation. */
	public final activateId:Int;

	/** The id of the function that deactivates it. */
	public final deactivateId:Int;

	/** The id of the function that answers its state, as a `String`. */
	public final saveStateId:Int;

	/** The id of the function that takes up the state the previous generation saved. */
	public final restoreStateId:Int;

	/** A plugin calling the functions of `module` with these ids. */
	public function new(module:LoadedModule, activateId:Int, deactivateId:Int, saveStateId:Int, restoreStateId:Int) {
		this.module = module;
		this.activateId = activateId;
		this.deactivateId = deactivateId;
		this.saveStateId = saveStateId;
		this.restoreStateId = restoreStateId;
	}

	/** Calls the module's activate function. */
	public function activate():Void
		module.callVoid(activateId);

	/** Calls the module's deactivate function. */
	public function deactivate():Void
		module.callVoid(deactivateId);

	/** The state the module's save function answers. */
	public function saveState():Bytes {
		// The module's function is declared to return a `String`, but what a loaded module answers is not checked.
		var payload = module.callString(saveStateId);
		if (payload == null)
			throw new Exception("the plugin's save function answered null, not its state");
		return new PluginState(payload).encode();
	}

	/** Hands the saved state to the module's restore function. */
	public function restoreState(state:Bytes):Void
		module.callStringArg(restoreStateId, PluginState.decode(state).payload);
}
