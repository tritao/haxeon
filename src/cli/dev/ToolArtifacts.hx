package cli.dev;

import build.CompilerSources;
import build.HashLinkPath;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import platform.ProcessRunner;
import platform.ProcessStatus;
import project.Sdk;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.crypto.Sha256;
import std.fs.FileTree;
import std.fs.Files;
import std.io.Reader;
import std.io.Stdio;
import std.io.Writer;
import std.regex.Regex;
import std.text.StringBuilder;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

/** An entry point of this checkout to build to HashLink bytecode. */
typedef ToolRequest = {
	/** The `-main` class, such as `compiler.driver.CompilerMain`. */
	final main:String;

	/** Class paths added after the ones `common.hxml` lists, relative to the checkout or absolute. */
	final classPaths:Array<String>;

	/** Defines, as `NAME` or `NAME=VALUE`. */
	final defines:Array<String>;
}

/**
 * HashLink builds of this checkout's own entry points (the compiler, the build tool, the CLI, test mains), kept in `out/tools` under a
 * hash of everything the build reads: `common.hxml` and every file under its class paths and the extra ones, the packages the tools
 * use (`CompilerSources.PACKAGES`), the compiler that builds
 * it with its standard library, and the request itself. The checked-in compiler (`bootstrap/compiler.hl`) builds them: pinned, so an
 * edit to the sources rebuilds only the tools, not first the compiler that builds them. The pre-push hook and CI check that it still
 * builds the compiler from the sources (tests/integration/test-bootstrap-loads.sh); `haxeon dev bootstrap` refreshes it. A script asks
 * for a tool by its main class and gets the same file until one of those inputs changes, so no script builds its own temporary copy or hands a path to its children.
 *
 * Builds go to a temporary file renamed into place, so a reader never sees a partial one. Two callers that miss at once both build and
 * the second rename is dropped; scripts that start many children resolve their tools first. The newest builds of each main are kept,
 * and older ones are removed only once they are an hour old, so a run that resolved a path keeps finding it.
 */
class ToolArtifacts {
	/** Bump when the key's layout or the build command changes. */
	static inline final FORMAT = 4;

	/**
	 * The build mode of a Haxeon-built tool, and of the checked-in bootstrap compiler. Tools are release builds (ADR 0003 section
	 * 12): smaller and quicker to load, with the function identities and line table kept inline so their crash traces still name
	 * functions and lines; nothing reads development metadata (source snapshots, opcode spans, live patch metadata) from a tool's
	 * own bytecode. scripts/check-self-hosting.hx reaches its fixed point in the same mode, so what the bootstrap is built with is
	 * what the compiler compiling itself tests.
	 */
	public static inline final BUILD_MODE = CompilerSources.TOOL_BUILD_MODE;

	static inline final KEEP_PER_MAIN = 3;
	static inline final PRUNE_AGE_SECONDS = 3600.0;

	final home:String;
	final directory:String;

	public function new(home:String) {
		this.home = Paths.normalize(home);
		directory = Paths.join([this.home, "out", "tools"]);
	}

	/**
	 * Runs the build of `request` on this checkout's VM with `arguments`, the caller's standard streams and directory, and
	 * returns its exit status: `haxeon dev run`, `haxeon lsp` and `haxeon ffi`.
	 */
	public function run(request:ToolRequest, arguments:Array<String>):Int {
		var vm = HashLinkPath.compilerVm(Sdk.ofCheckout(home));
		return ProcessRunner.runStep(vm[0], vm.slice(1).concat([resolve(request)]).concat(arguments));
	}

	/** The path of an up-to-date build of `request`, building it first when there is none. Throws when the build fails. */
	public function resolve(request:ToolRequest):String {
		validateMain(request.main);
		var builder = bootstrapCompiler(),
			full = key(request, builder),
			key = full.slice(full.startIndex(), full.utf8Bytes().textIndex(16)),
			output = Paths.join([directory, '${request.main}-$key.hl']);
		if (HostFiles.exists(output))
			return output;
		buildWithHaxeon(builder, request, output);
		prune(request.main, output);
		return output;
	}

	/** The checked-in compiler, which builds the tools with Haxeon. */
	function bootstrapCompiler():String {
		var path = Paths.join([home, "bootstrap", "compiler.hl"]);
		if (!HostFiles.exists(path))
			throw new InternalError('Missing $path, the compiler that builds the tools with Haxeon');
		return path;
	}

