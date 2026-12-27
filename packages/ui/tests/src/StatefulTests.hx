import haxeon.ui.style.StyleType;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.StructuredPropertyEditor;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.TableView;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.commands.CommandPalette;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.text.Text;
import std.json.JsonValue;
import std.test.Expect;

/** A counter's state: kept per mount, disposed when the mount ends. */
class CounterState implements Observable implements Disposable {
	public var count:Int;
	public var start:Int;
	@:unobservable public var disposed:Bool = false;

	public function new(start:Int) {
		this.start = start;
		count = start;
	}

	public function dispose():Void
		disposed = true;
}

/** What the counters did, for the checks. */
class CounterLog {
	public static var created = 0;
	public static var updated = 0;
	public static var bodies = 0;
	public static var last:Null<CounterState> = null;
	public static var foreign:CounterState = new CounterState(0);

	public static function reset():Void {
		created = 0;
		updated = 0;
		bodies = 0;
		last = null;
		foreign = new CounterState(0);
	}
}

/** A stateful struct component: its state starts at `start`, and a new `start` resets it. */
struct Counter implements Stateful<CounterState> implements Equatable {
	public static final Kind = new StyleType("counter");

	public final start:Int;

	public function new(start:Int)
		this.start = start;

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):CounterState {
		CounterLog.created++;
		var state = new CounterState(start);
		CounterLog.last = state;
		return state;
	}

	public function updateState(state:CounterState):Void {
		CounterLog.updated++;
		if (state.start != start) {
			state.start = start;
			state.count = start;
		}
	}

	public function body(context:BuildContext, state:CounterState):ViewRoot {
		CounterLog.bodies++;
		var _ = state.count;
		return context.createNode(context.rootId("counter"), LayoutVisualKind.Box);
	}
}

/** Writes an object other than its state from `updateState`, which the write check rejects. */
struct Meddler implements Stateful<CounterState> implements Equatable {
	public static final Kind = new StyleType("meddler");

	public final value:Int;

	public function new(value:Int)
		this.value = value;

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):CounterState
		return new CounterState(value);

	public function updateState(state:CounterState):Void
		CounterLog.foreign.count = value;

	public function body(context:BuildContext, state:CounterState):ViewRoot {
		var _ = CounterLog.foreign.count;
		return context.createNode(context.rootId("meddler"), LayoutVisualKind.Box);
	}
}

/** Twenty items twenty pixels tall. */
private class TwentyRows implements ListViewModel {
	public function new() {}

	public function count():Int return 20;

	public function keyAt(index:Int):String return 'row-$index';

	public function estimatedExtent():Float return 20;

	public function extentIsUniform():Bool return true;

	public function extentAt(index:Int):Float return 20;

	public function totalExtent():Null<Float> return 400;

	public function buildItem(index:Int):View return new Empty();
}

/** Ten roots twenty pixels tall, none with children. */
private class TenRoots implements TreeViewModel {
	public function new() {}

	public function rootCount():Int return 10;

	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata>
		return [for (index in start...start + count) new TreeRootMetadata('item-$index')];

	public function childCount(parentKey:String):Int return 0;

	public function childKeyAt(parentKey:String, index:Int):String throw new Exception("no children");

	public function initiallyExpanded(key:String):Bool return false;

	public function estimatedExtent():Float return 20;

	public function extentIsUniform():Bool return true;

	public function extentAt(key:String):Float return 20;

	public function buildItem(key:String):View return new Empty();
}

private class Empty implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("empty"), LayoutVisualKind.Box);
}

/** Shows the counter `shown` of two, a and b, keeping the other one alive when `keep`. */
@:access(haxeon.ui.core.ViewRoot) struct Switcher implements Component implements Equatable {
	public static final Kind = new StyleType("switcher");

	public final shown:String;
	public final keep:Bool;

	public function new(shown:String, keep:Bool) {
		this.shown = shown;
		this.keep = keep;
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("switcher"), LayoutVisualKind.Box);
		var child:View = new Counter(shown == "a" ? 1 : 2);
		root.add(context.buildKeyed(new Key(shown), child).node());
		var other = shown == "a" ? "b" : "a";
		if (keep) @:privateAccess context.keepAliveAt(new Key(other), Counter.Kind);
		return root;
	}
}

