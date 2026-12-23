package cli.dev;

import build.HashLinkPath;
import build.Sdk;
import build.execution.ProcessRunner;
import build.execution.ProcessStatus;
import compiler.core.InternalError;
import haxe.io.Bytes;
import haxe.io.Path;
import portable.ContentDigest;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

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
 * hash of everything the build reads: `common.hxml` and every file under its class paths and the extra ones, the compiler that builds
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
	static inline final FORMAT = 3;

	/**
	 * The build mode of a Haxeon-built tool, and of the checked-in bootstrap compiler. Tools are release builds (ADR 0003 section
	 * 12): smaller and quicker to load, with the function identities and line table kept inline so their crash traces still name
	 * functions and lines; nothing reads development metadata (source snapshots, opcode spans, live patch metadata) from a tool's
	 * own bytecode. scripts/check-self-hosting.hx reaches its fixed point in the same mode, so what the bootstrap is built with is
	 * what the compiler compiling itself tests.
	 */
	public static inline final BUILD_MODE = "release";

	static inline final KEEP_PER_MAIN = 3;
	static inline final PRUNE_AGE_SECONDS = 3600.0;

	final home:String;
	final directory:String;

	public function new(home:String) {
		this.home = Path.normalize(home);
		directory = Path.join([this.home, "out", "tools"]);
	}

	/**
	 * Runs the build of `request` on this checkout's VM with `arguments`, the caller's standard streams and directory, and
	 * returns its exit status: `haxeon dev run`, `haxeon lsp` and `haxeon ffi`.
	 */
	public function run(request:ToolRequest, arguments:Array<String>):Int
		return ProcessRunner.runStep(HashLinkPath.executable(Sdk.ofCheckout(home)),
			[resolve(request)].concat(arguments));

	/** The path of an up-to-date build of `request`, building it first when there is none. Throws when the build fails. */
	public function resolve(request:ToolRequest):String {
		validateMain(request.main);
		var builder = bootstrapCompiler(),
			key = key(request, builder).substr(0, 16),
			output = Path.join([directory, '${request.main}-$key.hl']);
		if (FileSystem.exists(output))
			return output;
		buildWithHaxeon(builder, request, output);
		prune(request.main, output);
		return output;
	}

	/** The checked-in compiler, which builds the tools with Haxeon. */
	function bootstrapCompiler():String {
		var path = Path.join([home, "bootstrap", "compiler.hl"]);
		if (!FileSystem.exists(path))
			throw new InternalError('Missing $path, the compiler that builds the tools with Haxeon');
		return path;
	}

	/** The class paths `common.hxml` lists, in its order: the one list every stock-Haxe build of the compiler uses. */
	public function commonClassPaths():Array<String> {
		var result = [];
		for (line in File.getContent(Path.join([home, "common.hxml"])).split("\n")) {
			line = StringTools.trim(line);
			if (StringTools.startsWith(line, "-cp "))
				result.push(StringTools.trim(line.substr(4)));
		}
		if (result.length == 0)
			throw new InternalError('${Path.join([home, "common.hxml"])} lists no class path');
		return result;
	}

	/** The digest of what a build of `request` reads; `builder` is the Haxeon compiler that builds it. */
	function key(request:ToolRequest, builder:String):String {
		var text = new StringBuf();
		text.add('format $FORMAT\nmain ${request.main}\n');
		for (define in request.defines)
			text.add('define $define\n');
		text.add('haxeon ${digestFile(builder)} $BUILD_MODE\n');
		text.add('common.hxml ${digestFile(Path.join([home, "common.hxml"]))}\n');
		var roots = commonClassPaths().concat(request.classPaths);
		roots.push("stdlib");
		for (root in roots) {
			var absolute = absolutePath(root);
			if (!FileSystem.exists(absolute) || !FileSystem.isDirectory(absolute))
				throw new InternalError('Class path is not a directory: $root');
			text.add('root $root\n');
			digestTree(absolute, "", text);
		}
		return ContentDigest.makeHex(Bytes.ofString(text.toString()));
	}

	/** Every file below `directory`, in a fixed order, as its relative path and content digest. */
	static function digestTree(directory:String, relative:String, into:StringBuf):Void {
		var entries = FileSystem.readDirectory(Path.join([directory, relative]));
		entries.sort(compareNames);
		for (entry in entries) {
			var child = relative == "" ? entry : relative + "/" + entry,
				path = Path.join([directory, child]);
			if (FileSystem.isDirectory(path))
				digestTree(directory, child, into);
			else
				into.add('$child ${digestFile(path)}\n');
		}
	}

	static function digestFile(path:String):String
		return ContentDigest.makeHex(File.getBytes(path));

	static function collectHaxeSources(directory:String, into:Array<String>):Void {
		var entries = FileSystem.readDirectory(directory);
		entries.sort(compareNames);
		for (entry in entries) {
			var path = Path.join([directory, entry]);
			if (FileSystem.isDirectory(path))
				collectHaxeSources(path, into);
			else if (StringTools.endsWith(entry, ".hx"))
				into.push(path);
		}
	}

	/**
	 * Builds `request` with the Haxeon compiler `builder`. The build writes files of its own beside its output, which no tool reads,
	 * so it writes into a directory of its own and only the bytecode is kept.
	 */
	function buildWithHaxeon(builder:String, request:ToolRequest, output:String):Void {
		var source = mainSource(request),
			work = Path.join([
				directory,
				'.${Path.withoutDirectory(output)}.${Std.int(Sys.time() * 1000) % 100000000}-${Std.random(1000000)}'
			]),
			built = Path.join([work, "tool.hl"]),
			arguments = [
				builder,
				'--build-mode=$BUILD_MODE',
				"--verbosity=quiet",
				"--compat=haxe",
				'--entry=${request.main}',
				'--stdlib=${absolutePath("stdlib")}',
				'--output=$built'
			];
		ensureDirectory(work);
		for (root in commonClassPaths().concat(request.classPaths))
			arguments.push('--root=${absolutePath(root)}');
		var stdlibCompat = absolutePath("stdlib/compat");
		if (FileSystem.exists(stdlibCompat) && FileSystem.isDirectory(stdlibCompat)) {
			arguments.push('--root=$stdlibCompat');
			var compatSources:Array<String> = [];
			collectHaxeSources(stdlibCompat, compatSources);
			if (compatSources.length > 0) {
				var compatManifest = Path.join([work, "compat-sources.txt"]);
				File.saveContent(compatManifest, compatSources.join("\n") + "\n");
				arguments.push('--sources-file=$compatManifest');
			}
		}
		for (define in request.defines)
			arguments.push('--define=$define');
		arguments.push(source);
		var status = runForwardingToStderr(HashLinkPath.executable(Sdk.ofCheckout(home)), arguments);
		if (status == 0 && FileSystem.exists(built) && !FileSystem.exists(output))
			try
				FileSystem.rename(built, output)
			catch (_:haxe.Exception) {} // Another caller may have built and moved the equivalent output meanwhile.
		removeTree(work);
		if (status != 0 || !FileSystem.exists(output))
			throw new InternalError('Building ${request.main} with Haxeon failed (exit $status)');
	}

	/** The file that declares `request.main`, in the first class path that has it. */
	function mainSource(request:ToolRequest):String {
		var relative = request.main.split(".").join("/") + ".hx";
		for (root in commonClassPaths().concat(request.classPaths)) {
			var path = Path.join([absolutePath(root), relative]);
			if (FileSystem.exists(path))
				return path;
		}
		throw new InternalError('No class path has $relative for ${request.main}');
	}

	/** Runs a build whose output is diagnostics: both of its streams go to stderr, because stdout carries the resolved path. */
	static function runForwardingToStderr(command:String, arguments:Array<String>):Int {
		var process = new Process(command, arguments);
		#if (target.threaded && !eval)
		var done = new sys.thread.Lock(),
			stderrLock = new sys.thread.Mutex();
		sys.thread.Thread.create(() -> {
			try
				copyTo(process.stdout, Sys.stderr(), stderrLock)
			catch (_:haxe.Exception) {}
			done.release();
		});
		try
			copyTo(process.stderr, Sys.stderr(), stderrLock)
		catch (_:haxe.Exception) {}
		done.wait();
		#else
		copyTo(process.stdout, Sys.stderr(), null);
		copyTo(process.stderr, Sys.stderr(), null);
		#end
		var status = ProcessStatus.wait(process);
		process.close();
		return status;
	}

	static function copyTo(input:haxe.io.Input, output:haxe.io.Output, lock:Null<sys.thread.Mutex>):Void {
		var buffer = Bytes.alloc(8192);
		try {
			while (true) {
				var count = input.readBytes(buffer, 0, buffer.length);
				if (count <= 0)
					break;
				if (lock != null)
					lock.acquire();
				try {
					output.writeBytes(buffer, 0, count);
					output.flush();
				} catch (error:haxe.Exception) {
					if (lock != null)
						lock.release();
					throw error;
				}
				if (lock != null)
					lock.release();
			}
		} catch (_:haxe.io.Eof) {}
	}

	/** Removes older builds of `main` beyond the newest few, and abandoned temporary files, once they are old enough. */
	function prune(main:String, keep:String):Void {
		var now = Sys.time(), builds:Array<{path:String, time:Float}> = [];
		for (entry in FileSystem.readDirectory(directory)) {
			var path = Path.join([directory, entry]), time:Float;
			try
				time = FileSystem.stat(path).mtime.getTime() / 1000.0
			catch (_:haxe.Exception)
				continue;
			if (StringTools.startsWith(entry, ".")) {
				if (now - time > PRUNE_AGE_SECONDS)
					if (FileSystem.isDirectory(path))
						removeTree(path);
					else
						removeQuietly(path);
			} else if (StringTools.startsWith(entry, main + "-")
				&& StringTools.endsWith(entry, ".hl")
				&& entry.length == main.length + 20
				&& path != keep)
				builds.push({path: path, time: time});
		}
		builds.sort((a, b) -> a.time > b.time ? -1 : a.time < b.time ? 1 : 0);
		for (index in 0...builds.length)
			if (index >= KEEP_PER_MAIN - 1 && now - builds[index].time > PRUNE_AGE_SECONDS)
				removeQuietly(builds[index].path);
	}

	function absolutePath(path:String):String
		return Path.normalize(Path.isAbsolute(path) ? path : Path.join([home, path]));

	static function validateMain(main:String):Void {
		if (!~/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/.match(main))
			throw new InternalError('Not a main class path: "$main"');
	}

	static function compareNames(a:String, b:String):Int
		return a < b ? -1 : a > b ? 1 : 0;

	static function ensureDirectory(path:String):Void {
		if (FileSystem.exists(path))
			return;
		ensureDirectory(Path.directory(path));
		try
			FileSystem.createDirectory(path)
		catch (_:haxe.Exception)
			if (!FileSystem.exists(path))
			throw new InternalError('Could not create $path');
	}

	static function removeTree(path:String):Void {
		try {
			for (entry in FileSystem.readDirectory(path)) {
				var child = Path.join([path, entry]);
				if (FileSystem.isDirectory(child))
					removeTree(child);
				else
					removeQuietly(child);
			}
			FileSystem.deleteDirectory(path);
		} catch (_:haxe.Exception) {}
	}

	static function removeQuietly(path:String):Void {
		try
			if (FileSystem.exists(path))
				FileSystem.deleteFile(path)
		catch (_:haxe.Exception) {}
	}
}
