package tools.dev;

import build.HashLinkPath;
import build.HaxeonSdk;
import build.execution.ContentDigest;
import build.execution.ProcessStatus;
import compiler.core.InternalError;
import haxe.io.Bytes;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/** Which compiler builds the tools of a checkout. */
enum ToolCompiler {
	/** The pinned stock Haxe: the default, until a Haxeon build after an edit is as quick (ADR 0006, gate 4). */
	StockHaxe;

	/**
	 * Haxeon (`haxeon dev tool-path --haxeon`), run as the build of the compiler (`ToolArtifacts.BUILDER`) that stock Haxe makes
	 * from the same sources: every tool but that one, which builds the others.
	 */
	Haxeon;
}

/** An entry point of this checkout to build to HashLink bytecode. */
typedef ToolRequest = {
	/** The `-main` class, such as `compiler.tools.HaxeonCompiler`. */
	final main:String;

	/** Class paths added after the ones `common.hxml` lists, relative to the checkout or absolute. */
	final classPaths:Array<String>;

	/** Defines, as `NAME` or `NAME=VALUE`. */
	final defines:Array<String>;
}

/**
 * HashLink builds of this checkout's own entry points (the compiler, the build tool, the CLI, test mains), kept in `out/tools` under a
 * hash of everything the build reads: `common.hxml` and every file under its class paths and the extra ones, the compiler that builds
 * it with its standard library, and the request itself. Stock Haxe builds them, or Haxeon when asked (`ToolCompiler`), run as the
 * compiler stock Haxe builds from these sources; the checked-in bootstrap cannot be that compiler, because the standard library may
 * already need a newer compiler. A script asks for a tool by its main class and gets the same file until one of those
 * inputs changes, so no script builds its own temporary copy or hands a path to its children.
 *
 * Builds go to a temporary file renamed into place, so a reader never sees a partial one. Two callers that miss at once both build and
 * the second rename is dropped; scripts that start many children resolve their tools first. The newest builds of each main are kept,
 * and older ones are removed only once they are an hour old, so a run that resolved a path keeps finding it.
 */
class ToolArtifacts {
	/** Bump when the key's layout or the build command changes. */
	static inline final FORMAT = 2;

	/** The tool that builds the others with Haxeon; stock Haxe builds it. */
	public static inline final BUILDER = "compiler.tools.HaxeonCompiler";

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
	final compiler:ToolCompiler;

	public function new(home:String, compiler = ToolCompiler.StockHaxe) {
		this.home = Path.normalize(home);
		this.compiler = compiler;
		directory = Path.join([this.home, "out", "tools"]);
	}

	/**
	 * Runs the build of `request` on this checkout's VM with `arguments`, the caller's standard streams and directory, and
	 * returns its exit status: `haxeon dev run`, `haxeon lsp` and `haxeon ffi`.
	 */
	public function run(request:ToolRequest, arguments:Array<String>):Int
		return Sys.command(HashLinkPath.executable(HaxeonSdk.ofCheckout(home)), [resolve(request)].concat(arguments));

	/** The path of an up-to-date build of `request`, building it first when there is none. Throws when the build fails. */
	public function resolve(request:ToolRequest):String {
		validateMain(request.main);
		var builder = compiler == Haxeon && request.main != BUILDER ? resolveBuilder() : null,
			key = key(request, builder).substr(0, 16),
			output = Path.join([directory, '${request.main}-$key.hl']);
		if (FileSystem.exists(output))
			return output;
		if (builder == null)
			buildWithHaxe(request, output);
		else
			buildWithHaxeon(builder, request, output);
		prune(request.main, output);
		return output;
	}

	/** The compiler that builds the tools with Haxeon, as stock Haxe builds it. */
	public function resolveBuilder():String
		return new ToolArtifacts(home, StockHaxe).resolve({main: BUILDER, classPaths: [], defines: []});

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

