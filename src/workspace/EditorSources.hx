package workspace;

import compiler.core.FileVersion;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.modules.ModulePath;
import compiler.service.LanguageService;

private typedef EditorSource = {
	var text:Null<String>;
	final physicalPath:Null<String>;
	var lazy:Bool;

	/** The source file of the text, made when first asked for (`source`). */
	var ?file:SourceFile;
}

/**
 * The sources the editor's own compiler answers from, by compiler path: each workspace file's text on disk, below an open
 * document's. Unopened plain-root files can be registered lazily (`updateLazy`) and read on demand via `lazyLoad` when the
 * compiler resolves a dependency, so opening one file never reads or pre-loads hundreds of unrelated closed workspace files.
 */
class EditorSources {
	final sources:Map<String, EditorSource> = [];
	final pathByModule:Map<String, String> = [];
	final pathByPhysical:Map<String, String> = [];

	/** The compiler paths whose source changed or went since the compiler was last given them. */
	final pending:Map<String, Bool> = [];

	/** Guards the maps the LSP reader and syntax threads read (`loadedText`, `fileOf`) while the worker changes them. */
	final mutex = new std.thread.Mutex();

	public function new() {}

	/** Sets the module at compiler path `path` to `text`, the file on disk at `physicalPath`. */
	public function update(path:String, text:String, ?physicalPath:String):Void {
		mutex.acquire();
		var known = sources.get(path);
		if (known != null && pathByPhysical.get(Paths.key(known.physicalPath ?? path)) == path)
			pathByPhysical.remove(Paths.key(known.physicalPath ?? path));
		sources.set(path, {text: text, physicalPath: physicalPath, lazy: false});
		pathByModule.set(ModulePath.fromFile(path), path);
		pathByPhysical.set(Paths.key(physicalPath ?? path), path);
		pending.set(path, true);
		mutex.release();
	}

	/**
	 * Registers a closed disk-backed source at compiler path `path` without reading its bytes upfront or scheduling an eager
	 * flush into `compiler.modules`. Its text is read lazily on demand (`lazyLoad`, `sourceOf`, or `flushAll`).
	 */
	public function updateLazy(path:String, physicalPath:String):Void {
		mutex.acquire();
		var known = sources.get(path);
		if (known != null && pathByPhysical.get(Paths.key(known.physicalPath ?? path)) == path)
			pathByPhysical.remove(Paths.key(known.physicalPath ?? path));
		sources.set(path, {text: null, physicalPath: physicalPath, lazy: true});
		pathByModule.set(ModulePath.fromFile(path), path);
		pathByPhysical.set(Paths.key(physicalPath), path);
		mutex.release();
	}

	/** Removes the module at compiler path `path`. */
	public function remove(path:String):Void {
		mutex.acquire();
		var known = sources.get(path);
		if (known != null) {
			sources.remove(path);
			var module = ModulePath.fromFile(path), key = Paths.key(known.physicalPath ?? path);
			if (pathByModule.get(module) == path)
				pathByModule.remove(module);
			if (pathByPhysical.get(key) == path)
				pathByPhysical.remove(key);
		}
		pending.set(path, true);
		mutex.release();
	}

	/** The text known for the file on disk at `physicalPath`, or null; safe on the LSP reader thread, which reads no disk. */
	public function loadedText(physicalPath:String):Null<String> {
		mutex.acquire();
		var path = pathByPhysical.get(Paths.key(physicalPath)),
			known = path == null ? null : sources.get(path),
			text = known == null ? null : known.text;
		mutex.release();
		return text;
	}

	/** Whether the module at compiler path `path` is `text`, the file at `physicalPath`, already. */
	public function holds(path:String, text:String, physicalPath:String):Bool {
		var known = sources.get(path);
		return known != null && known.text != null && known.text == text
			&& Paths.equals(known.physicalPath ?? path, physicalPath);
	}

	/** Every module with a source, by name, sorted. */
	public function modules():Array<String> {
		var names = [for (module in pathByModule.keys()) module];
		std.Comparison.sort(names);
		return names;
	}

	/** `physicalPathOf`, safe on any thread. */
	public function fileOf(module:String):Null<String> {
		mutex.acquire();
		var file = physicalPathOf(module);
		mutex.release();
		return file;
	}

