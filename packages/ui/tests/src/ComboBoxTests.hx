import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.AccessibilityAudit;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.Select;
import std.reactive.Signal;
import std.test.Expect;

class ComboBoxTests {
	static function check(value:Bool, message:String):Void {
		if (!value) throw message;
	}
	public static function checkComboBoxes():Void {
		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		// A retained layout can resolve more than once; a deferred history clear must run only once.
		var historyProbe = new haxeon.ui.widgets.text.TextEditorState(fonts, "");
		historyProbe.insert("old");
		check(historyProbe.syncExternal("external", true), "External text did not synchronize");
		historyProbe.finishBuildSynchronization();
		historyProbe.insert("new");
		historyProbe.finishBuildSynchronization();
		check(historyProbe.undo() && historyProbe.text == "external", "A repeated resolve cleared new editing history");
		historyProbe.insert("ab");
		var beforeSelection = historyProbe.text;
		std.reactive.ReactiveRuntime.withTracking(new haxeon.ui.core.Dependencies(), () -> {
			historyProbe.setAnchoredSelection(new haxeon.ui.widgets.text.TextEditorState.TextSelection(0, 0), true);
			return 0;
		});
		check(historyProbe.selectionFocus == 0 && historyProbe.text == beforeSelection,
			"A tracked external selection must update the local caret without writing history");
		historyProbe.finishBuildSynchronization();
		historyProbe.insert("x");
		check(historyProbe.undo() && historyProbe.text == beforeSelection,
			"Deferred selection synchronization must keep subsequent typing in a separate undo group");
		historyProbe.dispose();
		var ui = new UiContext(null, fonts);
		ui.diagnose(Verified.everyFrame());
		var changes = 0;
		// The caller controls the value, enabling and box: it keeps what the combo box reports and describes it with them.
		var comboValue = "one", comboEnabled = true, comboStyle:Null<LayoutStyle> = null;
		function combo():ComboBox<String>
			return new ComboBox<String>([
				new SelectOption("one", "One", "one"),
				new SelectOption("two", "Two", "two"),
				new SelectOption("blocked", "Blocked", "blocked", false)
			], comboValue, next -> {
				changes++;
				comboValue = next;
			}, comboStyle, enabled: comboEnabled);
		var root = ui.submit(combo(), new LayoutFrame(400, 280));
		function build():Void {
			root = ui.submit(combo(), new LayoutFrame(400, 280));
		}
		function input():RenderNode return root.children[0];
		// The toggle is the field's trailing accessory: found by what it is, not where it sits.
		function arrow():RenderNode {
			function find(node:RenderNode):Null<RenderNode> {
				var semantics = node.semantics;
				if (semantics != null && (semantics.label == "Show options" || semantics.label == "Hide options"))
					return node;
				for (child in node.children) {
					var found = find(child);
					if (found != null) return found;
				}
				return null;
			}
			var found = find(input());
			if (found == null) throw new Exception("The combo box has no toggle");
			return found;
		}
		// Inside the field's border, against its right side, and as tall as its content.
		function arrowInside(bounds:Rect, toggle:Rect):Bool
			return toggle.x + toggle.width <= bounds.x + bounds.width
				&& bounds.x + bounds.width - toggle.x - toggle.width <= 8.0
				&& toggle.y >= bounds.y && toggle.y + toggle.height <= bounds.y + bounds.height;
		function open():Bool return root.children.length == 2;
		function click(node:RenderNode):Void {
			var b = node.globalBounds();
			ui.pointerDown(b.x + b.width / 2, b.y + b.height / 2, 0);
			ui.pointerUp(b.x + b.width / 2, b.y + b.height / 2, 0);
			build();
		}
		build();
		var bounds = input().globalBounds(), toggleBounds = arrow().globalBounds();
		check(arrowInside(bounds, toggleBounds), "Arrow is not inside the field against its right side");
		var arrowSemantics:Semantics = cast arrow().semantics;
		check(AccessibilityAudit.isValid(root), "Invalid ComboBox accessibility tree");
		check(arrowSemantics.role == AccessibilityRole.Button && arrowSemantics.label == "Show options",
			"Arrow is not an accessible button");
		ui.focusWidget(input().id);
		ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
		build();
		var before:Semantics = cast input().semantics;
		for (_ in 0...3) {
			click(arrow());
			check(open(), "Arrow failed to open");
			var expanded:Semantics = cast arrow().semantics;
			check(expanded.label == "Hide options" && expanded.states.contains(AccessibilityState.Expanded),
				"Arrow did not expose expanded state");
			click(arrow());
			check(!open(), "Arrow failed to close or reopened through the editor");
			var after:Semantics = cast input().semantics;
			check(after.selectionStart == before.selectionStart && after.selectionEnd == before.selectionEnd
				&& input().accessibleValue() == "One",
				"Arrow edited the query or selection");
			var focused = ui.focus.focusedId;
			check(focused != null && focused.equals(input().id), "Closing did not restore editor focus");
		}
		check(ui.accessibilityAction(arrow().id.value, AccessibilityRequestAction.Expand, null, -1, -1, 1),
			"Accessible expand failed");
		build();
		check(open() && AccessibilityAudit.isValid(root), "Accessible expand did not open a valid tree: "
			+ [for (issue in AccessibilityAudit.inspect(root)) issue.code + "@" + issue.nodeId].join(", "));
		check(ui.accessibilityAction(arrow().id.value, AccessibilityRequestAction.Collapse, null, -1, -1, 1),
			"Accessible collapse failed");
		build();
		check(!open(), "Accessible collapse reopened the popup");
		// The default box, narrower.
		comboStyle = new LayoutStyle();
		comboStyle.width = LayoutAxis.fixed(160);
		comboStyle.height = LayoutAxis.fixed(40.0);
		comboStyle.clipHorizontal = true;
		build();
		bounds = input().globalBounds();
		toggleBounds = arrow().globalBounds();
		check(arrowInside(bounds, toggleBounds), "Resize displaced the arrow");
		// Keyboard activation goes through the button, not the editor's submit handler.
		ui.focusWidget(arrow().id);
		ui.key(UiEventKind.KeyDown, UiKey.Enter);
		build();
		check(open() && changes == 0, "Keyboard arrow activation selected an option");
		ui.key(UiEventKind.KeyDown, UiKey.Escape);
		build();
		check(!open(), "Escape failed");
		ui.focusWidget(arrow().id);
		ui.key(UiEventKind.KeyDown, UiKey.Space);
		build();
		check(open(), "Space did not activate the arrow");
		ui.pointerDown(350, 200, 0);
		ui.pointerUp(350, 200, 0);
		build();
		check(!open(), "Outside click failed to dismiss");
		click(input());
		check(open(), "Text click did not open options");
		ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
		ui.text(UiEventKind.TextInput, "Tw");
		build();
		var filtered = root.children[1].children[0].children[0].children[0].children;
		check(open() && filtered.length == 1, "Editing did not filter options");
		var option:Semantics = cast filtered[0].semantics;
		check(option.label == "Two", "Wrong filtered option");
		click(arrow());
		check(!open(), "Filtered list did not close");
		click(arrow());
		check(open(), "Filtered list did not reopen");
		check(input().accessibleValue() == "Tw", "Reopening replaced the edited query");
		ui.key(UiEventKind.KeyDown, UiKey.Enter);
		build();
		check(!open() && comboValue == "two" && changes == 1, "Enter did not select the filtered option exactly once");
		comboEnabled = false;
		build();
		click(arrow());
		check(!open() && !arrow().enabled && !arrow().focusable && changes == 1, "Disabled arrow activated");
		ui.dispose();
		fonts.dispose();
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
@:test function comboBoxes():Void
	ComboBoxTests.checkComboBoxes();

/** A combo box in a host that runs again when a value it reads changes, as an application's panel does. */
private class ComboBoxFixture {
	public final reported:Array<String> = [];

	/** The caller's value, and a read of the host that has nothing to do with it. */
	public final model = new Signal<String>("a");
	public final unrelated = new Signal<Int>(0);
	public var accepts = false;

	final fonts:FontCollection;
	final ui:UiContext;
	final host:View;

	public function new(listens:Bool = true) {
		fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		ui = new UiContext(null, fonts);
		ui.diagnose(Verified.everyFrame());
		var options = [
			new SelectOption("a", "Apple", "a"),
			new SelectOption("b", "Banana", "b"),
			new SelectOption("c", "Cherry", "c")
		];
		var onChange:Null<(String) -> Void> = listens ? next -> {
			reported.push(next);
			if (accepts) model.value = next;
		} : null;
		host = new TrackedScope("host", () -> {
			var _ = unrelated.value;
			return new ComboBox<String>(options, model.value, onChange);
		});
		submit();
	}

	public function submit():Void {
		_ = ui.submit(host, new LayoutFrame(300, 300));
	}

	public function dispose():Void {
		ui.dispose();
		fonts.dispose();
	}

	function findAll(matches:(Semantics) -> Bool):Array<RenderNode> {
		var root = ui.root, found:Array<RenderNode> = [];
		if (root == null) throw new Exception("Nothing is mounted");
		root.walk(node -> {
			var semantics = node.semantics;
			if (semantics != null && matches(semantics)) found.push(node);
		});
		return found;
	}

	function find(matches:(Semantics) -> Bool):RenderNode {
		var found = findAll(matches);
		if (found.length == 0) throw new Exception("No such control");
		return found[0];
	}

	function field():RenderNode
		return find(semantics -> semantics.role == AccessibilityRole.ComboBox);

	function rows():Array<RenderNode>
		return findAll(semantics -> semantics.role == AccessibilityRole.ListItem);

	function click(node:RenderNode):Void {
		var bounds = node.globalBounds();
		ui.pointerDown(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
		ui.pointerUp(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
	}

	/** Opens the list, which offers every option, and clicks the one labelled `label`, without submitting the result. */
	public function pick(label:String):Void {
		click(field());
		submit();
		submit();
		Expect.equal(rows().length, 3);
		click(find(semantics -> semantics.role == AccessibilityRole.ListItem && semantics.label == label));
	}

	/** Replaces the field's text with `query` and submits, leaving the list open on what matches. */
	public function type(query:String):Void {
		ui.focusWidget(field().id);
		ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
		ui.text(UiEventKind.TextInput, query);
		submit();
		submit();
	}

	/** Picks the active option with the keyboard, without submitting the result. */
	public function enter():Void
		ui.key(UiEventKind.KeyDown, UiKey.Enter);

	/** Picks the option of `key` with the list closed, as assistive technology does. */
	public function setValue(key:String):Void {
		if (!ui.accessibilityAction(field().id.value, AccessibilityRequestAction.SetValue, key, 0, 0, 0))
			Expect.fail('the combo box did not take the value $key');
	}

	/** Checks the field's text, with the list closed. */
	public function shows(label:String):Void {
		Expect.equal(field().accessibleValue() ?? "none", label);
		Expect.equal(rows().length, 0);
	}
}

/** A refused pick shows the caller's value, whether or not the caller is built again, and can be tried again. */
@:test function comboBoxShowsTheCallersValueAfterARefusedPick():Void {
	var fixture = new ComboBoxFixture();
	defer fixture.dispose();
	fixture.shows("Apple");
	fixture.pick("Banana");
	Expect.equal(fixture.reported.join(","), "b");
	// Only the combo box runs again: the refusal changed nothing the host reads.
	fixture.submit();
	fixture.shows("Apple");
	fixture.unrelated.value++;
	fixture.submit();
	fixture.shows("Apple");
	fixture.pick("Banana");
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,b");
	fixture.shows("Apple");
	fixture.setValue("c");
	fixture.unrelated.value++;
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,b,c");
	fixture.shows("Apple");
}

/** A refused pick of a filtered option drops the query typed to find it, so the list offers every option again. */
@:test function comboBoxDropsTheQueryOfARefusedPick():Void {
	var fixture = new ComboBoxFixture();
	defer fixture.dispose();
	fixture.type("Ban");
	fixture.enter();
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b");
	fixture.shows("Apple");
	fixture.pick("Cherry");
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,c");
	fixture.shows("Apple");
}

/** An accepted pick shows, a later refusal goes back to it, and a value the caller sets itself shows too. */
@:test function comboBoxShowsAcceptedPicks():Void {
	var fixture = new ComboBoxFixture();
	defer fixture.dispose();
	fixture.accepts = true;
	fixture.pick("Banana");
	fixture.submit();
	fixture.shows("Banana");
	fixture.accepts = false;
	fixture.pick("Cherry");
	fixture.submit();
	fixture.shows("Banana");
	fixture.model.value = "c";
	fixture.submit();
	fixture.shows("Cherry");
	Expect.equal(fixture.reported.join(","), "b,c");
}

/** Going back to the shown value before the caller's first change is built is reported, so the caller ends with it. */
@:test function comboBoxReportsAPickBackBeforeTheNextBuild():Void {
	var fixture = new ComboBoxFixture();
	defer fixture.dispose();
	fixture.accepts = true;
	fixture.setValue("b");
	fixture.setValue("a");
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,a");
	fixture.shows("Apple");
}

/** Without an `onChange` the combo box keeps the user's choice, until the caller gives a different value. */
@:test function comboBoxWithoutOnChangeKeepsItsChoice():Void {
	var fixture = new ComboBoxFixture(false);
	defer fixture.dispose();
	fixture.pick("Banana");
	fixture.submit();
	fixture.shows("Banana");
	fixture.unrelated.value++;
	fixture.submit();
	fixture.shows("Banana");
	fixture.model.value = "c";
	fixture.submit();
	fixture.shows("Cherry");
}
#end
