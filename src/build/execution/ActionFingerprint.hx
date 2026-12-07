package build.execution;

import compiler.core.InternalError;
import compiler.core.TextDigest;
import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

private typedef StoredFingerprint = {
	final fingerprint:String;
}

private class FingerprintFields {
	final buffer:StringBuf = new StringBuf();

	public function new() {}

	public function add(value:String):Void {
		buffer.add(value.length);
		buffer.add(":");
		buffer.add(value);
		buffer.add("\n");
	}

	public inline function push(value:String):Void
		add(value);

	public function digest():String
		return TextDigest.sha256(buffer.toString());
}

/** Conservative project-local fingerprints for process actions. */
class ActionFingerprint {
	public static function compute(action:ExecutionAction, buildRoot:String, target:String,
			dependencies:Array<Null<String>>,
			?digests:ContentDigestCache, compiledInputs:Bool = false):String {
		if (digests == null)
			digests = new ContentDigestCache();
		var fields = new FingerprintFields();
		fields.add("action-v4");
		fields.add(action.id.key());
		fields.add(target);
		fields.add(action.description);
		for (output in action.outputs)
			fields.add(action.directoryOutputs.indexOf(output) >= 0 ? "output:directory" : "output:file");
		switch action.action {
			case Process(command, arguments, cwd, environment):
				appendCommand(fields, command, arguments, cwd, environment, digests);
			case Compiler(command, arguments, cwd, environment, _):
				appendCommand(fields, command, arguments, cwd, environment, digests);
				appendCompilerInputs(fields, arguments, buildRoot, digests, compiledInputs);
		}
		digests.prefetch(inputFiles(action.inputs, buildRoot));
		for (input in action.inputs) {
			fields.add('input:$input');
			appendPath(fields, input, new Map(), buildRoot, digests);
		}
		for (content in action.contentInputs)
			fields.add('content:$content');
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		orderedDependencies.sort(Reflect.compare);
		for (dependency in orderedDependencies)
			fields.push('dependency:$dependency');
		return fields.digest();
	}

	/**
	 * The fingerprint an action that always runs (`alwaysRun`: CMake builds and the like, which check their own inputs) hands
	 * to the actions after it, taken once it ran: its command, its dependencies and what it produced. Hashing its inputs instead
	 * would mean walking a whole source tree (a UI package's is thousands of files) before every build, to learn what the
	 * delegated tool works out anyway.
	 *
	 * The declared outputs are identified by their content, through `digests`, whose stat cache only reads a file again when its
	 * size or times changed: a library relinked within the same second to the same size (timestamps are whole seconds) still
	 * gives the next actions new work, and one a delegated build left alone costs a stat. With each file output come the files
	 * beside it with the same extension that no other action of the plan produces (`otherOutputs`), such as the DLLs a CMake
	 * target leaves next to the libraries the manifest names. Those are identified by their stat signatures only: there can be
	 * many, and none is what the next actions were declared to use.
	 */
	public static function computeProduced(action:ExecutionAction, target:String, dependencies:Array<Null<String>>,
			otherOutputs:Map<String, Bool>, ?digests:ContentDigestCache):String {
		if (digests == null)
			digests = new ContentDigestCache();
		var fields = new FingerprintFields();
		fields.add("produced-v1");
		fields.add(action.id.key());
		fields.add(target);
		fields.add(action.description);
		switch action.action {
			case Process(command, arguments, cwd, environment):
				appendCommandLine(fields, command, arguments, cwd, environment);
			case Compiler(command, arguments, cwd, environment, _):
				appendCommandLine(fields, command, arguments, cwd, environment);
		}
		var seen = new Map<String, Bool>();
		for (output in action.outputs) {
			seen.set(Path.normalize(output), true);
			fields.add('output:$output');
			var file = FileSystem.exists(output) && !FileSystem.isDirectory(output);
			fields.add(file ? digests.file(output) : statSignature(output));
		}
		for (output in action.outputs) {
			if (action.directoryOutputs.indexOf(output) >= 0)
				continue;
			var directory = Path.directory(output), extension = Path.extension(output);
			if (extension == "" || directory == "" || !FileSystem.exists(directory)
				|| !FileSystem.isDirectory(directory))
				continue;
			var entries = FileSystem.readDirectory(directory);
			entries.sort(Reflect.compare);
			for (entry in entries) {
				var sibling = Path.normalize(Path.join([directory, entry]));
				if (Path.extension(entry) != extension || seen.exists(sibling) || otherOutputs.exists(sibling))
					continue;
				seen.set(sibling, true);
				fields.add('beside:$sibling');
				fields.add(statSignature(sibling));
			}
		}
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		orderedDependencies.sort(Reflect.compare);
		for (dependency in orderedDependencies)
			fields.push('dependency:$dependency');
		return fields.digest();
	}

