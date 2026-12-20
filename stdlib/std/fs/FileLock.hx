package std.fs;

#if wasm
#error "std.fs.FileLock is not available on Wasm: its filesystem belongs to one session, which no other process shares"
#end
import runtime.NativeHandle;
import std.fs.FileNatives;

internal typedef LockHandle = runtime.NativeHandle<"hx_file_lock">;

@:hlNative("haxeon_runtime", "__fs_lock_try")
internal extern function nativeTry(path:String):Null<LockHandle>;

@:hlNative("haxeon_runtime", "__fs_lock_release")
internal extern function nativeRelease(lock:LockHandle):Void;

/**
 * The exclusive lock of a file, held by one process at a time: for one process among several to own a shared resource,
 * such as a cache directory or a server's session. The lock belongs to the process, not to a thread, and ends with
 * `release`, with the process, or when the lock is collected; a child process does not inherit it.
 */
class FileLock implements Disposable {
	var handle:Null<LockHandle>;

	function new(handle:LockHandle)
		this.handle = handle;

	/**
	 * Takes the lock of the file `path` without waiting: `Ok` with the lock, `Ok(null)` when another process holds it. A
	 * missing file is created private to this user. `PermissionDenied` when what is at `path` is not a private regular file
	 * of this user's (another user could hold or replace it), or another `FileError` when it cannot be opened. On Windows a
	 * program that has the file open for a moment, such as a virus scanner, is waited out for up to a second.
	 */
	public static function tryAcquire(path:Path):Result<Null<FileLock>, FileError> {
		var handle = nativeTry(path.toString());
		if (handle != null)
			return Ok(FileLock(handle));
		return FileNatives.nativeError() == 0 ? Ok(null) : Err(FileNatives.lastError());
	}

	/** Gives the lock up, for another process to take. Releasing it again does nothing. */
	public function release():Void {
		var held = handle;
		handle = null;
		if (held != null)
			nativeRelease(held);
	}

	/** Releases the lock, for `scoped` bindings. */
	public function dispose():Void
		release();
}
