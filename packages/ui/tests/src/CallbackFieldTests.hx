import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.controls.BinaryControl;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.controls.RadioGroup;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.navigation.BottomBar;
import haxeon.ui.widgets.navigation.BottomSheet;
import haxeon.ui.widgets.navigation.Chip;
import haxeon.ui.widgets.navigation.ChoiceList;
import haxeon.ui.widgets.navigation.Snackbar;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.text.TextField;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
/**
 * Describes `make(generation)` three times, from a host that runs again each time with new closures for its callbacks:
 * the component of kind `kind` must keep its body. Then `act` uses it, which must reach the newest description's
 * callback, as `seen` reports the generation it reached. Null when all of that holds, else what failed.
 */
function keptWithNewCallbacks(make:Int->View, kind:StyleType, act:(UiContext, RenderNode) -> Null<String>,
		seen:Void->Int):Null<String> {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	var generation = new Signal<Int>(0);
	var hostRuns = 0;
	var host = new TrackedScope("host", () -> {
		var current = generation.value;
		hostRuns++;
		return make(current);
	});
	var frame = new LayoutFrame(400, 300);
	var root = ui.submit(host, frame);
	inline function rebuilt():Int return ui.buildContext.rebuiltByComponent.get(kind.name) ?? 0;
	var before = rebuilt(), firstRuns = hostRuns;
	generation.value = 1;
	ui.submit(host, frame);
	generation.value = 2;
	ui.submit(host, frame);
	var failure:Null<String> = if (hostRuns <= firstRuns) 'the host did not run again' else if (rebuilt() != before)
		'the ${kind.name} was built again ${rebuilt() - before} times' else act(ui, root);
	if (failure == null
		&& seen() != 2) failure = 'the ${kind.name} called generation ${seen()}\'s callback, not the newest';
	ui.dispose();
	return failure;
}

/** Focuses the first part of the tree that takes focus and presses `key` there. */
function pressKey(key:UiKey):(UiContext, RenderNode) -> Null<String> {
	return (ui, root) -> {
		var focused = false;
		root.walk(node -> if (!focused) focused = ui.focusWidget(node.id));
		if (!focused) return 'nothing took focus';
		ui.key(UiEventKind.KeyDown, key);
		return null;
	};
}

/** Focuses the first part of the tree that takes focus and types `text` there. */
function typeText(text:String):(UiContext, RenderNode) -> Null<String> {
	return (ui, root) -> {
		var focused = false;
		root.walk(node -> if (!focused) focused = ui.focusWidget(node.id));
		if (!focused) return 'nothing took focus';
		ui.text(UiEventKind.TextInput, text);
		return null;
	};
}

/** Sends `action` with `value` to the first node that accepts it, as assistive technology would. */
function request(action:AccessibilityRequestAction, value:Null<String>,
		?label:String):(UiContext, RenderNode) -> Null<String> {
			return (ui, root) -> {
				var handled = false;
				root.walk(node -> {
					var semantics = node.semantics;
					if (!handled && semantics != null && (label == null || semantics.label == label))
						handled = ui.accessibilityAction(node.id.value, action, value, 0, 0, 0);
				});
				return handled ? null : 'no node took the request';
			};
		}

/** A checkbox described again with a new onChange keeps its body and calls the newest one. */
@:test function checkboxKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Checkbox("Wrap", false, _ -> seen = generation),
		BinaryControl.Kind, pressKey(UiKey.Space), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A radio button described again with a new onSelect keeps its body and calls the newest one. */
@:test function radioKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Radio("Small", "small", onSelect: _ -> seen = generation),
		Radio.Kind, pressKey(UiKey.Space), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A split view described again with a new onResize keeps its body and calls the newest one. */
@:test function splitViewKeptWithNewCallbacks():Void {
	var seen = -1;
	var pane = new Spacer(LayoutAxis.grow(), LayoutAxis.grow());
	var failure = keptWithNewCallbacks(generation -> new SplitView(pane, pane, extent: 200.0,
		onResize: _ -> seen = generation), SplitView.Kind, pressKey(UiKey.End), () -> seen);
	if (failure != null) Expect.fail(failure);
}
/** A slider described again with a new onChange keeps its body and calls the newest one. */
@:test function sliderKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Slider("Volume", 0.5, onChange: _ -> seen = generation),
		Slider.Kind, pressKey(UiKey.Right), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A radio group described again with a new onChange keeps its body and calls the newest one. */
