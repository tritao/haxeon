package pages;

import UiExplorer;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.commands.CommandButton;
import haxeon.ui.widgets.commands.CommandMenu;
import haxeon.ui.widgets.commands.CommandScope;
import haxeon.ui.widgets.commands.SearchPicker;
import haxeon.ui.widgets.commands.ShortcutKeycaps;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.CountBadge;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.Toolbar;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.text.Text;

/** Commands, toolbars, icon buttons, count badges, keycaps, menus, and searchable pickers. */
class CommandsPage {
	static final state:CommandsDemoState = CommandsDemoState();

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Commands & Toolbars",
			"CommandRegistry-backed Toolbar, CommandButton, IconButton, CountBadge, ShortcutKeycaps, CommandMenu, and SearchPicker.");

		var bodyChildren:Array<Keyed> = [
			explorer.keyed("toolbar-panel", buildToolbarPanel(explorer)),
			explorer.keyed("keycaps-panel", buildKeycapsPanel(explorer)),
			explorer.keyed("overlays-panel", buildMenuAndPickerPanel(explorer)),
			explorer.keyed("log-panel", buildCommandLogPanel(explorer))
		];

		var pageColumn = Column(bodyChildren,
			LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 16.0});
		items.push(explorer.keyed("commands-scope", CommandScope("commands-demo", pageColumn)));
	}

	static function buildToolbarPanel(explorer:UiExplorer):View {
		var toolbarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			padding = Insets(8.0, 6.0, 8.0, 6.0),
			childGap = 6.0,
			background = explorer.state.lightTheme
				? UiExplorer.color(0.92, 0.94, 0.98) : UiExplorer.color(0.08, 0.11, 0.17),
			radiusTopLeft = 6.0,
			radiusTopRight = 6.0,
			radiusBottomLeft = 6.0,
			radiusBottomRight = 6.0
		};
		var toolbar = Toolbar([
			"demo.new",
			"demo.save",
			"demo.undo",
			"demo.redo",
			"demo.snap",
			"demo.build"
		], state.registry, null, toolbarStyle);

		var iconRow = Row([
			explorer.keyed("ib-new", IconButton(IconName.NewFile, "New file",
				() -> state.runCommand("demo.new"))),
			explorer.keyed("ib-save", IconButton(IconName.Save, "Save file",
				() -> state.runCommand("demo.save"))),
			explorer.keyed("ib-undo", IconButton(IconName.Undo, "Undo",
				() -> state.runCommand("demo.undo"))),
			explorer.keyed("ib-redo", IconButton(IconName.Redo, "Redo",
				() -> state.runCommand("demo.redo"))),
			explorer.keyed("ib-play", IconButton(IconName.Play, "Run build",
				() -> state.runCommand("demo.build"))),
			explorer.keyed("ib-reset", IconButton(IconName.Reset, "Clear log",
				() -> state.clearLog())),
			explorer.keyed("badge-label", explorer.caption("Total runs:")),
			explorer.keyed("badge-count", CountBadge(state.totalExecutions)),
			explorer.keyed("badge-snap", explorer.caption(state.snapEnabled ? "Snap: ON" : "Snap: OFF"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			childGap = 8.0,
			childAlignY = LayoutAlignmentY.Center
		});

		var commandButtonsRow =
			Row([explorer.keyed("cb-build", CommandButton("demo.build", state.registry, null, null, null,
			ButtonVariant.Primary, "Build Project", IconName.Play)),
			explorer.keyed("cb-format", CommandButton("demo.format", state.registry, null, null, null,
			ButtonVariant.Secondary, null, IconName.Sliders)),
			explorer.keyed("cb-deploy", CommandButton("demo.deploy", state.registry, null, null, null,
			ButtonVariant.Secondary, null, IconName.Remote)),
			explorer.keyed("toggle-deploy", explorer.button(state.deployEnabled ? "Disable Deploy" : "Enable Deploy",
			"toggle-deploy-enabled", () -> {
				state.deployEnabled = !state.deployEnabled;
			}, state.deployEnabled))], LayoutStyle {
				width = LayoutAxis.grow(),
				direction = LayoutDirection.LeftToRight,
				childGap = 10.0,
				childAlignY = LayoutAlignmentY.Center
			});

		return explorer.panel("toolbar-panel", [
			explorer.keyed("heading", explorer.heading("Toolbar, IconButton & CommandButton")),
			explorer.keyed("copy",
				explorer.caption("Toolbar projects registered CommandRegistry entries; CommandButton reflects live enablement and checked state.")),
			explorer.keyed("toolbar", toolbar),
			explorer.keyed("icons", iconRow),
			explorer.keyed("buttons", commandButtonsRow)
		]);
	}

	static function buildKeycapsPanel(explorer:UiExplorer):View {
		var rows:Array<Keyed> = [
			explorer.keyed("heading", explorer.heading("ShortcutKeycaps")),
			explorer.keyed("copy",
				explorer.caption("Renders single chords, sequential chords, directional keys, and comma-separated alternatives."))
		];
		var samples:Array<{label:String, chord:String, selected:Bool}> = [
			{label: "Save Document", chord: "Ctrl+S", selected: false},
			{label: "Format Selection", chord: "Ctrl+Shift+F", selected: false},
			{label: "Command Chord", chord: "Ctrl+K Ctrl+S", selected: false},
			{label: "Move Line Up", chord: "Alt+Up", selected: false},
			{label: "New Window (Alt)", chord: "Ctrl+N, Ctrl+Shift+N", selected: true}
		];
		for (index in 0...samples.length) {
			var sample = samples[index];
			var rowBg = sample.selected
				? explorer.context.buildContext.theme.tokens.accent
				: (explorer.state.lightTheme
				? UiExplorer.color(0.94, 0.96, 0.99) : UiExplorer.color(0.11, 0.14, 0.21));
			var textColor:Null<Color> = sample.selected
				? explorer.context.buildContext.theme.tokens.textOnAccent : null;
			var rowStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 12.0,
				padding = Insets(12.0, 7.0, 12.0, 7.0),
				background = rowBg,
				radiusTopLeft = 5.0,
				radiusTopRight = 5.0,
				radiusBottomLeft = 5.0,
				radiusBottomRight = 5.0
			};
			rows.push(explorer.keyed('keycap-row-$index', Row([
				Keyed("label", Text(sample.label, LayoutStyle {width = LayoutAxis.grow()}, textColor,
					TextStyleOverride.text(13.0))),
				Keyed("caps", ShortcutKeycaps(sample.chord, sample.selected))
			], rowStyle)));
		}
		return explorer.panel("keycaps-panel", rows);
	}

	static function buildMenuAndPickerPanel(explorer:UiExplorer):View {
		var children:Array<Keyed> = [explorer.keyed("heading", explorer.heading("CommandMenu & SearchPicker")),
			explorer.keyed("copy",
			explorer.caption("Launch a live CommandMenu or interactive SearchPicker over the registered commands.")),
			explorer.keyed("actions",
			Row([explorer.keyed("open-menu", explorer.button(state.menuOpen ? "Close CommandMenu" : "Open CommandMenu",
			"open-cmd-menu", () -> {
				state.menuOpen = !state.menuOpen;
				if (state.menuOpen)
					state.pickerOpen = false;
			}, state.menuOpen)),
				explorer.keyed("open-picker",
				explorer.button(state.pickerOpen ? "Close SearchPicker" : "Open SearchPicker",
				"open-search-picker", () -> {
			state.pickerOpen = !state.pickerOpen;
			if (state.pickerOpen) {
				state.menuOpen = false;
				state.pickerQuery = "";
				state.pickerSelection = 0;
			}
		}, state.pickerOpen))], explorer.rowStyle(10.0)))];

		if (state.menuOpen || state.pickerOpen) {
			var stageStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(state.pickerOpen ? 290.0 : 210.0),
				clipHorizontal = true,
				clipVertical = true,
				background = explorer.state.lightTheme
					? UiExplorer.color(0.91, 0.94, 0.98) : UiExplorer.color(0.08, 0.11, 0.17),
				radiusTopLeft = 6.0,
				radiusTopRight = 6.0,
				radiusBottomLeft = 6.0,
				radiusBottomRight = 6.0
			};
			var layers:Array<StackChild> = [
				StackChild("stage-bg", Padding(explorer.caption(state.pickerOpen
					? "Type to filter commands; press Enter or click a row to execute."
					: "Select any enabled command from the menu."),
					Insets(12.0, 10.0, 12.0, 10.0)))
			];
			if (state.menuOpen) {
				var menu = CommandMenu([
					"demo.new",
					"demo.save",
					"demo.format",
					"demo.build",
					"demo.deploy"
				], 16.0, 34.0, state.registry, null, () -> {
					state.menuOpen = false;
				});
				layers.push(StackChild("command-menu", menu, 0.0, 0.0, 10));
			} else if (state.pickerOpen) {
				var pickerModel = CommandDemoPickerModel(state);
				var picker = SearchPicker(pickerModel,
					(ctx, index, selected, hovered, _) -> pickerModel.buildRow(ctx, index, selected, hovered),
					() -> {
						state.pickerOpen = false;
					},
						() -> {},
						width: 440.0,
						rowHeight: 34.0,
						maxListHeight: 190.0,
						x: 16.0,
						y: 34.0,
						centered: false,
						label: "Command search picker",
						placeholder: "Filter commands (e.g. build, save, format)...",
						modal: false,
						dimBackdrop: false);
				layers.push(StackChild("search-picker", picker, 0.0, 0.0, 10));
			}
			children.push(explorer.keyed("overlay-stage", Stack(layers, stageStyle)));
		}

		return explorer.panel("overlays-panel", children);
	}

	static function buildCommandLogPanel(explorer:UiExplorer):View {
		var headerRow = Row([explorer.keyed("title", explorer.heading("Live Command Log")),
			explorer.keyed("badge", CountBadge(state.logEntries.length)),
			explorer.keyed("clear", explorer.button("Clear log", "clear-cmd-log", () -> {
				state.clearLog();
			}))], LayoutStyle {
				width = LayoutAxis.grow(),
				direction = LayoutDirection.LeftToRight,
				childGap = 10.0,
				childAlignY = LayoutAlignmentY.Center
			});

		var logRows:Array<Keyed> = [];
		if (state.logEntries.length == 0) {
			logRows.push(explorer.keyed("empty",
				explorer.caption("No commands executed yet. Click any toolbar button, CommandButton, CommandMenu, or SearchPicker item.")));
		} else {
			var count = state.logEntries.length.min(8);
			for (index in 0...count) {
				var entry = state.logEntries[index];
				logRows.push(explorer.keyed('log-$index', Text(entry, null, null, TextStyleOverride.text(12.5))));
			}
		}

		var logBoxStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 10.0),
			childGap = 5.0,
			background = explorer.state.lightTheme
				? UiExplorer.color(0.93, 0.95, 0.98) : UiExplorer.color(0.08, 0.10, 0.15),
			radiusTopLeft = 6.0,
			radiusTopRight = 6.0,
			radiusBottomLeft = 6.0,
			radiusBottomRight = 6.0
		};

		return explorer.panel("log-panel", [
			explorer.keyed("header", headerRow),
			explorer.keyed("entries", Column(logRows, logBoxStyle))
		]);
	}
}

