import haxeon.canvas.Canvas;
import haxeon.canvas.Canvas.CompositeMode;
import haxeon.canvas.Color;
import haxeon.canvas.DisplayList;
import haxeon.canvas.EffectChain;
import haxeon.canvas.FontCollection;
import haxeon.canvas.FontCollection.FontFamily;
import haxeon.canvas.Image;
import haxeon.canvas.Image.ImageFormat;
import haxeon.canvas.Mask;
import haxeon.canvas.Paint.GradientStop;
import haxeon.canvas.Paint.LinearGradientPaint;
import haxeon.canvas.Paint.SolidPaint;
import haxeon.canvas.Path.PathBuilder;
import haxeon.canvas.Rect;
import haxeon.canvas.Renderer;
import haxeon.canvas.TextLayout;
import haxeon.canvas.TextStyle;
import haxeon.canvas.TextStyle.ParagraphStyle;
import haxeon.canvas.TextStyle.TextPaint;
import haxeon.canvas.TextStyle.TextPaintRun;
import haxeon.canvas.TextStyle.TextShapingRun;
import haxeon.canvas.VisualEffect.BlurEffect;
import std.bytes.Bytes;
import std.memory.Collector;

final TEST_FONT_PATH = "../../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data/IBMPlexSans-Regular.ttf";

@:test function pathAndPaintLifecycle():Void {
	var builder = new PathBuilder();
	builder.moveTo(0.0, 0.0).lineTo(100.0, 0.0).lineTo(100.0, 50.0).close();
	var path = builder.build();
	var solid = SolidPaint.create(Color.rgba(0.2, 0.5, 0.9, 1.0));
	var gradient = LinearGradientPaint.create(0.0, 0.0, 100.0, 0.0, [
		new GradientStop(0.0, Color.rgba(1.0, 0.0, 0.0, 1.0)),
		new GradientStop(1.0, Color.rgba(0.0, 0.0, 1.0, 1.0))
	]);
	if (path.isDisposed() || solid.isDisposed() || gradient.isDisposed())
		throw new Exception("Freshly created canvas resources reported disposed");
	path.dispose();
	solid.dispose();
	gradient.dispose();
	if (!path.isDisposed() || !solid.isDisposed() || !gradient.isDisposed())
		throw new Exception("Disposed canvas resources did not update isDisposed");
}

@:test function displayListRecordingAndClear():Void {
	var canvas = new Canvas();
	var list = DisplayList.create();
	var effects = EffectChain.of([new BlurEffect(4.0)]);
	var mask = Mask.roundedRect(8.0);
	canvas.save();
	canvas.beginLayer(0.9, CompositeMode.SourceOver, new Rect(0.0, 0.0, 120.0, 60.0), effects, mask);
	canvas.fillRect(new Rect(4.0, 4.0, 112.0, 52.0), Color.rgba(0.1, 0.2, 0.3, 1.0));
	canvas.endLayer();
	canvas.restore();
	list.update(canvas);
	var info = list.info();
	if (info.commandBytes <= 0 || info.commandCount <= 0)
		throw new Exception('Expected non-empty display list, got bytes=${info.commandBytes} commands=${info.commandCount}');
	list.clear();
	var cleared = list.info();
	if (cleared.commandBytes != 0 || cleared.commandCount != 0)
		throw new Exception('Expected empty display list after clear, got bytes=${cleared.commandBytes} commands=${cleared.commandCount}');
	list.dispose();
	canvas.releaseRetained();
}

@:test function fontCollectionAndTextLayout():Void {
	var fonts = FontCollection.create();
	fonts.add(TEST_FONT_PATH, FontFamily.Default);
	var style = new TextStyle(16.0, FontFamily.Default);
	var paragraph = new ParagraphStyle();
	var layout = TextLayout.create(fonts, "Hello NativeKit Canvas", 400.0, style, paragraph);
	var metrics = layout.measure();
	if (metrics.width <= 0.0 || metrics.height <= 0.0)
		throw new Exception('Expected positive text metrics, got ${metrics.width}x${metrics.height}');
	layout.dispose();
	fonts.dispose();
}