	/** The class paths `common.hxml` lists, in its order. */
	public function commonClassPaths():Array<String> {
		var result = [];
		for (line in HostFiles.readText(Paths.join([home, "common.hxml"])).split("\n")) {
			line = line.trim();
			if (line.startsWith("-cp "))
				result.push(line.removePrefix("-cp ").trim());
		}
		if (result.length == 0)
			throw new InternalError('${Paths.join([home, "common.hxml"])} lists no class path');
		return result;
	}

	/** The digest of what a build of `request` reads; `builder` is the Haxeon compiler that builds it. */
	function key(request:ToolRequest, builder:String):String {
		var text = new StringBuilder();
		text.append('format $FORMAT\nmain ${request.main}\n');
		for (define in request.defines)
			text.append('define $define\n');
		text.append('haxeon ${digestFile(builder)} $BUILD_MODE\n');
		text.append('common.hxml ${digestFile(Paths.join([home, "common.hxml"]))}\n');
		var roots = commonClassPaths().concat(request.classPaths);
		roots.push("stdlib");
		for (entry in CompilerSources.PACKAGES)
			roots.push(entry.path);
		for (root in roots) {
			var absolute = absolutePath(root);
			if (!HostFiles.exists(absolute) || !HostFiles.isDirectory(absolute))
				throw new InternalError('Class path is not a directory: $root');
			text.append('root $root\n');
			digestTree(absolute, "", text);
		}
		return Sha256.digest(Bytes.ofString(text.toString())).toHex();
	}

	/** Every file below `directory`, in a fixed order, as its relative path and content digest. */
	static function digestTree(directory:String, relative:String, into:StringBuilder):Void {
		var entries = HostFiles.readDirectory(Paths.join([directory, relative]));
		entries.sort(compareNames);
		for (entry in entries) {
			var child = relative == "" ? entry : relative + "/" + entry,
				path = Paths.join([directory, child]);
			if (HostFiles.isDirectory(path))
				digestTree(directory, child, into);
			else
				into.append('$child ${digestFile(path)}\n');
		}
	}

	static function digestFile(path:String):String
		return Sha256.digest(HostFiles.readBytes(path)).toHex();

	static function collectHaxeSources(directory:String, into:Array<String>):Void {
		var entries = HostFiles.readDirectory(directory);
		entries.sort(compareNames);
		for (entry in entries) {
			var path = Paths.join([directory, entry]);
			if (HostFiles.isDirectory(path))
				collectHaxeSources(path, into);
			else if (entry.endsWith(".hx"))
				into.push(path);
		}
	}

	/**
	 * Builds `request` with the Haxeon compiler `builder`. The build writes files of its own beside its output, which no tool reads,
	 * so it writes into a directory of its own and only the bytecode is kept.
	 */
	function buildWithHaxeon(builder:String, request:ToolRequest, output:String):Void {
		var source = mainSource(request),
			work = Paths.join([
				directory,
				'.${Paths.withoutDirectory(output)}.${(Clock.unixTime() * 1000).toInt() % 100000000}-${SystemRandom.next(1000000)}'
			]),
			built = Paths.join([work, "tool.hl"]),
			arguments = [
				builder,
				'--build-mode=$BUILD_MODE',
				"--verbosity=quiet",
				"--compat=haxe",
				'--entry=${request.main}',
				'--stdlib=${absolutePath("stdlib")}',
				'--output=$built'
			];
		Files.createDirectory(work).unwrap();
		for (root in commonClassPaths().concat(request.classPaths))
			arguments.push('--root=${absolutePath(root)}');
		var stdlibCompat = absolutePath("stdlib/compat");
		if (HostFiles.exists(stdlibCompat) && HostFiles.isDirectory(stdlibCompat)) {
			arguments.push('--root=$stdlibCompat');
			var compatSources:Array<String> = [];
			collectHaxeSources(stdlibCompat, compatSources);
			if (compatSources.length > 0) {
				var compatManifest = Paths.join([work, "compat-sources.txt"]);
				HostFiles.writeText(compatManifest, compatSources.join("\n") + "\n");
				arguments.push('--sources-file=$compatManifest');
			}
		}
		for (argument in CompilerSources.packageArguments(home))
			arguments.push(argument);
		for (define in request.defines)
			arguments.push('--define=$define');
		arguments.push(source);
		var vm = HashLinkPath.compilerVm(Sdk.ofCheckout(home)),
			status = runForwardingToStderr(vm[0], vm.slice(1).concat(arguments));
		if (status == 0 && HostFiles.exists(built) && !HostFiles.exists(output))
			try
				HostFiles.rename(built, output)
			catch (_:Exception) {} // Another caller may have built and moved the equivalent output meanwhile.
		_ = FileTree.removeAll(work);
		if (status != 0 || !HostFiles.exists(output))
			throw new InternalError('Building ${request.main} with Haxeon failed (exit $status)');
	}