class StatefulMain {
	public static function stateLivesWithTheMount():Void {
		CounterLog.reset();
		// Exact counts: verify mode builds every frame again in fresh scopes, each of which updates the state.
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 100);
		var view:View = new Counter(1);
		function build():View return view;
		ui.submit(new KeyedRoot("a", build), frame);
		if (CounterLog.created != 1 || CounterLog.updated != 0)
			return Expect.fail('the first run creates the state only: created ${CounterLog.created}, updated ${CounterLog.updated}');
		var state = CounterLog.last;
		if (state == null || state.count != 1) return Expect.fail("the state starts from the description");

		// A run caused by the state's own change keeps the scope: no update.
		var bodies = CounterLog.bodies;
		state.count = 2;
		ui.submit(new KeyedRoot("a", build), frame);
		if (CounterLog.bodies == bodies) return Expect.fail("a change to the state reruns the body");
		if (CounterLog.updated != 0) return Expect.fail("a rerun of the same scope does not update the state");

		// An equal description keeps the body; a new one is a new scope of the same mount: same state, updated.
		ui.submit(new KeyedRoot("b", build), frame);
		if (CounterLog.created != 1) return Expect.fail("an equal description keeps the state");
		view = new Counter(5);
		ui.submit(new KeyedRoot("c", build), frame);
		if (CounterLog.created != 1 || CounterLog.updated < 1) return Expect.fail("new inputs update the same state");
		if (CounterLog.last != state
			|| state.count != 5) {
			return Expect.fail('the update reset the count: ${state.count}');
		}