private class CommandsDemoState implements Observable {
	@:unobservable public final registry:CommandRegistry;
	public var snapEnabled:Bool = true;
	public var deployEnabled:Bool = false;
	public var totalExecutions:Int = 0;
	public var logEntries:Array<String> = [];
	public var menuOpen:Bool = false;
	public var pickerOpen:Bool = false;
	public var pickerQuery:String = "";
	public var pickerSelection:Int = 0;

	public function new() {
		registry = CommandRegistry();
		registry.registerAll([Command("demo.new", "New File", () -> record("demo.new", "Created untitled buffer"),
			Shortcut(UiKey.N, UiModifier.Control)),
			Command("demo.save", "Save", () -> record("demo.save", "Saved workspace changes"),
			Shortcut(UiKey.S, UiModifier.Control)),
			Command("demo.undo", "Undo", () -> record("demo.undo", "Reverted last edit"),
			Shortcut(UiKey.Z, UiModifier.Control)),
			Command("demo.redo", "Redo", () -> record("demo.redo", "Reapplied edit"),
			Shortcut(UiKey.Z, UiModifier.Control | UiModifier.Shift)),
			Command("demo.snap", "Snap to Grid", () -> {
				snapEnabled = !snapEnabled;
				record("demo.snap", snapEnabled ? "Grid snapping enabled" : "Grid snapping disabled");
			}, Shortcut(UiKey.G, UiModifier.Control), null, () -> snapEnabled),
				Command("demo.format", "Format Document", () -> record("demo.format", "Formatted active source file"),
				Shortcut(UiKey.F, UiModifier.Control | UiModifier.Shift)),
				Command("demo.build", "Run Build", () -> record("demo.build", "Incremental check completed in 42 ms"),
				Shortcut(UiKey.B, UiModifier.Control)),
				Command("demo.deploy", "Deploy Release", () -> record("demo.deploy", "Published release bundle"),
				Shortcut(UiKey.D, UiModifier.Control | UiModifier.Shift), () -> deployEnabled)], "commands-demo");
	}

