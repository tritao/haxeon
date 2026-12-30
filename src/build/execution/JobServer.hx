package build.execution;

import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.fs.FileHandle;
import std.fs.Files;
import std.process.Command;
import std.thread.Mutex;

/**
 * A GNU make jobserver in the FIFO style, so Ninja 1.13+ (and make 4.4+) can share one token pool with
 * Haxeon's own actions. Each running job holds one token; a client that runs several jobs, such as a
 * Ninja build, reads more tokens from the FIFO and returns them as its jobs finish.
 *
 * Haxeon holds the FIFO open read-write for the pool's life and moves its own tokens through that one handle.
 * Read-write never blocks the open on Linux or macOS, and with Haxeon itself a writer a read waits for a token
 * instead of seeing the end of the FIFO; the runtime leaves the GC free to run while a thread waits there. Clients
 * open the FIFO by its path, from MAKEFLAGS. Off on Windows.
 */
class JobServer {
	public final path:String;
	public final tokens:Int;

	/** Value for MAKEFLAGS in the environment of a jobserver client. */
	public final makeFlags:String;

	final token = Bytes.ofString("+");
	final mutex = new Mutex();

	/** Closed by the last thread to leave it once `stop` has begun, so no read or write meets a reused descriptor. */
	var pool:Null<FileHandle>;

	/** Threads using `pool`, counted under `mutex`; a read waiting for a token stays counted without holding it. */
	var users = 0;

	var stopping = false;

	function new(path:String, tokens:Int, pool:FileHandle) {
		this.path = path;
		this.tokens = tokens;
		this.makeFlags = ' -j$tokens --jobserver-auth=fifo:$path';
		this.pool = pool;
	}

	/** Returns null where FIFOs are unavailable or the pool cannot be created. */
	public static function start(directory:String, tokens:Int):Null<JobServer> {
		if (HostSystem.isWindows() || tokens < 1)
			return null;
		var fifo = Paths.join([directory, "jobserver-" + '${SystemRandom.next(1000000000)}' + ".fifo"]);
		try {
			Files.createDirectory(directory).unwrap();
			if (!new Command("mkfifo").args(["-m", "600", fifo]).status().match(Ok(Exited(0)))) {
				removeFifo(fifo);
				return null;
			}
		} catch (_:Exception) {
			removeFifo(fifo);
			return null;
		}
		switch FileHandle.open(fifo, ReadWrite) {
			case Ok(pool):
				// A pool is a few bytes, far below what a FIFO buffers, so this write does not wait for a reader.
				if (pool.write(Bytes.ofString(("+").repeat(tokens))).isOk())
					return new JobServer(fifo, tokens, pool);
				_ = pool.close();
			case Err(_):
		}
		removeFifo(fifo);
		return null;
	}

	static function removeFifo(fifo:String):Void {
		try
			if (HostFiles.exists(fifo))
				HostFiles.deleteFile(fifo)
		catch (_:Exception) {}
	}

	/** Blocks until a token is available, and answers whether it got one. The caller must `release` it. */
	public function acquire():Bool {
		var held = enter();
		if (held == null)
			return false;
		// One byte at a time: a larger read would swallow tokens that belong to other jobs.
		var got = switch held.read(Bytes.alloc(1)) {
			case Ok(count): count == 1;
			case Err(_): false;
		};
		return !leave() && got;
	}

	public function release():Void {
		var held = enter();
		if (held == null)
			return;
		_ = held.write(token);
		leave();
	}

	/**
	 * Closes the pool and removes the FIFO. Tokens held then are dropped, and later `acquire` answers false. A thread
	 * still waiting in `acquire` gets a token written for it so it can leave; the pool closes when the last one has.
	 */
	public function stop():Void {
		mutex.acquire();
		var held = stopping ? null : pool, waiting = users;
		stopping = true;
		if (held != null)
			users++;
		mutex.release();
		if (held != null) {
			if (waiting > 0)
				_ = held.write(Bytes.ofString(("+").repeat(waiting)));
			leave();
		}
		removeFifo(path);
	}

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
}
