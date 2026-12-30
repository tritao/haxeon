package haxeon.plugins;

import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import project.Sdk;
import std.Disposable;
import std.Exception;
import std.code.LoadedModule;
import std.code.Patch;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;

/** One virtual source file supplied by the host to a compiled `SourcePlugin`. */
typedef VirtualSource = {
	/** Module-relative path such as `"host/Api.hx"`. */
	final path:String;

	/** Haxeon source text for the virtual module. */
	final content:String;
}

/** One FFI `.hxi` interface supplied by the host to a compiled `SourcePlugin`. */
typedef PluginFfiInterface = {
	/** Virtual `.hxi` file name such as `"PluginHost.hxi"`. */
	final name:String;

	/** Canonical `.hxi` interface text. */
	final content:String;
}

/** Configuration for compiling and running a live-reloading `.hx` source plugin. */
typedef SourcePluginOptions = {
	/** Entry module name (for example `"Main"` for `Main.hx`). */
	final entry:String;

	/** On-disk `.hx` source paths belonging to the plugin. */
	final sources:Array<String>;

	/** Optional virtual Haxeon modules injected by the host (for example a typed host SDK facade). */
	final ?virtualSources:Array<VirtualSource>;

	/** Optional `.hxi` FFI interfaces registered with the plugin compiler. */
	final ?ffiInterfaces:Array<PluginFfiInterface>;

	/** Optional explicit path to the Haxeon standard library directory; resolved automatically when omitted. */
	final ?stdlibPath:String;

	/** Whether incremental live function patching is enabled (defaults to `true`). */
	final ?livePatching:Bool;

	/** Whether to inject `HaxeonPluginHost.hxi` and `haxeon/PluginRpc.hx` automatically (defaults to `false`). */
	final ?includePluginRpc:Bool;

	/** Whether to inject the zero-native `haxeon.ui.*` serializable widget mirror and export `PluginUi.dispatchAction`. */
	final ?includePluginUi:Bool;

	/** Optional `PluginHostRouter` token automatically bound into `haxeon.PluginRpc` on initial load and every reload. */
	final ?hostToken:String;
}

/** Outcome of `SourcePlugin.refresh()` or `SourcePlugin.applyPrepared()`. */
enum RefreshOutcome {
	/** No source content changed since the last build. */
	Unchanged;

	/** Compatible function bodies were hot-patched in place without reloading state. */
	Patched(revision:Int);

	/** Structural changes required reloading the module; `stateRestored` reports whether `restoreState` ran. */
	Reloaded(revision:Int, stateRestored:Bool);
}

/**
	A compiled build produced by `SourcePlugin.prepareRefresh()` (which may run on a background thread) and ready to be
	published with `applyPrepared()` or discarded with `rejectPrepared()` on the host thread.
 **/
class PreparedRefresh {
	/** Compiler revision number for this build. */
	public final revision:Int;

	/** Whether the compiler detected that the compiled artifact is unchanged from the published revision. */
	public final unchanged:Bool;

	/** Whether publishing this build requires reloading the module instead of applying a live patch. */
	public final requiresReload:Bool;

	@:allow(haxeon.plugins.SourcePlugin)
	final build:CompileResult;

	@:allow(haxeon.plugins.SourcePlugin)
	function new(build:CompileResult) {
		this.build = build;
		this.revision = build.revision;
		this.unchanged = build.unchanged;
		this.requiresReload = build.requiresReload;
	}
}

/**
	Compiles one or more `.hx` source files in-process with the embedded Haxeon compiler, loads the resulting HashLink
	module, and supports incremental live patching as well as full stateful reload (`stateVersion` / `saveState` /
	`restoreState`) with rollback on failure.
 **/
class SourcePlugin implements Disposable {
	/** The entry module name compiled for this plugin. */
	public final entry:String;

	/** On-disk `.hx` source file paths owned by this plugin. */
	public final sources:Array<String>;

	/** The current published compiler revision running in the loaded module. */
	public private(set) var revision:Int = 0;

	/** The last compile or reload error message, or `null` when healthy. */
	public private(set) var lastError:Null<String>;

	final compiler:Compiler;
	final contents:Array<String> = [];
	final includePluginRpc:Bool;
	final includePluginUi:Bool;
	var hostToken:Null<String>;
	var module:Null<LoadedModule>;
	var disposed:Bool = false;