		// Unmounted, the state is disposed; mounted again, it is new.
		view = new Empty();
		ui.submit(new KeyedRoot("d", build), frame);
		if (!state.disposed) return Expect.fail("the state is disposed when the mount ends");
		view = new Counter(1);
		ui.submit(new KeyedRoot("e", build), frame);
		if (CounterLog.created != 2 || CounterLog.last == state) return Expect.fail("a new mount makes a new state");
		ui.dispose();
	}

	/** Shows a, then b, then a again; returns whether a's state came back. */
	static function switchBack(keep:Bool, release:Bool):Bool {
		CounterLog.reset();
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 100);
		var view:View = new Switcher("a", keep);
		function build():View return view;
		ui.submit(new KeyedRoot("1", build), frame);
		var first = CounterLog.last;
		if (first == null) throw new Exception("a made no state");
		first.count = 7;
		view = new Switcher("b", keep);
		ui.submit(new KeyedRoot("2", build), frame);
		ui.submit(new KeyedRoot("3", build), frame);
		if (release) {
			ui.releaseRetained();
			ui.submit(new KeyedRoot("4", build), frame);
		}
		// While hidden, a change to what a's body read does not run it.
		var bodies = CounterLog.bodies;
		first.count = 8;
		ui.submit(new KeyedRoot(release ? "4" : "3", build), frame);
		if (keep && CounterLog.bodies != bodies) throw new Exception("a hidden body ran");
		view = new Switcher("a", keep);
		ui.submit(new KeyedRoot("5", build), frame);
		var kept = !first.disposed && CounterLog.created == 2;
		if (kept && CounterLog.bodies == bodies) throw new Exception("a shown again did not run with its change");
		ui.dispose();
		return kept;
	}

	public static function keptChildKeepsItsState():Void {
		if (!switchBack(true, false)) return Expect.fail("a kept child lost its state");
		if (switchBack(false, false)) return Expect.fail("a child not kept kept its state");
		if (!switchBack(true, true)) return Expect.fail("a kept child lost its state at a live-edit release");
	}

	/** Selects tab a, then b, then a again; returns whether a's page kept its state. */
	static function tabBack(keepPages:Bool):Bool {
		CounterLog.reset();
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(300, 200);
		var items = [new TabItem("a", "A", new Counter(1)), new TabItem("b", "B", new Counter(2))];
		function tabs(selected:String):View
			return new Tabs(items, selected, _ -> {}, selectionMode: TabsSelectionMode.Controlled,
				keepPages:);
		var view = tabs("a");
		function build():View return view;
		ui.submit(new KeyedRoot("a", build), frame);
		var first = CounterLog.last;
		if (first == null) throw new Exception("tab a made no state");
		view = tabs("b");
		ui.submit(new KeyedRoot("b", build), frame);
		ui.submit(new KeyedRoot("b", build), frame);
		view = tabs("a");
		ui.submit(new KeyedRoot("a2", build), frame);
		var kept = !first.disposed;
		ui.dispose();
		return kept;
	}

	public static function keptTabPagesKeepTheirState():Void {
		if (!tabBack(true)) return Expect.fail("a kept page lost its state");
		if (tabBack(false)) return Expect.fail("a page not kept kept its state");
	}

	/** The width of the split's trailing pane, which has the set extent. */
	static function trailingWidth(ui:UiContext):Float {
		var root = ui.root;
		if (root == null || root.children.length != 3) throw new Exception("the split is not the root");
		var pane:ResolvedLayoutItem = cast root.children[2].resolved;
		return pane.width;
	}

	/** Drags the split's divider `by` to the right. */
	static function dragDivider(ui:UiContext, by:Float):Void {
		var root = ui.root;
		if (root == null) throw new Exception("no split");
		var divider:ResolvedLayoutItem = cast root.children[1].resolved;
		var x = divider.x + divider.width * 0.5, y = divider.y + divider.height * 0.5;
		ui.pointerDown(x, y, 0);
		ui.pointerMove(x + by, y);
		ui.pointerUp(x + by, y, 0);
	}

	public static function splitAdoptsOnlyANewExtent():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(400, 200);
		var given = 120.0, shown = true;
		function build():View
			return shown ? new SplitView(new Empty(), new Empty(), extent: given,
				minimumExtent: 64.0) : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		if (trailingWidth(ui) != 120.0) return Expect.fail('the split starts at its extent: ${trailingWidth(ui)}');
		dragDivider(ui, -20.0);
		ui.submit(new KeyedRoot("2", build), frame);
		if (trailingWidth(ui) != 140.0) return Expect.fail('the same extent keeps the drag: ${trailingWidth(ui)}');
		given = 200.0;
		ui.submit(new KeyedRoot("3", build), frame);
		if (trailingWidth(ui) != 200.0) return Expect.fail('a new extent replaces the drag: ${trailingWidth(ui)}');
		// The drag lives with the mount: mounted again, the split starts from its extent.
		dragDivider(ui, -20.0);
		shown = false;
		ui.submit(new KeyedRoot("4", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("5", build), frame);
		if (trailingWidth(ui) != 200.0) return Expect.fail('a new mount starts from the extent: ${trailingWidth(ui)}');
		ui.dispose();
	}

	/** The index of the first row the list in `ui` built. */
	static function firstRow(ui:UiContext):Int {
		var root = ui.root, first = -1;
		if (root == null) throw new Exception("no list");
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
				&& (first < 0 || semantics.positionInSet - 1 < first)) {
				first = semantics.positionInSet - 1;
			}
		});
		return first;
	}

	public static function listScrollLivesWithItsMount():Void {
		var ui = new UiContext(LayoutSession.create());
		ui.buildContext.environment.reducedMotion = true;
		var frame = new LayoutFrame(200, 100);
		var shown = true;
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(100)};
		function build():View
			return shown ? new VirtualList(1000, 20, _ -> new Empty(), viewport) : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		ui.scroll(50, 50, 0, 400);
		// Each frame describes the list anew: its own scroll position is its mount's.
		ui.submit(new KeyedRoot("2", build), frame);
		var scrolled = firstRow(ui);
		if (scrolled <= 0) return Expect.fail('the list did not scroll: first row ${scrolled}');
		ui.submit(new KeyedRoot("3", build), frame);
		if (firstRow(ui) != scrolled) return Expect.fail('a new description lost the scroll position: ${firstRow(ui)}');
		shown = false;
		ui.submit(new KeyedRoot("4", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("5", build), frame);
		if (firstRow(ui) != 0) return Expect.fail('a new mount starts at the top: first row ${firstRow(ui)}');
		ui.dispose();
	}

	/** The selected cell of the table in `ui`, as row * 10 + column, or -1 for none. */
	static function selectedCell(ui:UiContext):Int {
		var root = ui.root, selected = -1;
		if (root == null) throw new Exception("no table");
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.Cell
				&& semantics.states.contains(AccessibilityState.Selected)) {
				selected = semantics.rowIndex * 10 + semantics.columnIndex;
			}
		});
		return selected;
	}

	/** The header the table in `ui` shows its sort on, with its arrow, or "" for none. */
	static function sortShown(ui:UiContext):String {
		var root = ui.root, shown = "";
		if (root == null) throw new Exception("no table");
		root.walk(node -> {
			var text = node.text;
			if (text == null) return;
			if (text.endsWith(" ↑") || text.endsWith(" ↓")) shown = text;
			else if ((text == "↑" || text == "↓") && node.parent != null) {
				var parts:Array<String> = [];
				for (sibling in node.parent.children) {
					if (sibling.text != null && sibling.text.length > 0) parts.push(sibling.text);
				}
				if (parts.length > 0) shown = parts.join(" ");
			}
		});
		return shown;
	}

	/** Whether the control in `ui` with the combo box role shows its list open. */
	static function listOpen(ui:UiContext):Bool {
		var root = ui.root, open = false;
		if (root == null) throw new Exception("no control");
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.ComboBox
				&& semantics.states.contains(AccessibilityState.Expanded)) {
				open = true;
			}
		});
		return open;
	}

	/** Opens the list of the control `make` describes, unmounts it and mounts it again: it must mount closed. */
	static function mountsClosed(make:() -> View):Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(300, 300), shown = true;
		function build():View
			return shown ? make() : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		click(ui, 20, 15);
		ui.submit(new KeyedRoot("2", build), frame);
		if (!listOpen(ui)) return Expect.fail("the list did not open");
		shown = false;
		ui.submit(new KeyedRoot("3", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("4", build), frame);
		if (listOpen(ui)) return Expect.fail("mounted again, the list is open");
		ui.dispose();
	}

	static function fruits():Array<SelectOption<String>>
		return [new SelectOption("a", "Apple", "apple"), new SelectOption("b", "Banana", "banana")];

	public static function selectMountsClosed():Void
		mountsClosed(() -> new Select(fruits(), "apple"));

	public static function comboBoxMountsClosed():Void
		mountsClosed(() -> new ComboBox(fruits(), "apple"));

	/** The text the field focused in `ui` shows, or null when no field has focus. */
	static function focusedFieldText(ui:UiContext):Null<String> {
		var node = ui.focus.focusedNode();
		if (node == null || node.styleType != "text-field") return null;
		return node.semantics == null ? null : node.accessibleValue() ?? "";
	}

	/** A palette opened again takes focus in its field, and starts from its given query, not the one typed before. */
	public static function paletteOpensAgainFresh():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(640, 480), shown = true, frames = 0;
		function submit():Void {
			frames++;
			ui.submit(new KeyedRoot('$frames', () -> shown ? new CommandPalette(query: "go") : new Empty()),
				frame);
		}
		submit();
		submit();
		if (focusedFieldText(ui) != "go") return Expect.fail('opened, the field shows ${focusedFieldText(ui)}');
		ui.text(UiEventKind.TextInput, "x");
		submit();
		if (focusedFieldText(ui) != "gox") return Expect.fail('typed, the field shows ${focusedFieldText(ui)}');
		shown = false;
		submit();
		shown = true;
		submit();
		submit();
		var text = focusedFieldText(ui);
		if (text == null) return Expect.fail("opened again, the field does not have focus");
		if (text != "go") return Expect.fail('opened again, the field shows $text');
		ui.dispose();
	}

	/** Whether the control labelled `label` in `ui` takes input; throws when there is none. */
	static function controlEnabled(ui:UiContext, label:String):Bool
		return findLabelled(ui, label).enabled;

	/** A structured value's staged edit ends with its editor's mount unless its extension keeps drafts. */
	public static function structuredDraftsEndWithTheirMount():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var list = new ListPropertyEditor(), registry = new PropertyEditorRegistry();
		registry.register(list);
		var current = JsonValue.List([JsonValue.Bool(true)]);
		var descriptor = new PropertyDescriptor("items", "Items", PropertyType.Custom(ListPropertyEditor.TYPE),
			() -> PropertyValue.Custom(ListPropertyEditor.TYPE, current), (_, _) -> {});
		var frame = new LayoutFrame(640, 480), shown = true, frames = 0;
		function submit():Void {
			frames++;
			ui.submit(new KeyedRoot('$frames', () -> shown ? new PropertyEditor([descriptor], null,
				registry) : new Empty()), frame);
		}
		submit();
		ui.accessibilityAction(findLabelled(ui, "Items Add item").id.value,
			haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1, 1);
		submit();
		if (!controlEnabled(ui, "Apply Items")) return Expect.fail("adding an item stages no draft");
		shown = false;
		submit();
		shown = true;
		submit();
		if (controlEnabled(ui, "Apply Items")) return Expect.fail("mounted again, the editor keeps the old draft");
		shown = false;
		submit();
		list.retainDrafts = true;
		shown = true;
		submit();
		ui.accessibilityAction(findLabelled(ui, "Items Add item").id.value,
			haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1, 1);
		submit();
		shown = false;
		submit();
		shown = true;
		submit();
		if (!controlEnabled(ui, "Apply Items") || !list.hasDrafts())
			return Expect.fail("with retainDrafts, the extension keeps the draft across mounts");
		ui.dispose();
	}

	static function findLabelled(ui:UiContext, label:String):RenderNode {
		var root = ui.root, found:Null<RenderNode> = null;
		if (root == null) throw new Exception("nothing is mounted");
		root.walk(node -> if (node.semantics != null && node.semantics.label == label) found = node);
		if (found == null) throw new Exception('no control is labelled $label');
		return found;
	}

	/** Whether the tooltip in `ui` shows. */
	static function tooltipShown(ui:UiContext):Bool {
		var root = ui.root, shown = false;
		if (root == null) throw new Exception("no tooltip");
		root.walk(node -> if (node.styleType == "tooltip" && node.style.visible) shown = true);
		return shown;
	}

	/** A tooltip mounted again waits for the pointer, though the one before showed when it was unmounted. */
	public static function tooltipMountsHidden():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(300, 200), shown = true, frames = 0;
		var anchorStyle = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(40)};
		function submit():Void {
			frames++;
			ui.submit(new KeyedRoot('$frames', () -> shown ? new Tooltip(new Text("anchor", anchorStyle),
				new Text("tip"), 0, 50) : new Empty()), frame);
		}
		submit();
		ui.pointerMove(20, 20);
		submit();
		if (!tooltipShown(ui)) return Expect.fail("hovered, the tooltip does not show");
		shown = false;
		submit();
		ui.pointerMove(250, 180);
		shown = true;
		submit();
		if (tooltipShown(ui)) return Expect.fail("mounted again, the tooltip shows before the pointer comes back");
		ui.dispose();
	}

	static function click(ui:UiContext, x:Float, y:Float):Void {
		ui.pointerDown(x, y, 0);
		ui.pointerUp(x, y, 0);
	}

	public static function tableAdoptsOnlyANewSortAndSelection():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(120, 120);
		var row = -1, column = 0, sortColumn = -1, ascending = true, shown = true;
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(120), height = LayoutAxis.fixed(120)};
		function build():View
			return shown ? new TableView(20, [new TableColumn("a", "A", 60), new TableColumn("b", "B", 60)],
				20,
				(index, column) -> new Text('$index${column.key}'), viewport, headerHeight: 20, selectedRow: row,
				selectedColumn: column, sortColumn:, sortAscending: ascending) : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		// The user sorts by A and selects the cell at row 2, column 1.
		click(ui, 10, 10);
		click(ui, 70, 70);
		ui.submit(new KeyedRoot("2", build), frame);
		if (sortShown(ui) != "A ↑" || selectedCell(ui) != 21)
			return Expect.fail('a new description keeps what the user chose: ${sortShown(ui)}, ${selectedCell(ui)}');
		row = 5;
		sortColumn = 1;
		ascending = false;
		ui.submit(new KeyedRoot("3", build), frame);
		if (sortShown(ui) != "B ↓" || selectedCell(ui) != 50)
			return Expect.fail('a new sort and selection replace the user\'s: ${sortShown(ui)}, ${selectedCell(ui)}');
		click(ui, 70, 10);
		ui.submit(new KeyedRoot("4", build), frame);
		if (sortShown(ui) != "B ↑") return Expect.fail('the user sorts again: ${sortShown(ui)}');
		shown = false;
		ui.submit(new KeyedRoot("5", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("6", build), frame);
		if (sortShown(ui) != "B ↓" || selectedCell(ui) != 50)
			return Expect.fail('a new mount starts from what the caller gives: ${sortShown(ui)}, ${selectedCell(ui)}');
		ui.dispose();
	}

	/** The selected item of the list in `ui`, or -1 for none. */
	static function selectedItem(ui:UiContext):Int {
		var root = ui.root, selected = -1;
		if (root == null) throw new Exception("no list");
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.CollectionItem
				&& semantics.states.contains(AccessibilityState.Selected)) {
				selected = semantics.positionInSet - 1;
			}
		});
		return selected;
	}

	/**
	 * Selects with clicks and a given index in a list described anew each frame, and mounts it again: with `owned`, the
	 * caller's controller keeps the selection across the mounts.
	 */
	static function listSelection(owned:Bool):Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 200);
		var given = -1, shown = true, model = new TwentyRows();
		var controller = owned ? new ListController() : null;
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(200)};
		function build():View
			return shown ? new ListView(model, viewport, null, 200, given,
				listController: controller) : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		click(ui, 50, 70);
		ui.submit(new KeyedRoot("2", build), frame);
		if (selectedItem(ui) != 3)
			return Expect.fail('a new description keeps the user\'s selection: ${selectedItem(ui)}');
		given = 5;
		ui.submit(new KeyedRoot("3", build), frame);
		if (selectedItem(ui) != 5) return Expect.fail('a new selection replaces the user\'s: ${selectedItem(ui)}');
		click(ui, 50, 30);
		shown = false;
		ui.submit(new KeyedRoot("4", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("5", build), frame);
		var expected = owned ? 1 : 5;
		if (selectedItem(ui) != expected)
			return Expect.fail('mounted again, the list shows ${selectedItem(ui)}, not $expected');
		if (owned && controller != null && controller.selectedIndex != 1)
			return Expect.fail('the controller holds ${controller.selectedIndex}');
		ui.dispose();
	}

	/** The selected item of the tree in `ui`, or "" for none. */
	static function selectedTreeItem(ui:UiContext):String {
		var root = ui.root, selected = "";
		if (root == null) throw new Exception("no tree");
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics != null && semantics.role == AccessibilityRole.TreeItem
				&& semantics.states.contains(AccessibilityState.Selected)) {
				selected =
					'item-${semantics.positionInSet - 1}';
			}
		});
		return selected;
	}

	/** As `listSelection`, for a tree: with `owned`, the caller's controller keeps the selection across the mounts. */
	static function treeSelection(owned:Bool):Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(100, 200);
		var given:Null<String> = null, shown = true, model = new TenRoots();
		var controller = owned ? new TreeController() : null;
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(200)};
		function build():View
			return shown ? new TreeView(model, viewport, selectedKey: given,
				treeController: controller) : new Empty();
		ui.submit(new KeyedRoot("1", build), frame);
		click(ui, 50, 70);
		ui.submit(new KeyedRoot("2", build), frame);
		if (selectedTreeItem(ui) != "item-3")
			return Expect.fail('a new description keeps the user\'s selection: ${selectedTreeItem(ui)}');
		given = "item-5";
		ui.submit(new KeyedRoot("3", build), frame);
		if (selectedTreeItem(ui) != "item-5")
			return Expect.fail('a new selection replaces the user\'s: ${selectedTreeItem(ui)}');
		click(ui, 50, 30);
		shown = false;
		ui.submit(new KeyedRoot("4", build), frame);
		shown = true;
		ui.submit(new KeyedRoot("5", build), frame);
		var expected = owned ? "item-1" : "item-5";
		if (selectedTreeItem(ui) != expected)
			return Expect.fail('mounted again, the tree shows ${selectedTreeItem(ui)}, not $expected');
		if (owned && controller != null && controller.selectedKey != "item-1")
			return Expect.fail('the controller holds ${controller.selectedKey}');
		ui.dispose();
	}

	/**
	 * Moves a list or tree that a caller's controller serves under another parent, as opening a pane beside it does: its
	 * new mount takes the controller over before the old mount goes after the build, and shows the selection. Two shown
	 * at once with one controller are still refused.
	 */
	static function controllerFollowsTheMove(ui:UiContext, make:() -> View, selected:() -> String, expected:String,
			what:String):Void {
		var frame = new LayoutFrame(100, 200), wrapped = false, twice = false;
		function build():View {
			if (twice) return new Column([new Keyed("first", make()), new Keyed("second", make())]);
			return wrapped ? new Column([new Keyed("moved", make())]) : make();
		}
		ui.submit(new KeyedRoot("1", build), frame);
		click(ui, 50, 70);
		wrapped = true;
		try {
			ui.submit(new KeyedRoot("2", build), frame);
		} catch (error:Exception) {
			return Expect.fail('moved under a column, the $what threw: ${error.message}');
		}
		if (selected() != expected) return Expect.fail('moved, the $what shows ${selected()}, not $expected');
		twice = true;
		var message = "";
		try {
			ui.submit(new KeyedRoot("3", build), frame);
		} catch (error:Exception) {
			message = error.message;
		}
		if (!message.contains('serves one mounted $what at a time'))
			Expect.fail('two ${what}s shown with one controller were not refused: "$message"');
	}

	public static function listControllerFollowsTheMove():Void {
		var ui = new UiContext(LayoutSession.create()), controller = new ListController(), model = new TwentyRows();
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(200)};
		controllerFollowsTheMove(ui, () -> new ListView(model, viewport, null, 200, -1, listController: controller),
			() -> '${selectedItem(ui)}', "3", "list");
	}

	public static function treeControllerFollowsTheMove():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts), controller = new TreeController(), model = new TenRoots();
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(200)};
		controllerFollowsTheMove(ui, () -> new TreeView(model, viewport, treeController: controller),
			() -> selectedTreeItem(ui), "item-3", "tree");
	}

	public static function treeSelectionLivesWithItsMount():Void treeSelection(false);

	public static function callerControllerKeepsTheTreeSelection():Void treeSelection(true);

	public static function listSelectionLivesWithItsMount():Void listSelection(false);

	public static function callerControllerKeepsTheListSelection():Void listSelection(true);

	public static function updateWritesOnlyItsState():Void {
		CounterLog.reset();
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 100);
		var view:View = new Meddler(1);
		function build():View return view;
		ui.submit(new KeyedRoot("a", build), frame);
		view = new Meddler(2);
		var message = "";
		try {
			ui.submit(new KeyedRoot("b", build), frame);
		} catch (error:Exception) {
			message = error.message;
		}
		if (!message.contains("Cannot write Observable field"))
			Expect.fail('updateState wrote an object other than its state: "${message}"');
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function stateLivesWithTheMount():Void
	StatefulMain.stateLivesWithTheMount();

