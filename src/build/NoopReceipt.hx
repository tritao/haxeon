package build;

import build.execution.ActionFingerprint;
import build.execution.AtomicFile;
import build.execution.DigestStore;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import build.execution.FileStats;
import compiler.core.Paths;
import compiler.core.TextDigest;
import compiler.core.WideDigest;
import platform.HostFiles;
import platform.HostSystem;
import project.PackageManifest;
import project.ResolvedProject;
import project.Sdk;
import std.bytes.Bytes;
import std.process.Environment;
import std.text.StringBuilder;
import std.time.Clock;

/** What the command that found everything up to date printed, which its repeat prints again. */
typedef NoopSummary = {
	/** The root package's name, and the target's and build mode's as the first line gives them. */
	final name:String;

	final target:String;
	final mode:String;

	/** What the last line names. */
	final output:String;
}

/**
 * Proof that a build command has nothing to do, checked without resolving the project, planning or fingerprinting.
 *
 * A build that found every action up to date records what that answer was made of: its command line and environment, and the
 * status of every file and directory it read. While all of that is as recorded, the same command has the same answer, which
 * then costs one `stat()` per path. Anything else (a file written, added or removed, another flag, variable or compiler)
 * leaves the command to the full build, which records again.
 *
 * Only a build whose dependencies are all known here is recorded: one compile, of packages found by path, with no native
 * code, FFI imports, generators or app runner (`eligible`). A file is trusted only once it had settled before the build began
 * to look at it, the rule of every persistent digest (`ContentDigestCache`): times are whole seconds, so a younger file could
 * be written again behind an unchanged status. Windows lets a writer put a directory's times back unnoticed, so there nothing
 * is recorded.
 */
class NoopReceipt {
	static inline final FORMAT = "noop-receipt-1";

	/** The same margin as `ContentDigestCache.racyMarginSeconds`. */
	static inline final SETTLE_SECONDS = 3.0;

	/** How many threads share the `stat()` calls of a long list; part of what a recorded signature means. */
	static inline final SLICES = 4;

	static inline final PATHS_PER_THREAD = 256;

	/** The variables beside `ActionFingerprint.INHERITED_ENVIRONMENT` that choose what a build does or where it looks. */
	static final ENVIRONMENT = [
		"HAXEON_COMPILER_SOURCE",
		"HAXEON_SELF_HOSTED",
		"HAXEON_EXECUTOR",
		"HOME",
		"USERPROFILE",
		"PATHEXT",
		"PROCESSOR_ARCHITECTURE",
		"HOSTTYPE",
		"MACHTYPE"
	];

	final home:String;
	final file:String;

	/** What a receipt must begin with to answer this command: everything it depends on but the file system. */
	final header:String;

	/** Seconds since the epoch, read before the command looked at any file; replaceable so a test can age files. */
	public var startedAt:Float = Clock.unixTime();

	/** The receipt of the command `arguments` run in `directory` with the SDK at `home`, kept beside `store` (the user's). */
	public function new(home:String, directory:String, arguments:Array<String>, ?store:DigestStore) {
		this.home = home;
		var command = new StringBuilder();
		function field(value:String):Void
			command.append('${value.byteLength()}:$value\n');
		field(home);
		field(directory);
		for (argument in arguments)
			field(argument);
		var identity = command.toString();
		file = (store == null ? DigestStore.shared() : store).beside("noop-" + TextDigest.sha256(identity));
		var variables = new StringBuilder();
		for (name in ActionFingerprint.INHERITED_ENVIRONMENT.concat(ENVIRONMENT)) {
			var value = Environment.variable(name);
			variables.append(value == null ? '-\n' : '${value.byteLength()}:$value\n');
		}
		header = '$FORMAT\n$identity${variables.toString()}\n';
	}

	/** The summary of the recorded build when everything it read is as it was, else null. */
	public function recall():Null<NoopSummary> {
		try {
			if (!HostFiles.exists(file))
				return null;
			var text = HostFiles.readText(file);
			if (!text.startsWith(header))
				return null;
			var lines = text.removePrefix(header).split("\n"), at = 0;
			function next():String
				return lines[at++];
			var summary:NoopSummary = {
				name: next(),
				target: next(),
				mode: next(),
				output: next()
			};
			// Which workspace file a manifest inherits from depends on the directories above it, which are not tracked.
			for (_ in 0...parseCount(next())) {
				var manifest = next(), workspace = next();
				if ((PackageManifest.workspaceFileOf(manifest) ?? "") != workspace)
					return null;
			}
			// The project's files, then the toolchain's: an edit of the project is found before the compiler's sources are asked.
			for (_ in 0...2) {
				var signature = next(), count = parseCount(next()), paths = lines.slice(at, at + count);
				at += count;
				if (paths.length != count || signatureOf(paths).signature != signature)
					return null;
			}
			return summary;
		} catch (_:Exception) {
			return null;
		}
	}

