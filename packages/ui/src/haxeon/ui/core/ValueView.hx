package haxeon.ui.core;

/**
 * A component whose description is a value: a struct implementing this, its inputs its fields, the framework keeping its
 * body when the new description equals the last one (equality through an interface: the same struct, every field equal).
 * Fields compare by their type's equality: a style by value, an event callback by presence (`Handler`), a class instance
 * it shares (a controller) by identity. Its body reads its newest description, for what outlives the build (handlers),
 * through `BuildContext.latestDescription`. ARCHITECTURE_NOTES.md, converting to value descriptions.
 */
interface ValueView extends View, Equatable {
	function inputsEqual(previous:View):Bool
		return Std.isOfType(previous, ValueView) && (cast previous:ValueView) == this;
}