@:test function keptChildKeepsItsState():Void
	StatefulMain.keptChildKeepsItsState();

@:test function keptTabPagesKeepTheirState():Void
	StatefulMain.keptTabPagesKeepTheirState();

@:test function splitAdoptsOnlyANewExtent():Void
	StatefulMain.splitAdoptsOnlyANewExtent();

@:test function listScrollLivesWithItsMount():Void
	StatefulMain.listScrollLivesWithItsMount();

@:test function tableAdoptsOnlyANewSortAndSelection():Void
	StatefulMain.tableAdoptsOnlyANewSortAndSelection();

@:test function paletteOpensAgainFresh():Void
	StatefulMain.paletteOpensAgainFresh();

@:test function structuredDraftsEndWithTheirMount():Void
	StatefulMain.structuredDraftsEndWithTheirMount();

@:test function tooltipMountsHidden():Void
	StatefulMain.tooltipMountsHidden();

@:test function selectMountsClosed():Void
	StatefulMain.selectMountsClosed();

@:test function comboBoxMountsClosed():Void
	StatefulMain.comboBoxMountsClosed();

@:test function treeSelectionLivesWithItsMount():Void
	StatefulMain.treeSelectionLivesWithItsMount();

@:test function callerControllerKeepsTheTreeSelection():Void
	StatefulMain.callerControllerKeepsTheTreeSelection();

@:test function listSelectionLivesWithItsMount():Void
	StatefulMain.listSelectionLivesWithItsMount();

@:test function callerControllerKeepsTheListSelection():Void
	StatefulMain.callerControllerKeepsTheListSelection();

@:test function listControllerFollowsTheMove():Void
	StatefulMain.listControllerFollowsTheMove();

@:test function treeControllerFollowsTheMove():Void
	StatefulMain.treeControllerFollowsTheMove();

@:test function updateWritesOnlyItsState():Void
	StatefulMain.updateWritesOnlyItsState();
#end
