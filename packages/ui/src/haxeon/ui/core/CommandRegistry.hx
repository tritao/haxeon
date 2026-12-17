package haxeon.ui.core;

import haxeon.ui.editing.EditHistory;
import haxeon.ui.editing.EditorDocument;


import haxeon.ui.core.Command;
import haxeon.ui.core.UiEvent;
/**
 * Ordered application command registry. The last active scope wins, making
 * viewport, text-editor, and modal scopes able to override global shortcuts.
 */
class CommandRegistry implements Observable {
	/**
	 * The scope that is always active: a command registered in it runs wherever no more specific scope binds its
	 * shortcut.
	 */
	public static inline var GlobalScope:String = "global";
	@:unobservable final commands:Map<String, Command>;
	@:unobservable final commandScopes:Map<String, String>;
	@:unobservable final commandOrder:Array<String>;
	@:unobservable final activeScopeStack:Array<String>;
	/** User bindings that replace a command's registered shortcuts; an empty list unbinds it. */
	@:unobservable final customShortcuts:Map<String, Array<Shortcut>>;
	var commandsRevision:Int;
	var shortcutsRevision:Int;
	var scopesRevision:Int;
	/** Optional observer for semantic command recording. */
	public var onInvoked:Null<String->CommandResult->Void> = null;

	/** An empty registry, with only the global scope active. */
	public function new() {
		commands = new Map();
		commandScopes = new Map();
		commandOrder = [];
		activeScopeStack = [GlobalScope];
		customShortcuts = new Map();
		commandsRevision = 0;
		shortcutsRevision = 0;
		scopesRevision = 0;
	}

	/** Registers a command without replacing an existing ID. */
	public function register(command:Command, scope:String = GlobalScope):Void {
		validateScope(scope);
		if (command == null)
			throw new Exception("Command registry cannot register null commands");
		if (commands.exists(command.id))
			throw new Exception('Command ${command.id} is already registered');
		commandsRevision++;
		commands.set(command.id, command);
		commandScopes.set(command.id, scope);
		commandOrder.push(command.id);
	}

	/** Registers every command in `entries` under `scope` without replacing an existing ID. */
	public function registerAll(entries:Null<Array<Command>>, scope:String = GlobalScope):Void {
		validateScope(scope);
		if (entries == null || entries.length == 0)
			return;
		if (entries.length == 1) {
			register(entries[0], scope);
			return;
		}
		var pending:Map<String, Bool> = new Map();
		for (command in entries) {
			if (command == null)
				throw new Exception("Command registry cannot register null commands");
			if (commands.exists(command.id) || pending.exists(command.id))
				throw new Exception('Command ${command.id} is already registered');
			pending.set(command.id, true);
		}
		commandsRevision++;
		for (command in entries) {
			commands.set(command.id, command);
			commandScopes.set(command.id, scope);
			commandOrder.push(command.id);
		}
	}

	/** Removes the command `id`. Returns whether there was one. */
	public function unregister(id:String):Bool {
		if (id == null || !commands.exists(id))
			return false;
		commandsRevision++;
		commands.remove(id);
		commandScopes.remove(id);
		commandOrder.remove(id);
		return true;
	}

	/**
	 * Removes every registered command and resets active scopes to the global scope while keeping user custom
	 * shortcut bindings for commands that will be registered again (for example across a live reload/rebuild).
	 */
	public function clear():Void {
		var hadCommands = commandOrder.length > 0;
		var hadExtraScopes = activeScopeStack.length > 1;
		if (!hadCommands && !hadExtraScopes)
			return;
		if (hadCommands)
			commandsRevision++;
		if (hadExtraScopes)
			scopesRevision++;
		if (hadCommands) {
			commands.clear();
			commandScopes.clear();
			commandOrder.truncate(0);
		}
		if (hadExtraScopes)
			activeScopeStack.truncate(1);
	}

	/** The command `id`, or null. */
	public function get(id:String):Null<Command> {
		if (id == null)
			return null;
		var _ = commandsRevision;
		return commands.get(id);
	}

	/** The registered commands' ids, in registration order. */
	public function ids():Array<String> {
		var _ = commandsRevision;
		return commandOrder.copy();
	}

	/** The scope a command was registered in, or null for an unknown ID. */
	public function scopeOf(id:String):Null<String> {
		if (id == null)
			return null;
		var _ = commandsRevision;
		return commandScopes.get(id);
	}

	/** The shortcuts that run a command now: the user's bindings, or else the registered ones. */
	public function shortcutsFor(id:String):Array<Shortcut> {
		var _ = shortcutsRevision;
		var custom = id == null ? null : customShortcuts.get(id);
		if (custom != null)
			return custom.copy();
		var command = get(id);
		return command == null ? [] : command.defaultShortcuts();
	}

