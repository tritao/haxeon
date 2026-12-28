package lint;

import compiler.Compiler;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/** A compiler a lint left warm: what it was made for, and the request it was last used in. */
private typedef WarmCompiler = {
	final key:String;
	final compiler:Compiler;
	var request:Int;
}

/**
 * The compilers a compile server keeps from one lint of a workspace to the next (`SharedLint`, `TypedLint.findFiles`), so that
 * what one rule's run typed, the standard library and the packages the projects share with it, is not typed again for the next.
 *
 * A compiler is found by all that made it but the text of its sources (`LintMember.key`): its options, defines, roots, the
 * files those hold and its FFI interfaces. Its sources are read again before it is used (`refresh`), and one whose file is gone is
 * not used.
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

	/** The compiler `take` made last, when it made the one it gave last. */
	var latest:Null<Compiler> = null;
	var request = 0;

	/** How many compilers were made and how many were found warm since the last `begin`. */
	public var made(default, null) = 0;

	public var reused(default, null) = 0;

	public function new() {}

	/** Starts a request: files may have changed since the last one. */
	public function begin():Void {
		request++;
		made = 0;
		reused = 0;
		latest = null;
		SharedLint.forgetFiles();
	}

	/** The compiler kept for `key`, its sources as `read` gives them now, or else the one `make` makes, which is then kept. */
	public function take(key:String, read:(path:String) -> String, make:() -> Compiler):Compiler {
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
	public function release(compiler:Compiler):Void {
		for (entry in kept)
			if (entry.compiler == compiler)
				return;
		close(compiler);
	}

	/** Whether `compiler`, the last one taken, was made then. */
	public function isNew(compiler:Compiler):Bool
		return latest == compiler;

	/** Drops `compiler`, which what it was asked last left in no state to be asked again. */
	public function discard(compiler:Compiler):Void
		for (entry in kept)
			if (entry.compiler == compiler) {
				drop(entry);
				return;
			}

	/** Ends a request: drops compilers it did not use while there are more modules than `UNUSED`. */
	public function end():Void {
		for (entry in kept.copy())
			if (entry.request != request && modules() > UNUSED)
				drop(entry);
	}

	function drop(entry:WarmCompiler):Void {
		kept.remove(entry);
		close(entry.compiler);
	}

	static function close(compiler:Compiler):Void {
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
	static function refresh(compiler:Compiler, read:(path:String) -> String):Bool {
		for (name => state in compiler.modules) {
			var path = state.source.physicalPath;
			// A module projected from an FFI interface has no file: the interface is part of the key.
			if (!Path.isAbsolute(path))
				continue;
			if (!FileSystem.exists(path))
				return false;
			compiler.refreshLoadedSource(name, read(path));
		}
		return true;
	}
}
