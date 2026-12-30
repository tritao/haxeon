import haxeon.platform.app.Runtime;
import haxeon.ui.*;
import haxeon.ui.core.*;
import haxeon.ui.host.*;
import haxeon.ui.theme.*;
import haxeon.ui.widgets.*;
import haxeon.ui.widgets.controls.*;
import haxeon.ui.widgets.layout.*;
import haxeon.ui.widgets.text.*;
import std.reactive.Signal;
import std.test.Expect;

// The context takes a NativeKit runtime's event pump; a Wasm test run has no native libraries.
#if !wasm
/** A view function is kept until the observed state it read changes, then built again. */
@:test function viewApplicationRebuildsOnObservedState():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var host = UiHostContext.detached(fonts, runtime.events);
	var count = Signal(0);
	var builds = 0;
	var app = ViewApplication(host, ui -> {
		builds++;
		return Column([
			Keyed("value", Text('You clicked ${count.value} times')),
			Keyed("add", Button("Add one", null, () -> count.value = count.value + 1))
		]);
	}, Theme.light());
	defer app.dispose();
	var frame = LayoutFrame(320, 200);
	app.submit(frame);
	app.submit(frame);
	Expect.equal(builds, 1);
	count.value = 1;
	app.submit(frame);
	Expect.equal(builds, 2);
}
#end
