package haxeon.ui.widgets.commands;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.widgets.controls.Button;

import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;

/** Button whose label, enabled state, and action are owned by a Command. */
struct CommandButton implements View implements Equatable {
	/** The class a command button adds to its `Button`. */
	public static final CommandButtonClass = StyleClass("command-button");

	/** The command the button runs, whose label and enabled state it shows. */
	public final commandId:String;

	/** The registry the commands come from; the build context's when null. */
	public final registry:Null<Shared<CommandRegistry>>;

	/** What the commands act on; the build context's when null. */
	public final invocationContext:Null<Shared<CommandContext>>;

	/** The button's box; the default when null. */
	public final style:Null<LayoutStyle>;
	/** Defaults to Secondary; callers mark primary commands explicitly. */
	public final variant:ButtonVariant;

	/** Text shown in place of the command's label. */
	public final displayLabel:Null<String>;

	/** An icon before the label. */
	public final leadingIcon:Null<IconName>;
	/** Size of the leading icon; defaults to the button's standard size (16 px). */
	public final iconSize:Null<Length>;
	/** Shorten a single-line label with an ellipsis when the button is narrow. */
	public final ellipsizeLabel:Bool;
	/** Additional presentation classes for toolbar and other command surfaces. */
	public final classes:Array<StyleClass>;

	/** Called with the outcome of each command run. */
	public final onResult:Null<Handler<(CommandResult) -> Void>>;

	/** A button running the command `commandId`. */
	public function new(commandId:String,
			?registry:CommandRegistry,
			?invocationContext:CommandContext,
			?style:LayoutStyle,
			?onResult:(CommandResult) -> Void,
			variant:ButtonVariant = ButtonVariant.Secondary,
			?displayLabel:String,
			?leadingIcon:IconName,
			?classes:Array<StyleClass>,
			?iconSize:Length,
			ellipsizeLabel:Bool = false) {
		if (commandId == null
			|| commandId.isEmpty()) {
			throw Exception("Command buttons require stable keys and command IDs");
		}
		this.commandId = commandId;
		this.registry = registry == null ? null : Shared(registry);
		this.invocationContext = invocationContext == null ? null : Shared(invocationContext);
		this.style = style ?? null;
		this.classes = classes == null ? [] : classes.copy();
		this.onResult = onResult == null ? null : Handler(onResult);
		this.variant = variant;
		this.displayLabel = displayLabel;
		this.leadingIcon = leadingIcon;
		this.iconSize = iconSize;
		this.ellipsizeLabel = ellipsizeLabel;
	}

	public function build(context:BuildContext):ViewRoot {
		var commands = registry?.value ?? context.commands;
		var invocation = invocationContext?.value;
		var command = commands.get(commandId);
		if (command == null) {
			var missing = Button("Missing command: " + commandId, style, enabled: false);
			return missing.build(context);
		}
		var flags = invocation == null ? context.commandFlags(commands,
			commandId) : (command.isEnabled(invocation) ? 1 : 0) | (command.isChecked(invocation) ? 2 : 0);
		// Visible text names the control; an icon-only presentation retains the command's full name.
		var accessibleName = displayLabel != null && displayLabel.isEmpty() ? command.label : null;
		var button = Button(displayLabel ?? command.label, style, () -> {
			var actualContext = invocation ?? context.commandContext;
			var result = commands.executeContext(commandId, actualContext);
			onResult?.call(result);
		}, enabled: (flags & 1) != 0, variant:, selected: (flags & 2) != 0,
			classes: [CommandButtonClass].concat(classes), leadingIcon:, ellipsizeLabel:, iconSize:,
			accessibilityLabel: accessibleName);
		return button.build(context);
	}
}
