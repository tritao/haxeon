package haxeon.ui.core;

import haxeon.ui.core.UiEvent;

/**
 * Reversible history or document contract carried by `CommandContext` and `CommandRegistry`
 * without coupling `core` to `editing`. Implemented by `haxeon.ui.editing.EditHistory` and
 * `haxeon.ui.editing.EditorDocument`.
 */
interface Undoable {
	/** Whether there is an edit to undo. */
	function hasUndo():Bool;

	/** Whether there is an edit to redo. */
	function hasRedo():Bool;

	/** Undoes the latest edit. */
	function undo():Bool;

	/** Redoes the latest undone edit. */
	function redo():Bool;
}

/** An application action exposed to menus, toolbars, palettes, and shortcuts. */
class Command {
	/** Identifies the command: what menus, toolbars and settings name it by. Never empty. */
	public final id:String;
	/** Opt in to OS key repeats for editing actions; destructive/menu actions default off. */
	public var repeatable:Bool = false;

	/** The command's name as people see it, in menus and the command palette. */
	public final label:String;

	/** The key chord that runs it, if any; `addShortcut` adds more. */
	public final shortcut:Null<Shortcut>;
	final alternateShortcuts:Array<Shortcut>;
	final action:() -> Void;
	var contextualAction:Null<(CommandContext) -> CommandResult>;
	final enabledPredicate:Null<() -> Bool>;
	final checkedPredicate:Null<() -> Bool>;
	var contextualEnabledPredicate:Null<(CommandContext) -> Bool>;
	var contextualCheckedPredicate:Null<(CommandContext) -> Bool>;

	/**
	 * A command that runs `action`, enabled while `enabled` says so (always, without it) and shown checked while
	 * `checked` does. Throws without an id, a label or an action.
	 */
	public function new(id:String, label:String, escaping action:() -> Void,
			?shortcut:Shortcut, ?enabled:() -> Bool, ?checked:() -> Bool) {
		if (id == null || id.isEmpty() || label == null || label.isEmpty() || action == null)
			throw Exception("Commands require a stable ID, label, and action");
		this.id = id;
		this.label = label;
		this.action = action;
		this.contextualAction = null;
		this.shortcut = shortcut;
		alternateShortcuts = [];
		this.enabledPredicate = enabled;
		this.checkedPredicate = checked;
		this.contextualEnabledPredicate = null;
		this.contextualCheckedPredicate = null;
	}

	/** Adds another chord for the same command without duplicating it in menus or palettes. */
	public function addShortcut(value:Shortcut):Command {
		if (value == null)
			throw Exception("Alternate shortcuts cannot be null");
		if ((shortcut == null || !shortcut.equals(value))
			&& !alternateShortcuts.any(existing -> existing.equals(value))) {
			alternateShortcuts.push(value);
		}
		return this;
	}

	/** The shortcuts the command was registered with, primary first. */
	public function defaultShortcuts():Array<Shortcut> {
		var result:Array<Shortcut> = [];
		if (shortcut != null)
			result.push(shortcut);
		for (alternate in alternateShortcuts)
			result.push(alternate);
		return result;
	}

	/** Whether the key `key` with `modifiers` is one of the command's shortcuts. */
	public function matchesShortcut(key:UiKey, modifiers:UiModifier):Bool {
		if (shortcut != null && shortcut.matches(key, modifiers)) return true;
		for (alternate in alternateShortcuts) {
			if (alternate.matches(key, modifiers)) return true;
		}
		return false;
	}

	/** Creates a command whose action and predicates receive invocation context. */
	public static function contextual(id:String, label:String,
			escaping action:(CommandContext) -> CommandResult, ?shortcut:Shortcut,
			enabled:(CommandContext) -> Bool = null,
			checked:(CommandContext) -> Bool = null):Command {
		if (action == null)
			throw Exception("Contextual commands require an action");
		var result = Command(id, label, () -> {}, shortcut) {
			contextualAction = action,
			contextualEnabledPredicate = enabled,
			contextualCheckedPredicate = checked
		};
		return result;
	}

