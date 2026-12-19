import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Spacer;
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
#end
