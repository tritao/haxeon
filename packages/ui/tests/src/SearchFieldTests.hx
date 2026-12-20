import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.controls.SearchField;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
/**
 * A search field described again alike, with new closures for its callbacks, keeps its body, and typing in it or pressing
 * Enter calls the newest description's callbacks.
 */
@:test function searchFieldDescribedAlikeKeepsItsBody():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	var generation = new Signal<Int>(0);
	var hostRuns = 0, changedBy = -1, submittedBy = -1;
	var host = new TrackedScope("host", () -> {
		var current = generation.value;
		hostRuns++;
		return new SearchField("", _ -> changedBy = current, onSubmit: _ -> submittedBy = current);
	});
	var frame = new LayoutFrame(240, 40);
	var root = ui.submit(host, frame);
	inline function rebuilt():Int return ui.buildContext.rebuiltByComponent.get(SearchField.Kind.name) ?? 0;
	var before = rebuilt(), firstRuns = hostRuns;
	generation.value = 1;
	ui.submit(host, frame);
	generation.value = 2;
	ui.submit(host, frame);
	if (hostRuns <= firstRuns) return Expect.fail('the host did not run again');
	if (rebuilt() != before) return Expect.fail('the search field was built again ${rebuilt() - before} times');
	var focused = false;
	root.walk(node -> if (!focused) focused = ui.focusWidget(node.id));
	if (!focused) return Expect.fail('no part of the search field took focus');
	ui.text(UiEventKind.TextInput, "q");
	if (changedBy != 2) return Expect.fail('typing called generation $changedBy\'s onChange, not the newest');
	ui.key(UiEventKind.KeyDown, UiKey.Enter);
	if (submittedBy != 2) return Expect.fail('Enter called generation $submittedBy\'s onSubmit, not the newest');
	ui.dispose();
}
#end
