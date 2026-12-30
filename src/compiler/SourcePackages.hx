package compiler;

import compiler.core.DiskFiles;
import compiler.core.Paths;

/**
 * A package and its directory: the package `name` owns every source under `root` (`--source-package=NAME=DIRECTORY`), and
 * `friends` may use its internal declarations (`--package-friend=NAME=FRIEND`, from the manifest's `package.friends`).
 */
class SourcePackage {
	public final name:String;
	public final root:String;
	public final friends:Array<String>;
	public final compatHaxe:Bool;

	public function new(name:String, root:String, ?friends:Array<String>, compatHaxe:Bool = false) {
		this.name = name;
		this.root = root;
		this.friends = friends == null ? [] : friends.copy();
		this.compatHaxe = compatHaxe;
	}

	/** The package `NAME=DIRECTORY` states, or null when it is not one. */
	public static function parse(value:String):Null<SourcePackage> {
		var pair = value.splitOnce("=");
		return pair == null || pair.before.isEmpty() || pair.after.isEmpty()
			? null : new SourcePackage(pair.before, pair.after);
	}

	/** The flag's value, which `parse` reads back. */
	public function argument():String
		return name + "=" + root;
}

/**
 * Which package each source belongs to: the one whose directory holds it, the innermost when one package's directory is inside
 * another's (a checkout's packages/ under its root). A source in no package's directory (the standard library, a lone file, an
 * FFI module generated into a build) belongs to none. `internal` declarations are shared by the sources of one package, and the
 * API model gives each source relative to its package's directory.
 */
class SourcePackages {
	final entries:Array<{name:String, root:String, rootKey:String, compatHaxe:Bool}>;
	final owners:Map<String, Null<{name:String, file:String}>> = [];

	/** Guards `owners`, which the threads typing bodies in parallel fill as they check internal access. */
	final ownersLock = new std.thread.Mutex();
	final friends:Map<String, Array<String>> = [];
	final compatByPackage:Map<String, Bool> = [];

	public function new(packages:Array<SourcePackage>) {
		for (entry in packages) {
			if (entry.friends.length > 0)
				friends.set(entry.name, entry.friends);
			if (entry.compatHaxe)
				compatByPackage.set(entry.name, true);
		}
		entries = [for (entry in packages) {
			var root = Paths.addTrailingSlash(absolute(entry.root)),
				key = Paths.key(root);
			{
				name: entry.name, root: root, rootKey: key.endsWith("/") ? key : key + "/", compatHaxe: entry.compatHaxe
			};
		}];
		entries.sort((left, right) -> right.root.byteLength() - left.root.byteLength());
	}

	/** The package holding the source at `path`, with the source's path relative to the package's directory. */
	public function locate(path:String):Null<{name:String, file:String}> {
		var cacheKey = Paths.key(path);
		ownersLock.acquire();
		var known = owners.exists(cacheKey), owner = known ? owners.get(cacheKey) : null;
		ownersLock.release();
		if (known)
			return owner;
		var full = absolute(path),
			fullKey = Paths.key(full),
			found:Null<{name:String, file:String}> = null;
		for (entry in entries)
			if (fullKey.startsWith(entry.rootKey)) {
				found = {name: entry.name, file: full.slice(full.utf8Bytes().textIndex(entry.root.byteLength()))};
				break;
			}
		ownersLock.acquire();
		owners.set(cacheKey, found);
		ownersLock.release();
		return found;
	}

	/**
	 * Whether the code of the package `user` may use what the package `owner` declares `internal`: its own, or a friend's
	 * it names. Null is the sources outside any package, which share theirs.
	 */
	public function mayUseInternals(owner:Null<String>, user:Null<String>):Bool {
		if (owner == user)
			return true;
		if (owner == null || user == null)
			return false;
		var allowed = friends.get(owner);
		return allowed != null && allowed.indexOf(user) >= 0;
	}

	/** The name of the package holding the source at `path`, or null for none. */
	public function packageOf(path:String):Null<String> {
		var found = locate(path);
		return found == null ? null : found.name;
	}

	/** Whether the package owning `path` declared `compat = ["haxe"]`, or null when `path` belongs to no registered package. */
	public function isCompatHaxe(path:String):Null<Bool> {
		var found = locate(path);
		return found == null ? null : compatByPackage.exists(found.name);
	}

	public static function absolute(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([DiskFiles.workingDirectory(), path]));
}