	/** Whether the command can run now, in `context` for a contextual command. */
	public function isEnabled(?context:CommandContext):Bool {
		if (contextualEnabledPredicate != null)
			return contextualEnabledPredicate(context ?? CommandContext());
		return enabledPredicate == null || enabledPredicate();
	}

	/** Whether the command shows as checked now, as a toggle in a menu does, in `context` for a contextual command. */
	public function isChecked(?context:CommandContext):Bool {
		if (contextualCheckedPredicate != null)
			return contextualCheckedPredicate(context ?? CommandContext());
		return checkedPredicate != null && checkedPredicate();
	}

	/** Executes the action when its current predicate allows it. */
	public function execute():Bool {
		if (contextualAction != null)
			return executeContext(CommandContext()).succeeded;
		if (!isEnabled())
			return false;
		action();
		return true;
	}

	/** Executes with typed document, selection, viewport, and parameter context. */
	public function executeContext(context:CommandContext):CommandResult {
		var actual = context ?? CommandContext();
		if (!isEnabled(actual))
			return CommandResult.disabled();
		if (contextualAction == null) {
			action();
			return CommandResult.executed();
		}
		try {
			var result = contextualAction(actual);
			return result ?? CommandResult.failed("Command returned no result");
		} catch (error:Exception) {
			return CommandResult.failed(error);
		}
	}
}

/** Typed accessors for arguments supplied by palettes, menus, or scripts. */
class CommandParameters {
	final values:Map<String, Dynamic>;

	/** No parameters. */
	public function new() {
		values = Map();
	}

	/** Whether a value named `name` is set. */
	public function has(name:String):Bool
		return name != null && values.exists(name);

	/** Sets the value named `name`. Throws when `name` is empty. */
	public function set(name:String, value:Dynamic):Void {
		if (name == null || name.isEmpty())
			throw Exception("Command parameter names require a stable name");
		values.set(name, value);
	}

	/** Sets the text named `name`. */
	public function setString(name:String, value:String):Void
		set(name, value);

	/** Sets the flag named `name`. */
	public function setBool(name:String, value:Bool):Void
		set(name, value);

	/** Sets the number named `name`. */
	public function setFloat(name:String, value:Float):Void
		set(name, value);

	/** Sets the integer named `name`. */
	public function setInt(name:String, value:Int):Void
		set(name, value);

	/** The text named `name`, or null when it is missing or not text. */
	public function getString(name:String):Null<String> {
		var value = values.get(name);
		return value == null || !(value is String) ? null : cast value;
	}

	/** The flag named `name`, or null when it is missing or not a flag. */
	public function getBool(name:String):Null<Bool> {
		var value = values.get(name);
		return value == null || !(value is Bool) ? null : cast value;
	}

	/** The number named `name`, an integer included, or null when it is missing or not a number. */
	public function getFloat(name:String):Null<Float> {
		var value = values.get(name);
		if (value == null || (!(value is Float) && !(value is Int)))
			return null;
		return cast value;
	}

	/** The number named `name`, truncated to an integer, or null when it is missing or not a number. */
	public function getInt(name:String):Null<Int> {
		var value = values.get(name);
		if (value == null || (!(value is Int) && !(value is Float)))
			return null;
		return (value:Float).toInt();
	}

	/** The value named `name`, whatever its type, or null. */
	public function get(name:String):Dynamic
		return values.get(name);

	/** An independent copy of the parameters. */
	public function copy():CommandParameters {
		var result = CommandParameters();
		for (name => value in values)
			result.set(name, value);
		return result;
	}
}

/** Outcome returned by a contextual command invocation. */
enum CommandStatus {
	/** It ran. */
	Executed;

	/** It did not apply here, so something else may handle the input. */
	NotHandled;

	/** It was not enabled. */
	Disabled;

	/** It refused, for the reason `message` gives, such as input it cannot act on. */
	Rejected(message:String);

	/** The user cancelled it, as by dismissing a dialog. */
	Cancelled(message:String);

