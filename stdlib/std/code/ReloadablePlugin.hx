package std.code;

import std.bytes.Bytes;

/** A plugin that hands its state to the generation that replaces it, as `PluginState` bytes the host owns. */
interface ReloadablePlugin extends Plugin {
	/** The generation's state, for the next one. */
	function saveState():Bytes;

	/** Takes up the state the previous generation saved. */
	function restoreState(state:Bytes):Void;
}
