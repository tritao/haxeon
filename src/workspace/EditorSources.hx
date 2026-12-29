package workspace;

import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.modules.ModulePath;
import compiler.service.LanguageService;

private typedef EditorSource = {
	final text:String;
	final physicalPath:Null<String>;

	/** The source file of the text, made when first asked for (`source`). */
	var ?file:SourceFile;
}

/**
 * The sources the editor's own compiler answers from, by compiler path: each workspace file's text on disk, below an open
 * document's. They are given to that compiler (`LanguageService.update` and `remove`) only when it answers a request (`flush`), so a
 * language server whose analyses and queries a check session serves (`CheckSessions`) never loads its workspace a second time. Until
 * then the modules, their files and their text are known here, which is all the server needs to send a session.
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
		sources.set(path, {text: text, physicalPath: physicalPath});
		pathByModule.set(ModulePath.fromFile(path), path);
		pathByPhysical.set(Paths.key(physicalPath ?? path), path);
		pending.set(path, true);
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
		return known != null && known.text == text && Paths.equals(known.physicalPath ?? path, physicalPath);
	}

	/** Every module with a source, by name, sorted. */
	public function modules():Array<String> {
		var names = [for (module in pathByModule.keys()) module];
		names.sort(Reflect.compare);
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

	/** The source file of `module`'s text, named by its compiler path, or null when it has no source here. */
	public function sourceOf(module:String):Null<SourceFile> {
		var path = pathByModule.get(module), known = path == null ? null : sources.get(path);
		if (known == null || path == null)
			return null;
		var file = known.file;
		if (file == null)
			known.file = file = new SourceFile(path, known.text, false, known.physicalPath);
		return file;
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
		paths.sort(Reflect.compare);
		// Removals first: a module that moved to another compiler path is removed by its name, which the new path shares.
		for (path in paths)
			if (!sources.exists(path))
				service.remove(path);
		for (path in paths) {
			var known = sources.get(path);
			if (known != null)
				service.update(path, known.text, known.physicalPath);
		}
	}
}
