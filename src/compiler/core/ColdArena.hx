package compiler.core;

#if !wasm
import runtime.StoreNatives;
#end
import std.bytes.Bytes;

/**
 * Where a server that waits puts what its session keeps but a build seldom reads: blocks without pointers (a memo's columns, a packed
 * body, a written section), in files mapped to be read and written as memory is. They leave the collector's heap, which then
 * neither holds nor marks around them, and the system may take their pages back, as it cannot a heap's; the next build reads
 * them where they lie, and writes there too, so nothing is made again for it.
 *
 * The files have no name and go with what lies in them: a chunk is unmapped once the collector finds nothing left that holds it.
 * Blocks are moved only while `during` runs, by its thread, when no other reads them: what a session's packing goes through
 * anyway (`NarrowColumn.narrow`, `AstBody.pack`) then also moves it.
 */
class ColdArena {
	/** A chunk takes the disk's room whether it is filled or not, so the first is small and each after it twice the last. */
	static inline final FIRST_CHUNK = 1 << 20;

	static inline final LARGEST_CHUNK = 1 << 25;

	/** A smaller block stays: what holds it takes about as much. */
	static inline final LEAST = 32;

	@:processWide("the arena of the pause in progress, set and read by its thread alone")
	static var current:Null<ColdArena> = null;

	/**
	 * The chunks texts are moved to, which stay while the process does: a String has no word to hold its chunk by. What a text
	 * no longer read leaves there is never used again, so `MOST_TEXT` bounds them; past it texts stay in the heap.
	 */
	@:processWide("the text chunks, added to by the pause in progress alone")
	static final textChunks:Array<Bytes> = [];

	@:processWide("the bytes taken of the last text chunk, written by the pause in progress alone")
	static var textUsed = 0;

	static inline final TEXT_CHUNK = 1 << 23;
	static inline final MOST_TEXT = 1 << 27;

	/** A text is moved whole, with no holder to take its place, so a short one leaves the heap too. */
	static inline final LEAST_TEXT = 8;

	final directory:String;
	var nextChunk = FIRST_CHUNK;
	var used = 0;
	var full = false;

	/** The chunk the last block placed lies in. */
	public var chunk(default, null):Null<Bytes> = null;

	/** The bytes moved. */
	public var moved(default, null) = 0;

	function new(directory:String)
		this.directory = directory;

	/** Runs `pack`, what it packs moving to files in `directory`; returns the bytes moved, 0 where files cannot be mapped so. */
	public static function during(directory:String, pack:() -> Void):Int {
		var arena = new ColdArena(directory);
		current = arena;
		try
			pack()
		catch (error:Exception) {
			current = null;
			throw error;
		}
		current = null;
		return arena.moved;
	}

	/** The arena blocks move to now, or null when none do. */
	public static inline function active():Null<ColdArena>
		return current;

	/** Room for `size` bytes in `chunk`: where they start, or -1 when the block stays where it is. */
	public function place(size:Int):Int {
		#if wasm
		return -1;
		#else
		if (size < LEAST || full)
			return -1;
		var room = chunk;
		if (room == null || room.length - used < size) {
			var made = StoreNatives.scratch(directory, size > nextChunk ? size : nextChunk);
			if (made == null) {
				full = true;
				return -1;
			}
			chunk = made;
			used = 0;
			if (nextChunk < LARGEST_CHUNK)
				nextChunk <<= 1;
		}
		var at = used;
		used = at + size + 7 & ~7;
		moved += size;
		return at;
		#end
	}

	/** Moves `text`'s storage, for all that hold the String or `over`, the Bytes over it. */
	public static function keepText(text:String, ?over:Bytes):Void {
		#if !wasm
		var arena = current;
		if (arena != null && !arena.full)
			arena.placeText(text, over);
		#end
	}

	#if !wasm
	function placeText(text:String, over:Null<Bytes>):Void {
		// The storage ends in a NUL.
		var size = StoreNatives.textSize(text) + 1, count = textChunks.length;
		if (size < LEAST_TEXT || size > TEXT_CHUNK || StoreNatives.holdsText(text))
			return;
		if (count == 0 || TEXT_CHUNK - textUsed < size) {
			var made = (count + 1) * TEXT_CHUNK > MOST_TEXT ? null : StoreNatives.scratch(directory, TEXT_CHUNK);
			if (made == null)
				return;
			textChunks.push(made);
			textUsed = 0;
			count++;
		}
		StoreNatives.moveText(text, over, textChunks[count - 1], textUsed);
		textUsed = textUsed + size + 7 & ~7;
		moved += size;
	}
	#end

	/**
	 * What `bytes` holds, in Bytes over a copy out of the heap, or `bytes` when it stays: for a holder that then drops `bytes`, of
	 * which a view may be kept, or which is one.
	 */
	public static function copied(bytes:Bytes):Bytes {
		var arena = current;
		if (arena == null || bytes.length < LEAST || holds(bytes))
			return bytes;
		var at = arena.place(bytes.length), room = arena.chunk;
		if (at < 0 || room == null)
			return bytes;
		room.blit(at, bytes, 0, bytes.length);
		return Bytes.view(room, at, bytes.length);
	}

	/** Whether `bytes` lie in a mapped file, a chunk or a stored segment. */
	public static function holds(bytes:Bytes):Bool {
		#if wasm
		return false;
		#else
		return StoreNatives.holds(AtomicSlab.ofBytes(bytes));
		#end
	}

	/** Moves what `bytes` holds, for all its holders: bytes no view was made of, or none that is kept. */
	public static function keep(bytes:Null<Bytes>):Void {
		#if !wasm
		var arena = current;
		if (arena == null || bytes == null || bytes.length < LEAST || holds(bytes))
			return;
		var at = arena.place(bytes.length), room = arena.chunk;
		if (at >= 0 && room != null)
			StoreNatives.move(bytes, room, at);
		#end
	}
}
