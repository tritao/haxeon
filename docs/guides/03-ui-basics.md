# UI basics

In this guide you build a small task list with the `ui` package: a list of tasks, a detail pane for the selected task, a
form that adds a task, a second tab with settings, and a switch between a light and a dark theme. Along the way you
meet layout, text, lists, forms, navigation and theming.

The [finished project](examples/03-ui-basics/tasks/) builds and runs on Linux, macOS and Windows using the SDK's runners.

## A window in one function

`UiHost.runView` takes a title and a function that returns the window's view. State the view reads lives in a `Signal`:
changing it runs the function again. This is a whole `src/Main.hx`, from the [counter example](examples/03-ui-basics/counter/):

```haxe
import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.host.UiHost;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

function main():Void {
	final count = Signal(0);
	final style = LayoutStyle {
		padding = Insets(24, 24, 24, 24),
		childGap = 12
	};
	UiHost.runView("Counter", ui -> Column([
		Keyed("value", Text('You clicked ${count.value} times')),
		Keyed("add", Button("Add one", onClick: () -> count.value++))
	], style));
}
```

The window is filled with the theme's surface color. A change to a plain variable is not seen, so keep what the view
shows in a `Signal`. `haxeon run --watch` needs the `start` and `tick` functions of the app template, which this short
form leaves out.

The rest of this guide writes the application as a class that implements `UiApplication`. Use that form when you need
your own `dispose()`, work on each frame, or live editing.

## Start from the app template

Create an app and run it once, so the first build of the UI package's native code is out of the way:

```sh
haxeon create tasks --org org.example --platforms linux,macos,windows
cd tasks
haxeon run
```

`haxeon create` writes `haxeon.toml` with a `ui` dependency table that names the `haxeon` registry and lists its
supported platforms (`linux`, `macos`, `web`, `windows`). For desktop-only apps you can either keep that generated table
or use the shorthand form shown in this guide's example:

```toml
[app]
name = "Tasks"
id = "org.example.tasks"
version = "1.0.0"
platforms = ["linux", "macos", "windows"]

[dependencies]
ui = "^0.3"
```

`src/Main.hx` holds the window's content and the code that opens the window. In this guide the content moves to its own
file, `src/App.hx`, and `src/Main.hx` uses module-level functions (`options`, `create`, and `main`) without wrapping
them in a `Main` class:

```haxe
function options():UiHostOptions {
	var options = UiHostOptions();
	options.title = "Task List";
	options.width = 720;
	options.height = 480;
	return options;
}

function create(host:UiHostContext):App {
	var created = App(host);
	app = created;
	return created;
}

/** `haxeon run`: open the window and run until it closes. */
function main():Void
	UiHost.run(create, options());
```

The rest of `src/Main.hx` (`start`, `tick`, `close`, `saveState`, `restoreState`) lets `haxeon run --watch`
patch the running app, and stays as the template wrote it, apart from the state it saves. Copy the whole file from the example project.

## How a window gets its content

`UiHost.run` starts the platform host and calls `create` once to make your application object. Each time the window draws
a frame, it calls the object's `submit`, which builds a tree of views and hands it to the `UiContext`:

```haxe
public function submit(frame:LayoutFrame):RenderNode
	return ui.submit(view(), frame);
```

`view()` is yours. It builds the whole window from the app's state, every time. You never change a view after you made
it: you change the state, and the next frame shows it. Keep the state in fields of the application object:

```haxe
// The app's state. `view()` builds the window's content from it each time the window draws a frame.
final tasks = [Task("Buy milk"), Task("Write the report"), Task("Call the plumber")];
var selected = 0;
var draft = "";
var tab = "tasks";
var dark = false;
var theme = Theme.light();
final listScroll = ScrollController();
```

`Task` is a plain class in `src/Task.hx`:

```haxe
class Task {
	public var title:String;
	public var done:Bool;

	public function new(title:String) {
		this.title = title;
		done = false;
	}
}
```

## Layout and text

`Column` stacks its children from top to bottom and `Row` from left to right. Each child is wrapped in a `Keyed`
with a key that is unique among its siblings. The key is how the UI recognises a view from one frame to the next, so the
text field you are typing in keeps its focus and its caret when the window is rebuilt.

A `LayoutStyle` says how big a view is and how it places its children:

```haxe
function view():View {
	var style = LayoutStyle {
		width = LayoutAxis.grow(),
		height = LayoutAxis.grow(),
		padding = Insets(16, 16, 16, 16),
		childGap = 12,
		background = theme.tokens.surface
	};
	return Column([
		Keyed("title", Text("Tasks", role: TextRole.Heading)),
		Keyed("tabs", tabs())
	], style);
}
```

- `LayoutAxis.grow()` takes the room the parent has left; `LayoutAxis.fixed(320)` is exactly 320 logical pixels;
  `LayoutAxis.fit()`, the default, is as big as the content.