@:test function textLayoutFromShapingRuns():Void {
	var fonts = FontCollection.create();
	fonts.add(TEST_FONT_PATH, FontFamily.Default);
	var small = TextStyle(16.0, FontFamily.Default);
	var large = small.withFontSize(32.0);
	var paragraph = ParagraphStyle();
	var plain = TextLayout.create(fonts, "Hello runs", 400.0, small, paragraph);
	var runs = TextLayout.createRuns(fonts, "Hello runs", 400.0,
		[TextShapingRun(0, 6, small), TextShapingRun(6, 10, large)], paragraph);
	var plainHeight = plain.measure().height, runHeight = runs.measure().height;
	if (!(runHeight > plainHeight))
		throw Exception('A larger run should make its line taller, got ${runHeight} against ${plainHeight}');
	if (runs.textStyle != small)
		throw Exception("A layout from runs takes its first run's style");
	runs.updateRuns("Hello runs", 400.0, [TextShapingRun(0, 10, small)], paragraph);
	if (runs.measure().height != plainHeight)
		throw Exception("One run lays the text out as its style alone does");
	var rejected = false;
	try
		runs.updateRuns("Hello runs", 400.0, [TextShapingRun(0, 4, small), TextShapingRun(5, 10, small)],
			paragraph)
	catch (_:Exception)
		rejected = true;
	if (!rejected)
		throw Exception("Runs with a gap between them must be rejected");
	var empty = TextLayout.createRuns(fonts, "", 400.0, [TextShapingRun(0, 0, large)], paragraph);
	empty.dispose();
	runs.dispose();
	plain.dispose();
	fonts.dispose();
}

@:test function packedTextRunsSteadyStateZeroAlloc():Void {
	var fonts = FontCollection.create();
	fonts.add(TEST_FONT_PATH, FontFamily.Default);
	var small = TextStyle(16.0, FontFamily.Default);
	var large = small.withFontSize(22.0);
	var paragraph = ParagraphStyle();
	var text = "0123456789abcdefghij";
	var twoRuns = [TextShapingRun(0, 10, small), TextShapingRun(10, 20, large)];
	var twentyRuns = [for (i in 0...20) TextShapingRun(i, i + 1, i % 2 == 0 ? small : large)];
	var paintRuns = [
		TextPaintRun(0, 10, TextPaint(Color.rgba(1.0, 0.2, 0.2, 1.0))),
		TextPaintRun(10, 20, TextPaint(Color.rgba(0.2, 0.6, 1.0, 1.0)))
	];
	var colorRuns = [
		0,
		10,
		Color.rgba(1.0, 0.2, 0.2, 1.0).toRgbaInt(),
		10,
		20,
		Color.rgba(0.2, 0.6, 1.0, 1.0).toRgbaInt()
	];
	var layout = TextLayout.createRuns(fonts, text, 400.0, twentyRuns, paragraph);
	// Warm the packed scratch buffers once to the largest run count.
	layout.updateRuns(text, 400.0, twentyRuns, paragraph);
	layout.updateRuns(text, 400.0, twoRuns, paragraph);
	layout.setPaintRuns(paintRuns);
	layout.setColorRunsPacked(colorRuns);
	var beforePaint = Collector.allocatedBytes();
	for (_ in 0...200) {
		layout.setPaintRuns(paintRuns);
		layout.setColorRunsPacked(colorRuns);
	}
	var paintDelta = Collector.allocatedBytes() - beforePaint;
	var beforeTwo = Collector.allocatedBytes();
	for (_ in 0...200)
		layout.updateRuns(text, 400.0, twoRuns, paragraph);
	var twoDelta = Collector.allocatedBytes() - beforeTwo;
	var beforeTwenty = Collector.allocatedBytes();
	for (_ in 0...200)
		layout.updateRuns(text, 400.0, twentyRuns, paragraph);
	var twentyDelta = Collector.allocatedBytes() - beforeTwenty;
	layout.dispose();
	fonts.dispose();
	if (paintDelta > 1024)
		throw Exception('Packed paint run updates should allocate nothing in steady state, allocated ${paintDelta} bytes');
	if (twentyDelta > twoDelta + 1024) {
		throw Exception('Packed shaping run updates should not scale allocations with run count, got ${twentyDelta} vs ${twoDelta} bytes');
	}
}

