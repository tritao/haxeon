import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.controls.BinaryControl;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.SplitView;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
/**
 * Describes `make(generation)` three times, from a host that runs again each time with new closures for its callbacks:
 * the component of kind `kind` must keep its body. Then the first part of it that takes focus gets `key`, which must
 * reach the newest description's callback, as `seen` reports the generation it reached. Null when all of that holds.
 */
function keptWithNewCallbacks(make:Int->View, kind:StyleType, key:UiKey, seen:Void->Int):Null<String> {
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
	var frame = new LayoutFrame(400, 200);
	var root = ui.submit(host, frame);
	inline function rebuilt():Int return ui.buildContext.rebuiltByComponent.get(kind.name) ?? 0;
	var before = rebuilt(), firstRuns = hostRuns;
	generation.value = 1;
	ui.submit(host, frame);
	generation.value = 2;
	ui.submit(host, frame);
	var failure:Null<String> = null;
	var focused = false;
	root.walk(node -> if (!focused) focused = ui.focusWidget(node.id));
	if (hostRuns <= firstRuns) failure = 'the host did not run again';
	else if (rebuilt() != before) failure = 'the ${kind.name} was built again ${rebuilt() - before} times';
	else if (!focused) failure = 'no part of the ${kind.name} took focus';
	else {
		ui.key(UiEventKind.KeyDown, key);
		if (seen() != 2) failure = 'the key reached generation ${seen()}\'s callback, not the newest';
	}
	ui.dispose();
	return failure;
}

/** A checkbox described again with a new onChange keeps its body and calls the newest one. */
@:test function checkboxKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Checkbox("Wrap", false, _ -> seen = generation),
		BinaryControl.Kind, UiKey.Space, () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A radio button described again with a new onSelect keeps its body and calls the newest one. */
@:test function radioKeptWithNewCallbacks():Void {
	var seen = -1;
	var failure = keptWithNewCallbacks(generation -> new Radio("Small", "small", onSelect: _ -> seen = generation),
		Radio.Kind, UiKey.Space, () -> seen);
	if (failure != null) Expect.fail(failure);
}

/** A split view described again with a new onResize keeps its body and calls the newest one. */
@:test function splitViewKeptWithNewCallbacks():Void {
	var seen = -1;
	var pane = new Spacer(LayoutAxis.grow(), LayoutAxis.grow());
	var failure = keptWithNewCallbacks(generation -> new SplitView(pane, pane, extent: 200.0,
		onResize: _ -> seen = generation), SplitView.Kind, UiKey.End, () -> seen);
	if (failure != null) Expect.fail(failure);
}
#end
