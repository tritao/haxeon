import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
/**
 * A scroll view described again alike, with a new closure for its callback, keeps its body, and a wheel over it calls the
 * newest description's callback.
 */
@:test function scrollViewDescribedAlikeKeepsItsBody():Void {
	var ui = new UiContext();
	var controller = new ScrollController();
	var generation = new Signal<Int>(0);
	var hostRuns = 0, seen = -1;
	var host = new TrackedScope("host", () -> {
		var current = generation.value;
		hostRuns++;
		return new ScrollView(new Column([new Keyed("filler",
			new Spacer(LayoutAxis.fixed(100), LayoutAxis.fixed(400)))]),
			new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(50)}, controller:,
			onScroll: _ -> seen = current);
	});
	var frame = new LayoutFrame(100, 50);
	ui.submit(host, frame);
	inline function rebuilt():Int return ui.buildContext.rebuiltByComponent.get(ScrollView.Kind.name) ?? 0;
	var before = rebuilt(), firstRuns = hostRuns;
	generation.value = 1;
	ui.submit(host, frame);
	generation.value = 2;
	ui.submit(host, frame);
	if (hostRuns <= firstRuns) return Expect.fail('the host did not run again');
	if (rebuilt() != before) return Expect.fail('the scroll view was built again ${rebuilt() - before} times');
	ui.scroll(4, 4, 0, 30);
	if (seen != 2) return Expect.fail('the wheel called generation $seen\'s callback, not the newest');
	if (controller.offsetY != 30) return Expect.fail('the wheel scrolled to ${controller.offsetY}, not 30');
	ui.dispose();
}

@:test function scrollViewContainScrollStopsBoundaryChaining():Void {
	var ui = new UiContext();
	var outer = new ScrollController();
	var inner = new ScrollController();
	var innerView = new ScrollView(new Column([new Keyed("inner-filler",
		new Spacer(LayoutAxis.fixed(100), LayoutAxis.fixed(120)))]),
		new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(60)},
		controller: inner,
		containScroll: true);
	var tree = new ScrollView(new Column([
		new Keyed("inner", innerView),
		new Keyed("outer-filler", new Spacer(LayoutAxis.fixed(100), LayoutAxis.fixed(400)))
	]),
		new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(120)},
		controller: outer);
	ui.submit(tree, new LayoutFrame(100, 120));
	// Scroll inner to its bottom (max = 60), then scroll further past the boundary.
	ui.scroll(20, 20, 0, 100);
	ui.scroll(20, 20, 0, 100);
	if (inner.offsetY != 60) return Expect.fail('inner scrolled to ${inner.offsetY}, expected 60');
	if (outer.offsetY != 0) return Expect.fail('containScroll leaked to outer scroll view (offsetY=${outer.offsetY})');
	ui.dispose();
}

@:test function popupTrapsScrollAtInnerBoundary():Void {
	var ui = new UiContext();
	var outer = new ScrollController();
	var inner = new ScrollController();
	var basePage =
		new ScrollView(new Column([new Keyed("page-filler", new Spacer(LayoutAxis.fixed(300), LayoutAxis.fixed(600)))]),
		new LayoutStyle {width = LayoutAxis.fixed(300), height = LayoutAxis.fixed(200)},
		controller: outer);
	var popupList = new ScrollView(new Column([new Keyed("popup-filler",
		new Spacer(LayoutAxis.fixed(180), LayoutAxis.fixed(120)))]),
		new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(60)},
		controller: inner);
	var popup = new Popup(popupList, 20, 20,
		new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(60)},
		() -> {});
	var tree = new Stack([new StackChild("page", basePage), new StackChild("popup", popup)],
		new LayoutStyle {width = LayoutAxis.fixed(300), height = LayoutAxis.fixed(200)});
	ui.submit(tree, new LayoutFrame(300, 200));
	// Scroll inside the popup list to its bottom (max = 60), then keep scrolling past the boundary.
	ui.scroll(50, 50, 0, 100);
	ui.scroll(50, 50, 0, 100);
	if (inner.offsetY != 60) return Expect.fail('popup inner scrolled to ${inner.offsetY}, expected 60');
	if (outer.offsetY != 0)
		return Expect.fail('popup scroll leaked to base page underneath (offsetY=${outer.offsetY})');
	ui.dispose();
}
#end
