import haxeon.gpu.SurfaceOptions;
import haxeon.platform.app.App;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.WindowOptions;

function main():Void
	Runtime.launch(runtime -> new ParticlesApp(runtime));

class ParticlesApp implements App {
	final surface:Surface;
	var scene:Null<Scene> = null;
	var open = true;

	public function new(runtime:Runtime) {
		var window = runtime.createWindow(new WindowOptions(640, 640));
		window.onClose(() -> open = false);
		surface = window.createSurface(SurfaceOptions.forGpu(640, 640));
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
		if (scene != null) scene.draw(tick, frame);
	}

	public function afterFrame():Void {}

	public function shouldQuit():Bool
		return !open;

	public function dispose():Void {
		var scene = this.scene;
		if (scene != null) scene.dispose();
	}
}
