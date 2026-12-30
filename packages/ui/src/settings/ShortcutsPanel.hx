package haxeon.ui.settings;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.settings.SettingDefinition;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.commands.ShortcutKeycaps;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;

/**
 * Lists every command with its shortcuts and lets the user rebind them.
 *
 * Commands are grouped by the first part of their ID ("editor.save" under
 * Editor). Clicking a shortcut records the next key chord: Escape cancels,
 * and modifier keys alone keep waiting. A chord another command in the same
 * scope used is moved to this one, and the panel says so.
 */
struct ShortcutsPanel implements View implements Equatable {
	/** The class of a quiet shortcut capture button whose keycaps or hint sit on a clean row. */
	public static final ShortcutButtonClass = StyleClass("shortcut-capture");

	/** The theme's rules for shortcut capture buttons, over its tokens. */
	@:processWide("the theme's rules, only ever read")
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, ShortcutButtonClass), [
			StyleValue.background(ThemeRules.Clear),
			StyleValue.borderWidth(0.0)
		]),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, ShortcutButtonClass, StyleState.Hovered),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceSunken, ShortcutButtonClass, StyleState.Pressed),
		ThemeRules.border(Button.Kind, \ThemeTokens.focusRing, 1.0, ShortcutButtonClass, StyleState.FocusVisible)
	];

	static final UnboundTextStyle = TextStyleOverride.paragraph(TextWrap.None);

	/** The commands' shortcuts and the user's search and recording, kept by the caller while the panel shows. */
	public final controller:Shared<ShortcutsPanelController>;

	/** Preferred width of the recording prompt button. */
	public final shortcutWidth:Float;

	/** A panel over `controller`. */
	public function new(controller:ShortcutsPanelController, shortcutWidth:Float = 240.0) {
		this.controller = Shared(controller);
		this.shortcutWidth = shortcutWidth;
	}

	public function build(context:BuildContext):ViewRoot {
		var _ = Rules;
		var panel = controller.value;
		var tokens = context.theme.tokens;
		var searchStyle = LayoutStyle();
		searchStyle.width = LayoutAxis.grow();
		var rows:Array<Keyed> = [];
		var shared = panel.sharedLabels();
		for (group in panel.groups()) {
			var headingStyle = LayoutStyle();
			headingStyle.padding = Insets(4.0, rows.length == 0 ? 4.0 : 12.0, 4.0, 4.0);
			rows.push(Keyed("group:" + group.name,
				Text(SettingDefinition.labelFor(group.name).toUpperCase(), headingStyle, tokens.textSecondary,
				null, TextRole.Caption)));
			for (id in group.ids)
				rows.push(Keyed("command:" + id, row(context, panel, id, group.name, shared)));
		}
		if (rows.length == 0)
			rows.push(Keyed("empty", Text("No commands match \"" + panel.filter + "\".")));
		var listStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.TopToBottom,
			childGap = 2.0,
			padding = Insets(4.0, 0.0, 12.0, 8.0)
		};
		var scrollStyle = fill();
		var children:Array<Keyed> = [
			Keyed("filter",
				SearchField(panel.filter, panel.setFilter, searchStyle, "Filter by name or shortcut")),
			Keyed("list",
				ScrollView(Column(rows, listStyle), scrollStyle))
		];
		var notice = panel.notice;
		if (notice != null)
			children.push(Keyed("notice", Text(notice)));
		var columnStyle = fill();
		columnStyle.childGap = 8.0;
		columnStyle.padding = Insets(0.0, 8.0, 0.0, 0.0);
		return Column(children, columnStyle).build(context);
	}

	function row(context:BuildContext, panel:ShortcutsPanelController, id:String, group:String,
			shared:Map<String, Bool>):View {
		var labelStyle = LayoutStyle();
		labelStyle.width = LayoutAxis.grow();
		var label = panel.labelOf(id);
		// What the row's buttons are named after. Two groups can each have an "Undo".
		var name = shared.exists(label) ? label + " (" + SettingDefinition.labelFor(group) + ")" : label;
		var children:Array<Keyed> = [Keyed("label", Text(label, labelStyle))];
		var commands = panel.bindings.commands;
		var hasShortcut = commands.shortcutsFor(id).length > 0;
		var recording = panel.recordingId == id;
		var shortcut = recording ? "Press a shortcut... (Esc cancels)" : panel.shortcutText(id);
		var capture:Button = if (recording) {
			var recordingStyle = LayoutStyle();
			recordingStyle.width = LayoutAxis.fit(shortcutWidth);
			Button(shortcut, recordingStyle, () -> panel.record(id),
				variant: ButtonVariant.Primary,
				accessibilityLabel: name + " shortcut: " + shortcut);
		} else if (hasShortcut) {
			var captureStyle = LayoutStyle {
				padding = Insets(6.0, 3.0, 6.0, 3.0)
			};
			Button(shortcut, captureStyle, () -> panel.record(id),
				variant: ButtonVariant.Secondary,
				classes: [ShortcutButtonClass],
				labelView: ShortcutKeycaps(shortcut),
				accessibilityLabel: name + " shortcut: " + shortcut);
		} else {
			var captureStyle = LayoutStyle {
				padding = Insets(8.0, 4.0, 8.0, 4.0)
			};
			Button(shortcut, captureStyle, () -> panel.record(id),
				variant: ButtonVariant.Secondary,
				classes: [ShortcutButtonClass],
				labelView: Text("Add shortcut…", null, context.theme.tokens.textSecondary, UnboundTextStyle,
				TextRole.Caption),
				accessibilityLabel: name + " shortcut: " + shortcut);
		};
		children.push(Keyed("capture", ShortcutCapture(capture, recording, panel)));
		if (commands.hasCustomShortcuts(id)) {
			children.push(Keyed("reset", IconButton(IconName.Reset,
				"Reset " + name + " to its default shortcut", () -> panel.reset(id))));
		}
		if (hasShortcut) {
			children.push(Keyed("clear", IconButton(IconName.Close,
				"Remove the shortcuts of " + name, () -> panel.clear(id))));
		}
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0,
			padding = Insets(8.0, 2.0, 4.0, 2.0)
		};
		return Row(children, rowStyle);
	}

	static function fill():LayoutStyle {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom
		};
		return style;
	}
}