	/** It failed with an error, described by `message`. */
	Failed(message:String);
}

/** Structured command outcome suitable for menus, palettes, and automation. */
class CommandResult {
	/** What happened. */
	public final status:CommandStatus;

	/** Whether running it changed anything, such as the document: false for a command that only looked. */
	public final changed:Bool;

	/** An outcome; the static constructors name the common ones. */
	public function new(status:CommandStatus, changed:Bool = false) {
		this.status = status;
		this.changed = changed;
	}

	/** Whether the command ran (`Executed`). */
	public var succeeded:Bool {
		inline get return switch (status) {
			case Executed: true;
			default: false;
		};
	}

	/** Why it was rejected, cancelled or failed; null otherwise. */
	public var message:Null<String> {
		get return switch (status) {
			case Rejected(value) | Cancelled(value) | Failed(value): value;
			default: null;
		};
	}

	/** The command ran; `changed` says whether it changed anything. */
	public static function executed(changed:Bool = true):CommandResult
		return CommandResult(Executed, changed);

	/** The command did not apply here. */
	public static function notHandled():CommandResult
		return CommandResult(NotHandled);

	/** The command was not enabled. */
	public static function disabled():CommandResult
		return CommandResult(Disabled);

	/** The command refused, for the reason `message` gives. */
	public static function rejected(message:String = "Command rejected"):CommandResult
		return CommandResult(Rejected(message));

	/** The user cancelled the command. */
	public static function cancelled(message:String = "Command cancelled"):CommandResult
		return CommandResult(Cancelled(message));

	/** The command failed with `error`, described as text. */
	public static function failed(error:Null<CommandFailure>):CommandResult {
		var message:Null<String> = error;
		return CommandResult(Failed(message ?? "Command failed"));
	}
}

/** Error text or `Exception` accepted by `CommandResult.failed`. */
abstract CommandFailure(String) {
	inline function new(message:String) this = message;

	/** Wraps failure message text for `CommandResult.failed`. */
	@:from public static inline function fromString(message:String):CommandFailure
		return CommandFailure(message);

	/** Wraps an `Exception` for `CommandResult.failed`. */
	@:from public static inline function fromException(error:Exception):CommandFailure
		return CommandFailure(error == null ? "Command failed" : '$error');

	/** The failure message as text. */
	@:to public inline function toString():String
		return this;
}

/** Trace payload emitted for each property edit attempt (`CommandContext.onPropertyEdit`). */
typedef PropertyEditEvent = {
	final id:String;
	final label:String;
	final value:String;
	final result:String;
}

/** Stable invocation data shared by menus, shortcuts, palettes, and scripts. */
class CommandContext {
	/** The document the command acts on, if any. */
	public final document:Null<Undoable>;

	/** The ids of what is selected in it. */
	public final selection:Array<String>;

	/** The viewport the command was invoked in, if any. */
	public final viewportId:Null<String>;

	/** Arguments a palette, menu item or script passes. */
	public final parameters:CommandParameters;

	/** What invoked the command, as the application names it, for its logs and tracing; ui does not read it. */
	public final source:Null<String>;
	/** Optional application trace hook for inspector edits. */
	public var onPropertyEdit:Null<(PropertyEditEvent) -> Void> = null;

	/** Invocation data for a command; everything is optional. */
	public function new(?document:Undoable, ?selection:Array<String>,
			?viewportId:String, ?parameters:CommandParameters, ?source:String) {
		this.document = document;
		this.selection = selection == null ? [] : selection.copy();
		this.viewportId = viewportId;
		this.parameters = parameters ?? CommandParameters();
		this.source = source;
	}

	/** Whether anything is selected. */
	public var hasSelection:Bool {
		inline get return selection.length > 0;
	}

	/** Whether `id` is among the selected. */
	public function hasSelected(id:String):Bool
		return id != null && selection.contains(id);
}

/** Observable holder for the immutable invocation context active in a build frame. */
internal class CommandContextState implements Observable {
	public var value:CommandContext;

	public function new()
		value = CommandContext();
}
