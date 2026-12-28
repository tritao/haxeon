import haxeon.gpu.SurfaceOptions;
import haxeon.platform.app.App;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.host.UiOverlay;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindowTypes;

function main():Void
	Runtime.launch(runtime -> ViewportApp(runtime));

class ViewportApp implements App {
	final surface:Surface;
	final overlay:UiOverlay;
	var scene:Null<Scene> = null;
	var open = true;

	public function new(runtime:Runtime) {
		var options = WindowOptions(960, 600);
		options.title = "Viewport";
		options.flags = WindowFlags.Resizable;
		var window = runtime.createWindow(options);
		window.onClose(() -> open = false);
		surface = window.createSurface(SurfaceOptions.forGpu(960, 600));
		overlay = UiOverlay.attach(window, surface, runtime.events);
		runtime.drive(surface);
	}

	public function ready():Void
		switch Scene.create(surface) {
			case Ok(created):
				scene = created;
			case Err(error):
				println('The GPU cannot draw the scene: ${error.describe()}');
				open = false;
		}

	public function frame(tick:FrameTick, frame:SurfaceFrame):Void {
		var scene = this.scene;
		if (scene != null) scene.draw(tick, frame, overlay);
	}

	public function afterFrame():Void {}

	public function shouldQuit():Bool
		return !open;

	public function dispose():Void {
		overlay.dispose();
		var scene = this.scene;
		if (scene != null) scene.dispose();
	}
}
