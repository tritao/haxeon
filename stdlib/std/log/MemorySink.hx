package std.log;

import std.thread.Mutex;

/** Records kept in memory, in the order they came: for a test to read what was logged. */
class MemorySink implements Sink {
	final kept:Array<Record> = [];
	final lock = new Mutex();

	/** A sink holding nothing yet. */
	public function new() {}

	/** Keeps `record`. */
	public function write(record:Record):Void {
		lock.acquire();
		kept.push(record);
		lock.release();
	}

	/** The records written so far, as a new array. */
	public function records():Array<Record> {
		lock.acquire();
		var result = kept.copy();
		lock.release();
		return result;
	}

	/** Forgets the records written so far. */
	public function clear():Void {
		lock.acquire();
		kept.truncate(0);
		lock.release();
	}
}
