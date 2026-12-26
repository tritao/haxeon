package std.reactive;

/**
 * Tracking is local to the executing thread; reactive graphs remain owned by their application thread. A Wasm module
 * runs on one thread, which owns them.
 */
class ReactiveRuntime {
	#if wasm
	static var tracking:Null<ReactiveCollector>;
	static var creationLog:Null<ReactiveCreationLog>;
	#else
	static final ownerClaimed:Bool = reactiveClaimOwner();
	static final creationLogs = std.thread.ThreadLocal<ReactiveCreationLog>();
	#end
	static final pendingEffects:Array<Effect> = [];
	static var flushing:Bool = false;
	// The queue has one owner and cannot be flushed recursively. Keeping its cursor with
	// the queue also lets exception recovery see it without allocating a captured cell.
	static var flushIndex:Int = 0;
	static var flushFirstError:Null<Exception> = null;
	static var flushHasError:Bool = false;
	/** Additional failures from the last non-empty flush, after the first error. */
	public static private(set) var lastFlushSuppressedErrors:Int = 0;

	/**
	 * While set, told of every write that invalidates a reader, with the source written: for a caller that must say why a
	 * computation keeps being invalidated, such as a UI whose feedback passes do not settle, which reads the call stack
	 * there. Null, as it is but while such a caller looks, costs a write one check.
	 */
	public static var writeObserver:Null<ReactiveSource->Void> = null;

	/**
	 * A counter `changed` advances, for retained computations outside the dependency graph to tell that something
	 * changed.
	 */
	public static private(set) var version:Int = 0;

	/** Compiler-generated field reads branch on this once before loading per-object tracking state. */
	public static function isTracking():Bool {
		#if wasm
		return currentCollector() != null;
		#else
		return reactiveIsTracking();
		#end
	}

	static function currentCollector():Null<ReactiveCollector> {
		#if wasm
		return tracking;
		#else
		return reactiveCurrentCollector();
		#end
	}

	static function setCollector(value:Null<ReactiveCollector>):Void {
		#if wasm
		tracking = value;
		#else
		reactiveSetCollector(value);
		#end
	}

	/** The calling thread's creation log, or null before it tracked a creation. */
	static function currentCreationLog():Null<ReactiveCreationLog> {
		#if wasm
		return creationLog;
		#else
		return creationLogs.value;
		#end
	}

	/** Records an Observable allocated by this tracking invocation without retaining it afterwards. */
	public static function recordObservableCreation(object:Dynamic):Void {
		if (!isTracking()) return;
		var log = currentCreationLog();
		if (log == null) {
			log = ReactiveCreationLog();
			#if wasm
			creationLog = log;
			#else
			creationLogs.value = log;
			#end
		}
		log.append(object);
	}

	static function finishCreationScope(previousStart:Int, previousCount:Int, previous:Null<ReactiveCollector>):Void {
		var log = currentCreationLog();
		if (log != null) {
			log.clearFrom(previousCount);
			log.start = previousStart;
			#if !wasm
			// A worker thread must not retain its log after its outermost scope.
			if (previous == null && previousCount == 0 && !isOwnerThread()) creationLogs.value = null;
			#end
		}
	}

	/** Reactive subscriptions and observed writes belong to the application thread. */
	@:allow(std.reactive.ReactiveDependencySet) static function claimSubscriptionOwner(source:ReactiveSource,
			fieldBit:Int):Void {
		if (!isOwnerThread())
			throw Exception('Cannot subscribe to reactive field $fieldBit from a non-owner thread');
	}

	@:allow(std.reactive.ReactiveSource) static function assertOwnerThreadForInvalidation():Void {
		if (!isOwnerThread())
			throw Exception("Cannot invalidate reactive readers from a non-owner thread");
	}

	static function isOwnerThread():Bool {
		#if wasm
		return true;
		#else
		return ownerClaimed && reactiveIsOwner();
		#end
	}


	/** Creates a source once, using the concrete object's Observable layout. */
	public static function createObservableSource(fieldCount:Int):ObservableSource return ObservableSource(fieldCount);

	/** Shared slow path for a tracked Observable read. */
	public static function recordObservableRead(source:ObservableSource,
			fieldBit:Int):Void source.recordFieldRead(fieldBit);

	/** Shared slow path after a changed Observable field has been assigned. */
	public static function invalidateObservable(source:Null<ObservableSource>, fieldBit:Int):Void {
		if (source != null) source.invalidateField(fieldBit);
	}

	/** Publishes a change from an external retained computation. */
	public static function changed():Void version = version == 0x7fffffff ? 1 : version + 1;

	/** Enter tracking for a direct method call; callers restore the returned value on success and failure. */
	public static function enterTracking(collector:ReactiveCollector):TrackingFrame {
		if (collector == null) throw Exception("Reactive tracking requires a collector");
		var previous = currentCollector();
		var log = currentCreationLog();
		var previousStart = log == null ? 0 : log.start;
		var previousCount = log == null ? 0 : log.count;
		if (log != null) log.start = previousCount;
		setCollector(collector);
		return TrackingFrame(previous, previousStart, previousCount);
	}

	/**
	 * Restores the tracking `enterTracking` returned `frame` from. Call it whether the tracked code succeeded or threw.
	 */
	public static function leaveTracking(frame:TrackingFrame):Void {
		setCollector(frame.previous);
		finishCreationScope(frame.previousStart, frame.previousCount, frame.previous);
	}

