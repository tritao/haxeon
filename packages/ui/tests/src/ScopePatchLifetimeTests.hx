import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.UiContext;
import haxeon.ui.widgets.controls.Button;
import std.reactive.Signal;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** Replacing child descriptions through independent native updates must retire their ownership records. */
@:test function scopePatchLifetime():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	var session = LayoutSession.create(), ui = new UiContext(session, fonts);
	ui.verifyRetentionEvery = 1;
	var value = new Signal<Int>(0);
	var view = new TrackedScope("outer", () -> new Button('${value.value}', null, null, "button"));
	var build = () -> view;
	var frame = new LayoutFrame(200, 80);
	ui.submit(new KeyedRoot("stable", build), frame);
	var baseline = ui.buildContext.stateStore.diagnosticCounts().resources;
	for (i in 1...540) {
		value.value = i;
		ui.submit(new KeyedRoot("stable", build), frame);
		if (ui.buildContext.stateStore.diagnosticCounts().resources
			!= baseline) throw new Exception("Native patch updates retained obsolete component owners");
	}
	ui.dispose();
	session.dispose();
	fonts.dispose();
}
#end