	static function appendCommandLine(fields:FingerprintFields, command:String, arguments:Array<String>, cwd:String,
			environment:Map<String, String>):Void {
		fields.add('command:$command');
		fields.add('cwd:$cwd');
		for (argument in arguments)
			fields.add('argument:$argument');
		var keys = [for (key in environment.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys)
			fields.add('environment:$key=${environment.get(key)}');
	}

	static function statSignature(path:String):String {
		if (!FileSystem.exists(path))
			return "missing";
		if (FileSystem.isDirectory(path))
			return "directory";
		var stat = FileSystem.stat(path);
		return stat.size + ":" + stat.mtime.getTime() + ":" + stat.ctime.getTime();
	}

	/** Read the compiler's dependency report rather than guessing which source-root modules it loaded. */
	static function appendCompilerInputs(fields:FingerprintFields, arguments:Array<String>, buildRoot:String,
			digests:ContentDigestCache, compiledInputs:Bool):Void {
		for (argument in arguments) {
			if (!StringTools.startsWith(argument, "--inputs-output="))
				continue;
			var path = argument.substr("--inputs-output=".length);
			if (!FileSystem.exists(path)) {
				fields.add("missing-compiler-inputs");
				continue;
			}
			try {
				var rows:Array<Array<String>> = Json.parse(File.getContent(path));
				for (row in rows) {
					if (row.length != 3)
						throw new InternalError("Invalid compiler input row");
					fields.add("module:" + row[0]);
					if (!Path.isAbsolute(row[1])) {
						// Generated FFI modules have virtual paths; their interface/projection files are declared inputs.
						fields.add("generated:" + row[1]);
						fields.add(row[2]);
					} else if (compiledInputs) {
						// Save the bytes the compiler read, even if the file was edited during compilation.
						fields.push('file:${row[1]}');
						fields.push(row[2]);
					} else
						appendPath(fields, row[1], new Map(), buildRoot, digests);
				}
			} catch (_:Dynamic) {
				fields.add("invalid-compiler-inputs");
			}
		}
	}

	/** Portable identity for the global artifact cache; project-local paths are excluded. */
	public static function globalKey(action:ExecutionAction, target:String, dependencies:Array<Null<String>>,
			?digests:ContentDigestCache):String {
		if (digests == null)
			digests = new ContentDigestCache();
		var fields = new FingerprintFields();
		fields.add("artifact-action-v3");
		fields.add(action.id.key());
		fields.add(target);
		fields.add(action.description);
		for (output in action.outputs)
			fields.add(action.directoryOutputs.indexOf(output) >= 0 ? "output:directory" : "output:file");
		switch action.action {
			case Process(command, arguments, _, environment):
				appendPortableCommand(fields, command, arguments, environment, action, digests);
			case Compiler(command, arguments, _, environment, _):
				appendPortableCommand(fields, command, arguments, environment, action, digests);
		}
		var inputIndex = 0;
		for (input in action.inputs) {
			fields.push('input:$inputIndex');
			appendPortablePath(fields, input, "", new Map(), digests);
			inputIndex++;
		}
		for (content in action.contentInputs)
			fields.push('content:$content');
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		orderedDependencies.sort(Reflect.compare);
		for (dependency in orderedDependencies)
			fields.push('dependency:$dependency');
		return fields.digest();
	}

	public static function load(buildRoot:String, action:ExecutionAction):Null<String> {
		var path = recordPath(buildRoot, action);
		if (!FileSystem.exists(path))
			return null;
		try {
			var stored:StoredFingerprint = cast Json.parse(File.getContent(path));
			return stored.fingerprint;
		} catch (_:Dynamic) {
			return null;
		}
	}

	public static function save(buildRoot:String, action:ExecutionAction, fingerprint:String):Void {
		var path = recordPath(buildRoot, action),
			directory = Path.directory(path);
		Directories.ensure(directory);
		File.saveContent(path, Json.stringify({fingerprint: fingerprint}) + "\n");
	}

	/** Drops the recorded fingerprint, so no build takes outputs it is about to replace for up to date. */
	public static function forget(buildRoot:String, action:ExecutionAction):Void {
		var path = recordPath(buildRoot, action);
		if (FileSystem.exists(path))
			FileSystem.deleteFile(path);
	}

	public static function outputsExist(action:ExecutionAction):Bool {
		if (action.outputs.length == 0)
			return false;
		for (output in action.outputs)
			if (!action.outputExists(output))
				return false;
		return true;
	}

	static function recordPath(buildRoot:String, action:ExecutionAction):String
		return Path.join([buildRoot, ".haxeon", "actions", TextDigest.sha256(action.id.key()) + ".json"]);

	static function appendPath(fields:FingerprintFields, path:String, visitedDirectories:Map<String, Bool>,
			buildRoot:String, digests:ContentDigestCache):Void {
		if (!FileSystem.exists(path)) {
			fields.push('missing:$path');
			return;
		}
		if (FileSystem.isDirectory(path)) {
			fields.push('directory:$path');
			var canonicalDirectory = Path.normalize(FileSystem.fullPath(path));
			if (visitedDirectories.exists(canonicalDirectory)) {
				fields.push('directory-cycle:$canonicalDirectory');
				return;
			}
			visitedDirectories.set(canonicalDirectory, true);
			appendGitIdentity(fields, path);
			var entries = FileSystem.readDirectory(path);
			entries.sort(Reflect.compare);
			for (entry in entries) {
				var child = Path.join([path, entry]);
				if (ignoredDirectoryEntry(entry, child, buildRoot)) {
					fields.add('ignored:$entry');
					continue;
				}
				fields.push('entry:$child');
				appendPath(fields, child, visitedDirectories, buildRoot, digests);
			}
			return;
		}
		fields.push('file:$path');
		fields.push(digests.file(path));
	}

	/**
	 * The files `appendPath` hashes for `inputs`, by the same walk, so their digests can be taken side by side first
	 * (`ContentDigestCache.prefetch`). A compile's inputs are its sources and the compiler's (thousands of files); read one at a
	 * time, files no process has read yet cost several milliseconds each on Windows, where the virus scanner checks a file on
	 * its first read, and that wait overlaps when several reads are in flight.
	 */
	static function inputFiles(inputs:Array<String>, buildRoot:String):Array<String> {
		var files:Array<String> = [], visited = new Map<String, Bool>();
		try {
			for (input in inputs)
				collectFiles(input, buildRoot, visited, files);
		} catch (_:Dynamic) {}
		return files;
	}

	static function collectFiles(path:String, buildRoot:String, visited:Map<String, Bool>, files:Array<String>):Void {
		if (!FileSystem.exists(path))
			return;
		if (!FileSystem.isDirectory(path)) {
			files.push(path);
			return;
		}
		var canonical = Path.normalize(FileSystem.fullPath(path));
		if (visited.exists(canonical))
			return;
		visited.set(canonical, true);
		for (entry in FileSystem.readDirectory(path)) {
			var child = Path.join([path, entry]);
			if (!ignoredDirectoryEntry(entry, child, buildRoot))
				collectFiles(child, buildRoot, visited, files);
		}
	}

	static function appendPortablePath(fields:FingerprintFields, path:String, relative:String,
			visitedDirectories:Map<String, Bool>,
			digests:ContentDigestCache):Void {
		if (!FileSystem.exists(path)) {
			fields.push('missing:$relative');
			return;
		}
		if (FileSystem.isDirectory(path)) {
			fields.push('directory:$relative');
			var canonicalDirectory = Path.normalize(FileSystem.fullPath(path));
			if (visitedDirectories.exists(canonicalDirectory)) {
				fields.add('directory-cycle:$relative');
				return;
			}
			visitedDirectories.set(canonicalDirectory, true);
			appendGitIdentity(fields, path);
			var entries = FileSystem.readDirectory(path);
			entries.sort(Reflect.compare);
			for (entry in entries) {
				var child = Path.join([path, entry]);
				if (ignoredDirectoryEntry(entry, child, "")) {
					fields.add('ignored:$entry');
					continue;
				}
				appendPortablePath(fields, child, Path.join([relative, entry]), visitedDirectories, digests);
			}
			return;
		}
		fields.push('file:$relative:${digests.file(path)}');
	}

	static function appendCommand(fields:FingerprintFields, command:String, arguments:Array<String>, cwd:String,
			environment:Map<String, String>,
			digests:ContentDigestCache):Void {
		fields.add('command:$command');
		fields.add('cwd:${Path.normalize(FileSystem.fullPath(cwd))}');
		var executable = resolveTool(command);
		fields.add('tool:$executable');
		if (FileSystem.exists(executable) && !FileSystem.isDirectory(executable))
			fields.add('tool-content:${digests.file(executable)}');
		for (argument in arguments)
			fields.add('argument:$argument');
		for (name in [
			"PATH",
			"CC",
			"CXX",
			"AR",
			"CFLAGS",
			"CPPFLAGS",
			"LDFLAGS",
			"CPATH",
			"C_INCLUDE_PATH",
			"LIBRARY_PATH",
			"INCLUDE",
			"LIB",
			"LIBPATH",
			"SDKROOT",
			"MACOSX_DEPLOYMENT_TARGET"
		]) {
			var value = ProcessRunner.environmentValue(name);
			if (value != null)
				fields.add('inherited:$name=$value');
		}
		var keys = [for (key in environment.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys)
			fields.add('environment:$key=${environment.get(key)}');
	}

	static function appendPortableCommand(fields:FingerprintFields, command:String, arguments:Array<String>,
			environment:Map<String, String>,
			action:ExecutionAction, digests:ContentDigestCache):Void {
		fields.add('command:${Path.withoutDirectory(command)}');
		var executable = resolveTool(command);
		if (FileSystem.exists(executable) && !FileSystem.isDirectory(executable))
			fields.add('tool-content:${digests.file(executable)}');
		for (argument in arguments)
			fields.add('argument:${portableArgument(argument, action)}');
		var keys = [for (key in environment.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys)
			fields.add('environment:$key=${portableArgument(environment.get(key), action)}');
	}

	static function ignoredDirectoryEntry(name:String, path:String, buildRoot:String):Bool {
		if (!FileSystem.isDirectory(path))
			return name == ".git";
		if (name == ".git" || name == ".tools" || name == "build" || name == "out"
			|| StringTools.startsWith(name, "cmake-build-"))
			return true;
		if (buildRoot == null || buildRoot.length == 0)
			return false;
		if (!FileSystem.exists(buildRoot))
			return false;
		return Path.normalize(FileSystem.fullPath(path)) == Path.normalize(FileSystem.fullPath(buildRoot));
	}

	static function appendGitIdentity(fields:FingerprintFields, directory:String):Void {
		var marker = Path.join([directory, ".git"]);
		if (!FileSystem.exists(marker))
			return;
		try {
			var gitDirectory = marker;
			if (!FileSystem.isDirectory(marker)) {
				var markerContent = StringTools.trim(File.getContent(marker));
				if (!StringTools.startsWith(markerContent, "gitdir:"))
					return;
				var configured = StringTools.trim(markerContent.substr(7));
				gitDirectory = Path.normalize(Path.isAbsolute(configured) ? configured : Path.join([
					directory,
					configured
				]));
			}
			var headPath = Path.join([gitDirectory, "HEAD"]);
			if (!FileSystem.exists(headPath))
				return;
			var head = StringTools.trim(File.getContent(headPath)),
				revision = head;
			if (StringTools.startsWith(head, "ref:")) {
				var reference = StringTools.trim(head.substr(4)),
					referencePath = Path.join([gitDirectory, reference]);
				if (FileSystem.exists(referencePath))
					revision = StringTools.trim(File.getContent(referencePath));
				else {
					var packed = Path.join([gitDirectory, "packed-refs"]);
					if (FileSystem.exists(packed))
						for (line in File.getContent(packed).split("\n"))
							if (!StringTools.startsWith(line, "#")
								&& !StringTools.startsWith(line, "^")
								&& StringTools.endsWith(line, ' $reference')) {
								revision = line.substr(0, line.indexOf(" "));
								break;
							}
				}
			}
			fields.add('git:$revision');
		} catch (_:Dynamic) {}
	}

	static function portableArgument(argument:String, action:ExecutionAction):String {
		var result = argument;
		for (output in action.outputs)
			result = StringTools.replace(result, output, "<output>");
		for (input in action.inputs)
			result = StringTools.replace(result, input, "<input>");
		if (Path.isAbsolute(result))
			return "<path>";
		return result;
	}

	static function resolveTool(command:String):String {
		if (Path.isAbsolute(command) || command.indexOf("/") >= 0 || command.indexOf("\\") >= 0)
			return FileSystem.exists(command) ? FileSystem.fullPath(command) : command;
		var path = ProcessRunner.environmentValue("PATH");
		if (path == null)
			return command;
		var extensions = ProcessRunner.environmentValue("PATHEXT"),
			suffixes = Sys.systemName() == "Windows"
				? [""].concat((extensions == null ? ".COM;.EXE;.BAT;.CMD" : extensions).split(";")) : [""];
		for (directory in path.split(Sys.systemName() == "Windows" ? ";" : ":"))
			for (suffix in suffixes) {
				var candidate = Path.join([directory, command + suffix]);
				if (FileSystem.exists(candidate) && !FileSystem.isDirectory(candidate))
					return FileSystem.fullPath(candidate);
			}
		return command;
	}
}
