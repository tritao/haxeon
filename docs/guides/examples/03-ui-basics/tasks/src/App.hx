import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.Keyed;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/** The window's content: a list of tasks, the selected task's detail, a form that adds one, and a settings tab. */
class App implements UiApplication implements UiDiagnosticsProvider {
	final ui:UiContext;
	final host:UiHostContext;

	// The app's state. `view()` builds the window's content from it each time the window draws a frame.
	final tasks = [Task("Buy milk"), Task("Write the report"), Task("Call the plumber")];
	var selected = 0;
	var draft = "";
	var tab = "tasks";
	var dark = false;
	var theme = Theme.light();
	final listScroll = ScrollController();

	public function new(host:UiHostContext) {
		this.host = host;
		ui = UiContext(null, host.fonts, theme);
	}

	function view():View {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(16, 16, 16, 16),
			childGap = 12,
			background = theme.tokens.surface
		};
		return Column([
			Keyed("title", Text("Tasks", null, null, null, TextRole.Heading)),
			Keyed("tabs", tabs())
		], style);
	}

	function tabs():Tabs {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		};
		return Tabs([
			TabItem("tasks", "Tasks", tasksPage()),
			TabItem("settings", "Settings", settingsPage())
		], tab, key -> tab = key, style, selectionMode: TabsSelectionMode.Controlled);
	}

	function tasksPage():View {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(0, 12, 0, 0),
			childGap = 16
		};
		return Row([
			Keyed("list", Column([
				Keyed("list", taskList()),
				Keyed("form", addForm())
			], column(320))),
			Keyed("detail", detail())
		], style);
	}

	function taskList():VirtualList {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			clipVertical = true
		};
		return VirtualList(tasks.length, 40, index -> {
			var task = tasks[index];
			var label = task.done ? '${task.title} (done)' : task.title;
			var row = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(36)
			};
			return Button(label, row, () -> selected = index, selected: index == selected);
		}, style, index -> 'task-$index', listScroll);
	}

	function detail():View {
		if (tasks.length == 0)
			return Text("No tasks yet.", null, null, null, TextRole.Caption);
		var task = tasks[selected];
		return Column([
			Keyed("title", Text(task.title, null, null, null, TextRole.Heading)),
			Keyed("done", Checkbox("Done", task.done, value -> task.done = value)),
			Keyed("remove", Button("Remove", null, () -> remove(selected)))
		], column(0));
	}

	function addForm():View {
		var field = TextField(draft, text -> draft = text, placeholder: "New task",
			onSubmit: _ -> add());
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			childGap = 8
		};
		return Row([
			Keyed("field", field),
			Keyed("add",
				Button("Add", onClick: add, enabled: draft.length > 0, variant: ButtonVariant.Primary))
		], style);
	}

	function add():Void {
		if (draft.length == 0)
			return;
		tasks.push(Task(draft));
		selected = tasks.length - 1;
		draft = "";
	}

	function remove(index:Int):Void {
		tasks.splice(index, 1);
		selected = tasks.length == 0 ? 0 : Math.trunc(Math.min(index, tasks.length - 1));
	}

	function settingsPage():View {
		var style = column(0);
		style.padding = Insets(0, 12, 0, 0);
		var toggle = Toggle("Dark theme", dark, setDark);
		return Column([Keyed("dark", toggle)], style);
	}

	function setDark(value:Bool):Void {
		dark = value;
		theme = dark ? Theme.dark() : Theme.light();
		ui.setTheme(theme);
	}

	/** A vertical stack, `width` wide, or as wide as there is room for with 0. */
	static function column(width:Float):LayoutStyle
		return LayoutStyle {
			width = width > 0 ? LayoutAxis.fixed(width) : LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			childGap = 8
		};

	public function context():UiContext
		return ui;

	public function submit(frame:LayoutFrame):RenderNode
		return ui.submit(view(), frame);

	public function dispose():Void {}

	public function diagnosticState():JsonValue
		return Object(JsonObject.of([
			JsonField("tasks", Integer(tasks.length)),
			JsonField("selected", Integer(selected)),
			JsonField("tab", JsonValue.Text(tab)),
			JsonField("dark", Bool(dark))
		]));

	/** Before a patch that removes code: let go of the UI built from the old code, its handlers among them. */
	public function release():Void
		ui.releaseRetained();

	/** After every patch: draw a frame, which builds the UI from the patched code. */
	public function rebuild():Void
		host.requestFrame();
}