@:test function imageCreationAndDisposal():Void {
	var pixels = Bytes.alloc(4 * 4 * 4);
	for (i in 0...pixels.length)
		pixels.set(i, 255);
	var image = Image.create(4, 4, ImageFormat.Rgba8, pixels);
	if (image.width != 4 || image.height != 4)
		throw new Exception('Expected 4x4 image, got ${image.width}x${image.height}');
	image.dispose();
	if (!image.isDisposed())
		throw new Exception("Image was not marked disposed");
}

@:test function imageLoadFromBytes():Void {
	// Valid 1x1 red RGBA PNG.
	var pngData = [
		0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
		0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
		0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
		0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82
	];
	var png = Bytes.alloc(pngData.length);
	for (i in 0...pngData.length)
		png.set(i, pngData[i]);
	var loaded = Image.loadBytes(png);
	if (loaded.width != 1 || loaded.height != 1)
		throw new Exception('Expected 1x1 decoded image, got ${loaded.width}x${loaded.height}');
	loaded.dispose();

	var rejected = false;
	try
		Image.loadBytes(Bytes.ofString("not a png"))
	catch (_:Exception)
		rejected = true;
	if (!rejected)
		throw new Exception("Invalid image bytes must be rejected");
}

@:test function canvasRetainedStateTracking():Void {
	var canvas = new Canvas();
	canvas.retainRectangles = true;
	var list = DisplayList.create();
	defer list.dispose();
	// Non-retained commands leave `hasRetainedState()` false so callers can keep reusing a shared scratch canvas.
	canvas.drawRectBorder(new Rect(0.0, 0.0, 40.0, 20.0), 1.0, Color.rgba(1.0, 1.0, 1.0, 1.0));
	canvas.fillRoundedRect(new Rect(2.0, 2.0, 36.0, 16.0), 4.0, Color.rgba(0.2, 0.4, 0.6, 1.0));
	list.update(canvas);
	if (canvas.hasRetainedState())
		throw new Exception("Canvas without retained fillRect/wavy commands must not report retained state");
	// Retained `fillRect` flips `hasRetainedState()` true and preserves it across one reset (kept in `retainedRects`).
	canvas.reset();
	canvas.fillRect(new Rect(4.0, 4.0, 20.0, 10.0), Color.rgba(0.5, 0.5, 0.5, 1.0));
	list.update(canvas);
	if (!canvas.hasRetainedState())
		throw new Exception("Canvas with retained fillRect must report retained state");
	canvas.reset();
	if (!canvas.hasRetainedState())
		throw new Exception("Retained rectangles carried for the next update must still report retained state");
	// A subsequent reset after an empty paint sweeps all retained rects and clears `hasRetainedState()`.
	canvas.reset();
	if (canvas.hasRetainedState())
		throw new Exception("Canvas after sweeping unused retained rects must report no retained state");
	canvas.fillRect(new Rect(4.0, 4.0, 20.0, 10.0), Color.rgba(0.5, 0.5, 0.5, 1.0));
	canvas.releaseRetained();
	if (canvas.hasRetainedState())
		throw new Exception("Canvas after releaseRetained must report no retained state");
}

@:test function rendererLifecycle():Void {
	var renderer = Renderer.create();
	var stats = renderer.stats();
	if (stats.pathPreparations != 0)
		throw new Exception('Expected fresh renderer pathPreparations == 0, got ${stats.pathPreparations}');
	renderer.dispose();
	if (!renderer.isDisposed())
		throw new Exception("Renderer was not marked disposed");
}
