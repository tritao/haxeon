package build.execution;

import compiler.core.InternalError;
import haxe.io.Path;
import std.fs.Files;

/** Exclusive locks between the processes of one user, each the OS lock of a file. */
class ProcessLock {
	/**
	 * Takes the lock of the file at `path`, creating it and its directory, and returns what releases it. Waits up to
	 * `waitSeconds` for a process that holds it to finish `work`, as the error of a wait in vain calls it. The file stays, so
	 * callers always lock the same inode. Stock Haxe, which has no file locks, takes none.
	 */
	public static function acquire(path:String, work:String, waitSeconds:Float = 120):() -> Void {
		#if haxeon
		Files.createDirectory(Path.directory(path)).unwrap();
		var file = std.fs.Path.of(path), deadline = Sys.time() + waitSeconds;
		while (true) {
			switch std.fs.FileLock.tryAcquire(file) {
				case Ok(null):
				case Ok(lock):
					if (lock != null) {
						var acquired:std.fs.FileLock = lock;
						return () -> acquired.release();
					}
				case Err(error):
					throw new InternalError('Could not lock $path: ${error.describe()}');
			}
			if (Sys.time() >= deadline)
				throw new InternalError('Timed out waiting for $work');
			Sys.sleep(0.05);
		}
		#else
		return () -> {};
		#end
	}
}