	public function runCommand(id:String):Void {
		registry.executeContext(id, CommandContext());
	}

	public function record(id:String, detail:String):Void {
		totalExecutions++;
		var next = logEntries.copy();
		next.unshift('#$totalExecutions  [$id]  $detail');
		if (next.length > 20)
			next.truncate(20);
		logEntries = next;
	}

	public function clearLog():Void {
		logEntries = [];
	}
}

private class CommandDemoPickerModel implements SearchPickerModel {
	final state:CommandsDemoState;
	final matched:Array<Command>;

	public function new(state:CommandsDemoState) {
		this.state = state;
		matched = [];
		var needle = state.pickerQuery.trim().toLowerCase();
		for (id in state.registry.ids()) {
			var cmd = state.registry.get(id);
			if (cmd != null && (needle.isEmpty()
				|| cmd.label.toLowerCase().contains(needle)
				|| cmd.id.toLowerCase().contains(needle)))
				matched.push(cmd);
		}
	}

	public function query():String
		return state.pickerQuery;

	public function selectedIndex():Int {
		if (matched.length == 0)
			return -1;
		return state.pickerSelection.clamp(0, matched.length - 1);
	}

	public function count():Int
		return matched.length;

	public function labelAt(index:Int):String
		return matched[index].label;

	public function enabledAt(index:Int):Bool
		return matched[index].isEnabled();

