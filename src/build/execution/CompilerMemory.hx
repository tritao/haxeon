package build.execution;

import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import runtime.NumberText;
import runtime.SystemRandom;
import std.regex.Regex;
import std.text.Format;

/** A compile under way: the most memory it is expected to hold, and what its process holds now. */
typedef CompileLoad = {
	final expected:Float;
	final resident:Float;
}

/**
 * What the compiles of every build on this machine hold in memory and are still going to take, by which a compile starts now
 * or waits (`CompilerClient.admit`). Free memory alone does not say: several compiles that start together each find it free,
 * and take it only later. So each compile under way is a file of the session directory, whose lock its client holds
 * (`reserve`): the lock ends with the client however that ends, and the file's name has what the compile is expected to take.
 *
 * Memory is measured through procfs: elsewhere `measured` is false, and no compile waits.
 */
class CompilerMemory {
	static inline final MEGABYTE = 1048576.0;

	/** What a compile is expected to take when its output was not compiled here before. */
	static inline final UNKNOWN_PEAK = 2048 * MEGABYTE;

	/** The part of the machine's memory compiles leave to everything else. */
	static inline final RESERVED_PART = 0.1;

	/** The part of the machine's memory that is free while idle workers stay for the next edit. */
	static inline final IDLE_FREE_PART = 0.2;

	public static final measured = HostSystem.isLinux();

	static function runningName():Regex
		return Regex.compile("^compile-([0-9a-f]{16})-([0-9]+)-[0-9a-f]+\\.running$").unwrap();

	/**
	 * How much memory is missing for a compile that is going to take `need` more, with `free` bytes free and `running` under
	 * way: none when zero or less. A compile that takes nothing more misses none, however little is free.
	 */
	public static function missing(need:Float, free:Float, running:Array<CompileLoad>):Float {
		if (need <= 0)
			return 0;
		for (load in running)
			need += Math.max(0, load.expected - load.resident);
		return need - free;
	}

	/**
	 * What compiles may still take: what the machine has free beyond `RESERVED_PART`, and no more than `limit` leaves when the
	 * processes of all workers hold `resident`.
	 */
	public static function free(resident:Float, limit:Null<Float>):Float {
		var machine = readMachine(),
			left = machine.available - machine.total * RESERVED_PART;
		return limit == null ? left : Math.min(left, limit - resident);
	}

	/** How much memory idle workers should give back while all workers hold `resident`; none when zero or less. */
	public static function idleExcess(resident:Float, limit:Null<Float>):Float {
		var excess = limit == null ? Math.NEGATIVE_INFINITY : resident - limit;
		if (!measured)
			return excess;
		var machine = readMachine();
		return Math.max(excess, machine.total * IDLE_FREE_PART - machine.available);
	}

	static function readMachine():{available:Float, total:Float} {
		var text = readProcFile("/proc/meminfo");
		return {available: kilobytesOf(text, "MemAvailable:"), total: kilobytesOf(text, "MemTotal:")};
	}

	/** The bytes a process holds in memory, or the most it held (`peak`): 0 when they cannot be read. */
	public static function ofProcess(pid:Int, peak:Bool = false):Float
		return try kilobytesOf(readProcFile('/proc/$pid/status'), peak ? "VmHWM:" : "VmRSS:")
			catch (_:Exception) 0;

	static function kilobytesOf(text:String, name:String):Float {
		for (line in text.split("\n"))
			if (line.startsWith(name)) {
				var kilobytes = NumberText.parseFloat(line.removePrefix(name).trim().split(" ")[0]);
				return Math.isNaN(kilobytes) ? 0 : kilobytes * 1024;
			}
		return 0;
	}

	static function peakPath(directory:String, output:String):String
		return Paths.join([directory, output + ".peak"]);

	/** What the compile of `output` (the digest that ends its worker's key) is expected to take: the most its last worker held. */
	public static function expected(directory:String, output:String):Float {
		var path = peakPath(directory, output);
		if (!HostFiles.exists(path))
			return UNKNOWN_PEAK;
		var megabytes = try NumberText.parseIntPrefix(HostFiles.readText(path)) catch (_:Exception) null;
		return megabytes == null || megabytes <= 0 ? UNKNOWN_PEAK : megabytes * MEGABYTE;
	}

	/** Records the most memory the process `pid`, which compiled `output`, held. */
	public static function recordPeak(directory:String, output:String, pid:Int):Void {
		var peak = ofProcess(pid, true);
		if (peak > 0)
			try
				HostFiles.writeText(peakPath(directory, output), '${Math.ceil(peak / MEGABYTE)}')
			catch (_:Exception) {}
	}

	static function releaseAndRemove(lock:std.fs.FileLock, path:String):Void {
		// Windows opens lock handles without FILE_SHARE_DELETE, so the handle must close before unlinking;
		// on POSIX unlink before unlock so no concurrent waiter can lock the unlinked inode.
		if (HostSystem.isWindows()) {
			lock.release();
			_ = std.fs.FileTree.removeAll(path);
		} else {
			_ = std.fs.FileTree.removeAll(path);
			lock.release();
		}
	}

	/** Notes that a compile of `output` expected to take `expected` runs, until the result is called. */
	public static function reserve(directory:String, output:String, expected:Float):() -> Void {
		// A client that looks for abandoned files can hold a new file's lock for a moment: another name is taken then.
		for (_ in 0...8) {
			var nonce = Format.hex(SystemRandom.next(0x3fffffff), 8),
				path = Paths.join([directory, 'compile-$output-${Math.ceil(expected / MEGABYTE)}-$nonce.running']);
			switch std.fs.FileLock.tryAcquire(std.fs.Path.of(path)) {
				case Ok(lock) if (lock != null):
					var held:std.fs.FileLock = lock;
					return () -> releaseAndRemove(held, path);
				case _:
			}
		}
		return () -> {};
	}

	/**
	 * The compiles under way, by output, with what each is expected to take. Removes the files of clients that ended.
	 * `entries` is the directory's listing when the caller has it.
	 */
	public static function running(directory:String, ?entries:Array<String>):Map<String, Float> {
		var result:Map<String, Float> = [];
		var name = runningName();
		for (entry in entries != null ? entries : HostFiles.readDirectory(directory)) {
			var found = entry.endsWith(".running") ? name.find(entry) : null;
			if (found == null)
				continue;
			var output = found.group(1) ?? "",
				megabytes = NumberText.parseIntPrefix(found.group(2)),
				path = Paths.join([directory, entry]);
			switch std.fs.FileLock.tryAcquire(std.fs.Path.of(path)) {
				case Ok(lock) if (lock != null):
					releaseAndRemove(lock, path);
				case _:
					var expected = (megabytes == null ? 0 : megabytes) * MEGABYTE, known = result.get(output);
					// Requests for one output are served by one worker, one after another.
					result.set(output, known == null ? expected : Math.max(known, expected));
			}
		}
		return result;
	}

	/**
	 * Reads a procfs file, whose reported size is zero, by streaming it. NUL separators become spaces,
	 * since HashLink strings end at the first NUL.
	 */
	public static function readProcFile(path:String):String {
		scoped var input = HostFiles.open(path, Read);
		var bytes = input.readAll().unwrap();
		for (index in 0...bytes.length)
			if (bytes.get(index) == 0)
				bytes.set(index, " ".code);
		return bytes.toString();
	}
}