- `padding` is the space inside the view's edges (left, top, right, bottom) and `childGap` the space between its children.
- `background` fills the view. Here it comes from the theme, so it changes with it (see [Theming](#theming)).

`Text` shows a string. Its role (`Body` by default, `Heading`, `Label`, `Caption` or `Button`) picks its size and colour
from the theme.

The task page puts the list and the form in a fixed-width column on the left, and the detail on the right:

```haxe
return Row([
	Keyed("list", Column([
		Keyed("list", taskList()),
		Keyed("form", addForm())
	], column(320))),
	Keyed("detail", detail())
], style);
```

`column(width)` is a small helper of the example that makes a vertical `LayoutStyle`; with 0 it grows:

```haxe
static function column(width:Float):LayoutStyle
	return LayoutStyle {
		width = width > 0 ? LayoutAxis.fixed(width) : LayoutAxis.grow(),
		height = LayoutAxis.grow(),
		childGap = 8
	};
```

## Lists

`VirtualList` shows rows of the same height and builds only the rows that are visible, so it stays fast with thousands
of items. Give it the number of rows, their height, and a function that builds the row at an index:

```haxe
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
```

Each row is a `Button`: clicking it sets `selected`, and the button of the selected task is drawn as selected. The
arguments after the label are the style, the action, whether it is enabled, its variant and whether it is selected. The `ScrollController` is a field, so the list keeps its scroll position from frame to frame.

For rows of different heights, or a list backed by a data model, the package also has `ListView`, `TreeView` and
`TableView` in `haxeon.ui.widgets.collections`.

## Forms

The detail pane shows the selected task with a checkbox and a button:

```haxe
function detail():View {
	if (tasks.length == 0)
		return Text("No tasks yet.", role: TextRole.Caption);
	var task = tasks[selected];
	return Column([
		Keyed("title", Text(task.title, role: TextRole.Heading)),
		Keyed("done", Checkbox("Done", task.done, value -> task.done = value)),
		Keyed("remove", Button("Remove", onClick: () -> remove(selected)))
	], column(0));
}
```

A control shows the value you pass it and calls your function when the user changes it. `Checkbox` takes the current
value and a function that receives the new one; the function updates the task, and the next frame shows it. `Toggle`
works the same way and looks like a switch.

The form adds a task. A `TextField` reports every edit through its change function, and `onSubmit` runs when the user
presses Enter. A control is built in one call: its later options are given by name, and nothing changes it afterwards.

```haxe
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
			Button("Add", onClick: add, enabled: !draft.isEmpty(), variant: ButtonVariant.Primary))
	], style);
}

function add():Void {
	if (draft.isEmpty())
		return;
	tasks.push(Task(draft));
	selected = tasks.length - 1;
	draft = "";
}
```

The field shows `draft`, so setting `draft` to an empty string in `add()` clears it. The Add button is enabled only
while there is text, and `ButtonVariant.Primary` marks it as the main action.

Other controls follow the same pattern: `RadioGroup`, `Select`, `ComboBox` and `Slider` (in
`haxeon.ui.widgets.controls`), and a multiline `TextField` (`multiline: true`).

## Navigation

`Tabs` shows a row of tab headers and the page of the selected one. With `TabsSelectionMode.Controlled` the app owns the
selection: `tab` says which page is shown, and the change function updates it when the user picks another tab:

```haxe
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
```

Because the selection is ordinary state, any code can switch tabs by setting `tab`.

For screens that slide in over each other, as on a phone, the package has `NavigationStack` with a
`NavigationController` (`push`, `pop`) in `haxeon.ui.widgets.navigation`. Each screen's builder is given the controller,
so a screen pushes the next one itself: `{id: "detail", build: nav -> DetailScreen(nav)}`.

## Theming

A `Theme` holds the colours, text styles and spacing every control draws with. `Theme.light()` and `Theme.dark()` are the
two built-in palettes. The app passes its theme to the `UiContext` when it makes it:

```haxe
public function new(host:UiHostContext) {
	this.host = host;
	ui = UiContext(null, host.fonts, theme);
}
```

The settings page has a switch that changes it:

```haxe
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
```

`ui.setTheme` restyles every control on the next frame. Colours you set yourself, like the window's background, read
the theme's tokens (`theme.tokens.surface`), so they change with it. `Theme` and `ThemeTokens` in
`haxeon.ui.theme` list every colour and text style a theme has.

## Run it

```sh
haxeon run
```

Click a task to select it, tick Done, type a title and press Enter, then switch to Settings and turn on the dark theme.

For scripted or headless runs (`--frames=N`, `--capture=DIR`, `--input-script=PATH`, and `xvfb-run` on Linux), see
[Run options](../reference/cli/build-run.md#run).

## Next

- Change the code while the app runs: `haxeon run --watch` keeps the window open and applies your edits.
- [Calling a C or C++ library](04-calling-c-and-cpp.md) from your app.
- [Shipping](05-shipping.md) the app as an executable.
- The UI package's own documentation: [packages/ui/README.md](https://github.com/tritao/haxeon/blob/main/packages/ui/README.md).
