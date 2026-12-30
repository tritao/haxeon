package haxeon.plugins;

import haxeon.plugins.LivePluginReloader.LiveReloadOptions;
import haxeon.plugins.PluginHostRouter.TokenDispatchHandler;
import haxeon.plugins.SourcePlugin.PluginFfiInterface;
import haxeon.plugins.SourcePlugin.RefreshOutcome;
import haxeon.plugins.SourcePlugin.VirtualSource;
import std.Disposable;
import std.Exception;
import std.collections.ReadonlyArray;

/** Options for creating a `ManagedSourcePlugin` with an isolated token-bound host route and live reloader. */
typedef ManagedSourcePluginOptions = {
	/** Declarative manifest (`plugin.toml`, `haxeon.toml [plugin]`, or standalone `.hx`) describing the plugin. */
	final manifest:PluginManifest;

	/** Token-bound host RPC dispatcher for this plugin instance: `(method, payload) -> result`. */
	final dispatch:TokenDispatchHandler;

	/** Optional virtual Haxeon SDK modules injected into the plugin compiler. */
	final ?virtualSources:Array<VirtualSource>;

	/** Optional extra FFI `.hxi` interfaces exposed to the plugin. */
	final ?ffiInterfaces:Array<PluginFfiInterface>;

	/** Optional override path to the Haxeon stdlib directory. */
	final ?stdlibPath:String;

	/** Whether compatible edits should live-patch in place (defaults to `true`). */
	final ?livePatching:Bool;

	/** Whether to inject `haxeon.PluginRpc` (defaults to `true`). */
	final ?includePluginRpc:Bool;

	/** Whether to inject the zero-native `haxeon.ui.*` serializable widget mirror (defaults to `false`). */
	final ?includePluginUi:Bool;

	/** Optional timing and thread options for the managed `LivePluginReloader`. */
	final ?reloadOptions:LiveReloadOptions;
}

/**
	Owns the complete host-side lifecycle of one live-reloading `.hx` source plugin:
	- Acquires `PluginHostRouter` and registers a unique per-instance token.
	- Compiles and loads `SourcePlugin` with that token automatically bound into `haxeon.PluginRpc`.
	- Manages a `LivePluginReloader` for debounced background recompilation or synchronous refresh.
	- Guarantees atomic rollback on startup failure and orderly teardown on `dispose()`.
 **/
class ManagedSourcePlugin implements Disposable {
	/** Parsed declarative manifest for this plugin. */
	public final manifest:PluginManifest;

	/** Unique `PluginHostRouter` token permanently bound to this plugin instance. */
	public final hostToken:String;

	/** Underlying live-reloading `SourcePlugin`. */
	public final plugin:SourcePlugin;

	/** Debounced file watcher and background compiler driving `plugin`. */
	public final reloader:LivePluginReloader;

	var disposed:Bool = false;

	/** Acquires the router, registers a token, compiles `options.manifest`, and attaches a `LivePluginReloader`. */
	public function new(options:ManagedSourcePluginOptions) {
		manifest = options.manifest;
		PluginHostRouter.acquire();
		var token = "";
		var loaded:Null<SourcePlugin> = null;
		try {
			token = PluginHostRouter.registerToken(options.dispatch);
			loaded = SourcePlugin.fromManifest(options.manifest, options.virtualSources, options.ffiInterfaces,
				options.stdlibPath, options.livePatching != false, options.includePluginRpc != false, token,
				options.includePluginUi == true);
		} catch (error:Exception) {
			loaded?.dispose();
			if (!token.isEmpty())
				PluginHostRouter.unregisterToken(token);
			PluginHostRouter.release();
			throw error;
		}
		var ready = loaded ?? throw Exception('Failed to initialize plugin "${options.manifest.id}"');
		hostToken = token;
		plugin = ready;
		reloader = LivePluginReloader(ready, options.reloadOptions);
	}

