import haxeon.platform.Runtime;
import haxeon.platform.event.PlatformEvent;
import haxeon.ui.Paint.SolidPaint;
import nativekit.ffi.NativeKitTypes.SurfaceOptions as NativeSurfaceOptions;
import nativekit.ffi.NativeKitTypes.WindowOptions as NativeWindowOptions;
import std.test.Expect;

import haxeon.platform.Surface;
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

import haxe.io.Bytes;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitTypes;

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function canvasTransactionThroughGpu():Void {
	var init = new InitOptions();
	init.set_api_version(NativeKitConstants.NK_API_VERSION);
	init.set_event_queue_capacity(32);
	// Scoped, so a failed check leaves NativeKit stopped for the tests after it.
	scoped var runtime = Runtime.startNative(init);

	var windowOptions = new NativeWindowOptions();
	windowOptions.set_flags(WindowFlags.Resizable);
	windowOptions.set_width(256);
	windowOptions.set_height(192);
	windowOptions.set_title("Haxeon: NativeKit UI");
	var createdWindow = NativeKit.nk_window_create(windowOptions);
	if (createdWindow.status != Result.Ok)
		return Expect.fail("check 11");
	var window = createdWindow.out_window.borrow();
	var surfaceOptions = new NativeSurfaceOptions();
	surfaceOptions.set_flags(SurfaceFlags.ForwardCompatible | SurfaceFlags.Stencil);
	surfaceOptions.set_api(GraphicsApi.Opengl);
	surfaceOptions.set_major_version(3);
	surfaceOptions.set_minor_version(3);
	surfaceOptions.set_width(256);
	surfaceOptions.set_height(192);
	var createdSurface = NativeKit.nk_surface_create(new Handle(window.rawValue), surfaceOptions);
	if (createdSurface.status != Result.Ok) {
		NativeKit.nk_window_destroy(window);
		return Expect.fail("check 12");
	}
	var surface = createdSurface.out_surface.borrow();
	scoped var managedSurface = Surface.borrowNativeHandle(surface);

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
		|| text.paragraphStyle.wrap != TextWrap.Word)
		return Expect.fail("check 18");
	var updatedTextStyle = new TextStyle(19.5, FontFamily.Default, -0.5);
	var updatedParagraphStyle = new ParagraphStyle(TextWrap.WordCharacter,
		TextAlignment.Center, 22.0, TextDirection.Rtl);
	text.update("Updated — こんにちは — مرحبا", 220.0, updatedTextStyle,
		updatedParagraphStyle);
	updatedTextStyle = updatedTextStyle.withFontSize(28.0);
	updatedParagraphStyle = updatedParagraphStyle.withAlignment(TextAlignment.End);
	if (text.textStyle.fontSize != 19.5 || text.textStyle.letterSpacing != -0.5 || text.paragraphStyle.alignment
		!= TextAlignment.Center || text.paragraphStyle.lineHeight != 22.0 || text.paragraphStyle.direction
		!= TextDirection.Rtl || textStyle.fontSize != 30.0 || paragraphStyle.wrap != TextWrap.None)
		return Expect.fail("check 19");
	var beforeColors = text.measure();
	text.setColorRanges([new TextColorRange(0, 3, Color.rgba(1.0, 0.0, 0.0))]);
	text.setColor(Color.rgba(0.0, 0.0, 1.0));
	var overlapRejected = false;
	try {
		text.setColorRanges([
			new TextColorRange(0, 3, Color.rgba(1.0, 0.0, 0.0)),
			new TextColorRange(2, 4, Color.rgba(0.0, 1.0, 0.0))
		]);
	} catch (_:String) {
		overlapRejected = true;
	}
	if (!overlapRejected)
		return Expect.fail("check 20");
	text.setColorRanges([]);
	text.setColorRanges([new TextColorRange(0, 7, Color.rgba(0.0, 0.85, 0.0))]);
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
	var submitted:Null<haxe.Int64> = null;
	var failure:Null<haxeon.platform.NativeKitError> = null;
	var attempts = 0;
	var eventSubscription = runtime.events.listen(value -> switch value {
		case SurfaceReady(source) if (source.rawValue == surface.rawValue): ready = true;
		case SurfaceFrameComplete(source, token, outcome)
			if (source.rawValue == surface.rawValue && submitted != null && submitted == token):
			submitted = null;
			switch outcome {
				case Ok(_): rendered++;
				case Err(error): failure = error;
			}
		case _:
	});
	// Frames complete on the render thread, so a turn with no event waits for one.
	while (rendered < 3 && attempts < 120) {
		if (!runtime.events.poll())
			runtime.events.wait(1.0 / 60.0);
		if (failure != null)
			return Expect.fail("check 16");
		if (ready && rendered < 3 && submitted == null) {
			var size = NativeKit.nk_surface_get_framebuffer_size(surface);
			if (size.status != Result.Ok || size.out_width <= 0 || size.out_height <= 0)
				return Expect.fail("check 14");
			var scale = NativeKit.nk_window_get_scale(window);
			if (scale.status != Result.Ok || scale.out_scale <= 0.0)
				return Expect.fail("check 15");
			var frame = new FrameInfo(256.0, 192.0, size.out_width, size.out_height, scale.out_scale);
			try {
				var acquired = managedSurface.acquireFrame();
				defer if (!acquired.isFinished()) acquired.cancel();
				var step = renderer.frameStep(list, acquired, frame, false);
				defer step.dispose();
				acquired.submit([step]);
				submitted = acquired.token();
			} catch (_:Dynamic) {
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
	} catch (_:Dynamic) {
		staleRejected = true;
	}
	if (!staleRejected)
		return Expect.fail("check 7");
	eventSubscription.dispose();
	NativeKit.nk_surface_destroy(surface);
	NativeKit.nk_window_destroy(window);
}
#end
