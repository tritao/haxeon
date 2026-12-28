package build.execution;

import haxe.io.Path;
import std.fs.Files;
import sys.FileSystem;
#if haxeon
import std.bytes.Bytes;
import std.fs.FileHandle;
import sys.thread.Mutex;
#end

/**
 * A GNU make jobserver in the FIFO style, so Ninja 1.13+ (and make 4.4+) can share one token pool with
 * Haxeon's own actions. Each running job holds one token; a client that runs several jobs, such as a
 * Ninja build, reads more tokens from the FIFO and returns them as its jobs finish.
 *
 * Haxeon holds the FIFO open read-write for the pool's life and moves its own tokens through that one handle.
 * Read-write never blocks the open on Linux or macOS, and with Haxeon itself a writer a read waits for a token
 * instead of seeing the end of the FIFO; the runtime leaves the GC free to run while a thread waits there. Clients
 * open the FIFO by its path, from MAKEFLAGS. Off on Windows and when built by stock Haxe.
 */
class JobServer {
	public final path:String;
	public final tokens:Int;

	/** Value for MAKEFLAGS in the environment of a jobserver client. */
	public final makeFlags:String;

	#if haxeon
	final token = Bytes.ofString("+");
	final mutex = new Mutex();

	/** Closed by the last thread to leave it once `stop` has begun, so no read or write meets a reused descriptor. */
	var pool:Null<FileHandle>;

	/** Threads using `pool`, counted under `mutex`; a read waiting for a token stays counted without holding it. */
	var users = 0;

	var stopping = false;
	#end

	function new(path:String, tokens:Int #if haxeon, pool:FileHandle #end) {
		this.path = path;
		this.tokens = tokens;
		this.makeFlags = ' -j$tokens --jobserver-auth=fifo:$path';
		#if haxeon
		this.pool = pool;
		#end
	}

	/** Returns null where FIFOs are unavailable or the pool cannot be created. */
	public static function start(directory:String, tokens:Int):Null<JobServer> {
		#if haxeon
		if (Sys.systemName() == "Windows" || tokens < 1)
			return null;
		var fifo = Path.join([directory, "jobserver-" + Std.string(Std.random(1000000000)) + ".fifo"]);
		try {
			Files.createDirectory(directory).unwrap();
			if (Sys.command("mkfifo", ["-m", "600", fifo]) != 0) {
				removeFifo(fifo);
				return null;
			}
		} catch (_:haxe.Exception) {
			removeFifo(fifo);
			return null;
		}
		switch FileHandle.open(fifo, ReadWrite) {
			case Ok(pool):
				// A pool is a few bytes, far below what a FIFO buffers, so this write does not wait for a reader.
				if (pool.write(Bytes.ofString(StringTools.lpad("", "+", tokens))).isOk())
					return new JobServer(fifo, tokens, pool);
				_ = pool.close();
			case Err(_):
		}
		removeFifo(fifo);
		#end
		return null;
	}

	static function removeFifo(fifo:String):Void {
		try
			if (FileSystem.exists(fifo))
				FileSystem.deleteFile(fifo)
		catch (_:haxe.Exception) {}
	}

	/** Blocks until a token is available, and answers whether it got one. The caller must `release` it. */
	public function acquire():Bool {
		#if haxeon
		var held = enter();
		if (held == null)
			return false;
		// One byte at a time: a larger read would swallow tokens that belong to other jobs.
		var got = switch held.read(Bytes.alloc(1)) {
			case Ok(count): count == 1;
			case Err(_): false;
		};
		return !leave() && got;
		#else
		return false;
		#end
	}

	public function release():Void {
		#if haxeon
		var held = enter();
		if (held == null)
			return;
		_ = held.write(token);
		leave();
		#end
	}

	/**
	 * Closes the pool and removes the FIFO. Tokens held then are dropped, and later `acquire` answers false. A thread
	 * still waiting in `acquire` gets a token written for it so it can leave; the pool closes when the last one has.
	 */
	public function stop():Void {
		#if haxeon
		mutex.acquire();
		var held = stopping ? null : pool, waiting = users;
		stopping = true;
		if (held != null)
			users++;
		mutex.release();
		if (held != null) {
			if (waiting > 0)
				_ = held.write(Bytes.ofString(StringTools.lpad("", "+", waiting)));
			leave();
		}
		#end
		removeFifo(path);
	}

	#if haxeon
	function enter():Null<FileHandle> {
		mutex.acquire();
		var held = stopping ? null : pool;
		if (held != null)
			users++;
		mutex.release();
		return held;
	}

	function leave():Bool {
		mutex.acquire();
		users--;
		var wasStopping = stopping;
		var closing = stopping && users == 0 ? pool : null;
		if (closing != null)
			pool = null;
		mutex.release();
		if (closing != null)
			_ = closing.close();
		return wasStopping;
	}
	#end
}
