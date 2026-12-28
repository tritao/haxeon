import haxeon.gpu.SurfaceOptions as GpuSurfaceOptions;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.Paint.SolidPaint;
import std.test.Expect;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.DisplayList;
import haxeon.ui.FontCollection;
import haxeon.ui.FrameInfo;
import haxeon.ui.Image;
import haxeon.ui.Path;
import haxeon.ui.Rect;
import haxeon.ui.Renderer;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;

import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindow;
import std.bytes.Bytes;

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function canvasTransactionThroughGpu():Void {
	scoped var runtime = Runtime.start();
	var windowOptions = new WindowOptions(256, 192);
	windowOptions.title = "Haxeon: NativeKit UI";
	var window = runtime.createWindow(windowOptions);
	// The graphics API the system's renderer draws through, as an app's host asks for it.
	var surface = window.createSurface(GpuSurfaceOptions.forGpu(256, 192));

	var list = DisplayList.create();
	var path = new PathBuilder().moveTo(0.0, 0.0).lineTo(244.0, 12.0).lineTo(244.0, 180.0).lineTo(12.0,
		180.0).close().build();
	var paint = SolidPaint.create(Color.rgba(0.2, 0.6, 0.9));
	var pixels = Bytes.alloc(4);
	pixels.set(0, 20);
	pixels.set(1, 80);
	pixels.set(2, 220);
	pixels.set(3, 255);
	var image = Image.create(1, 1, ImageFormat.Rgba8, pixels);
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	var textStyle = new TextStyle(18.0);
	textStyle = textStyle.withLetterSpacing(-0.25);
	var paragraphStyle = new ParagraphStyle().withWrap(TextWrap.Word);
	var text = TextLayout.create(fonts, "NativeKit — こんにちは — مرحبا", 220.0,
		textStyle, paragraphStyle);
	textStyle = textStyle.withFontSize(30.0);
	paragraphStyle = paragraphStyle.withWrap(TextWrap.None);
	if (text.textStyle.fontSize != 18.0 || text.textStyle.letterSpacing != -0.25
		|| text.paragraphStyle.wrap != TextWrap.Word) {
		return Expect.fail("check 18");
	}
	var updatedTextStyle = new TextStyle(19.5, FontFamily.Default, -0.5);
	var updatedParagraphStyle = new ParagraphStyle(TextWrap.WordCharacter,
		TextAlignment.Center, 22.0, TextDirection.Rtl);
	text.update("Updated — こんにちは — مرحبا", 220.0, updatedTextStyle,
		updatedParagraphStyle);
	updatedTextStyle = updatedTextStyle.withFontSize(28.0);
	updatedParagraphStyle = updatedParagraphStyle.withAlignment(TextAlignment.End);
	if (text.textStyle.fontSize != 19.5 || text.textStyle.letterSpacing != -0.5 || text.paragraphStyle.alignment
		!= TextAlignment.Center || text.paragraphStyle.lineHeight != 22.0 || text.paragraphStyle.direction
		!= TextDirection.Rtl || textStyle.fontSize != 30.0 || paragraphStyle.wrap != TextWrap.None) {
		return Expect.fail("check 19");
	}
	var beforeColors = text.measure();
	text.setPaintRuns([TextPaintRun(0, 3, TextPaint.colored(Color.rgba(1.0, 0.0, 0.0)))]);
	text.setColor(Color.rgba(0.0, 0.0, 1.0));
	var overlapRejected = false;
	try {
		text.setPaintRuns([
			TextPaintRun(0, 3, TextPaint.colored(Color.rgba(1.0, 0.0, 0.0))),
			TextPaintRun(2, 4, TextPaint.colored(Color.rgba(0.0, 1.0, 0.0)))
		]);
	} catch (_:Exception) {
		overlapRejected = true;
	}
	if (!overlapRejected)
		return Expect.fail("check 20");
	text.setPaintRuns([]);
	text.setPaintRuns([TextPaintRun(0, 7, TextPaint.colored(Color.rgba(0.0, 0.85, 0.0)))]);
	var metrics = text.measure();
	if (metrics.width != beforeColors.width || metrics.height != beforeColors.height)
		return Expect.fail("check 21");
	var position = text.hitTest(16.0, 24.0);
	var caret = text.caret(position);
	if (metrics.width <= 0.0 || position.offset < 0 || caret.slope != caret.slope)
		return Expect.fail("check 8");
	var canvas = new Canvas(8);
	canvas.withState(canvas -> {
		canvas.translate(4.0, 5.0);
		canvas.withClip(new Rect(0.0, 0.0, 100.0, 80.0), canvas -> {
			canvas.setAlpha(0.5);
			canvas.fill(path, paint);
			canvas.stroke(path, paint, 2.0, LineCap.Round, LineJoin.Round);
			canvas.drawText(text, 16.0, 24.0);
			canvas.withLayer(0.6, canvas -> {
				canvas.drawImage(image, new Rect(4.0, 4.0, 12.0, 12.0));
			});
		});
	});
	canvas.update(list);
	var info = list.info();
	if (info.commandCount != 15 || info.commandBytes <= 0)
		return Expect.fail("check 3");

	var renderer = Renderer.create();
	var ready = false;
	var rendered = 0;
	var submitted:Null<Int64> = null;
	var failure:Null<haxeon.platform.NativeKitError> = null;
	var attempts = 0;
	var readySubscription = surface.onReady(() -> ready = true);
	var frameSubscription = surface.onFrameComplete((token, outcome) -> {
		if (submitted == null || submitted != token)
			return;
		submitted = null;
		switch outcome {
			case Ok(_): rendered++;
			case Err(error): failure = error;
		}
	});
	// Frames complete on the render thread, so a turn with no event waits for one.
	while (rendered < 3 && attempts < 120) {
		if (!runtime.events.poll())
			runtime.events.wait(1.0 / 60.0);
		if (failure != null)
			return Expect.fail("check 16");
		var size = ready && rendered < 3 && submitted == null
			? NativeKitWindow.nk_surface_get_framebuffer_size(surface.nativeHandle()) : null;
		if (size != null && size.status != Result.Ok)
			return Expect.fail("check 14");
		// A ready surface's framebuffer size is 0 while it has no frames, as on macOS until the window server reports
		// its window visible: the next turn asks again.
		if (size != null && size.out_width > 0 && size.out_height > 0) {
			var scale = NativeKitWindow.nk_window_get_scale(window.nativeHandle());
			if (scale.status != Result.Ok || scale.out_scale <= 0.0)
				return Expect.fail("check 15");
			var frame = new FrameInfo(256.0, 192.0, size.out_width, size.out_height, scale.out_scale);
			try {
				var acquired = surface.acquireFrame();
				defer if (!acquired.isFinished()) acquired.cancel();
				var step = renderer.frameStep(list, acquired, frame, false);
				defer step.dispose();
				acquired.submit([step]);
				submitted = acquired.token();
			} catch (_:Exception) {
				return Expect.fail("check 16");
			}
		}
		attempts++;
	}
	if (!ready || rendered != 3)
		return Expect.fail("check 17");
	var _ = renderer.stats();
	renderer.dispose();
	list.clear();
	info = list.info();
	if (info.commandCount != 0)
		return Expect.fail("check 5");
	canvas.reset();
	canvas.update(list);
	if (list.info().commandCount != 0)
		return Expect.fail("check 6");
	list.dispose();
	text.dispose();
	fonts.dispose();
	image.dispose();
	paint.dispose();
	path.dispose();
	var staleRejected = false;
	try {
		canvas.setPaint(paint);
	} catch (_:Exception) {
		staleRejected = true;
	}
	if (!staleRejected)
		return Expect.fail("check 7");
	readySubscription.dispose();
	frameSubscription.dispose();
	surface.dispose();
	window.dispose();
}
#end
