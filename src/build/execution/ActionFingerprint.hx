package build.execution;

import compiler.core.InputsLine;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.HostFiles;
import platform.HostSystem;
import std.fs.Files;
import std.process.Environment;
import std.text.StringBuilder;
import std.text.TextCursor;

private enum WalkToken {
	Field(value:String);
	FileDigest(path:String);
}

private class FingerprintFields {
	final buffer:StringBuilder = new StringBuilder();

	public function new() {}

	public function add(value:String):Void {
		buffer.append('${value.byteLength()}');
		buffer.append(":");
		buffer.append(value);
		buffer.append("\n");
	}

	public inline function push(value:String):Void
		add(value);

	public function digest():String
		return TextDigest.sha256(buffer.toString());
}

/** Conservative project-local fingerprints for process actions. */
class ActionFingerprint {
	/** The environment variables a command takes from the process, which its fingerprint names. */
	public static final INHERITED_ENVIRONMENT = [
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
	];

	public static function compute(action:ExecutionAction, buildRoot:String, target:String,
			dependencies:Array<Null<String>>,
			?digests:ContentDigestCache, compiledInputs:Bool = false):String {
		if (digests == null)
			digests = new ContentDigestCache();
		var fields = new FingerprintFields();
		fields.add("action-v5");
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
				appendCompilerInputs(fields, arguments, digests, compiledInputs);
			case InProcess(arguments, _):
				appendArguments(fields, arguments);
		}
		// Walk the inputs once, then resolve all discovered file digests in one pass (only hashing uncached misses in parallel).
		var tokens:Array<WalkToken> = [], files:Array<String> = [];
		for (input in action.inputs) {
			tokens.push(Field('input:$input'));
			collectInputWalk(input, new Map(), buildRoot, tokens, files);
		}
		var resolved = digests.resolveAll(files), fileIndex = 0;
		for (token in tokens)
			switch token {
				case Field(value):
					fields.add(value);
				case FileDigest(path):
					var digest = resolved[fileIndex++];
					fields.push(digest != null ? digest : digests.file(path));
			}
		for (content in action.contentInputs)
			fields.add('content:$content');
		var deferred = action.deferredContent;
		if (deferred != null)
			fields.add('content:${deferred()}');
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		std.Comparison.sort(orderedDependencies);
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
			case InProcess(arguments, _):
				appendArguments(fields, arguments);
		}
		var seen = new Map<String, Bool>(), normalizedOthers = new Map<String, Bool>();
		for (path in otherOutputs.keys())
			if (otherOutputs.get(path) == true)
				normalizedOthers.set(outputKey(path), true);
		for (output in action.outputs) {
			seen.set(outputKey(output), true);
			fields.add('output:$output');
			var file = HostFiles.exists(output) && !HostFiles.isDirectory(output);
			fields.add(file ? digests.file(output) : statSignature(output));
		}
		for (output in action.outputs) {
			if (action.directoryOutputs.indexOf(output) >= 0)
				continue;
			var directory = Paths.directory(output), extension = producedExtension(output);
			if (extension == "" || directory == "" || !HostFiles.exists(directory)
				|| !HostFiles.isDirectory(directory))
				continue;
			var entries = HostFiles.readDirectory(directory);
			std.Comparison.sort(entries);
			for (entry in entries) {
				var sibling = Paths.normalize(Paths.join([directory, entry])), siblingKey = outputKey(sibling);
				if (producedExtension(entry) != extension || seen.exists(siblingKey)
					|| normalizedOthers.exists(siblingKey))
					continue;
				seen.set(siblingKey, true);
				fields.add('beside:$sibling');
				fields.add(statSignature(sibling));
			}
		}
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		std.Comparison.sort(orderedDependencies);
		for (dependency in orderedDependencies)
			fields.push('dependency:$dependency');
		return fields.digest();
	}

	/** Whether `name` ends with `.so.<digits>(.<digits>)*` (Linux versioned shared libraries), without mutable shared EReg state. */
	static function isVersionedSo(name:String):Bool {
		var found = name.find(".so.");
		while (found != null) {
			var version = new TextCursor(name, found);
			version.skipText(".so.");
			var valid = !version.atEnd(), sawDigit = false;
			while (!version.atEnd()) {
				var code = version.advance();
				if (code >= "0".code && code <= "9".code)
					sawDigit = true;
				else if (code == ".".code && sawDigit)
					sawDigit = false;
				else {
					valid = false;
					break;
				}
			}
			if (valid && sawDigit)
				return true;
			found = name.find(".so.", name.indexAfter(found));
		}
		return false;
	}

	/** File extension for `computeProduced` sibling matching: treats Linux versioned `.so.*` libraries as `so`. */
	static function producedExtension(path:String):String {
		var name = Paths.withoutDirectory(path);
		if (isVersionedSo(name))
			return "so";
		var extension = Paths.extension(name);
		return HostSystem.isWindows() ? extension.toLowerCase() : extension;
	}

	static function outputKey(path:String):String {
		var normalized = Paths.normalize(path);
		return HostSystem.isWindows() ? normalized.toLowerCase() : normalized;
	}

	static function appendArguments(fields:FingerprintFields, arguments:Array<String>):Void
		for (argument in arguments)
			fields.add('argument:$argument');

	static function appendCommandLine(fields:FingerprintFields, command:String, arguments:Array<String>, cwd:String,
			environment:Map<String, String>):Void {
		fields.add('command:$command');
		fields.add('cwd:$cwd');
		appendArguments(fields, arguments);
		var keys = [for (key in environment.keys()) key];
		std.Comparison.sort(keys);
		for (key in keys)
			fields.add('environment:$key=${environment.get(key)}');
	}

	static function statSignature(path:String):String {
		if (!HostFiles.exists(path))
			return "missing";
		if (HostFiles.isDirectory(path))
			return "directory";
		var stat = HostFiles.status(path);
		return stat.size + ":" + stat.modifiedMilliseconds + ":" + stat.changedMilliseconds;
	}

	/**
	 * Read the compiler's dependency report rather than guessing which source-root modules it loaded. The report names each file
	 * with the digest of the bytes the compiler read, so it stands for them all while every file still has that content, and with
	 * `compiledInputs` even if a file was edited during the compilation; otherwise a file that differs is named beside it.
	 */
	static function appendCompilerInputs(fields:FingerprintFields, arguments:Array<String>, digests:ContentDigestCache,
			compiledInputs:Bool):Void {
		for (argument in arguments) {
			if (!argument.startsWith("--inputs-output="))
				continue;
			var path = argument.removePrefix("--inputs-output=");
			if (!HostFiles.exists(path)) {
				fields.add("missing-compiler-inputs");
				continue;
			}
			try {
				var report = HostFiles.readBytes(path), reported = std.crypto.Sha256.digest(report).toHex();
				if (compiledInputs) {
					fields.add('compiler-inputs:$reported');
					continue;
				}
				var rows = compilerInputRows(report.toString()),
					files:Array<String> = [],
					expected:Array<String> = [];
				for (row in rows) {
					if (row.length != 3)
						throw new InternalError("Invalid compiler input row");
					// Generated FFI modules have virtual paths; their interface/projection files are declared inputs.
					if (Paths.isAbsolute(row[1])) {
						files.push(row[1]);
						expected.push(row[2]);
					}
				}
				// The value for files that differ is only ever compared with the report's own, so one of them is enough.
				function differing(index:Int, digest:Null<String>):String {
					var changed = new FingerprintFields();
					changed.add(reported);
					changed.add(files[index]);
					changed.add(digest ?? "missing");
					return changed.digest();
				}
				var current = digests.derived('compiler inputs of ${HostFiles.fullPath(path)}', reported, files,
					found -> {
						for (index in 0...files.length)
							if (found[index] != expected[index])
								return differing(index, found[index]);
						return reported;
					}, (index, digest) -> digest == expected[index] ? null : differing(index, digest), true);
				fields.add('compiler-inputs:$current');
			} catch (_:Exception) {
				fields.add("invalid-compiler-inputs");
			}
		}
	}

	/**
	 * The rows of a compiler's inputs report (`compiler.driver.InputsReport`), `[name, path, digest]` each. A row of another
	 * length is left for the caller to reject; a report cut off inside its last line is rejected here.
	 */
	public static function compilerInputRows(text:String):Array<Array<String>> {
		if (text == "")
			return [];
		if (!text.endsWith("\n"))
			throw new InternalError("Truncated compiler inputs report");
		var rows = [for (line in text.removeSuffix("\n").split("\n")) line.split("\t")];
		if (text.contains("%"))
			for (row in rows)
				if (row.length == 3)
					row[1] = InputsLine.unescapePath(row[1]);
		return rows;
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
			case InProcess(arguments, _):
				appendArguments(fields, [for (argument in arguments) portableArgument(argument, action)]);
		}
		var inputIndex = 0;
		for (input in action.inputs) {
			fields.push('input:$inputIndex');
			appendPortablePath(fields, input, "", new Map(), digests);
			inputIndex++;
		}
		for (content in action.contentInputs)
			fields.push('content:$content');
		var deferred = action.deferredContent;
		if (deferred != null)
			fields.push('content:${deferred()}');
		var orderedDependencies = action.fingerprintDependencies ? dependencies.copy() : [];
		std.Comparison.sort(orderedDependencies);
		for (dependency in orderedDependencies)
			fields.push('dependency:$dependency');
		return fields.digest();
	}

	public static function load(buildRoot:String, action:ExecutionAction):Null<String> {
		var path = recordPath(buildRoot, action);
		if (!HostFiles.exists(path))
			return null;
		try {
			var record = JsonText.read(HostFiles.readText(path));
			return record == null ? null : JsonText.textOf(record.field("fingerprint"));
		} catch (_:Exception) {
			return null;
		}
	}

	public static function save(buildRoot:String, action:ExecutionAction, fingerprint:String):Void {
		var path = recordPath(buildRoot, action),
			directory = Paths.directory(path);
		Files.createDirectory(directory).unwrap();
		var record = JsonText.writer().beginObject().name("fingerprint").string(fingerprint).endObject();
		HostFiles.writeText(path, record.toString() + "\n");
	}

	/** Drops the recorded fingerprint, so no build takes outputs it is about to replace for up to date. */
	public static function forget(buildRoot:String, action:ExecutionAction):Void {
		var path = recordPath(buildRoot, action);
		if (HostFiles.exists(path))
			HostFiles.deleteFile(path);
	}

	public static function outputsExist(action:ExecutionAction):Bool {
		if (action.outputs.length == 0)
			return false;
		for (output in action.outputs)
			if (!action.outputExists(output))
				return false;
		return true;
	}

	/** Where `save` keeps the fingerprint of `action`. */
	public static function recordPath(buildRoot:String, action:ExecutionAction):String
		return Paths.join([buildRoot, ".haxeon", "actions", TextDigest.sha256(action.id.key()) + ".json"]);

	/**
	 * Walks `path` once, recording the exact sequence of fingerprint tokens and collecting all regular files to digest via
	 * `ContentDigestCache.resolveAll`, so warm builds neither walk nor `stat()` the tree twice.
	 */
	static function collectInputWalk(path:String, visitedDirectories:Map<String, Bool>, buildRoot:String,
			tokens:Array<WalkToken>, files:Array<String>):Void {
		if (!HostFiles.exists(path)) {
			tokens.push(Field('missing:$path'));
			return;
		}
		if (HostFiles.isDirectory(path)) {
			tokens.push(Field('directory:$path'));
			var canonicalDirectory = Paths.normalize(HostFiles.fullPath(path));
			if (visitedDirectories.exists(canonicalDirectory)) {
				tokens.push(Field('directory-cycle:$canonicalDirectory'));
				return;
			}
			visitedDirectories.set(canonicalDirectory, true);
			var git = gitIdentity(path);
			if (git != null)
				tokens.push(Field('git:$git'));
			var entries = HostFiles.readDirectory(path);
			std.Comparison.sort(entries);
			for (entry in entries) {
				var child = Paths.join([path, entry]);
				if (ignoredDirectoryEntry(entry, child, buildRoot)) {
					tokens.push(Field('ignored:$entry'));
					continue;
				}
				tokens.push(Field('entry:$child'));
				collectInputWalk(child, visitedDirectories, buildRoot, tokens, files);
			}
			return;
		}
		tokens.push(Field('file:$path'));
		tokens.push(FileDigest(path));
		files.push(path);
	}

	static function appendPortablePath(fields:FingerprintFields, path:String, relative:String,
			visitedDirectories:Map<String, Bool>,
			digests:ContentDigestCache):Void {
		if (!HostFiles.exists(path)) {
			fields.push('missing:$relative');
			return;
		}
		if (HostFiles.isDirectory(path)) {
			fields.push('directory:$relative');
			var canonicalDirectory = Paths.normalize(HostFiles.fullPath(path));
			if (visitedDirectories.exists(canonicalDirectory)) {
				fields.add('directory-cycle:$relative');
				return;
			}
			visitedDirectories.set(canonicalDirectory, true);
			appendGitIdentity(fields, path);
			var entries = HostFiles.readDirectory(path);
			std.Comparison.sort(entries);
			for (entry in entries) {
				var child = Paths.join([path, entry]);
				if (ignoredDirectoryEntry(entry, child, "")) {
					fields.add('ignored:$entry');
					continue;
				}
				appendPortablePath(fields, child, Paths.join([relative, entry]), visitedDirectories, digests);
			}
			return;
		}
		fields.push('file:$relative:${digests.file(path)}');
	}

	static function appendCommand(fields:FingerprintFields, command:String, arguments:Array<String>, cwd:String,
			environment:Map<String, String>,
			digests:ContentDigestCache):Void {
		fields.add('command:$command');
		fields.add('cwd:${Paths.normalize(HostFiles.fullPath(cwd))}');
		var executable = resolveTool(command);
		fields.add('tool:$executable');
		if (HostFiles.exists(executable) && !HostFiles.isDirectory(executable))
			fields.add('tool-content:${digests.file(executable)}');
		appendArguments(fields, arguments);
		for (name in INHERITED_ENVIRONMENT) {
			var value = Environment.variable(name);
			if (value != null)
				fields.add('inherited:$name=$value');
		}
		var keys = [for (key in environment.keys()) key];
		std.Comparison.sort(keys);
		for (key in keys)
			fields.add('environment:$key=${environment.get(key)}');
	}

	static function appendPortableCommand(fields:FingerprintFields, command:String, arguments:Array<String>,
			environment:Map<String, String>,
			action:ExecutionAction, digests:ContentDigestCache):Void {
		fields.add('command:${Paths.withoutDirectory(command)}');
		var executable = resolveTool(command);
		if (HostFiles.exists(executable) && !HostFiles.isDirectory(executable))
			fields.add('tool-content:${digests.file(executable)}');
		for (argument in arguments)
			fields.add('argument:${portableArgument(argument, action)}');
		var keys = [for (key in environment.keys()) key];
		std.Comparison.sort(keys);
		for (key in keys) {
			var value = environment.get(key);
			if (value != null)
				fields.add('environment:$key=${portableArgument(value, action)}');
		}
	}

	/**
	 * Whether a directory walk skips `name` at `path`: version control, installed tools, CMake trees, the build root,
	 * and a project's `build` and `out` directories, beside its manifest. A `build` or `out` directory anywhere else is
	 * ordinary input, as this compiler's own `src/build` is.
	 */
	static function ignoredDirectoryEntry(name:String, path:String, buildRoot:String):Bool {
		if (!HostFiles.isDirectory(path))
			return name == ".git";
		if (name == ".git" || name == ".tools" || name.startsWith("cmake-build-"))
			return true;
		if ((name == "build" || name == "out") && besideManifest(path))
			return true;
		if (buildRoot == null || buildRoot.isEmpty())
			return false;
		if (!HostFiles.exists(buildRoot))
			return false;
		return Paths.normalize(HostFiles.fullPath(path)) == Paths.normalize(HostFiles.fullPath(buildRoot));
	}

	/** Whether the directory of `path` holds a project's manifest: haxeon.toml, or only alternates such as haxeon.checks.toml. */
	static function besideManifest(path:String):Bool {
		var directory = Paths.directory(path);
		return HostFiles.exists(Paths.join([directory, project.PackageManifest.TOML_NAME]))
			|| HostFiles.readDirectory(directory).any(name -> project.PackageManifest.variantOf(name) != null);
	}

	static function appendGitIdentity(fields:FingerprintFields, directory:String):Void {
		var revision = gitIdentity(directory);
		if (revision != null)
			fields.add('git:$revision');
	}

	static function gitIdentity(directory:String):Null<String> {
		var marker = Paths.join([directory, ".git"]);
		if (!HostFiles.exists(marker))
			return null;
		try {
			var gitDirectory = marker;
			if (!HostFiles.isDirectory(marker)) {
				var markerContent = HostFiles.readText(marker).trim();
				if (!markerContent.startsWith("gitdir:"))
					return null;
				var configured = markerContent.removePrefix("gitdir:").trim();
				gitDirectory = Paths.normalize(Paths.isAbsolute(configured) ? configured : Paths.join([
					directory,
					configured
				]));
			}
			var headPath = Paths.join([gitDirectory, "HEAD"]);
			if (!HostFiles.exists(headPath))
				return null;
			var head = HostFiles.readText(headPath).trim(),
				revision = head;
			if (head.startsWith("ref:")) {
				var reference = head.removePrefix("ref:").trim(),
					referencePath = Paths.join([gitDirectory, reference]);
				if (HostFiles.exists(referencePath))
					revision = HostFiles.readText(referencePath).trim();
				else {
					var packed = Paths.join([gitDirectory, "packed-refs"]);
					if (HostFiles.exists(packed))
						for (line in HostFiles.readText(packed).split("\n"))
							if (!line.startsWith("#")
								&& !line.startsWith("^")
								&& line.endsWith(' $reference')) {
								revision = line.splitOnce(" ")?.before ?? "";
								break;
							}
				}
			}
			return revision;
		} catch (_:Exception) {
			return null;
		}
	}

	static function portableArgument(argument:String, action:ExecutionAction):String {
		var result = argument;
		for (output in action.outputs)
			if (output != "")
				result = result.replace(output, "<output>");
		for (input in action.inputs)
			if (input != "")
				result = result.replace(input, "<input>");
		if (Paths.isAbsolute(result))
			return "<path>";
		return result;
	}

	static function resolveTool(command:String):String {
		if (Paths.isAbsolute(command) || command.contains("/") || command.contains("\\"))
			return HostFiles.exists(command) ? HostFiles.fullPath(command) : command;
		var path = Environment.variable("PATH");
		if (path == null)
			return command;
		var extensions = Environment.variable("PATHEXT"),
			suffixes = HostSystem.isWindows()
				? [""].concat((extensions == null ? ".COM;.EXE;.BAT;.CMD" : extensions).split(";")) : [""];
		for (directory in path.split(HostSystem.isWindows() ? ";" : ":"))
			for (suffix in suffixes) {
				var candidate = Paths.join([directory, command + suffix]);
				if (HostFiles.exists(candidate) && !HostFiles.isDirectory(candidate))
					return HostFiles.fullPath(candidate);
			}
		return command;
	}
}
