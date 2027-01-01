package build;

import build.execution.ContentDigestCache;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.BuildOutput;
import platform.HostFiles;
import platform.HostSystem;
import project.Sdk;
import std.fs.Files;
import std.text.StringBuilder;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;

/**
 * Haxeon built ahead of time to C (`--target=hlc`, docs/design/AOT_BACKEND.md): the executable `haxeon-aot` beside the VM,
 * one program for the CLI, which the `haxeon` launcher runs, and for every role in which the CLI runs the compiler
 * (`cli.CompilerExecutable`: a compile, a compile server, the language server). It starts in a tenth of the time the VM takes
 * to JIT the bytecode. The CLI's sources are the compiler's, so one stamp covers both. A release ships it prebuilt for
 * its platform, so a user needs no C compiler; in a checkout `haxeon dev aot` builds it (`cli.dev.AotBuild`).
 *
 * A release also ships, beside the VM (`cli.dev.ReleasePackage`), the other programs a checkout builds from the compiler's
 * sources when a command needs them (`shipped`): the compiler's roles as bytecode, `haxeon-compiler.hl`, which it runs on the VM
 * when it has no executable, as it runs the CLI's own bytecode (`haxeon-cli.hl`), and the live development host
 * (`cli.live.LiveHostBuild`). A release has no sources to build them from, as a checkout does.
 *
 * Each is used only while it is current: built from the sources the CLI would otherwise build it from. Its stamp
 * (`haxeon-aot.sources`, `haxeon-compiler.hl.sources`, ...) holds the digest of those sources when it was built; a program
 * without one, or with another digest, is ignored and the CLI builds it from the sources (in a checkout) as before. So an
 * edit in a checkout never runs an older CLI or compiler, and nothing chooses between them but what is installed. A release ships no compiler sources,
 * as its compiler cannot change: there the digest to match is the one its marker records (`Sdk.COMPILER_SOURCES`),
 * written when the release was made.
 */
class AotCompiler {
	public static inline final NAME = "haxeon-aot";

	/** The compiler's roles as bytecode, beside the VM. */
	public static inline final BYTECODE = "haxeon-compiler.hl";

	/** Bump when what the digest covers changes. */
	static inline final FORMAT = 1;

	/**
	 * The files and directories of the compiler's sources whose text `haxeon --help` and `--version` print: the CLI, the
	 * project settings the help lists (lint rules and groups) and the lint rules that need the compiler.
	 */
	public static final INFORMATION_SOURCES = ["cli", "project", "compiler/service/TypedLintRules.hx"];

	/**
	 * Whether `program` says, once, that the executable is stale and the compiler runs on the VM instead (`staleNotice`). The CLI
	 * turns it on for builds that print progress, so a quiet build or a script says nothing.
	 */
	public static var announceStale = false;

	static var staleAnnounced = false;
	static var verifiedHome:Null<String> = null;
	static var verifiedSources:Null<String> = null;
	static var verifiedDigest:Null<String> = null;

	/**
	 * Remembers a sources digest just verified at process startup (by `cli.CompilerExecutable`), so the build's first
	 * `SourcesDigest` consumes it instead of walking the compiler and standard library trees a second time.
	 */
	public static function rememberVerified(home:String, compilerSource:Null<String>, digest:String):Void {
		verifiedHome = home;
		verifiedSources = compilerSource;
		verifiedDigest = digest;
	}

	@:allow(build.SourcesDigest)
	static function consumeVerified(home:String, compilerSource:Null<String>):Null<String> {
		var digest = verifiedDigest;
		if (digest == null || verifiedHome != home || verifiedSources != compilerSource)
			return null;
		verifiedHome = null;
		verifiedSources = null;
		verifiedDigest = null;
		return digest;
	}

	/** Where the executable is, whether or not it exists. */
	public static function executable(home:String):String
		return HashLinkPath.executable(home, NAME);

	/** Where the compiler's bytecode for the VM is, whether or not it exists. */
	public static function bytecode(home:String):String
		return shipped(home, BYTECODE);

	/** The stamp beside the executable: the digest of the sources it was built from. */
	public static function stamp(home:String):String
		return Paths.join([HashLinkPath.directory(home), NAME + ".sources"]);

