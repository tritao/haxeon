package std.reactive;

import runtime.IdentityHash;

/** A versioned source with intrusive links to the computations that read it. */
class ReactiveSource {
	/** A counter that advances each time the source changes. */
	public private(set) var version:Int = 0;
	@:allow(std.reactive.ReactiveDependencySet)
	@:allow(std.reactive.ReactiveIdentityIndex)
	final identityHash:Int;
	var observerHead:Null<ReactiveEdge>;

	/** A source nothing reads yet. */
	public function new() identityHash = IdentityHash.of(this);

	/** Ordinary reactive sources have one dependency; Observable sources have field bits. */
	@:allow(std.reactive.ReactiveDependencySet)
	function checkFieldBit(fieldBit:Int):Void {
		if (fieldBit != 0) throw Exception('Reactive dependency bit $fieldBit is outside the source');
	}

	@:allow(std.reactive.ReactiveDependencySet)
	function firstReader():Null<ReactiveEdge> return observerHead;

	/** Version of the dependency represented by one edge. Ordinary sources have a single version. */
	public function versionAt(fieldBit:Int):Int return version;

	@:allow(std.reactive.ReactiveRuntime)
	function recordRead():Void
		ReactiveRuntime.track(this);

	@:allow(std.reactive.ReactiveDependencySet)
	function subscribe(edge:ReactiveEdge):Void {
		edge.sourcePrevious = null;
		edge.sourceNext = observerHead;
		if (observerHead != null) observerHead.sourcePrevious = edge;
		observerHead = edge;
	}

	@:allow(std.reactive.ReactiveDependencySet)
	function unsubscribe(edge:ReactiveEdge):Void {
		if (edge.sourcePrevious == null)
			observerHead = edge.sourceNext;
		else
			edge.sourcePrevious.sourceNext = edge.sourceNext;
		if (edge.sourceNext != null) edge.sourceNext.sourcePrevious = edge.sourcePrevious;
		edge.sourcePrevious = null;
		edge.sourceNext = null;
	}

	@:allow(std.reactive.ReactiveDependencySet)
	@:allow(std.reactive.Signal)
	function bumpVersion():Void
		version = version == 0x7fffffff ? 1 : version + 1;

	/** Derived sources pull their inputs here before a reader compares versions. */
	public function ensureCurrent():Void {}

	/** Pushes a maybe-stale mark; readers pull versions before doing their work. */
	public function invalidateReaders():Void {
		var edge = observerHead;
		if (edge == null) return;
		ReactiveRuntime.assertOwnerThreadForInvalidation();
		var observer = ReactiveRuntime.writeObserver;
		if (observer != null)
			observer(this);
		while (edge != null) {
			var next = edge.sourceNext;
			edge.reader.markMaybeStale();
			edge = next;
		}
	}

	/** Pushes invalidation only to readers of one field on a multi-field source. */
	public function invalidateFieldReaders(fieldBit:Int):Void markFieldReaders(fieldBit, true);

	/**
	 * Marks the readers of one field maybe stale, for a source whose `versionAt` tells whether that field changed: a
	 * reader that saw the version it has now stays clean.
	 */
	public function wakeFieldReaders(fieldBit:Int):Void markFieldReaders(fieldBit, false);

	function markFieldReaders(fieldBit:Int, forget:Bool):Void {
		var edge = observerHead;
		var observer = ReactiveRuntime.writeObserver;
		var checkedOwner = false;
		while (edge != null) {
			var next = edge.sourceNext;
			if (edge.fieldBit == fieldBit) {
				if (!checkedOwner) {
					ReactiveRuntime.assertOwnerThreadForInvalidation();
					checkedOwner = true;
				}
				if (observer != null) {
					observer(this);
					observer = null;
				}
				// Observable field versions are represented by each subscribed edge. Marking
				// the edge stale needs no per-object version array or allocation on first write.
				if (forget) edge.seenVersion = -1;
				edge.reader.markMaybeStale();
			}
			edge = next;
		}
	}

	/** Whether a computation depends on the field `fieldBit` of this source. */
	public function hasFieldReaders(fieldBit:Int):Bool {
		var edge = observerHead;
		while (edge != null) {
			if (edge.fieldBit == fieldBit)
				return true;
			edge = edge.sourceNext;
		}
		return false;
	}
}
