package lint;

import platform.HostFiles;
import compiler.CompilerBase;
import compiler.core.EmbeddedText;
import compiler.core.EmbeddedText.EmbeddedInput;
import compiler.service.UnreachableFunctions.UnreachableAnalysis;
import compiler.core.Paths;

/** A compiler a lint left warm: what it was made for, and the request it was last used in. */
private typedef WarmCompiler = {
	final key:String;
	final compiler:CompilerBase;
	var request:Int;
}

/** What `unreachable` found in members typed together, or in one typed alone, each by its place in what was asked. */
typedef ReachabilityAnswer = {
	/** Null for a member the shared program does not answer for. */
	final found:Array<Null<UnreachableAnalysis>>;

	/** The members an error left out. */
	final failed:Array<Int>;
}

/** A `ReachabilityAnswer`, with all that its analysis read beside its `key`: it holds while that is the same. */
private typedef KeptAnswer = {
	final key:String;
	final answer:ReachabilityAnswer;

	/** The text of each file, by its path. */
	final texts:Map<String, String>;

	final embedded:Array<EmbeddedInput>;
	var request:Int;
}

/**
 * The compilers a compile server keeps from one lint of a workspace to the next (`SharedLint`, `TypedLint.findFiles`), so that
 * what one rule's run typed, the standard library and the packages the projects share with it, is not typed again for the next.
 *
 * A compiler is found by all that made it but the text of its sources (`LintMember.key`): its options, defines, roots, the
 * files those hold and its FFI interfaces. Its sources are read again before it is used (`refresh`), and one whose file is gone is
 * not used.
 *
 * `unreachable` leaves its answers instead (`recall`), and types again when a file they were read from changed. It walks every body
 * a program has, those checked for their errors alone included, and an analysis gives those only as it types them
 * (`AnalysisResult.checkedBodies`): in a compiler that typed the program for another rule, what a library's generic function calls
 * would be missing, and so be reported.
 */
class LintCompilers {
	/**
	 * How many modules the kept compilers hold together at most (about 300 KB each): one made beyond that is its caller's to use and
	 * let go of, so that the compilers found first in a request are those found again in the next.
	 */
	static inline final MOST = 4000;

	/** How many are left when a request ends, before the compilers it did not use are dropped, the oldest first. */
	static inline final UNUSED = 2000;

	final kept:Array<WarmCompiler> = [];
	final answers:Array<KeptAnswer> = [];

	/** The compiler `take` made last, when it made the one it gave last. */
	var latest:Null<CompilerBase> = null;
	var request = 0;

	/** How many compilers were made and how many were found warm since the last `begin`. */
	public var made(default, null) = 0;

	public var reused(default, null) = 0;

	/** How many answers were recalled since the last `begin`. */
	public var recalled(default, null) = 0;

	public function new() {}

	/** Starts a request: files may have changed since the last one. */
	public function begin():Void {
		request++;
		made = 0;
		reused = 0;
		recalled = 0;
		latest = null;
		SharedLint.forgetFiles();
	}

	/** The compiler kept for `key`, its sources as `read` gives them now, or else the one `make` makes, which is then kept. */
	public function take(key:String, read:(path:String) -> String, make:() -> CompilerBase):CompilerBase {
		for (entry in kept)
			if (entry.key == key) {
				if (refresh(entry.compiler, read)) {
					entry.request = request;
					reused++;
					latest = null;
					return entry.compiler;
				}
				drop(entry);
				break;
			}
		var compiler = make();
		made++;
		latest = compiler;
		if (modules() < MOST)
			kept.push({key: key, compiler: compiler, request: request});
		return compiler;
	}

	/** Lets go of `compiler`, which its caller is done with, unless it is kept. */
	public function release(compiler:CompilerBase):Void {
		for (entry in kept)
			if (entry.compiler == compiler)
				return;
		close(compiler);
	}

	/** Whether `compiler`, the last one taken, was made then. */
	public function isNew(compiler:CompilerBase):Bool
		return latest == compiler;

	/** Drops `compiler`, which what it was asked last left in no state to be asked again. */
	public function discard(compiler:CompilerBase):Void
		for (entry in kept)
			if (entry.compiler == compiler) {
				drop(entry);
				return;
			}

	/** The answer kept for `key`, when each file it was read from is as `read` gives it now; else null, and it is dropped. */
	public function recall(key:String, read:(path:String) -> String):Null<ReachabilityAnswer> {
		for (entry in answers)
			if (entry.key == key) {
				if (holds(entry, read)) {
					entry.request = request;
					recalled++;
					return entry.answer;
				}
				answers.remove(entry);
				break;
			}
		return null;
	}

	/** Keeps `answer` for `key`, as `compiler` read it from its modules and from `texts`, by path. */
	public function remember(key:String, answer:ReachabilityAnswer, compiler:CompilerBase,
			texts:Map<String, String>):Void {
		var embedded:Array<EmbeddedInput> = [];
		for (state in compiler.modules) {
			var path = state.source.physicalPath;
			// A module projected from an FFI interface has no file: the interface is part of the key.
			if (Paths.isAbsolute(path) && !texts.exists(path))
				texts.set(path, state.loadedText);
			for (input in state.embeddedInputs)
				embedded.push(input);
		}
		answers.push({key: key, answer: answer, texts: texts, embedded: embedded, request: request});
	}

	static function holds(entry:KeptAnswer, read:(path:String) -> String):Bool {
		for (path => text in entry.texts)
			if (!HostFiles.exists(path) || read(path) != text)
				return false;
		for (input in entry.embedded)
			if (EmbeddedText.changed(input))
				return false;
		return true;
	}

	/**
	 * Ends a request: drops compilers it did not use while there are more modules than `UNUSED`, and the answers it did not use when
	 * it used or left any.
	 */
	public function end():Void {
		if (answers.any(entry -> entry.request == request))
			for (entry in answers.copy())
				if (entry.request != request)
					answers.remove(entry);
		for (entry in kept.copy())
			if (entry.request != request && modules() > UNUSED)
				drop(entry);
	}

	function drop(entry:WarmCompiler):Void {
		kept.remove(entry);
		close(entry.compiler);
	}

	static function close(compiler:CompilerBase):Void {
		compiler.retireSources();
		compiler.close();
	}

	/** How many modules the kept compilers hold together. */
	function modules():Int {
		var count = 0;
		for (entry in kept)
			for (_ in entry.compiler.modules.keys())
				count++;
		return count;
	}

	/** Gives `compiler` the text its files have now; false when one is gone. */
	static function refresh(compiler:CompilerBase, read:(path:String) -> String):Bool {
		for (name => state in compiler.modules) {
			var path = state.source.physicalPath;
			// A module projected from an FFI interface has no file: the interface is part of the key.
			if (!Paths.isAbsolute(path))
				continue;
			if (!HostFiles.exists(path))
				return false;
			compiler.refreshLoadedSource(name, read(path));
		}
		return true;
	}
}