	/** Where the program `name`, built from the compiler's sources, is beside the VM, whether or not it exists. */
	public static function shipped(home:String, name:String):String
		return Paths.join([HashLinkPath.directory(home), name]);

	/** The stamp beside a program built from the compiler's sources, `shipped` or the bytecode: the digest of those sources. */
	public static function stampOf(program:String):String
		return program + ".sources";

	/**
	 * The compiler's sources an SDK was built from: the `src` directory of its checkout, as `CompilerSources` takes it, or null for
	 * a release, which ships none.
	 */
	public static function sources(home:String):Null<String> {
		var source = Sdk.source(home);
		return source == null ? null : Paths.join([source, "src"]);
	}

	/**
	 * Whether the executable of checkout SDK `home` still prints what its sources say for help and the version: it was published
	 * after every file of `INFORMATION_SOURCES` last changed. Only those commands may ask this instead of `current`, which
	 * walks every source: it costs a `stat()` of a few dozen files, and an executable that is stale elsewhere still answers
	 * them. False when in doubt, as in a release, which has no sources.
	 */
	public static function informationCurrent(home:String):Bool {
		var source = sources(home);
		if (source == null)
			return false;
		try {
			var published = changedAt(stamp(home));
			for (path in INFORMATION_SOURCES)
				if (!unchangedSince(Paths.join([source, path]), published))
					return false;
			return true;
		} catch (_:Exception) {
			return false;
		}
	}

	/** Whether the file `path`, or every file below the directory `path`, last changed in a second before `time`. */
	static function unchangedSince(path:String, time:Float):Bool {
		if (!HostFiles.isDirectory(path))
			return changedAt(path) < time;
		for (entry in Files.list(path).unwrap())
			if (!unchangedSince(path + "/" + entry.name, time))
				return false;
		return true;
	}

	/** When the file `path` last changed, in milliseconds: its status change too, which no write can put back. */
	static function changedAt(path:String):Float {
		var stat = HostFiles.status(path), modified = stat.modifiedMilliseconds, changed = stat.changedMilliseconds;
		return modified > changed ? modified : changed;
	}

	/**
	 * The executable when it was built from the compiler in `compilerSource` (a `src` directory, as `CompilerSources` takes; by
	 * default the SDK's `sources`) and the SDK's standard library, else null: when it is missing, has no stamp, or is stale.
	 */
	public static function current(home:String, ?compilerSource:String, ?digests:ContentDigestCache):Null<String> {
		var digest = new SourcesDigest(home, compilerSource, digests);
		return digest.matching(executable(home), stamp(home)) != null ? executable(home) : null;
	}

	/** The program `name` beside the VM (`shipped`) when it was built from those sources, else null. */
	public static function currentShipped(home:String, name:String, ?compilerSource:String,
			?digests:ContentDigestCache):Null<String> {
		var digest = new SourcesDigest(home, compilerSource, digests), path = shipped(home, name);
		return digest.matching(path, stampOf(path)) != null ? path : null;
	}

	/**
	 * The command that runs the compiler without building it from its sources, to which a role's arguments are added (`serve
	 * STATE`, `lsp`, or a compile's): the executable when it is current, else the VM with the bytecode when that is current, else
	 * null. A stale executable is said once (`staleNotice`) when `announceStale` is on.
	 */
	public static function program(home:String, ?compilerSource:String,
			?digests:ContentDigestCache):Null<CompilerProgram>
		return programOf(new SourcesDigest(home, compilerSource, digests));

	/** As `program`, with the sources' digest a caller already holds for its build. */
	public static function programOf(digest:SourcesDigest):Null<CompilerProgram> {
		var home = digest.home,
			native = executable(home),
			nativeDigest = digest.matching(native, stamp(home));
		if (nativeDigest != null)
			return {command: [native], native: true, sourceDigest: nativeDigest};
		if (announceStale && !staleAnnounced && HostFiles.exists(native)) {
			staleAnnounced = true;
			BuildOutput.error(staleNotice());
		}
		var code = bytecode(home), bytecodeDigest = digest.matching(code, stampOf(code));
		return bytecodeDigest != null ? {
			command: HashLinkPath.compilerVm(home).concat([code]),
			native: false,
			sourceDigest: bytecodeDigest
		} : null;
	}