	/**
	 * Records that the command which built `plan` of `project` found every action up to date. Nothing is recorded when what the
	 * build read is not all known, or some of it changed too recently to be told apart from a later change.
	 */
	public function record(summary:NoopSummary, project:ResolvedProject, environment:BuildEnvironment,
			plan:ExecutionPlan):Void {
		try {
			if (HostSystem.isWindows() || !eligible(project, plan))
				return;
			var manifests:Array<{path:String, workspace:String}> = [];
			for (resolvedPackage in project.packages.packages) {
				var workspace = PackageManifest.workspaceFileOf(resolvedPackage.manifestPath) ?? "";
				// A workspace resolves dependencies by scanning its members, which is not tracked.
				if (workspace != "" && project.packages.packages.length > 1)
					return;
				manifests.push({path: resolvedPackage.manifestPath, workspace: workspace});
			}
			var action = plan.actions[0], settledBefore = startedAt - SETTLE_SECONDS;
			// Right after a compile its outputs are too young: found out from them alone, before anything is listed.
			if (signatureOf(action.outputs).newest > settledBefore)
				return;
			var projectPaths = new TrackedPaths(), toolPaths = new TrackedPaths();
			for (resolvedPackage in project.packages.packages) {
				var root = resolvedPackage.root, manifest = resolvedPackage.manifestPath;
				projectPaths.require(manifest);
				// Files that may appear beside the manifest and change the resolution. The directory itself is not tracked: a
				// build writes below it, and so may the digest store.
				projectPaths.allow(Paths.join([root, PackageManifest.TOML_NAME]));
				projectPaths.allow(Paths.join([root, PackageManifest.JSON_NAME]));
				projectPaths.allow(Paths.join([Paths.directory(manifest), "haxeon.lock"]));
				for (sourceRoot in resolvedPackage.sourceRoots)
					for (path in AotCompiler.tree(sourceRoot))
						projectPaths.require(path);
				for (source in resolvedPackage.sources)
					projectPaths.require(source);
			}
			for (manifest in manifests)
				if (manifest.workspace != "")
					projectPaths.require(manifest.workspace);
			for (output in action.outputs)
				projectPaths.require(output);
			projectPaths.require(ActionFingerprint.recordPath(environment.buildRoot, action));
			if (!addCompiledInputs(action, projectPaths))
				return;

			toolPaths.require(Paths.join([home, Sdk.MANIFEST]));
			var binaries = HashLinkPath.directory(home);
			for (name in ["hl", "haxeon-cli.hl", "haxeon-cli-aot"])
				toolPaths.allow(Paths.join([binaries, name]));
			for (input in action.inputs)
				if (HostFiles.isDirectory(input))
					for (path in AotCompiler.tree(input))
						toolPaths.require(path);
				else
					toolPaths.require(input);
			var configured = Environment.variable("HAXEON_COMPILER_SOURCE"),
				compilerSource = configured == null || configured == "" ? AotCompiler.sources(home) : configured;
			if (compilerSource != null) {
				for (entry in CompilerSources.PACKAGES)
					toolPaths.allow(Paths.join([CompilerSources.checkout(compilerSource), entry.path]));
				for (path in AotCompiler.sourceTree(home, compilerSource))
					toolPaths.require(path);
			}

			var text = new StringBuilder();
			text.append(header);
			for (line in [
				summary.name,
				summary.target,
				summary.mode,
				summary.output,
				'${manifests.length}'
			])
				if (!appendLine(text, line))
					return;
			for (manifest in manifests)
				if (!appendLine(text, manifest.path) || !appendLine(text, manifest.workspace))
					return;
			for (tracked in [projectPaths, toolPaths]) {
				var found = signatureOf(tracked.paths);
				// A required path that is gone was removed after the build read it.
				if (found.newest > settledBefore || tracked.missingRequired(found.missing))
					return;
				text.append('${found.signature}\n${tracked.paths.length}\n');
				for (path in tracked.paths)
					if (!appendLine(text, path))
						return;
			}
			AtomicFile.writeText(file, text.toString());
		} catch (_:Exception) {}
	}