	/** The file that declares `request.main`, in the first class path that has it. */
	function mainSource(request:ToolRequest):String {
		var relative = request.main.split(".").join("/") + ".hx";
		for (root in commonClassPaths().concat(request.classPaths)) {
			var path = Paths.join([absolutePath(root), relative]);
			if (HostFiles.exists(path))
				return path;
		}
		throw new InternalError('No class path has $relative for ${request.main}');
	}

	/** Runs a build whose output is diagnostics: both of its streams go to stderr, because stdout carries the resolved path. */
	static function runForwardingToStderr(command:String, arguments:Array<String>):Int {
		var process = ProcessStatus.start(command, arguments);
		var done = new Semaphore(),
			stderrLock = new Mutex();
		Thread.spawn("haxeon.tool.stdout", () -> {
			try
				copyTo(ProcessStatus.output(process), Stdio.stderr(), stderrLock)
			catch (_:Exception) {}
			done.release();
		});
		try
			copyTo(ProcessStatus.errors(process), Stdio.stderr(), stderrLock)
		catch (_:Exception) {}
		done.acquire();
		var status = ProcessStatus.wait(process);
		process.close();
		return status;
	}

	static function copyTo(input:Reader, output:Writer, lock:Null<Mutex>):Void {
		var buffer = Bytes.alloc(8192);
		while (true) {
			var count = switch input.read(buffer, 0, buffer.length) {
				case Ok(count): count;
				case Err(error): throw Exception(error.describe());
			}
			if (count <= 0)
				break;
			if (lock != null)
				lock.acquire();
			try {
				HostFiles.written(output.write(buffer, 0, count));
				HostFiles.written(output.flush());
			} catch (error:Exception) {
				if (lock != null)
					lock.release();
				throw error;
			}
			if (lock != null)
				lock.release();
		}
	}

	/** Removes older builds of `main` beyond the newest few, and abandoned temporary files, once they are old enough. */
	function prune(main:String, keep:String):Void {
		var now = Clock.unixTime(), builds:Array<{path:String, time:Float}> = [];
		for (entry in HostFiles.readDirectory(directory)) {
			var path = Paths.join([directory, entry]), time:Float;
			try
				time = HostFiles.status(path).modifiedMilliseconds / 1000.0
			catch (_:Exception)
				continue;
			if (entry.startsWith(".")) {
				if (now - time > PRUNE_AGE_SECONDS)
					if (HostFiles.isDirectory(path))
						_ = FileTree.removeAll(path);
					else
						removeQuietly(path);
			} else if (entry.startsWith(main + "-")
				&& entry.endsWith(".hl")
				&& entry.byteLength() == main.byteLength() + 20
				&& path != keep)
				builds.push({path: path, time: time});
		}
		builds.sort((a, b) -> a.time > b.time ? -1 : a.time < b.time ? 1 : 0);
		for (index in 0...builds.length)
			if (index >= KEEP_PER_MAIN - 1 && now - builds[index].time > PRUNE_AGE_SECONDS)
				removeQuietly(builds[index].path);
	}

	function absolutePath(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([home, path]));

	static function validateMain(main:String):Void {
		if (!Regex.compile("^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)*$").unwrap().isMatch(main))
			throw new InternalError('Not a main class path: "$main"');
	}

	static function compareNames(a:String, b:String):Int
		return a < b ? -1 : a > b ? 1 : 0;

	static function removeQuietly(path:String):Void {
		try
			if (HostFiles.exists(path))
				HostFiles.deleteFile(path)
		catch (_:Exception) {}
	}
}