	/** What a build says when the executable is stale, so a checkout's slower start has a stated cause and remedy. */
	public static function staleNotice():String
		return 'note: $NAME is older than the sources, so the CLI and the compiler run on the VM (a slower start); '
			+ 'rebuild it with "haxeon dev aot"';

	/**
	 * The digest of every file of the compiler's sources (`CompilerSources.roots`), of the packages its programs use
	 * (`CompilerSources.packageRoots`) and of the standard library it is built with, by
	 * path relative to its root and content, so it does not depend on where a checkout or a release is unpacked.
	 *
	 * Every command asks, through the executable's stamp. A file unchanged since a process hashed it is not read again: its digest
	 * comes from the user's `DigestStore`, behind every `ContentDigestCache`. Neither are the trees listed again while they are
	 * unchanged: the last listing is kept (`SourceTreeSnapshot`), and the check costs a `stat()` of each directory and file.
	 */
	public static function sourcesDigest(home:String, compilerSource:String, ?digests:ContentDigestCache):String {
		if (digests == null)
			digests = new ContentDigestCache();
		var roots = sourceRoots(home, compilerSource),
			// Windows lets a writer put a directory's times back unnoticed, so there the trees are always listed.
			snapshot = HostSystem.isWindows() ? null : new SourceTreeSnapshot(digests,
				'compiler tree of $home\n$compilerSource', 'format $FORMAT\n' + roots.join("\n"));
		if (snapshot != null) {
			var known = snapshot.recall();
			if (known != null)
				return known;
		}
		// Read before any directory is listed, for the snapshot to be of what the digest is.
		var listedAt = digests.clock(),
			// Each line names a root or a file, which is followed by its digest; the files are listed first, so their digests are
			// taken side by side, or the whole taken as it was when none changed (`ContentDigestCache.derived`).
			lines:Array<String> = [],
			paths:Array<Null<String>> = [],
			directories:Array<String> = [],
			// The lines but for the digests follow from the paths, once the roots and where each one's files start are known.
			inputs = 'format $FORMAT';
		for (index in 0...roots.length) {
			inputs += '\n${lines.length} ${roots[index]}';
			lines.push('root $index');
			paths.push(null);
			listTree(roots[index], "", lines, paths, directories);
		}
		var filePaths:Array<String> = [];
		for (path in paths)
			if (path != null)
				filePaths.push(path);
		var cache = digests;
		var digest = digests.derived('compiler sources of $home\n$compilerSource', inputs, filePaths, resolved -> {
			var fileIndex = 0, text = new StringBuilder();
			text.append('format $FORMAT\n');
			for (index in 0...lines.length) {
				var path = paths[index];
				if (path == null)
					text.append(lines[index] + "\n");
				else {
					var digest = resolved[fileIndex++];
					text.append('${lines[index]} ${digest != null ? digest : cache.file(path)}\n');
				}
			}
			return TextDigest.sha256(text.toString());
		});
		if (snapshot != null)
			snapshot.keep(directories.concat(filePaths), digest, listedAt);
		return digest;
	}

	/** The directories whose files `sourcesDigest` is of. */
	static function sourceRoots(home:String, compilerSource:String):Array<String>
		return CompilerSources.roots(compilerSource)
			.concat(CompilerSources.packageRoots(compilerSource))
			.concat([Sdk.stdlib(home)]);

	/** Every directory and file `sourcesDigest` is of: a change to any of them, or in one of the directories, may change it. */
	public static function sourceTree(home:String, compilerSource:String):Array<String>
		return [
			for (root in sourceRoots(home, compilerSource))
				for (path in tree(root))
				path
		];

	/** `root` and every directory and file below it. */
	public static function tree(root:String):Array<String> {
		var lines:Array<String> = [], paths:Array<Null<String>> = [], directories:Array<String> = [];
		listTree(root, "", lines, paths, directories);
		for (path in paths)
			if (path != null)
				directories.push(path);
		return directories;
	}