	/** Whether everything a build of `project` reads is something `record` tracks. */
	static function eligible(project:ResolvedProject, plan:ExecutionPlan):Bool {
		if (project.manifest.app != null || project.manifest.workspace.length > 0 || plan.actions.length != 1
			|| !plan.actions[0].action.match(Compiler(_, _, _, _, _)))
			return false;
		for (resolvedPackage in project.packages.packages) {
			if (!resolvedPackage.source.match(Path(_)))
				return false;
			if (resolvedPackage.manifest.native != null || resolvedPackage.nativeSources.length > 0
				|| resolvedPackage.ffiImports.length > 0 || resolvedPackage.ffiAudits.length > 0
				|| resolvedPackage.generators.length > 0)
				return false;
		}
		return true;
	}

	/** Adds the files the compiler read, from its report; false when there is no report to read them from. */
	static function addCompiledInputs(action:ExecutionAction, into:TrackedPaths):Bool {
		switch action.action {
			case Compiler(_, arguments, _, _, _):
				for (argument in arguments)
					if (argument.startsWith("--inputs-output=")) {
						var report = HostFiles.readText(argument.removePrefix("--inputs-output="));
						for (row in ActionFingerprint.compilerInputRows(report))
							if (row.length != 3)
								return false;
							else if (Paths.isAbsolute(row[1]))
								into.require(row[1]);
						return true;
					}
			case Process(_, _, _, _) | InProcess(_, _):
		}
		return false;
	}

	static function appendLine(text:StringBuilder, line:String):Bool {
		if (line.contains("\n"))
			return false;
		text.append(line);
		text.append("\n");
		return true;
	}

	static function parseCount(text:String):Int
		return switch Int.parse(text) {
			case Ok(count): count;
			case Err(_): throw new Exception("truncated receipt");
		};

	/**
	 * One signature of the statuses of `paths`, with the newest time among them and the indices of those that have none. A long
	 * list is shared among `SLICES` threads, each with a digest of its own.
	 */
	static function signatureOf(paths:Array<String>):{signature:String, newest:Float, missing:Array<Int>} {
		var slices:Array<SliceStatus> = [for (_ in 0...SLICES) new SliceStatus()],
			finished = new std.thread.Semaphore(),
			spawned = 0;
		if (paths.length >= SLICES * PATHS_PER_THREAD)
			for (slice in 1...SLICES)
				try {
					std.thread.Thread.spawn("sys.thread", () -> {
						try
							slices[slice].read(paths, slice, SLICES)
						catch (_:Exception) {}
						finished.release();
					});
					spawned++;
				} catch (_:Exception) {
					break;
				}
		slices[0].read(paths, 0, SLICES);
		for (slice in spawned + 1...SLICES)
			slices[slice].read(paths, slice, SLICES);
		for (_ in 0...spawned)
			finished.acquire();
		var signature = new StringBuilder(), newest = 0.0, missing:Array<Int> = [];
		for (slice in slices) {
			// A slice a failed thread left unread gives a signature no complete one has.
			if (!slice.complete)
				throw new Exception("cannot read file statuses");
			var digest = slice.digest;
			signature.append('${digest.first}.${digest.second}.${digest.third}.${digest.fourth};');
			if (slice.newest > newest)
				newest = slice.newest;
			for (index in slice.missing)
				missing.push(index);
		}
		return {signature: signature.toString(), newest: newest, missing: missing};
	}
}

/** The paths of a receipt, each once, and which of them must exist for it to be recorded. */
private class TrackedPaths {
	public final paths:Array<String> = [];

	final known:Map<String, Int> = [];
	final required:Map<Int, Bool> = [];

	public function new() {}

	/** A path the build read. */
	public function require(path:String):Void
		required.set(allow(path), true);

	/** A path the build looked for, which may be missing: its appearing changes the answer. */
	public function allow(path:String):Int {
		var index = known.get(path);
		if (index != null)
			return index;
		known.set(path, paths.length);
		paths.push(path);
		return paths.length - 1;
	}

	public function missingRequired(missing:Array<Int>):Bool {
		for (index in missing)
			if (required.exists(index))
				return true;
		return false;
	}
}

/** The statuses of every `slices`th path of a list, digested. */
private class SliceStatus {
	public final digest = new WideDigest();
	public final missing:Array<Int> = [];
	public var newest = 0.0;
	public var complete = false;

	public function new() {}

	public function read(paths:Array<String>, slice:Int, slices:Int):Void {
		var stat = new FileStats(), index = slice;
		while (index < paths.length) {
			if (stat.read(paths[index])) {
				var modified = stat.modified(), changed = stat.changed();
				digest.int(stat.size());
				digest.int(stat.inode());
				digest.int(stat.device());
				digest.int(modified.toInt());
				digest.int(changed.toInt());
				if (modified > newest)
					newest = modified;
				if (changed > newest)
					newest = changed;
			} else {
				digest.int(-1);
				missing.push(index);
			}
			index += slices;
		}
		digest.finish();
		complete = true;
	}
}
