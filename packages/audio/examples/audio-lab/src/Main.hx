import audiolab.AudioLabEngine;
import audiolab.AudioLabView;
import haxeon.gpu.SurfaceOptions;
import haxeon.platform.app.App;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.host.UiOverlay;
import haxeon.ui.widgets.FrameworkErrorView;
import nativekit.ffi.NativeKitTypes.WindowFlags;

function main():Void
	Runtime.launch(runtime -> new AudioLabApp(runtime));

/** Audio Lab uses one frame for its controls and diagnostics. */
class AudioLabApp implements App {
	static inline var width = 1220;
	static inline var height = 820;

	final lab = new AudioLabEngine(true);
	final view:AudioLabView;
	final overlay:UiOverlay;
	var running = true;
	var frames = 0;
	var lastDelta = 0.0;
	var errorView:Null<FrameworkErrorView>;

	public function new(runtime:Runtime) {
		view = new AudioLabView(lab);
		var options = new WindowOptions(width, height) {title = "NativeKit Audio Lab", flags = WindowFlags.Resizable};
		var window = runtime.createWindow(options);
		var surface = window.createSurface(SurfaceOptions.forGpu(width, height));
		overlay = UiOverlay.attach(window, surface, runtime.events);
		var initialized = false;
		defer if (!initialized) dispose();
		window.onClose(() -> running = false);
		runtime.drive(surface);
		initialized = true;
	}

	public function ready():Void {}

	public function frame(tick:FrameTick, acquired:SurfaceFrame):Void {
		lastDelta = tick.deltaSeconds;
		frames++;
		if (frames == 1)
			println('nativekit-audio-lab: first frame ${tick.width}x${tick.height}');
		try {
			var step = overlay.frameStep(errorView == null ? view : errorView, acquired, tick);
			defer step.dispose();
			acquired.submit([step]);
		} catch (error:Exception) {
			if (errorView != null) throw error;
			println('nativekit-audio-lab: frame ${frames} failed: ' + error.message);
			errorView = new FrameworkErrorView(error.message, 0);
			overlay.invalidate();
		}
	}

	public function afterFrame():Void {
		if (errorView == null) {
			lab.advance(lastDelta);
			overlay.invalidate();
		}
	}

	public function shouldQuit():Bool
		return !running;

	public function dispose():Void {
		defer lab.dispose();
		if (overlay != null) overlay.dispose();
	}
}