	/** The file on disk of `module`, or null when it has no source here. */
	public function physicalPathOf(module:String):Null<String> {
		var path = pathByModule.get(module), known = path == null ? null : sources.get(path);
		return known == null || path == null ? null : known.physicalPath ?? path;
	}

	function readText(path:String, known:EditorSource):Null<String> {
		if (known.text != null)
			return known.text;
		var disk = known.physicalPath ?? path;
		var loaded:Null<String> = try FileVersion.readSource(disk) catch (_:Exception) null;
		if (loaded != null) {
			mutex.acquire();
			known.text = loaded;
			mutex.release();
		}
		return loaded;
	}

	/** The source file of `module`'s text, named by its compiler path, or null when it has no source here. */
	public function sourceOf(module:String):Null<SourceFile> {
		var path = pathByModule.get(module), known = path == null ? null : sources.get(path);
		if (known == null || path == null)
			return null;
		var file = known.file;
		if (file == null) {
			var text = readText(path, known);
			if (text == null)
				return null;
			known.file = file = new SourceFile(path, text, false, known.physicalPath);
		}
		return file;
	}

	static function inScope(scopeKeys:Null<Array<String>>, physicalPath:Null<String>):Bool {
		if (scopeKeys == null || physicalPath == null)
			return true;
		var candidate = Paths.key(physicalPath);
		for (root in scopeKeys)
			if (Paths.keyContains(root, candidate))
				return true;
		return false;
	}

	/** Demand-loads one module from this workspace if present and within `scopeKeys`. */
	public function lazyLoad(module:String,
			?scopeKeys:Array<String>):Null<{
				path:String,
				text:String,
				physicalPath:Null<String>
			}> {
		var path = pathByModule.get(module), known = path == null ? null : sources.get(path);
		if (known == null || path == null || !inScope(scopeKeys, known.physicalPath))
			return null;
		var text = readText(path, known);
		return text == null ? null : {path: path, text: text, physicalPath: known.physicalPath};
	}

	/** Direct child module names of `packageName` known in this workspace within `scopeKeys`. */
	public function lazyPackageModules(packageName:String, ?scopeKeys:Array<String>):Array<String> {
		var prefix = packageName.isEmpty() ? "" : packageName + ".",
			result:Array<String> = [];
		for (module => path in pathByModule) {
			if (!module.startsWith(prefix))
				continue;
			var nested = module.removePrefix(prefix);
			if (nested.isEmpty() || nested.contains("."))
				continue;
			var known = sources.get(path);
			if (known != null && inScope(scopeKeys, known.physicalPath))
				result.push(module);
		}
		std.Comparison.sort(result);
		return result;
	}

	/** All module names known in this workspace within `scopeKeys`. */
	public function lazyAllModules(?scopeKeys:Array<String>):Array<String> {
		var result:Array<String> = [];
		for (module => path in pathByModule) {
			var known = sources.get(path);
			if (known != null && inScope(scopeKeys, known.physicalPath))
				result.push(module);
		}
		std.Comparison.sort(result);
		return result;
	}

	/** Whether a source changed since the compiler was last given them (`flush`). */
	public inline function changed():Bool
		return pending.keys().hasNext();

	/** Gives `service` every source that changed since the last flush: their text, or their removal. */
	public function flush(service:LanguageService):Void {
		if (!changed())
			return;
		var paths = [for (path in pending.keys()) path];
		pending.clear();
		std.Comparison.sort(paths);
		// Removals first: a module that moved to another compiler path is removed by its name, which the new path shares.
		for (path in paths)
			if (!sources.exists(path))
				service.remove(path);
		for (path in paths) {
			var known = sources.get(path);
			if (known != null && known.text != null)
				service.update(path, known.text, known.physicalPath);
		}
	}

	/** Materializes all lazy disk-backed sources (within `scopeKeys`, if given) into `service`. */
	public function flushAll(service:LanguageService, ?scopeKeys:Array<String>):Void {
		flush(service);
		var toLoad:Array<String> = [];
		for (path => known in sources)
			if (known.lazy && inScope(scopeKeys, known.physicalPath))
				toLoad.push(path);
		if (toLoad.length == 0)
			return;
		std.Comparison.sort(toLoad);
		for (path in toLoad) {
			var known = sources.get(path);
			if (known == null)
				continue;
			var text = readText(path, known);
			if (text != null) {
				known.lazy = false;
				service.update(path, text, known.physicalPath);
			}
		}
	}
}
