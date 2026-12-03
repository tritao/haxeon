import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** An unobserved idle frame allocates nothing; observed metrics stay independent snapshots. */
@:test function idleFrameAllocatesNothing():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 80);
	ui.verifyRetentionEvery = 1;
	var source = new Signal<String>("one");
	function build():View return new Text(source.value);
	// Built once, as an application keeps its root: an idle submit allocates nothing.
	var root:View = new KeyedRoot("test", build);
	ui.submit(root, frame);
	var first = ui.frameMetrics;
	if (first == null) return Expect.fail("the first frame has no metrics");
	var firstNumber = first.frameNumber;
	ui.submit(root, frame);
	Allocations.expectNone("idle-submit", () -> ui.submit(root, frame));
	var idleRoot = ui.root;
	Expect.that(idleRoot != null && idleRoot.layout.text == "one", "the idle frame lost its root's text");
	var idle = ui.frameMetrics;
	Expect.that(idle != null && idle.reusedSubmission && !idle.nativeLayoutSubmitted && idle.nativeLayoutReused
		&& idle.frameNumber == firstNumber + 2 && idle.nodeCount == first.nodeCount
		&& first.frameNumber == firstNumber, "an idle frame's metrics do not say it reused the submission");
	source.value = "two";
	var changed = ui.submit(root, frame);
	var current = ui.frameMetrics;
	Expect.that(changed.layout.text == "two" && current != null && !current.reusedSubmission
		&& first.frameNumber == firstNumber, "a changed frame reused the submission, or changed an earlier snapshot");
	ui.dispose();
	fonts.dispose();
}
#end
