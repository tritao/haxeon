package std.reactive;

/**
 * The sources a computation read, kept from one run to the next: what `Derived` and `Effect` are built on. Each run tracks
 * the sources it reads, once each, and a change to one of them marks the computation stale.
 */
class ReactiveDependencySet extends ReactiveSource implements ReactiveCollector {
	static inline var Clean:Int = 0;
	static inline var MaybeStale:Int = 1;
	static inline var Dirty:Int = 2;
	static inline var Failed:Int = 3;
	static inline var MaxStamp:Int = 0x7fffffff;
	static inline var IndexThreshold:Int = 64;

	/**
	 * Whether the set only records what a computation reads, for its owner to read back, instead of subscribing to it.
	 */
	public final captureOnly:Bool;
	var readerHead:Null<ReactiveEdge>;
	// The capture-only form has no edge tail and uses this slot for its index.
	var readerTail:Dynamic;
	var edgeCount:Int = 0;
	var runStamp:Int = 0;
	// Capture-only readers use this for their source array. Subscribing readers
	// use the otherwise unused slot for their optional large-reader index.
	var captureSources:Dynamic;
	// Made with the source array, by a capture-only reader's first read.
	var captureFieldBits:Null<Array<Int>>;
	// Capture readers store the slice start; subscribing readers count fallback
	// scan work until an index is warranted.
	var captureSliceStart:Int = 0;
	var status:Int = Dirty;

	inline function captureArray():Array<ReactiveSource> return cast captureSources;
	inline function getIdentityIndex():Null<ReactiveIdentityIndex> return captureOnly
		? cast readerTail : cast captureSources;
	inline function setIdentityIndex(index:ReactiveIdentityIndex):Void {
		if (captureOnly) readerTail = index else captureSources = index;
	}

	/** Whether a source the computation read has changed since it last ran, checked now: `validateIfNeeded`. */
	public var dirty(get, never):Bool;

	/** Whether a source the computation read has changed since it last ran: `validateIfNeeded`. */
	public function get_dirty():Bool return validateIfNeeded();

	/** An empty set, subscribing to what is tracked unless `captureOnly`. */
	public function new(captureOnly:Bool = false) {
		super();
		this.captureOnly = captureOnly;
		if (captureOnly) status = Clean;
	}

	/** Records a source once in the active run, reusing its edge on the next run. */
	public function track(source:ReactiveSource):Void {
		trackField(source, 0);
	}

	/** Records one field dependency on a shared observable object source. */
	public function trackField(source:ReactiveSource, fieldBit:Int):Void {
		if (source == null) throw new Exception("Reactive dependencies require a source");
		source.checkFieldBit(fieldBit);
		if (captureOnly) {
			if (captureSources == null) {
				var initial:Array<ReactiveSource> = [];
				captureSources = initial;
			}
			var fieldBits = captureFieldBits;
			if (fieldBits == null) {
				fieldBits = [];
				captureFieldBits = fieldBits;
			}
			var sources = captureArray(), identityIndex = getIdentityIndex();
			if (identityIndex != null) {
				if (identityIndex.contains(source, fieldBit)) return;
				identityIndex.put(source, fieldBit, null);
			} else {
				for (index in captureSliceStart...sources.length)
					if ((sources[index] == source) && fieldBits[index] == fieldBit) return;
				if (sources.length - captureSliceStart >= IndexThreshold) {
					identityIndex = new ReactiveIdentityIndex(true);
					setIdentityIndex(identityIndex);
					for (index in captureSliceStart...sources.length)
						identityIndex.put(sources[index], fieldBits[index], null);
					identityIndex.put(source, fieldBit, null);
				}
			}
			sources.push(source);
			fieldBits.push(fieldBit);
			return;
		}
		var edge:Null<ReactiveEdge> = null,
			identityIndex = getIdentityIndex(),
			tail:Null<ReactiveEdge> = cast readerTail;
		if (identityIndex != null) edge = identityIndex.get(source, fieldBit);
		else if (tail != null && (tail.source == source) && tail.fieldBit == fieldBit)
			edge = tail;
		else {
			var first = source.firstReader();
			if (first != null && (first.reader == this) && first.fieldBit == fieldBit)
				edge = first;
			else if (first != null && first.sourceNext != null) {
				var candidate = readerHead;
				while (candidate != null) {
					if (captureSliceStart < IndexThreshold) captureSliceStart++;
					if ((candidate.source == source) && candidate.fieldBit == fieldBit) {
						edge = candidate;
						break;
					}
					candidate = candidate.readerNext;
				}
				if (edgeCount > IndexThreshold && captureSliceStart >= IndexThreshold) {
					identityIndex = new ReactiveIdentityIndex(false);
					setIdentityIndex(identityIndex);
					candidate = readerHead;
					while (candidate != null) {
						identityIndex.put(candidate.source, candidate.fieldBit, candidate);
						candidate = candidate.readerNext;
					}
				}
			}
		}
		if (edge == null) {
			ReactiveRuntime.claimSubscriptionOwner(source, fieldBit);
			edge = new ReactiveEdge(source, this, fieldBit);
			linkReader(edge);
			source.subscribe(edge);
			if (identityIndex != null) identityIndex.put(source, fieldBit, edge);
		}
		edge.stamp = runStamp;
	}