@:test function radioGroupKeptWithNewCallbacks():Void {
	var seen = -1;
	var options = [new RadioOption("s", "Small", "small"), new RadioOption("l", "Large", "large")];
	var failure = keptWithNewCallbacks(generation -> new RadioGroup(options, "small", _ -> seen = generation),
		RadioGroup.Kind, pressKey(UiKey.Down), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A select described again with a new onChange keeps its body and calls the newest one. */
@:test function selectKeptWithNewCallbacks():Void {
	var seen = -1;
	var options = [new SelectOption("s", "Small", "small"), new SelectOption("l", "Large", "large")];
	var failure = keptWithNewCallbacks(generation -> new Select(options, "small", _ -> seen = generation),
		Select.Kind, request(AccessibilityRequestAction.SetValue, "l"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A combo box described again with a new onQueryChange keeps its body and calls the newest one. */
@:test function comboBoxKeptWithNewCallbacks():Void {
	var seen = -1;
	var options = [new SelectOption("s", "Small", "small"), new SelectOption("l", "Large", "large")];
	var failure = keptWithNewCallbacks(generation -> new ComboBox(options, "small",
		onQueryChange: _ -> seen = generation), ComboBox.Kind, typeText("L"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A choice list described again with a new onChange keeps its body and calls the newest one. */
@:test function choiceListKeptWithNewCallbacks():Void {
	var seen = -1;
	var items = [new ChoiceItem(id: "s", label: "Small"), new ChoiceItem(id: "l", label: "Large")];
	var failure = keptWithNewCallbacks(generation -> new ChoiceList(items, ["s"], false, _ -> seen = generation),
		ChoiceList.Kind, request(AccessibilityRequestAction.Activate, null, "Large"), () -> seen);
	if (failure != null) Expect.fail(failure);
}
/** A text field described again with a new onChange keeps its body and calls the newest one. */
@:test function textFieldKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new TextField("", _ -> seen = generation), TextField.Kind,
		typeText("x"), () -> seen);
	if (failure != null) Expect.fail(failure);
}
/** An icon button described again with a new onClick keeps its body and calls the newest one. */
@:test function iconButtonKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new IconButton(IconName.Search, "Search",
		onClick: () -> seen = generation), IconButton.Kind,
		request(AccessibilityRequestAction.Activate, null, "Search"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A chip described again with a new onClick keeps its body and calls the newest one. */
@:test function chipKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Chip("Tag", () -> seen = generation), Chip.Kind,
		request(AccessibilityRequestAction.Activate, null, "Tag"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A chip described again with a new clear callback keeps its body and calls the newest one. */
@:test function chipClearKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Chip("Tag", () -> {},
		trailing: Clear(Handler(() -> seen = generation))), Chip.Kind,
		request(AccessibilityRequestAction.Activate, null, "Clear Tag"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A snackbar described again with a new onAction keeps its body and calls the newest one. */
@:test function snackbarKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Snackbar("Saved", "Undo", () -> seen = generation),
		Snackbar.Kind, request(AccessibilityRequestAction.Activate, null, "Undo"), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A bottom bar described again with new items and a new onSelect keeps its body and calls the newest one. */
@:test function bottomBarKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new BottomBar([
		new BottomBarItem(id: "home", icon: IconName.Search, label: "Home")
	], "home", _ -> seen = generation), BottomBar.Kind, request(AccessibilityRequestAction.Activate, null, "Home"),
		() -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A menu described again with new items and callbacks keeps its body and calls the newest item's. */
@:test function menuKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Menu([new MenuItem("open", "Open", () -> seen = generation)],
		onDismiss: () -> {}), Menu.Kind, (ui, root) -> {
			var failure = pressKey(UiKey.Down)(ui, root);
			if (failure == null) ui.key(UiEventKind.KeyDown, UiKey.Enter);
			return failure;
		}, () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A bottom sheet described again over the same content keeps its body and dismisses through the newest callback. */
@:test function bottomSheetKeptWithNewCallbacks():Void {
	var seen = -1;
	var content = new Spacer(LayoutAxis.grow(), LayoutAxis.fixed(40.0));
	var failure = keptWithNewCallbacks(generation -> new BottomSheet("Sheet", content, () -> seen = generation),
		BottomSheet.Kind, pressKey(UiKey.Escape), () -> seen);
	if (failure != null) Expect.fail(failure);
}
/** A virtual grid described again with a new onCellActivate keeps its body and its cells call the newest one. */
@:test function virtualGridKeptWithNewCallbacks():Void {
	var seen = -1;
	var cell = (row:Int, column:Int) -> (new Spacer(LayoutAxis.fixed(40.0), LayoutAxis.fixed(20.0)):View);
	var failure = keptWithNewCallbacks(generation -> new VirtualGrid(4, 3, 20.0, 40.0, cell,
		onCellActivate: (_, _) -> seen = generation), VirtualGrid.Kind,
		request(AccessibilityRequestAction.Activate, null), () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** Five items twenty pixels tall. */
private class FiveRows implements ListViewModel {
	public function new() {}

	public function count():Int return 5;

	public function keyAt(index:Int):String return 'row-$index';

	public function estimatedExtent():Float return 20;

	public function extentIsUniform():Bool return true;

	public function extentAt(index:Int):Float return 20;

	public function totalExtent():Null<Float> return 100;

	public function buildItem(index:Int):View return new Spacer(LayoutAxis.grow(), LayoutAxis.fixed(20.0));
}

/** A list view described again with a new onItemActivated keeps its body and activates through the newest one. */
@:test function listViewKeptWithNewCallbacks():Void {
	var seen = -1;
	var model = new FiveRows();
	var failure = keptWithNewCallbacks(generation -> new ListView(model, viewportHeight: 100.0,
		onItemActivated: _ -> seen = generation), ListView.Kind, request(AccessibilityRequestAction.Activate, null),
		() -> seen);
	if (failure != null) Expect.fail(failure);
}

#end