	/** Compiles and loads the plugin described by `options`. */
	public function new(options:SourcePluginOptions) {
		this.entry = options.entry;
		this.sources = options.sources.copy();
		this.includePluginRpc = options.includePluginRpc == true;
		this.includePluginUi = options.includePluginUi == true;
		this.hostToken = options.hostToken;
		var stdlib = options.stdlibPath ?? resolveStandardLibrary();
		compiler = Compiler(stdlib);
		compiler.livePatching = options.livePatching ?? true;
		if (this.includePluginRpc)
			compiler.addFfiInterface("HaxeonPluginHost.hxi", PluginBridge.NATIVE_INTERFACE);
		if (options.ffiInterfaces != null) {
			for (iface in options.ffiInterfaces)
				compiler.addFfiInterface(iface.name, iface.content);
		}
		compiler.enablePublicationTracking();
		if (this.includePluginRpc)
			compiler.update(PluginHostRouter.RPC_CLIENT_PATH, PluginHostRouter.RPC_CLIENT_SOURCE);
		if (this.includePluginUi) {
			for (virtual in PluginUiSchema.virtualSources())
				compiler.update(virtual.path, virtual.content);
		}
		if (options.virtualSources != null) {
			for (virtual in options.virtualSources)
				compiler.update(virtual.path, virtual.content);
		}
		for (source in this.sources) {
			var content = readSourceFile(source);
			contents.push(content);
			compiler.update(modulePath(source), content);
		}
		var build = compileModule(), artifact = BackendArtifacts.hashLink(build.artifact);
		switch LoadedModule.load(BackendArtifacts.hashLinkBytes(artifact).toBytes(), artifact.runtimeIdentity) {
			case Ok(loaded):
				module = loaded;
				applyHostToken(loaded);
			case Err(error):
				throw Exception(error.describe());
		}
		revision = build.revision;
		compiler.acknowledgePublication(build.revision);
	}

	/**
		Re-reads on-disk source files and compiles a `PreparedRefresh` if any source changed. Returns `Ok(null)` when
		no source changed. Safe to invoke on a background worker thread provided callers serialize access per plugin.
	 **/
	public function prepareRefresh():Result<Null<PreparedRefresh>, String> {
		if (disposed)
			return Err("SourcePlugin has been disposed");
		try {
			if (!updateSources())
				return Ok(null);
			return Ok(PreparedRefresh(compileModule()));
		} catch (error:Exception) {
			return Err(error.message);
		}
	}

