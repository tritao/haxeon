package haxeon.ui.host;

import haxeon.platform.event.EventPump;
import haxeon.ui.FontCollection;
import haxeon.ui.FrameInfo;
import haxeon.ui.Renderer;
import haxeon.ui.core.UiContext;
import std.bytes.Bytes;

/**
 * Windowless GPU UI host backed by NativeKit's headless GPU renderer (EGL on Linux, Metal on macOS, D3D11 on Windows).
 *
 * Exposes a live `UiHostContext` with a real `gpuRendererId` so 3D viewports (such as SceneKit) share the same headless
 * GPU device, executes queued `SurfaceFrameStep` work synchronously, composites the UI offscreen, and reads back
 * tightly packed top-left RGBA8 pixels with zero OS window or display server.
 */
class HeadlessUiHost implements Disposable {
	/** The host context to pass to hosted applications and viewports. */
	public final context:UiHostContext;
	/** Whether the application called `context.requestFrame()` since the last clear. */
	public var frameRequested:Bool = false;

	final renderer:Renderer;
	final frameInfo:FrameInfo;
	var disposed:Bool = false;

	/** Creates and prepares a headless GPU UI host over `fonts` and `events`. */
	public function new(fonts:FontCollection, events:EventPump) {
		renderer = Renderer.create();
		var gpuId = renderer.prepareHeadless();
		context = UiHostContext(fonts, events, () -> {}, () -> frameRequested = true);
		context.setRenderer(renderer);
		context.setGpuRenderer(gpuId);
		frameInfo = FrameInfo(1.0, 1.0, 1, 1, 1.0);
	}

	/**
	 * Executes any queued `SurfaceFrameStep` work synchronously on the shared headless GPU renderer and returns how
	 * many steps ran.
	 */
	public function runFrameSteps():Int {
		ensureLive();
		var steps = context.frameSteps;
		if (steps.length == 0) return 0;
		var pending = steps.copy();
		steps.truncate(0);
		var ran = 0;
		for (step in pending) {
			step.runHeadless();
			ran++;
		}
		return ran;
	}

	/**
	 * Renders the last submitted frame of `ui` into this host's offscreen RGBA8 framebuffer, running any queued frame
	 * steps first. Returns how many new frame steps custom paints queued during rendering (e.g. a 3D viewport that
	 * requested an image render and needs one more submit/render pass to display it).
	 */
	public function render(ui:UiContext, logicalWidth:Float, logicalHeight:Float, pixelScale:Float = 1.0):Int {
		ensureLive();
		runFrameSteps();
		var fbWidth = Math.max(1.0, Math.round(logicalWidth * pixelScale)).toInt();
		var fbHeight = Math.max(1.0, Math.round(logicalHeight * pixelScale)).toInt();
		frameInfo.set(logicalWidth, logicalHeight, fbWidth, fbHeight, pixelScale);
		frameRequested = false;
		ui.renderHeadless(renderer, frameInfo);
		return context.frameSteps.length;
	}

	/**
	 * Reads back the last rendered frame as tightly packed top-left RGBA8 pixels into `destination`
	 * (`framebufferWidth * framebufferHeight * 4` bytes), returning the bytes written.
	 */
	public function readRgba(destination:Bytes):Int {
		ensureLive();
		return renderer.readHeadlessRgba(destination);
	}

	/**
	 * Convenience helper: renders `ui` and reads back tightly packed top-left RGBA8 pixels, reusing `buffer` when its
	 * length matches the framebuffer byte size.
	 */
	public function captureRgba(ui:UiContext, logicalWidth:Float, logicalHeight:Float, pixelScale:Float = 1.0,
			?buffer:Bytes):Bytes {
		render(ui, logicalWidth, logicalHeight, pixelScale);
		var fbWidth = Math.max(1.0, Math.round(logicalWidth * pixelScale)).toInt();
		var fbHeight = Math.max(1.0, Math.round(logicalHeight * pixelScale)).toInt();
		var needed = fbWidth * fbHeight * 4;
		var out = buffer != null && buffer.length == needed ? buffer : Bytes.alloc(needed);
		readRgba(out);
		return out;
	}

	/** Disposes any unconsumed frame steps and releases the headless GPU renderer. */
	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		for (step in context.frameSteps) step.dispose();
		context.frameSteps.truncate(0);
		context.setGpuRenderer(0);
		context.setRenderer(null);
		renderer.dispose();
	}

	function ensureLive():Void {
		if (disposed) throw Exception("HeadlessUiHost has been disposed");
	}
}
