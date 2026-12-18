package std.fs;

import std.fs.Files;
#if wasm
import std.bytes.Bytes;
#else
import std.process.Environment;
import std.random.SecureRandom;
#end

/**
 * A directory of its own under the system's temporary directory, for files that live only as long as some work: made
 * fresh, only this user can reach it, and removed with everything in it by `dispose`, which a `scoped` binding calls at
 * the end of its scope. On Wasm it is a directory of the session's in-memory filesystem, under `/tmp`.
 *
 * ```haxe
 * scoped var scratch = try TempDir.create("build-");
 * try Files.writeText(scratch.path.join("input.txt"), text);
 * ```
 */
class TempDir implements Disposable {
	/** How many fresh names `create` tries before it gives up with `AlreadyExists`. */
	static inline final attempts = 16;

	/** The directory. */
	public final path:Path;

	var disposed = false;

	function new(path:Path) {
		this.path = path;
	}

	/**
	 * Makes a new directory under the system's temporary directory (`Environment.temporaryDirectory`), named `prefix`
	 * and random letters, that only this user can reach. It is never one that was there before: a name something already
	 * holds is passed over for another.
	 */
	public static function create(prefix:String = "haxeon-"):Result<TempDir, FileError> {
		var base = #if wasm Path.of("/tmp") #else Environment.temporaryDirectory() #end;
		for (_ in 0...attempts) {
			var candidate = base.join(prefix + uniqueName());
			// createPrivateDirectory accepts a directory of this user's that is already there; only a free name is used.
			switch Files.linkMetadata(candidate) {
				case Ok(_):
					continue;
				case Err(NotFound):
				case Err(error):
					return Err(error);
			}
			try Files.createPrivateDirectory(candidate);
			return Ok(new TempDir(candidate));
		}
		return Err(AlreadyExists);
	}

	/**
	 * Makes a directory as `create` does, gives it to `action` and removes it when `action` returns or throws: the
	 * result of `action`, or why the directory could not be made. An exception from `action` passes on.
	 */
	public static function with<T>(prefix:String, action:(TempDir) -> T):Result<T, FileError> {
		var dir = try create(prefix);
		defer dir.dispose();
		return Ok(action(dir));
	}

	/** Whether `dispose` has been called. */
	public function isDisposed():Bool
		return disposed;

	/**
	 * Removes the directory and everything in it; removing it again does nothing. A failure to remove it is ignored, as
	 * the system's own cleaning of its temporary directory catches what is left.
	 */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		_ = Files.removeTree(path);
	}

	/**
	 * 32 random hexadecimal letters, from the system's secure source. On Wasm the runtime's own generator, which needs no
	 * host import: the filesystem is the session's own, so a name need not be unguessable, only unused.
	 */
	static function uniqueName():String {
		#if wasm
		var bytes = Bytes.alloc(16);
		for (index in 0...bytes.length)
			bytes.set(index, runtime.SystemRandom.next(256));
		return bytes.toHex();
		#else
		return SecureRandom.bytes(16).toHex();
		#end
	}
}
