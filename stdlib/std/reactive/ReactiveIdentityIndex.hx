package std.reactive;

/** An adaptive reader-local table. Hashes choose a bucket; identity decides equality. */
internal class ReactiveIdentityIndex {
	var sources:Array<Null<ReactiveSource>> = [];
	var bits:Array<Int> = [];
	var edges:Null<Array<Null<ReactiveEdge>>>;
	// Capture slices can become small again after a large one. Keep the occupied
	// slots so clearing a slice costs O(its reads), not O(the largest past slice).
	final occupied:Null<Array<Int>>;
	var count:Int = 0;

	public function new(captureOnly:Bool) {
		occupied = captureOnly ? [] : null;
		edges = captureOnly ? null : [];
		// Promotion happens after 64 entries. Start below half full.
		resize(128);
	}

	/** Grows the empty tables to `capacity` slots. */
	function resize(capacity:Int):Void {
		sources.resize(capacity);
		bits.resize(capacity);
		var e = edges;
		if (e != null) e.resize(capacity);
	}

	function slot(source:ReactiveSource, bit:Int):Int {
		var mask = sources.length - 1;
		var index = (source.identityHash ^ (bit * 0x9e3779b9)) & mask;
		while (sources[index] != null && (!(sources[index] == source) || bits[index] != bit))
			index = (index + 1) & mask;
		return index;
	}

	public function contains(source:ReactiveSource, bit:Int):Bool return sources[slot(source, bit)] != null;

	public function get(source:ReactiveSource, bit:Int):Null<ReactiveEdge> {
		var e = edges;
		return e == null ? null : e[slot(source, bit)];
	}

	public function put(source:ReactiveSource, bit:Int, edge:Null<ReactiveEdge>):Void {
		if ((count + 1) * 2 > sources.length) grow();
		var index = slot(source, bit);
		if (sources[index] == null) {
			count++;
			if (occupied != null) occupied.push(index);
		}
		sources[index] = source;
		bits[index] = bit;
		var e = edges;
		if (e != null) e[index] = edge;
	}

	function grow():Void {
		var oldSources = sources, oldBits = bits, oldEdges = edges;
		sources = [];
		bits = [];
		if (oldEdges != null) edges = [];
		resize(oldSources.length * 2);
		count = 0;
		if (occupied != null) occupied.truncate(0);
		for (index in 0...oldSources.length) {
			var source = oldSources[index];
			if (source != null) put(source, oldBits[index], oldEdges != null ? oldEdges[index] : null);
		}
	}

	public function remove(source:ReactiveSource, bit:Int):Void {
		var index = slot(source, bit);
		if (sources[index] == null) return;
		var mask = sources.length - 1;
		var e = edges;
		sources[index] = null;
		if (e != null) e[index] = null;
		count--;
		index = (index + 1) & mask;
		var displacedSource = sources[index];
		while (displacedSource != null) {
			var displacedBit = bits[index];
			var displacedEdge = e != null ? e[index] : null;
			sources[index] = null;
			if (e != null) e[index] = null;
			count--;
			put(displacedSource, displacedBit, displacedEdge);
			index = (index + 1) & mask;
			displacedSource = sources[index];
		}
	}

	public function clear():Void {
		var slots = occupied;
		var e = edges;
		if (slots != null) {
			for (index in slots) {
				sources[index] = null;
				if (e != null) e[index] = null;
			}
			slots.truncate(0);
		} else
			for (index in 0...sources.length) {
				sources[index] = null;
				if (e != null) e[index] = null;
			}
		count = 0;
	}
}