	/**
	 * Replaces a command's shortcuts with the user's choice; an empty list
	 * unbinds it. Choosing the registered shortcuts again clears the custom
	 * binding. IDs that are not registered yet are kept for when they are.
	 */
	public function setShortcuts(id:String, shortcuts:Array<Shortcut>):Void {
		if (id == null || id.isEmpty() || shortcuts == null)
			throw new Exception("Custom shortcuts require a command ID and a list");
		var unique:Array<Shortcut> = [];
		for (shortcut in shortcuts)
			if (shortcut != null && !Lambda.exists(unique, existing -> existing.equals(shortcut)))
				unique.push(shortcut);
		var command = commands.get(id);
		var existing = customShortcuts.get(id);
		if (command != null && sameShortcuts(unique, command.defaultShortcuts())) {
			if (existing == null)
				return;
			shortcutsRevision++;
			customShortcuts.remove(id);
		} else {
			if (existing != null && sameShortcuts(existing, unique))
				return;
			shortcutsRevision++;
			customShortcuts.set(id, unique);
		}
	}

	/** Drops the user's bindings for the command `id`: its registered shortcuts run it again. */
	public function resetShortcuts(id:String):Void {
		if (id == null || !customShortcuts.exists(id)) return;
		shortcutsRevision++;
		customShortcuts.remove(id);
	}

	/** Whether the user has rebound the command `id`. */
	public function hasCustomShortcuts(id:String):Bool {
		var _ = shortcutsRevision;
		return id != null && customShortcuts.exists(id);
	}

	/** Command IDs with custom bindings, including ones not registered yet. */
	public function customShortcutIds():Array<String> {
		var _ = shortcutsRevision;
		return [for (id in customShortcuts.keys()) id];
	}

	/** Registered commands in the scope that the shortcut runs now, in registration order. */
	public function commandsBoundTo(shortcut:Shortcut, scope:String = GlobalScope):Array<String> {
		var _ = commandsRevision;
		var _ = shortcutsRevision;
		var result:Array<String> = [];
		for (id in commandOrder)
			if (commandScopes.get(id) == scope
				&& Lambda.exists(shortcutsFor(id), existing -> existing.equals(shortcut)))
				result.push(id);
		return result;
	}

	function matches(id:String, command:Command, key:UiKey, modifiers:UiModifier):Bool {
		var custom = customShortcuts.get(id);
		if (custom == null)
			return command.matchesShortcut(key, modifiers);
		for (shortcut in custom)
			if (shortcut.matches(key, modifiers))
				return true;
		return false;
	}

	static function sameShortcuts(first:Array<Shortcut>, second:Array<Shortcut>):Bool {
		if (first.length != second.length)
			return false;
		for (index in 0...first.length)
			if (!first[index].equals(second[index]))
				return false;
		return true;
	}

	/**
	 * The active scopes, the global one first and the most specific last: a shortcut runs the command of the last
	 * scope that binds it.
	 */
	public function activeScopes():Array<String> {
		var _ = scopesRevision;
		return activeScopeStack.copy();
	}

	/** Activates a context-specific scope until it is popped. */
	public function pushScope(scope:String):Void {
		validateScope(scope);
		if (scope == GlobalScope)
			return;
		scopesRevision++;
		activeScopeStack.push(scope);
	}

	/**
	 * Deactivates the most recent activation of `scope`. Returns whether it was active; the global scope never is
	 * popped.
	 */
	public function popScope(scope:String):Bool {
		validateScope(scope);
		if (scope == GlobalScope)
			return false;
		var index = activeScopeStack.length - 1;
		while (index > 0) {
			if (activeScopeStack[index] == scope) {
				scopesRevision++;
				activeScopeStack.splice(index, 1);
				return true;
			}
			index--;
		}
		return false;
	}

	/** Makes `scopes` the active ones, in priority order after the global scope, which stays active. */
	public function setActiveScopes(scopes:Array<String>):Void {
		var next = [GlobalScope];
		if (scopes != null)
			for (scope in scopes) {
				validateScope(scope);
				if (scope != GlobalScope)
					next.push(scope);
			}
		if (sameStrings(activeScopeStack, next))
			return;
		scopesRevision++;
		activeScopeStack.truncate(1);
		for (index in 1...next.length)
			activeScopeStack.push(next[index]);
	}

	/** Runs a callback with a temporary highest-priority scope. */
	public function withScope<T>(scope:String, callback:Void->T):T {
		if (callback == null)
			throw new Exception("Command scope callbacks cannot be null");
		pushScope(scope);
		defer popScope(scope);
		return callback();
	}

	/** Executes a command by ID when its current enabled predicate allows it. */
	public function execute(id:String):Bool {
		var command = get(id);
		if (command == null)
			return false;
		var succeeded = false;
		try succeeded = command.execute() catch (error:Exception) {
			notifyInvocation(id, CommandResult.failed(error));
			throw error;
		}
		notifyInvocation(id, succeeded ? CommandResult.executed() : CommandResult.disabled());
		if (!succeeded) return false;
		return true;
	}

	/** Executes a command by ID with an invocation context and structured result. */
	public function executeContext(id:String, context:CommandContext):CommandResult {
		var command = get(id);
		if (command == null)
			return CommandResult.notHandled();
		var result = command.executeContext(context);
		notifyInvocation(id, result);
		return result;
	}

