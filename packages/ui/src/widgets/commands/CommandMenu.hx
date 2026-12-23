package haxeon.ui.widgets.commands;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.overlays.Menu;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Popup menu projection of registered commands, including live enablement, checked state and shortcuts. */
struct CommandMenu implements View implements Equatable {

	/** The commands it lists, in order. */
	public final commandIds:Array<String>;

	/** The registry the commands come from; the build context's when null. */
	public final registry:Null<Shared<CommandRegistry>>;

	/** What the commands act on; the build context's when null. */
	public final invocationContext:Null<Shared<CommandContext>>;

	/** Its left edge, in its parent's coordinates. */
	public final x:Float;

	/** Its top edge, in its parent's coordinates. */
	public final y:Float;

	/** Called when the menu closes without a choice. */
	public final onDismiss:Null<Handler<Void->Void>>;

	/** Called with the outcome of each command run. */
	public final onResult:Null<Handler<CommandResult->Void>>;

	/** Whether the first enabled command is selected when the menu opens, as when it is opened from the keyboard. */
	public final selectFirstOnOpen:Bool;

	/** A menu of the commands `commandIds` at (`x`, `y`). */
	public function new(commandIds:Array<String>, x:Float = 0.0, y:Float = 0.0,
			?registry:CommandRegistry, ?invocationContext:CommandContext,
			?onDismiss:Void->Void, ?onResult:CommandResult->Void,
			selectFirstOnOpen:Bool = false) {
		this.commandIds = commandIds == null ? [] : commandIds.copy();
		this.x = x;
		this.y = y;
		this.registry = registry == null ? null : Shared(registry);
		this.invocationContext = invocationContext == null ? null : Shared(invocationContext);
		this.onDismiss = onDismiss == null ? null : Handler(onDismiss);
		this.onResult = onResult == null ? null : Handler(onResult);
		this.selectFirstOnOpen = selectFirstOnOpen;
	}

	public function build(context:BuildContext):ViewRoot {
		var commands = registry?.value ?? context.commands;
		var actualContext = invocationContext?.value ?? context.commandContext;
		var items:Array<MenuItem> = [];
		for (commandId in commandIds) {
			var command = commands.get(commandId);
			if (command == null)
				continue;
			var capturedId = commandId;
			var shortcuts = commands.shortcutsFor(capturedId);
			items.push(MenuItem(capturedId, command.label, () -> {
				var result = commands.executeContext(capturedId, actualContext);
				if (onResult != null)
					onResult.call(result);
			}, command.isEnabled(actualContext), shortcuts.length == 0 ? null : shortcuts[0].label(),
				checked: command.isChecked(actualContext)));
		}
		var menu = Menu(items, x, y, onDismiss == null ? null : () -> onDismiss?.call(), selectFirstOnOpen:);
		return menu.build(context);
	}
}