	public function setQuery(value:String):Void {
		state.pickerQuery = value;
		state.pickerSelection = 0;
	}

	public function navigate(key:UiKey, modifiers:UiModifier, pageSize:Int):Void {
		if (matched.length == 0)
			return;
		switch key {
			case UiKey.Down:
				state.pickerSelection = (selectedIndex() + 1) % matched.length;
			case UiKey.Up:
				state.pickerSelection = (selectedIndex() - 1 + matched.length) % matched.length;
			case UiKey.Home:
				state.pickerSelection = 0;
			case UiKey.End:
				state.pickerSelection = matched.length - 1;
			case UiKey.PageDown:
				state.pickerSelection = (selectedIndex() + pageSize).min(matched.length - 1);
			case UiKey.PageUp:
				state.pickerSelection = (selectedIndex() - pageSize).max(0);
			default:
		}
	}

	public function activate(index:Int):Void {
		if (index < 0 || index >= matched.length)
			return;
		var cmd = matched[index];
		if (!cmd.isEnabled())
			return;
		state.runCommand(cmd.id);
		state.pickerOpen = false;
	}

	public function buildRow(context:BuildContext, index:Int, selected:Bool, hovered:Bool):View {
		var cmd = matched[index];
		var enabled = cmd.isEnabled();
		var tokens = context.theme.tokens;
		var bg = selected ? tokens.accent : (hovered ? tokens.surfaceHover : Color.rgba(0.0, 0.0, 0.0, 0.0));
		var fg = selected ? tokens.textOnAccent : (enabled ? tokens.textPrimary : tokens.textSecondary);
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(34.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 10.0,
			padding = Insets(10.0, 4.0, 10.0, 4.0),
			background = bg,
			radiusTopLeft = 4.0,
			radiusTopRight = 4.0,
			radiusBottomLeft = 4.0,
			radiusBottomRight = 4.0
		};
		var children:Array<Keyed> = [
			Keyed("label", Text(cmd.label, LayoutStyle {width = LayoutAxis.grow()}, fg,
				TextStyleOverride.text(13.0)))
		];
		var shortcuts = state.registry.shortcutsFor(cmd.id);
		if (shortcuts.length > 0)
			children.push(Keyed("shortcut", ShortcutKeycaps(shortcuts[0].label(), selected)));
		return Row(children, rowStyle);
	}
}
