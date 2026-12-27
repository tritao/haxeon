package haxeon.ui.widgets.controls;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.commands.CommandButton;
import haxeon.ui.widgets.layout.Row;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

import haxeon.ui.widgets.controls.Button;
/** Shared horizontal command surface for editor and simulation controls. */
struct Toolbar implements View implements Equatable {

	/** The commands shown, as buttons in this order; an id the registry does not know is left out. */
	public final commandIds:Array<String>;

	/** Where the commands are looked up; the build context's registry when null. */
	public final registry:Null<Shared<CommandRegistry>>;

	/** What the commands act on when invoked, passed to each command. */
	public final invocationContext:Null<Shared<CommandContext>>;

	/** The toolbar's row: always left to right, 4 pixels between buttons by default. */
	public final style:LayoutStyle;

	/** A toolbar of the commands named by `commandIds`. */
	public function new(commandIds:Array<String>, ?registry:CommandRegistry,
			?invocationContext:CommandContext, ?style:LayoutStyle) {
		this.commandIds = commandIds == null ? [] : commandIds.copy();
		this.registry = registry == null ? null : Shared(registry);
		this.invocationContext = invocationContext == null ? null : Shared(invocationContext);
		this.style = defaultStyle().overriddenBy(style);
		this.style.direction = LayoutDirection.LeftToRight;
	}

	public function build(context:BuildContext):ViewRoot {
		var commands = registry?.value ?? context.commands;
		var children:Array<Keyed> = [];
		for (commandId in commandIds) {
			if (commandId != null && !commandId.isEmpty() && commands.get(commandId) != null)
				{
				var button = CommandButton(commandId, registry?.value, invocationContext?.value,
					variant: ButtonVariant.Navigation);
				children.push(Keyed(commandId, button));
			}
		}
		return Row(children, style).build(context);
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), childGap = 4.0};
		return result;
	}
}