	function linkReader(edge:ReactiveEdge):Void {
		var tail:Null<ReactiveEdge> = cast readerTail;
		edge.readerPrevious = tail;
		edge.readerNext = null;
		if (tail == null) readerHead = edge else tail.readerNext = edge;
		readerTail = edge;
		edgeCount++;
	}

	/** How many sources the set holds. */
	public function dependencyCount():Int return captureOnly ? pendingCount() : edgeCount;

	/**
	 * A position in what the set has recorded, to give `truncatePending` later; for a capturing set, it also starts a
	 * new slice that dependencies are told apart within.
	 */
	public function dependencyMarker():Int {
		if (!captureOnly) return edgeCount;
		var marker = pendingCount();
		// Each retained computation needs its own slice even when a sibling read
		// the same source earlier in this frame. Keep deduplication within a slice.
		captureSliceStart = marker;
		var identityIndex = getIdentityIndex();
		if (identityIndex != null) identityIndex.clear();
		return marker;
	}

	function unlinkReader(edge:ReactiveEdge):Void {
		var identityIndex = getIdentityIndex();
		if (identityIndex != null) identityIndex.remove(edge.source, edge.fieldBit);
		var previous = edge.readerPrevious, next = edge.readerNext;
		if (previous == null) readerHead = next else previous.readerNext = next;
		if (next == null) readerTail = previous else next.readerPrevious = previous;
		edge.readerPrevious = null;
		edge.readerNext = null;
		edgeCount--;
	}

	function beginDependencies():Void {
		captureSliceStart = 0;
		if (runStamp == MaxStamp) {
			var edge = readerHead;
			while (edge != null) {
				edge.stamp = 0;
				edge = edge.readerNext;
			}
			runStamp = 1;
		} else
			runStamp++;
	}

	function finishDependencies():Void {
		var edge = readerHead;
		while (edge != null) {
			var next = edge.readerNext;
			if (edge.stamp != runStamp) {
				edge.source.unsubscribe(edge);
				unlinkReader(edge);
			} else {
				edge.seenVersion = edge.source.versionAt(edge.fieldBit);
			}
			edge = next;
		}
		status = Clean;
	}

	/** A failed run retains only the inputs it reached, without pulling them again. */
	function failDependencies():Void {
		var edge = readerHead;
		while (edge != null) {
			var next = edge.readerNext;
			if (edge.stamp != runStamp) {
				edge.source.unsubscribe(edge);
				unlinkReader(edge);
			} else edge.seenVersion = edge.source.versionAt(edge.fieldBit);
			edge = next;
		}
		status = Failed;
	}

	/** Pulls derived inputs and checks whether any source version changed. */
	function sourcesChanged():Bool {
		var edge = readerHead;
		while (edge != null) {
			edge.source.ensureCurrent();
			if (edge.seenVersion != edge.source.versionAt(edge.fieldBit)) return true;
			edge = edge.readerNext;
		}
		return false;
	}

	/**
	 * Whether the computation must run again: it is dirty or failed, or a source that may be stale proves changed.
	 * Marks it clean otherwise.
	 */
	public function validateIfNeeded():Bool {
		if (status == Clean) return false;
		if (status == Dirty || status == Failed) return true;
		if (sourcesChanged()) {
			markDirty();
			return true;
		}
		status = Clean;
		return false;
	}

	/** Whether a source the computation read may have changed, not yet checked. */
	public function hasMaybeStaleInputs():Bool return status == MaybeStale;

	/** Whether the computation is known to need running again: dirty, or failed last time. */
	public function isDirtyState():Bool return status == Dirty || status == Failed;

	/** Whether the computation's last run threw an error. */
	public function isFailedState():Bool return status == Failed;

	/** Marks the computation current. */
	public function markClean():Void status = Clean;

