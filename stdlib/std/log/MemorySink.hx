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
		defer lock.release();
		kept.push(record);
	}

	/** The records written so far, as a new array. */
	public function records():Array<Record> {
		lock.acquire();
		defer lock.release();
		return kept.copy();
	}

	/** Forgets the records written so far. */
	public function clear():Void {
		lock.acquire();
		defer lock.release();
		kept.truncate(0);
	}
}