	/** Executes the highest-priority enabled command matching a key chord. */
	public function dispatch(key:UiKey, modifiers:UiModifier):Bool {
		return dispatchContext(key, modifiers, null).succeeded;
	}

	/** Dispatches a key chord with context and returns the command outcome. */
	public function dispatchContext(key:UiKey, modifiers:UiModifier,
			context:Null<CommandContext>):CommandResult {
		return dispatchContextInScopes(key, modifiers, context, null);
	}

	/**
	 * Dispatches through focused-node scopes before the registry's active scopes.
	 * The supplied path is ordered from root to focused node; the deepest scope
	 * therefore wins without mutating the registry's persistent scope stack.
	 * An optional filter can leave the winning enabled command's keys to an input
	 * widget. A filtered command never exposes a lower-priority binding.
	 */
	public function dispatchContextInScopes(key:UiKey, modifiers:UiModifier,
			context:Null<CommandContext>, pathScopes:Null<Array<String>>, repeated:Bool = false,
			?shortcutFilter:String->Bool):CommandResult {
		var normalized = Shortcut.normalizeModifiers(modifiers);
		var actual = context == null ? new CommandContext() : context;
		var scopes:Array<String> = [];
		var seen:Map<String, Bool> = new Map();
		if (pathScopes != null) {
			var pathIndex = pathScopes.length - 1;
			while (pathIndex >= 0) {
				var pathScope = pathScopes[pathIndex];
				if (pathScope != null && !pathScope.isEmpty()) {
					validateScope(pathScope);
					if (!seen.exists(pathScope)) {
						scopes.push(pathScope);
						seen.set(pathScope, true);
					}
				}
				pathIndex--;
			}
		}
		var activeIndex = activeScopeStack.length - 1;
		while (activeIndex >= 0) {
			var activeScope = activeScopeStack[activeIndex];
			if (!seen.exists(activeScope)) {
				scopes.push(activeScope);
				seen.set(activeScope, true);
			}
			activeIndex--;
		}
		var disabled:Null<CommandResult> = null;
		for (scope in scopes) {
			var commandIndex = commandOrder.length - 1;
			while (commandIndex >= 0) {
				var id = commandOrder[commandIndex];
				var command = commands.get(id);
				if (command != null && commandScopes.get(id) == scope && matches(id, command, key, normalized)) {
					if (!command.isEnabled(actual)) {
						disabled = CommandResult.disabled();
						notifyInvocation(id, disabled);
						break;
					}
					if (shortcutFilter != null && !shortcutFilter(id)) return CommandResult.notHandled();
					if (repeated && !command.repeatable) return CommandResult.executed(false);
					var result = command.executeContext(actual);
					notifyInvocation(id, result);
					if (result.succeeded) {
						return result;
					}
					return result;
				}
				commandIndex--;
			}
		}
		return disabled == null ? CommandResult.notHandled() : disabled;
	}

	function notifyInvocation(id:String, result:CommandResult):Void {
		if (onInvoked != null) onInvoked(id, result);
	}

	/** Adds standard undo/redo commands to this registry. */
	public function installHistoryCommands(history:EditHistory,
			undoId:String = "edit.undo", redoId:String = "edit.redo"):Void {
		if (history == null)
			throw new Exception("History commands require an edit history");
		registerAll([new Command(undoId, "Undo", () -> {
			history.undo();
		}, new Shortcut(UiKey.Z, UiModifier.Control), () -> history.canUndo),
			new Command(redoId, "Redo", () -> {
			history.redo();
		}, new Shortcut(UiKey.Y, UiModifier.Control), () -> history.canRedo)]);
	}

	/** Adds undo/redo commands that follow the document in the invocation context. */
	public function installDocumentHistoryCommands(document:EditorDocument,
			undoId:String = "edit.undo", redoId:String = "edit.redo"):Void {
		if (document == null)
			throw new Exception("Document history commands require a document");
		registerAll([Command.contextual(undoId, "Undo", context -> {
			if (context.document != document)
				return CommandResult.rejected("The active document changed");
			return document.undo() ? CommandResult.executed() : CommandResult.rejected("Nothing to undo");
		}, new Shortcut(UiKey.Z, UiModifier.Control), context -> {
			return context.document == document && document.canUndo;
		}),
			Command.contextual(redoId, "Redo", context -> {
			if (context.document != document)
				return CommandResult.rejected("The active document changed");
			return document.redo() ? CommandResult.executed() : CommandResult.rejected("Nothing to redo");
		}, new Shortcut(UiKey.Y, UiModifier.Control), context -> {
			return context.document == document && document.canRedo;
		})]);
	}

	function validateScope(scope:String):Void {
		if (scope == null || scope.isEmpty())
			throw new Exception("Command scopes require a stable name");
	}

	static function sameStrings(first:Array<String>, second:Array<String>):Bool {
		if (first.length != second.length)
			return false;
		for (index in 0...first.length)
			if (first[index] != second[index])
				return false;
		return true;
	}
}