	/** Marks the computation as having failed, so it runs again on its next read. */
	public function markFailed():Void status = Failed;

	/** Publishes a changed computed value after its dependencies have been refreshed. */
	public function publishVersionChange():Void {
		bumpVersion();
		invalidateReaders();
	}

	/** Marks the computation as needing to run again, and invalidates what read it. */
	public function markDirty():Void {
		if (status == Dirty) return;
		status = Dirty;
		bumpVersion();
		invalidateReaders();
		onInvalidated();
	}

	function markDirtyOnly():Void {
		if (status == Dirty) return;
		status = Dirty;
		invalidateReaders();
		onInvalidated();
	}

	/** Called only once an input's version proves that this reader is stale. */
	public function onInvalidated():Void {}

	/** Pushes a candidate invalidation through the graph; values are checked on demand. */
	public function markMaybeStale():Void {
		// A failed computation stays dirty, but a later input change must propagate again.
		if (status == Failed) {
			onMaybeStale();
			invalidateReaders();
			return;
		}
		if (status != Clean) return;
		status = MaybeStale;
		onMaybeStale();
		invalidateReaders();
	}

	/** Called when a source the computation read may have changed; an `Effect` queues itself here. */
	public function onMaybeStale():Void {}

	override public function ensureCurrent():Void
		validateIfNeeded();

	/** Replaces dependencies from a reusable slice of source objects. */
	public function setDependencies(sources:Array<ReactiveSource>, start:Int, end:Int):Void {
		if (captureOnly) throw new Exception("A capture-only dependency log cannot subscribe");
		beginDependencies();
		var limit = end > sources.length ? sources.length : end;
		var first = start < 0 ? 0 : start > limit ? limit : start;
		for (index in first...limit) track(sources[index]);
		finishDependencies();
	}

	/** How many sources a capturing set has recorded; 0 for a subscribing one. */
	public function pendingCount():Int
		return !captureOnly || captureSources == null ? 0 : captureArray().length;

	/** The source a capturing set recorded at `index`. */
	public function pendingSourceAt(index:Int):ReactiveSource
		return captureArray()[index];

	/** The field of the source a capturing set recorded at `index`. */
	public function pendingFieldBitAt(index:Int):Int {
		var fieldBits = captureFieldBits;
		return fieldBits == null ? 0 : fieldBits[index];
	}

	/** Forgets what a capturing set recorded after `marker`, a `dependencyMarker`. */
	public function truncatePending(marker:Int):Void {
		if (!captureOnly) return;
		var identityIndex = getIdentityIndex();
		if (identityIndex != null) identityIndex.clear();
		var fieldBits = captureFieldBits;
		if (captureSources != null && fieldBits != null) {
			var sources = captureArray();
			sources.truncate(marker < 0 ? 0 : marker);
			fieldBits.resize(sources.length);
			captureSliceStart = sources.length;
		} else captureSliceStart = 0;
	}

	/** Forgets everything a capturing set recorded. */
	public function clearPending():Void {
		if (!captureOnly) return;
		var identityIndex = getIdentityIndex();
		if (identityIndex != null) identityIndex.clear();
		if (captureSources != null) captureArray().truncate(0);
		var fieldBits = captureFieldBits;
		if (fieldBits != null) fieldBits.truncate(0);
		captureSliceStart = 0;
	}

	/** Tracks each of this set's sources in `target` too. */
	public function appendDependenciesTo(target:ReactiveDependencySet):Void {
		if (captureOnly) {
			var fieldBits = captureFieldBits;
			if (captureSources != null && fieldBits != null) {
				var sources = captureArray();
				for (index in 0...sources.length) target.trackField(sources[index], fieldBits[index]);
			}
			return;
		}
		var edge = readerHead;
		while (edge != null) {
			target.trackField(edge.source, edge.fieldBit);
			edge = edge.readerNext;
		}
	}

	/** Unsubscribe retained readers when their owning cache or context is released. */
	public function clearDependencies():Void {
		// A capture log has no subscriptions; its pending slice remains intact.
		if (captureOnly) {
			status = Dirty;
			return;
		}
		var identityIndex = getIdentityIndex();
		if (identityIndex != null) identityIndex.clear();
		var edge = readerHead;
		while (edge != null) {
			var next = edge.readerNext;
			edge.source.unsubscribe(edge);
			edge.readerPrevious = null;
			edge.readerNext = null;
			edge.sourcePrevious = null;
			edge.sourceNext = null;
			edge = next;
		}
		readerHead = null;
		readerTail = null;
		edgeCount = 0;
		status = Dirty;
	}
}