	/**
	 * Runs `run` with `collector` recording the sources it reads, and returns its result; the previous tracking comes
	 * back after, also when `run` throws.
	 */
	public static function withTracking<T>(collector:ReactiveCollector, run:Void->T):T {
		if (run == null) throw Exception("Reactive tracking requires a computation");
		var frame = enterTracking(collector);
		try {
			var result = run();
			leaveTracking(frame);
			return result;
		} catch (error:Exception) {
			leaveTracking(frame);
			throw error;
		}
	}

	/** Runs a framework callback outside the build/effect scope that scheduled it. */
	public static function withoutTracking<T>(run:Void->T):T {
		var previous = currentCollector();
		if (previous == null) return run();
		setCollector(null);
		try {
			var result = run();
			setCollector(previous);
			return result;
		} catch (error:Exception) {
			setCollector(previous);
			throw error;
		}
	}

	/** Runs a one-argument framework callback without allocating a wrapper closure. */
	public static function withoutTracking1<T>(run:T->Void, value:T):Void {
		var previous = currentCollector();
		if (previous == null) {
			run(value);
			return;
		}
		setCollector(null);
		try {
			run(value);
			setCollector(previous);
		} catch (error:Exception) {
			setCollector(previous);
			throw error;
		}
	}

	@:allow(std.reactive.ReactiveSource) static function track(source:ReactiveSource):Void {
		var current = currentCollector();
		if (current != null) current.track(source);
	}

	@:allow(std.reactive.ObservableSource) static function trackField(source:ReactiveSource, fieldBit:Int):Void {
		var current = currentCollector();
		if (current != null) current.trackField(source, fieldBit);
	}

	/** Signal writes are forbidden in every tracking invocation. */
	public static function assertSignalWritable(source:ReactiveSource, ?operation:String):Void {
		if (isTracking()) throw Exception("Cannot write " + (operation
			== null ? "a signal, State or Observable field" : operation) + " inside a reactive tracking scope");
		if (source.hasFieldReaders(0)
			&& !isOwnerThread()) throw Exception("Cannot write Signal.value from a non-owner thread");
	}

	/** 0 permits a write, 1 rejects a tracked write, and 2 rejects a write by another thread. */
	public static function observableWriteStatus(source:Null<ObservableSource>, fieldBit:Int, owner:Dynamic):Int {
		if (isTracking()) {
			var log = currentCreationLog();
			if (log == null || !log.contains(owner)) return 1;
		}
		if (source != null && source.hasFieldReaders(fieldBit) && !isOwnerThread()) return 2;
		return 0;
	}

	@:allow(std.reactive.Effect) static function enqueue(effect:Effect):Void {
		if (!effect.pending && !effect.disposed) {
			effect.pending = true;
			pendingEffects.push(effect);
		}
	}

	static inline final MAX_FLUSH_ITERATIONS = 10000;

	/** Recomputes queued effects once after the frame's writes have settled. */
	@:noWarning("throw-non-exception")
	public static function flushEffects():Void {
		if (flushing || isTracking() || pendingEffects.length == 0) return;
		if (!isOwnerThread()) throw Exception("Cannot flush reactive effects from a non-owner thread");
		flushing = true;
		flushIndex = 0;
		flushHasError = false;
		flushFirstError = null;
		lastFlushSuppressedErrors = 0;
		while (flushIndex < pendingEffects.length) {
			if (flushIndex >= MAX_FLUSH_ITERATIONS) {
				for (i in flushIndex...pendingEffects.length)
					pendingEffects[i].pending = false;
				if (!flushHasError) {
					flushFirstError =
						Exception("Reactive effect flush exceeded maximum iterations (possible cycle)");
					flushHasError = true;
				}
				break;
			}
			var effect = pendingEffects[flushIndex];
			flushIndex++;
			try {
				effect.pending = false;
				if (!effect.disposed && effect.dirty) effect.run();
			} catch (error:Exception) {
				// Validation can throw before runBody marks the effect as failed.
				effect.markFailed();
				if (!flushHasError) {
					flushFirstError = error;
					flushHasError = true;
				} else lastFlushSuppressedErrors++;
			}
		}
		pendingEffects.truncate(0);
		flushIndex = 0;
		flushing = false;
		if (flushHasError) {
			var first = flushFirstError;
			flushFirstError = null;
			flushHasError = false;
			if (first != null)
				throw first;
		}
	}
}

/** Reused per-thread object identities, with one slice per nested tracking invocation. */
private class ReactiveCreationLog {
	final objects:Array<Dynamic> = [];
	public var start:Int = 0;
	public var count:Int = 0;
	public function new() {}
	public function append(object:Dynamic):Void {
		if (count == objects.length) objects.push(object);
		else objects[count] = object;
		count++;
	}
	public function contains(object:Dynamic):Bool {
		var index = count;
		while (index > start) {
			index--;
			if (objects[index] == object) return true;
		}
		return false;
	}
	public function clearFrom(first:Int):Void {
		while (count > first) {
			count--;
			objects[count] = null;
		}
	}
}

#if !wasm
@:hlNative("haxeon_runtime", "__reactive_is_tracking") internal extern function reactiveIsTracking():Bool;

@:hlNative("haxeon_runtime", "__reactive_claim_owner") internal extern function reactiveClaimOwner():Bool;

@:hlNative("haxeon_runtime", "__reactive_is_owner") internal extern function reactiveIsOwner():Bool;

@:hlNative("haxeon_runtime",
	"__reactive_current_collector") internal extern function reactiveCurrentCollector():Dynamic;

@:hlNative("haxeon_runtime",
	"__reactive_set_collector") internal extern function reactiveSetCollector(value:Dynamic):Void;

#end
