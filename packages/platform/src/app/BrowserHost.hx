package haxeon.platform.app;

import haxeon.platform.BindingError;

/** Where a browser app is in its life. */
enum BrowserAppStatus:Int {
	/** Running, with no frame presented yet. */
	Starting = 0;

	/** Running, with a frame on screen. */
	Presented = 1;

	/** Finished. */
	Stopped = 2;
}

/** Drives the application registered by Runtime.launch from requestAnimationFrame. */
class BrowserHost {
	static var active:Null<AppLaunch>;

	@:allow(haxeon.platform.app.Runtime)
	static function requireIdle():Void {
		if (active != null)
			throw BindingError.invalidArgument("Runtime.launch", "A browser application is already running");
	}

	@:allow(haxeon.platform.app.Runtime)
	static function attach(launch:AppLaunch):Void
		active = launch;

	/** Runs one animation frame of the app. */
	public static function tick():BrowserAppStatus
		return advance(null);

	#if wasm
	/** Seconds until the next poll deadline. Native events can wake the host earlier. */
	public static function wakeDelay():Float {
		var launch = active;
		return launch == null ? Math.POSITIVE_INFINITY : launch.browserWakeDelay();
	}

	/** Cumulative submitted or presented frames for browser diagnostics. */
	public static function frameCount(presented:Bool):Int {
		var launch = active;
		return launch == null ? 0 : launch.browserFrameCount(presented);
	}
	#end

	/** Switches the app to explicit frame times for deterministic captures and benchmarks. */
	public static function step(timeSeconds:Float):BrowserAppStatus {
		if (!timeSeconds.isFinite() || timeSeconds < 0.0)
			throw BindingError.invalidArgument("BrowserHost.step", "Frame time must be finite and nonnegative");
		return advance(timeSeconds);
	}

	static function advance(timeSeconds:Null<Float>):BrowserAppStatus {
		var launch = active;
		if (launch == null) return Stopped;
		var running = false;
		defer if (!running) active = null;
		running = timeSeconds == null ? launch.tick() : launch.stepFrame(timeSeconds);
		if (!running) return Stopped;
		return launch.firstFramePresented() ? Presented : Starting;
	}

	/** Requests shutdown. Returns false while the app still needs ticks to drain its last frame. */
	public static function stop():Bool {
		if (active == null) return true;
		if (!active.stop()) return false;
		active = null;
		return true;
	}
}
