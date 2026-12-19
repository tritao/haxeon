import std.bytes.Bytes;
import std.memory.Collector;

/**
 * Keeps one Bytes of every forty made, every other one only through a view of it, beside the Bytes of a String: their data
 * is what a compaction has to move for the pages the others left to be given back.
 */
class Phase {
	public final whole:Array<Null<Bytes>> = [];
	public final views:Array<Bytes> = [];
	public final texts:Array<Bytes> = [];

	static inline final MARGIN = 16;

	static inline function sizeOf(index:Int):Int
		return 300 + index % 1500;

	static inline function byteAt(index:Int, position:Int):Int
		return (index * 31 + position * 7) & 0xff;

	public function new() {
		for (index in 0...60000) {
			var size = sizeOf(index), bytes = Bytes.alloc(size);
			if (index % 40 != 0)
				continue;
			for (position in 0...size)
				bytes.set(position, byteAt(index, position));
			whole.push(index % 80 == 0 ? bytes : null);
			views.push(Bytes.view(bytes, MARGIN, size - 2 * MARGIN));
			texts.push(Bytes.ofString("text " + index));
		}
	}

	public function intact():Bool {
		for (place in 0...views.length) {
			var index = place * 40, size = sizeOf(index), view = views[place], bytes = whole[place];
			if (view.length != size - 2 * MARGIN)
				return false;
			for (position in 0...view.length)
				if (view.get(position) != byteAt(index, position + MARGIN))
					return false;
			if (bytes != null) {
				if (bytes.length != size || bytes.get(0) != byteAt(index, 0)
					|| bytes.get(size - 1) != byteAt(index, size - 1))
					return false;
				// A view reads and writes the data of the Bytes it was made from, wherever that data now lies.
				var read = bytes.get(MARGIN), written = read ^ 0xff;
				view.set(0, written);
				if (bytes.get(MARGIN) != written)
					return false;
				view.set(0, read);
			}
			var text = texts[place];
			if (text.getString(0, text.length) != "text " + index)
				return false;
		}
		return true;
	}
}

function main():Int {
	if (!Collector.allowMoving())
		return 1;
	for (_ in 0...3) {
		// Nothing is collected while the phase allocates, so what it keeps lies a few blocks to a page.
		Collector.setAutomatic(false);
		var phase = new Phase();
		Collector.setAutomatic(true);
		Collector.collectFully();
		var before = Collector.heapBytes();
		if (!Collector.compact(64 * 1024 * 1024))
			return 2;
		Collector.trim();
		if (Collector.heapBytes() * 2 > before)
			return 3;
		if (!phase.intact())
			return 4;
		// What the survivors moved to and left is allocated from again.
		var after = new Phase();
		if (!phase.intact() || !after.intact())
			return 5;
	}
	return 42;
}