	static function listTree(root:String, relative:String, lines:Array<String>, paths:Array<Null<String>>,
			directories:Array<String>):Void {
		var directory = relative == "" ? root : root + "/" + relative;
		directories.push(directory);
		var entries = Files.list(directory).unwrap();
		entries.sort((left, right) -> left.name < right.name ? -1 : (left.name > right.name ? 1 : 0));
		for (entry in entries) {
			var child = relative == "" ? entry.name : relative + "/" + entry.name, path = root + "/" + child;
			// A link to a directory counts as one: the kind of any other entry came with its name, without asking for each file's.
			if (entry.kind == Directory || (entry.kind == SymbolicLink && HostFiles.isDirectory(path)))
				listTree(root, child, lines, paths, directories);
			else {
				lines.push(child);
				paths.push(path);
			}
		}
	}
}

/**
 * The digest of the compiler's sources and the standard library of SDK `home` (`AotCompiler.sourcesDigest`), taken at most once,
 * when first asked; in a release, which ships no sources, the one its manifest records. A build takes one and hands it to
 * everything that asks which compiler it runs (the compile action's identity, `AotCompiler.programOf`), so the trees are
 * walked once per build.
 */
class SourcesDigest {
	public final home:String;

	/** The compiler's sources (`AotCompiler.sources` by default), null in a release. */
	public final compilerSource:Null<String>;
	final digests:Null<ContentDigestCache>;
	var digest:Null<String> = null;
	var taken = false;

	/** The digests `begin` started a thread for, which `joinStarted` waits for. */
	static final started:Array<SourcesDigest> = [];

	/** Signalled when the thread `begin` started ends, with its digest in `computed` or its failure in `failure`. */
	var pending:Null<Semaphore> = null;

	var computed:Null<String> = null;
	var failure:Null<Exception> = null;
	final mutex = new Mutex();

	public function new(home:String, compilerSource:Null<String>, digests:Null<ContentDigestCache>) {
		this.home = home;
		this.compilerSource = compilerSource == null ? AotCompiler.sources(home) : compilerSource;
		this.digests = digests;
	}

	/**
	 * Starts taking the digest of a checkout's sources on a thread of its own, so that the caller's work goes on until it asks
	 * for the `value`. A release reads its manifest then, and no thread is started for it.
	 */
	public function begin():Void {
		var sources = compilerSource;
		if (sources == null || taken || pending != null)
			return;
		var done = new Semaphore();
		try {
			Thread.spawn("sys.thread", () -> {
				Thread.nameCurrent("haxeon.sources");
				try
					computed = take(sources)
				catch (error:Exception)
					failure = error;
				done.release();
			});
			pending = done;
			started.push(this);
		} catch (_:Exception) {}
	}

	/**
	 * Waits for the threads `begin` started whose digest nothing asked for, as after a failed or planned build, so that the
	 * process does not end under one that is writing what it found.
	 */
	public static function joinStarted():Void {
		for (digest in started)
			try
				digest.value()
			catch (_:Exception) {}
		started.truncate(0);
	}

	/** The digest, or null in a release whose manifest records none. */
	public function value():Null<String> {
		mutex.acquire();
		try {
			if (!taken) {
				var sources = compilerSource, thread = pending;
				if (sources == null)
					digest = Sdk.field(home, Sdk.COMPILER_SOURCES);
				else if (thread != null) {
					thread.acquire();
					pending = null;
					var error = failure;
					failure = null;
					if (error != null)
						throw error;
					digest = computed;
				} else
					digest = take(sources);
				taken = true;
			}
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
		mutex.release();
		return digest;
	}

	function take(sources:String):String {
		var verified = AotCompiler.consumeVerified(home, sources);
		return verified != null ? verified : AotCompiler.sourcesDigest(home, sources, digests);
	}

	/** The digest when the program `path` exists and its stamp matches it. */
	public function matching(path:String, stampPath:String):Null<String> {
		try {
			if (!HostFiles.exists(path) || !HostFiles.exists(stampPath))
				return null;
			var known = value();
			return known != null && HostFiles.readText(stampPath).trim() == known ? known : null;
		} catch (_:Exception) {
			return null;
		}
	}
}

/** How the CLI runs a compiler it did not build from sources (`AotCompiler.program`). */
typedef CompilerProgram = {
	/** The program and the arguments before a role's. */
	final command:Array<String>;

	/** The executable built ahead of time, rather than the VM running bytecode. */
	final native:Bool;

	/** The compiler and standard library sources verified against the program's stamp. */
	final sourceDigest:String;
}