	/** Replaces the token-bound host dispatcher without changing the plugin's bound token identity. */
	public function updateDispatch(escaping handler:TokenDispatchHandler):Void {
		if (!disposed)
			PluginHostRouter.updateToken(hostToken, handler);
	}

	/** Drives debounced file watching and background reload publication at monotonic timestamp `now` (seconds). */
	public function update(now:Float, ?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Bool {
		if (disposed)
			return false;
		return reloader.update(now, beforeSwap, afterSwap, onRollback);
	}

	/** Requests an asynchronous background recompile if one is not already running. */
	public function requestRefresh():Bool {
		if (disposed)
			return false;
		return reloader.requestRefresh();
	}

	/** Synchronously re-reads source files and live-patches or reloads the plugin in place. */
	public function refresh(?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Result<Null<RefreshOutcome>, String> {
		if (disposed)
			return Err('Plugin "${manifest.id}" has been disposed');
		return reloader.refresh(beforeSwap, afterSwap, onRollback);
	}

	/** Whether a background compilation is currently in flight. */
	public function busy():Bool
		return !disposed && reloader.busy();

	/** Current compiled revision running inside this plugin. */
	public function revision():Int
		return plugin.revision;

	/** Last compile or reload diagnostic, or `null` when healthy. */
	public function lastError():Null<String>
		return plugin.lastError;

	/** Calls an optional exported `()->String` plugin hook, returning `null` if not exported. */
	public function callOptionalString(name:String):Null<String> {
		if (disposed || plugin.findFunctionId(name) == null)
			return null;
		return plugin.callString(name);
	}

	/**
		Validates at load/reload time that every declared `handlerNames` entry is exported by the compiled plugin.
		Returns `Err(...)` listing all missing handlers so manifest/source typos fail immediately.
	 **/
	public function validateHandlers(handlerNames:ReadonlyArray<String>):Result<Bool, String> {
		if (disposed)
			return Err('Plugin "${manifest.id}" has been disposed');
		var missing:Array<String> = [];
		for (name in handlerNames) {
			var trimmed = name.trim();
			if (trimmed.isEmpty())
				continue;
			if (plugin.findFunctionId(trimmed) == null && !missing.contains(trimmed))
				missing.push(trimmed);
		}
		if (missing.length > 0)
			return Err('Plugin "${manifest.id}" is missing declared handler export(s): ${missing.join(", ")}');
		return Ok(true);
	}

	/**
		Dispatches an interactive `PluginUi` callback (`actionId`, `valueJson`) back into this plugin's
		local callback registry via `haxeon.ui.PluginUi.dispatchAction`. Returns `false` when disposed or unavailable.
	 **/
	public function dispatchUiAction(actionId:String, valueJson:String = "null"):Bool {
		if (disposed || plugin.findFunctionId(PluginUiSchema.DISPATCH_ACTION_FUNCTION) == null)
			return false;
		plugin.callStringArg(PluginUiSchema.DISPATCH_ACTION_FUNCTION,
			PluginUiSchema.encodeActionPayload(actionId, valueJson));
		return true;
	}

	/** Merges declarative manifest `dependsOn` with an optional comma-separated exported dependency list. */
	public static function mergeDependencies(manifestDeps:ReadonlyArray<String>,
			exportedRaw:Null<String>):Array<String> {
		var out:Array<String> = manifestDeps.copy();
		if (exportedRaw != null && !exportedRaw.trim().isEmpty()) {
			for (part in exportedRaw.split(",")) {
				var trimmed = part.trim();
				if (!trimmed.isEmpty() && !out.contains(trimmed))
					out.push(trimmed);
			}
		}
		return out;
	}

	/** Disposes the reloader and loaded module, retires the router token, and releases the bridge owner. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		PluginHostRouter.unregisterToken(hostToken);
		reloader.dispose();
		plugin.dispose();
		PluginHostRouter.release();
	}
}