	/**
		Publishes a `PreparedRefresh` returned by `prepareRefresh()` onto the live module (live-patching compatible edits
		or performing a stateful reload with rollback). Invokes `beforeSwap` before replacing the module, `afterSwap`
		after restoring state on the replacement, and `onRollback` (falling back to `afterSwap`) if activation fails.
	 **/
	public function applyPrepared(prepared:PreparedRefresh, ?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Result<RefreshOutcome, String> {
		if (disposed) {
			rejectPrepared(prepared);
			return Err("SourcePlugin has been disposed");
		}
		return publish(prepared.build, beforeSwap, afterSwap, onRollback);
	}

	/** Discards a `PreparedRefresh` without publishing it, returning the compiler's publication state to the live revision. */
	public function rejectPrepared(prepared:PreparedRefresh):Void {
		if (!prepared.unchanged)
			compiler.rejectPublication(prepared.revision);
	}

	/** Records `message` as `lastError` (useful when a background `prepareRefresh()` failed outside `applyPrepared()`). */
	public function recordError(message:Null<String>):Void {
		lastError = message;
	}

	/** Re-reads source files, recompiles if changed, and either live-patches or reloads the loaded module. */
	public function refresh(?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Result<RefreshOutcome, String> {
		switch prepareRefresh() {
			case Ok(prepared):
				if (prepared == null) {
					lastError = null;
					return Ok(Unchanged);
				}
				return applyPrepared(prepared, beforeSwap, afterSwap, onRollback);
			case Err(message):
				lastError = message;
				return Err(message);
		}
	}

	/** Returns the stable function ID of exported function `name`, or `null` when not exported. */
	public function findFunctionId(name:String):Null<Int> {
		var loaded = requireModule();
		var direct = loaded.functionId(name);
		if (direct != null)
			return direct;
		return loaded.functionId(entry + "." + name);
	}

	/** Returns the stable function ID of exported function `name`, throwing if missing. */
	public function functionId(name:String):Int
		return requiredId(requireModule(), name);

	/** Calls exported `() -> Void` function `name`. */
	public function callVoid(name:String):Void
		requireModule().callVoid(functionId(name));

	/** Calls exported `() -> Void` function by cached `id`. */
	public function callVoidById(id:Int):Void
		requireModule().callVoid(id);

	/** Calls exported `() -> Int` function `name`. */
	public function callInt(name:String):Int
		return requireModule().callInt(functionId(name));

	/** Calls exported `() -> String` function `name`. */
	public function callString(name:String):Null<String>
		return requireModule().callString(functionId(name));

	/** Calls exported `(String) -> Void` function `name` with `value`. */
	public function callStringArg(name:String, value:String):Void
		requireModule().callStringArg(functionId(name), value);

	/** Disposes the loaded HashLink module. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		var loaded = module;
		module = null;
		loaded?.dispose();
	}

	/** Compiles and loads the plugin described by declarative `manifest`. */
	public static function fromManifest(manifest:PluginManifest, ?virtualSources:Array<VirtualSource>,
			?ffiInterfaces:Array<PluginFfiInterface>, ?stdlibPath:String, livePatching:Bool = true,
			includePluginRpc:Bool = true, ?hostToken:String, includePluginUi:Bool = false):SourcePlugin {
		return SourcePlugin({
			entry: manifest.entry,
			sources: manifest.sources.copy(),
			virtualSources: virtualSources,
			ffiInterfaces: ffiInterfaces,
			stdlibPath: stdlibPath,
			livePatching: livePatching,
			includePluginRpc: includePluginRpc,
			includePluginUi: includePluginUi,
			hostToken: hostToken
		});
	}

	/** Binds (or updates) the `PluginHostRouter` token inside the currently loaded module and remembers it for future reloads. */
	public function bindHostToken(token:String):Void {
		hostToken = token;
		var loaded = module;
		if (loaded != null)
			applyHostToken(loaded);
	}

	/** Resolves the Haxeon standard library directory from `Sdk.current()`, `HAXEON_ROOT`, or nearby checkouts. */
	public static function resolveStandardLibrary():String {
		var sdk = Sdk.current();
		if (sdk != null)
			return Sdk.stdlib(sdk);
		var root = Environment.variable("HAXEON_ROOT");
		if (root != null && !root.isEmpty()) {
			var rootPath:Path = root;
			var stdlib = rootPath.join("stdlib").toString();
			if (isDirectory(stdlib))
				return stdlib;
		}
		var cwd = Files.workingDirectory();
		var cwdStdlib = cwd.join("stdlib").toString();
		if (isDirectory(cwdStdlib))
			return cwdStdlib;
		var subStdlib = cwd.join("haxeon").join("stdlib").toString();
		if (isDirectory(subStdlib))
			return subStdlib;
		throw Exception("Unable to locate Haxeon standard library (set HAXEON_SDK or HAXEON_ROOT)");
	}

	static function isDirectory(path:String):Bool {
		return switch Files.metadata(path) {
			case Ok(meta): meta.isDirectory();
			case Err(_): false;
		};
	}

	static function readSourceFile(path:String):String {
		return switch Files.readText(path) {
			case Ok(text): text;
			case Err(error): throw Exception('Failed to read plugin source "$path": ${error.describe()}');
		};
	}

	function updateSources():Bool {
		var changed = false;
		for (index in 0...sources.length) {
			var content = readSourceFile(sources[index]);
			if (content != contents[index]) {
				contents[index] = content;
				compiler.update(modulePath(sources[index]), content);
				changed = true;
			}
		}
		return changed;
	}

	function compileModule():CompileResult {
		try {
			compiler.setExportedFunctions(exportedFunctions());
			return compiler.compile(entry);
		} catch (error:CompileError) {
			var diagnostic = error.diagnostic;
			throw Exception('${diagnostic.span.file.path}:${diagnostic.span.start}: ${diagnostic.code}: ${diagnostic.message}');
		}
	}

	function publish(build:CompileResult, ?beforeSwap:() -> Void, ?afterSwap:() -> Void,
			?onRollback:() -> Void):Result<RefreshOutcome, String> {
		var settled = build.unchanged;
		function acknowledge():Void {
			if (settled)
				return;
			settled = true;
			compiler.acknowledgePublication(build.revision);
		}
		function reject():Void {
			if (settled)
				return;
			settled = true;
			compiler.rejectPublication(build.revision);
		}
		try {
			var artifact = BackendArtifacts.hashLink(build.artifact), patchBytes = artifact.patchBytes;
			if (patchBytes != null && !build.requiresReload) {
				var current = requireModule();
				if (build.revision > revision && patchBytes.length > 0 && build.changedFunctions.length > 0) {
					switch current.apply(Patch(revision, build.revision, patchBytes, build.changedFunctions)) {
						case Ok(_):
							revision = build.revision;
							acknowledge();
							lastError = null;
							return Ok(Patched(revision));
						case Err(_):
							return reload(build, acknowledge, reject, beforeSwap, afterSwap, onRollback);
					}
				}
				return reload(build, acknowledge, reject, beforeSwap, afterSwap, onRollback);
			}
			if (build.requiresReload)
				return reload(build, acknowledge, reject, beforeSwap, afterSwap, onRollback);
			reject();
			lastError = null;
			return Ok(Unchanged);
		} catch (error:Exception) {
			reject();
			var message = error.message;
			lastError = message;
			return Err(message);
		}
	}

	function reload(build:CompileResult, acknowledge:() -> Void, reject:() -> Void, ?beforeSwap:() -> Void,
			?afterSwap:() -> Void, ?onRollback:() -> Void):Result<RefreshOutcome, String> {
		var artifact = BackendArtifacts.hashLink(build.artifact),
			previous = requireModule(),
			previousRevision = revision;
		var stateVersionId = findInModule(previous, "stateVersion"),
			saveStateId = findInModule(previous, "saveState"),
			hasState = stateVersionId != null && saveStateId != null;
		var previousStateVersion = stateVersionId != null && saveStateId != null
			? previous.callInt(stateVersionId) : -1;
		var savedState = stateVersionId != null && saveStateId != null ? (previous.callString(saveStateId) ?? "") : "";
		var replacement:LoadedModule;
		switch LoadedModule.load(BackendArtifacts.hashLinkBytes(artifact).toBytes(), artifact.runtimeIdentity) {
			case Ok(loaded):
				replacement = loaded;
			case Err(error):
				reject();
				var message = error.describe();
				lastError = message;
				return Err(message);
		}
		var stateRestored = false;
		var swapped = false;
		try {
			var nextStateVersionId = findInModule(replacement, "stateVersion"),
				restoreStateId = findInModule(replacement, "restoreState");
			var nextStateVersion = nextStateVersionId != null ? replacement.callInt(nextStateVersionId) : -2;
			if (beforeSwap != null)
				beforeSwap();
			swapped = true;
			module = replacement;
			revision = build.revision;
			applyHostToken(replacement);
			if (hasState && restoreStateId != null && previousStateVersion == nextStateVersion) {
				replacement.callStringArg(restoreStateId, savedState);
				stateRestored = true;
			}
			if (afterSwap != null)
				afterSwap();
		} catch (error:Exception) {
			var message = error.message;
			if (swapped) {
				module = previous;
				revision = previousRevision;
				try replacement.dispose() catch (_:Exception) {
					// Best-effort cleanup of failed replacement module during rollback.
				}
				var rollbackHook = onRollback ?? afterSwap;
				if (rollbackHook != null) {
					try rollbackHook() catch (rollbackError:Exception) {
						message = 'plugin reload failed ($message) and rollback failed (${rollbackError.message})';
					}
				}
			} else {
				try replacement.dispose() catch (_:Exception) {
					// Best-effort cleanup of unused replacement module.
				}
			}
			reject();
			lastError = message;
			return Err(message);
		}
		acknowledge();
		try previous.dispose() catch (_:Exception) {
			// Best-effort disposal of retired module after successful swap.
		}
		lastError = null;
		return Ok(Reloaded(revision, stateRestored));
	}

	function exportedFunctions():Array<String> {
		var names:Array<String> = [];
		if (includePluginRpc)
			names.push(PluginHostRouter.BIND_FUNCTION);
		if (includePluginUi)
			names.push(PluginUiSchema.DISPATCH_ACTION_FUNCTION);
		for (index in 0...sources.length) {
			var path = modulePath(sources[index]);
			if (path != entry + ".hx")
				continue;
			var program = Parser(Lexer(SourceFile(path, contents[index])).tokenize()).parseProgram();
			for (fn in program.functions)
				names.push(entry + "." + fn.name);
			for (declaration in program.classes) {
				if (declaration.name == entry) {
					for (method in declaration.methods) {
						if (method.isStatic)
							names.push(entry + "." + method.name);
					}
				}
			}
		}
		return names;
	}

	function applyHostToken(loaded:LoadedModule):Void {
		var token = hostToken;
		if (token == null || token.isEmpty())
			return;
		var bindId = loaded.functionId(PluginHostRouter.BIND_FUNCTION);
		if (bindId != null)
			loaded.callStringArg(bindId, token);
	}

	function findInModule(loaded:LoadedModule, name:String):Null<Int> {
		var direct = loaded.functionId(name);
		if (direct != null)
			return direct;
		return loaded.functionId(entry + "." + name);
	}

	function requiredId(loaded:LoadedModule, name:String):Int {
		var resolved = findInModule(loaded, name);
		if (resolved != null)
			return resolved;
		throw Exception('Plugin "$entry" is missing exported function "$name"');
	}

	function requireModule():LoadedModule {
		var loaded = module;
		if (loaded == null)
			throw Exception('Plugin "$entry" has no loaded module');
		return loaded;
	}

	static function modulePath(path:String):String {
		var afterSlash = path.splitOnceLast("/")?.after ?? path;
		return afterSlash.splitOnceLast("\\")?.after ?? afterSlash;
	}
}
