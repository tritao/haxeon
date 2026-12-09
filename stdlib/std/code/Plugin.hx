package std.code;

/** Code a `PluginSlot` runs one generation of at a time: activated when it starts, deactivated when it is replaced or stops. */
interface Plugin {
	/** Starts the generation. */
	function activate():Void;

	/** Stops the generation. */
	function deactivate():Void;
}