	public function haxe():String {
		var path = Path.join([home, ".tools", "haxe", "haxe" + (Sys.systemName() == "Windows" ? ".exe" : "")]);
		if (!FileSystem.exists(path))
			throw new InternalError('Missing pinned Haxe compiler: $path; run scripts/bootstrap-tools.sh first');
		return path;
	}

	/** The digest of what a build of `request` reads; `builder` is the Haxeon compiler that builds it, or null for stock Haxe. */
	function key(request:ToolRequest, builder:Null<String>):String {
		var text = new StringBuf();
		text.add('format $FORMAT\nmain ${request.main}\n');
		for (define in request.defines)
			text.add('define $define\n');
		// The builder's name carries the digest of everything it is built from, the pinned Haxe among them.
		text.add(builder == null
			? 'haxe ${digestFile(haxe())}\n' : 'haxeon ${Path.withoutDirectory(builder)} $BUILD_MODE\n');
		text.add('common.hxml ${digestFile(Path.join([home, "common.hxml"]))}\n');
		var roots = commonClassPaths().concat(request.classPaths);
		roots.push(builder == null ? Path.join([".tools", "haxe", "std"]) : "stdlib");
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

	function buildWithHaxe(request:ToolRequest, output:String):Void {
		ensureDirectory(directory);
		var temporary = Path.join([
			directory,
			'.${Path.withoutDirectory(output)}.${Std.int(Sys.time() * 1000) % 100000000}-${Std.random(1000000)}.hl'
		]),
			arguments = [
				"--cwd",
				home,
				"common.hxml"
			];
		for (classPath in request.classPaths)
			arguments = arguments.concat(["-cp", classPath]);
		for (define in request.defines)
			arguments = arguments.concat(["-D", define]);
		arguments = arguments.concat(["-main", request.main, "-hl", temporary]);
		var status = runForwardingToStderr(haxe(), arguments);
		if (status != 0 || !FileSystem.exists(temporary)) {
			removeQuietly(temporary);
			throw new InternalError('Building ${request.main} with the pinned Haxe failed (exit $status)');
		}
		if (FileSystem.exists(output)) // Another caller built the same inputs meanwhile; its file is equivalent.
			removeQuietly(temporary);
		else
			FileSystem.rename(temporary, output);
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
				'--entry=${request.main}',
				'--stdlib=${absolutePath("stdlib")}',
				'--output=$built'
			];
		ensureDirectory(work);
		for (root in commonClassPaths().concat(request.classPaths))
			arguments.push('--root=${absolutePath(root)}');
		for (define in request.defines)
			arguments.push('--define=$define');
		arguments.push(source);
		var status = runForwardingToStderr(HashLinkPath.executable(HaxeonSdk.ofCheckout(home)), arguments);
		if (status == 0 && FileSystem.exists(built) && !FileSystem.exists(output))
			FileSystem.rename(built, output); // Else another caller built the same inputs meanwhile; its file is equivalent.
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
		var done = new sys.thread.Lock();
		sys.thread.Thread.create(() -> {
			copyTo(process.stdout, Sys.stderr());
			done.release();
		});
		copyTo(process.stderr, Sys.stderr());
		done.wait();
		#else
		copyTo(process.stdout, Sys.stderr());
		copyTo(process.stderr, Sys.stderr());
		#end
		var status = ProcessStatus.wait(process);
		process.close();
		return status;
	}

	static function copyTo(input:haxe.io.Input, output:haxe.io.Output):Void {
		var buffer = Bytes.alloc(8192);
		try {
			while (true) {
				var count = input.readBytes(buffer, 0, buffer.length);
				if (count <= 0)
					break;
				output.writeBytes(buffer, 0, count);
				output.flush();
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
			catch (_:Dynamic)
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
		catch (_:Dynamic)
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
		} catch (_:Dynamic) {}
	}

	static function removeQuietly(path:String):Void {
		try
			if (FileSystem.exists(path))
				FileSystem.deleteFile(path)
		catch (_:Dynamic) {}
	}
}
