package haxeon.platform.core;

import haxeon.platform.BindingError;
import haxeon.platform.app.RuntimeOptions;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistry;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.InitOptions;
#if !wasm
import std.process.Environment;
#end

/**
 * Owns one initialized NativeKit generation, without windows: what a server or a command-line program needs to use
 * `haxeon-net` and `haxeon-http`. `haxeon.platform.app.Runtime`, of the `haxeon-platform` package, is one that also opens
 * windows and drives an app.
 */
class Runtime implements Disposable {
	/** What it releases before NativeKit ends, such as its windows. */
	final owned = DisposalRegistry();

	/** The event pump every request, socket and server reports to. */
	public final events:EventPump;

	/**
	 * What the program was launched with, on every target, less what the runtime takes for itself: the process's arguments on
	 * desktop; on the web, the ones the page gives the host, which `HaxeonWasmHost.mountApp` makes from the page's query
	 * (`?name=value` is `--name=value`).
	 */
	public final arguments:Array<String>;
	var disposed:Bool = false;
	var disposing:Bool = false;

	private function new(arguments:Array<String>) {
		events = EventPump();
		this.arguments = arguments;
	}

	/** Starts NativeKit for a program without windows. */
	public static function startHeadless(?options:RuntimeOptions):Runtime
		return startNative((options ?? RuntimeOptions()).nativeValue());

	/** Starts NativeKit for a program without windows, from a generated init record. */
	public static function startNative(?options:InitOptions):Runtime {
		initialize(options);
		return Runtime(launchArguments());
	}

	/** Initializes NativeKit with `options`, or its defaults. */
	static function initialize(options:Null<InitOptions>):Void {
		var configured = options;
		if (configured == null) {
			configured = InitOptions();
			configured.set_api_version(NativeKit.nk_api_version());
		}
		NativeKit.nk_init_checked(configured);
		std.profile.ProfileNativeTrace.install("nativekit");
	}

	/** Every argument the program was launched with. */
	static function launchArguments():Array<String> {
		#if wasmgc
		// The host's arguments are strings in linear memory, which a Wasm GC program does not have.
		return [];
		#elseif wasm
		return [for (index in 0...runtime.wasm.HaxeonHost.argument_count()) runtime.wasm.HaxeonHost.argument(index)];
		#else
		return Environment.arguments();
		#end
	}

	/** Destroys what it owns, then ends the NativeKit generation. */
	public function dispose():Void {
		if (disposed || disposing)
			return;
		disposing = true;
		try {
			owned.releaseAll();
			NativeKit.nk_shutdown();
		} catch (error:Exception) {
			disposing = false;
			throw error;
		}
		disposing = false;
		disposed = true;
		events.runtimeShutdown();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed || disposing)
			throw BindingError.disposed("Runtime.ensureLive", "NativeKit runtime has been disposed");
	}
}