/**
 * What a `ShortcutsPanel` edits and where the user is in it: the bindings, the search, the command waiting for a chord and
 * the last notice. Keep one for as long as the panel shows; every change calls `onChanged` so the host rebuilds.
 */
class ShortcutsPanelController implements Observable {
	/** The commands' shortcuts, which the panel edits. */
	public final bindings:ShortcutBindings;

	/** The search text; set with `setFilter`. */
	public private(set) var filter:String;
	/** The command waiting for a key chord, or null. */
	public private(set) var recordingId:Null<String>;
	/** What the last change did besides the obvious, such as taking a chord from another command. */
	public private(set) var notice:Null<String>;

	/** Called after every change of the panel's state, so the host rebuilds. */
	public final onChanged:Null<() -> Void>;

	/** A controller editing `bindings`. */
	public function new(bindings:ShortcutBindings, ?onChanged:() -> Void) {
		this.bindings = bindings;
		filter = "";
		recordingId = null;
		notice = null;
		this.onChanged = onChanged;
	}

	/** Filters the commands by name or shortcut. */
	public function setFilter(value:String):Void {
		var next = value ?? "";
		if (next == filter)
			return;
		filter = next;
		changed();
	}

	/** Starts recording a chord for the command; recording it again stops. */
	public function record(id:String):Void {
		recordingId = recordingId == id ? null : id;
		notice = null;
		changed();
	}

	/**
	 * Handles a key press while recording. Returns true when the press was
	 * used: assigned, cancelled with Escape, or a modifier held for a chord.
	 */
	public function press(key:UiKey, modifiers:UiModifier):Bool {
		var id = recordingId;
		if (id == null)
			return false;
		if (Shortcut.isModifierKey(key))
			return true;
		recordingId = null;
		var normalized = Shortcut.normalizeModifiers(modifiers);
		if (key == UiKey.Escape && normalized.isEmpty()) {
			changed();
			return true;
		}
		var shortcut = Shortcut(key, normalized);
		var taken = bindings.assign(id, shortcut);
		notice = taken.length == 0 ? null : shortcut.label() + " was moved from "
			+ [for (other in taken) labelOf(other)].join(", ") + ".";
		changed();
		return true;
	}

