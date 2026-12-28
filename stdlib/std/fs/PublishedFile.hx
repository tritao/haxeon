package std.fs;

#if wasm
#error "std.fs.PublishedFile is not available on Wasm, whose filesystem is in memory: use Files.rename"
#end
import std.fs.Files;

/**
 * Putting a finished file in the place of the one before it, for a requester that waits on it. A rename over an existing file
 * is atomic, but ext4 also writes the new file's pending contents out inside it, so that a crash soon after does not leave the
 * name with an empty file; for a module of several megabytes that takes far longer than the rename. `replace` does not wait for
 * that, and `startWriting` asks for it once the requester has its answer, so the time a crash could cost the file is about what
 * it was. A file replaced and never followed by `startWriting` is written when the system next writes its pages.
 */
class PublishedFile {
	/** Renames `from` over `to`, atomically to whoever opens `to`; throws when it cannot. */
	public static function replace(from:String, to:String):Void {
		if (!nativePublish(from, to))
			// The rename says why it could not.
			Files.rename(from, to).unwrap();
	}

	/** Starts writing the contents of the file at `path` out, without waiting; does nothing where the system has no way to. */
	@:hlNative("haxeon_runtime", "__fs_start_writeback")
	public static extern function startWriting(path:String):Void;

	@:hlNative("haxeon_runtime", "__fs_publish")
	static extern function nativePublish(from:String, to:String):Bool;
}
