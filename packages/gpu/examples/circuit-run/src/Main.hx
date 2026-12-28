import Circuit.CircuitEvent;
import Circuit.Position;
import haxeon.gpu.SurfaceOptions;
import haxeon.platform.app.App;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.FrameRecorder;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.host.UiOverlay;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindowTypes;

function main():Void
	Runtime.launch(runtime -> new CircuitRunApp(runtime));

class CircuitRunApp implements App {
	static inline final stepSeconds = 1.0 / Circuit.ticksPerSecond;

	final game = new Circuit();
	final sounds = new Sounds();
	final surface:Surface;
	final hud:UiOverlay;
	var renderer:Null<CircuitRenderer> = null;
	// Made once every other field is, as its buttons call back into this app.
	var hudView:Null<CircuitHud> = null;

	var running = true;

	var previousPlayer:Position;
	var previousDrone:Position;
	var accumulator = 0.0;

	public function new(runtime:Runtime) {
		var initialized = false;
		defer if (!initialized) sounds.dispose();
		previousPlayer = game.playerPosition();
		previousDrone = game.dronePosition();
		var options = new WindowOptions(CircuitRenderer.width, CircuitRenderer.surfaceHeight) {
			title = "Circuit Run | Arrows to steer, R to restart, M to mute",
			flags = WindowFlags.Resizable
		};
		var window = runtime.createWindow(options);
		surface = window.createSurface(SurfaceOptions.forGpu(CircuitRenderer.width, CircuitRenderer.surfaceHeight));
		hud = UiOverlay.attach(window, surface, runtime.events, CircuitRenderer.width);
		defer if (!initialized) hud.dispose();
		hudView = new CircuitHud(game, sounds.soundEnabled, restart, toggleSound);

		window.onClose(() -> running = false);
		window.onKey(handleKey);
		var recorder = runtime.arguments.contains("--timing")
			? new FrameRecorder(timing -> println('frame ${timing.frameId} callback=${timing.callbackSeconds} submitted=${timing.submittedSeconds}'),
			(timing, seconds) -> println('frame ${timing.frameId} presented=${seconds}')) : null;
		runtime.drive(surface, recorder);
		initialized = true;
	}

	public function afterFrame():Void
		sounds.flush();

	public function shouldQuit():Bool
		return !running;

	public function dispose():Void {
		defer sounds.dispose();
		hud.dispose();
	}

	public function ready():Void
		switch CircuitRenderer.create(surface) {
			case Ok(created):
				renderer = created;
			case Err(error):
				println('Circuit Run cannot draw: ${error.describe()}');
				running = false;
		}

	function handleKey(key:Key, scancode:Int, action:InputAction, modifiers:Modifiers):Bool {
		if (action != InputAction.Press)
			return false;
		switch key {
			case Key.Right: game.steer(East);
			case Key.Down: game.steer(South);
			case Key.Left: game.steer(West);
			case Key.Up: game.steer(North);
			case Key.R: restart();
			case Key.M: toggleSound();
			case Key.Escape: running = false;
			case _: return false;
		}
		return true;
	}

	function restart():Void {
		game.reset();
		sounds.clear();
		snapshotPositions();
		accumulator = 0.0;
		hud.invalidate();
	}

	function toggleSound():Void {
		sounds.toggleMute();
		hud.invalidate();
	}

	function onGameEvent(event:CircuitEvent):Void {
		sounds.enqueue(switch event {
			case NodeCollected: Pickup;
			case RoundFinished(Captured): Caught;
			case RoundFinished(Cleared): Clear;
		});
		hud.invalidate();
	}

	public function frame(tick:FrameTick, frame:SurfaceFrame):Void {
		var width = tick.width;
		var height = tick.height;
		advanceSimulation(tick.deltaSeconds);
		var renderer = this.renderer, hudView = this.hudView;
		if (renderer == null || hudView == null)
			return;
		var progress = accumulator / stepSeconds;
		var player = lerp(previousPlayer, game.playerPosition(), progress);
		var drone = lerp(previousDrone, game.dronePosition(), progress);
		scoped var batch = renderer.record(game, player, drone, width, height);
		var gpuStep = batch.frameStep();
		defer gpuStep.dispose();
		var uiStep = hud.frameStep(hudView, frame, tick);
		defer uiStep.dispose();
		frame.submit([gpuStep, uiStep]);
	}

	function advanceSimulation(deltaSeconds:Float):Void {
		accumulator += deltaSeconds;

		while (accumulator >= stepSeconds) {
			snapshotPositions();
			game.step(onGameEvent);
			accumulator -= stepSeconds;
		}
	}

	function snapshotPositions():Void {
		previousPlayer = game.playerPosition();
		previousDrone = game.dronePosition();
	}

	static function lerp(from:Position, to:Position, progress:Float):Position
		return {x: from.x + (to.x - from.x) * progress, y: from.y + (to.y - from.y) * progress};
}