	/** Removes the command's shortcuts. */
	public function clear(id:String):Void {
		bindings.clear(id);
		recordingId = null;
		notice = null;
		changed();
	}

	/** Gives the command its default shortcuts back. */
	public function reset(id:String):Void {
		bindings.reset(id);
		recordingId = null;
		notice = null;
		// Resetting can bring back a chord another command has taken since.
		var scope = bindings.commands.scopeOf(id);
		if (scope != null) {
			for (shortcut in bindings.commands.shortcutsFor(id)) {
				var others =
					[for (other in bindings.commands.commandsBoundTo(shortcut, scope)) if (other != id) labelOf(other)];
				if (others.length > 0)
					notice = shortcut.label() + " is also used by " + others.join(", ") + ".";
			}
		}
		changed();
	}

	/** "Ctrl+S, Ctrl+Shift+S", or "None". */
	public function shortcutText(id:String):String {
		var shortcuts = bindings.commands.shortcutsFor(id);
		return shortcuts.length == 0 ? "None" : [for (shortcut in shortcuts) shortcut.label()].join(", ");
	}

	/** Visible command IDs by group, groups in order of their first command. */
	public function groups():Array<ShortcutGroup> {
		var result:Array<ShortcutGroup> = [];
		var byName:Map<String, ShortcutGroup> = Map();
		var text = filter.trim().toLowerCase();
		for (id in bindings.commands.ids()) {
			if (!text.isEmpty() && !labelOf(id).toLowerCase().contains(text) && !id.toLowerCase().contains(text)
				&& !shortcutText(id).toLowerCase().contains(text)) {
				continue;
			}
			var name = groupOf(id);
			var group = byName.get(name);
			if (group == null) {
				group = ShortcutGroup(name);
				byName.set(name, group);
				result.push(group);
			}
			group.ids.push(id);
		}
		return result;
	}

	/** The command's label, or its ID when it has none. */
	public function labelOf(id:String):String {
		var command = bindings.commands.get(id);
		return command == null ? id : command.label;
	}

	/** The labels more than one command has. */
	internal function sharedLabels():Map<String, Bool> {
		var seen:Map<String, Bool> = Map(), shared:Map<String, Bool> = Map();
		for (id in bindings.commands.ids()) {
			var label = labelOf(id);
			if (seen.exists(label))
				shared.set(label, true);
			seen.set(label, true);
		}
		return shared;
	}

	static function groupOf(id:String):String {
		var dot = id.find(".");
		return dot == null || dot.equals(id.startIndex()) ? id : id.slice(id.startIndex(), dot);
	}

	function changed():Void
		if (onChanged != null)
			onChanged();
}

/** Command IDs listed under one heading. */
class ShortcutGroup {
	/** The heading. */
	public final name:String;

	/** The command IDs under it, in order. */
	public final ids:Array<String>;

	/** An empty group headed `name`. */
	public function new(name:String) {
		this.name = name;
		ids = [];
	}
}

/** The shortcut button, which also takes the next key press while its row is recording. */
private struct ShortcutCapture implements View implements Equatable {
	final panel:Shared<ShortcutsPanelController>;

	public function new(final button:Button, final recording:Bool, panel:ShortcutsPanelController)
		this.panel = Shared(panel);

	public function build(context:BuildContext):ViewRoot {
		if (!recording) return button.build(context);
		var modifier = haxeon.ui.core.RootModifier();
		modifier.on(UiEventKind.KeyDown, (event:UiEvent) -> {
			if (panel.value.press(event.key, event.modifiers)) {
				// Keep the chord from running a command or closing the dialog.
				event.preventDefault();
				event.stopPropagation();
			}
		});
		return context.build(button, modifier);
	}
}
