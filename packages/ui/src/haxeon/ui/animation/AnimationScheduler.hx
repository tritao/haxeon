package haxeon.ui.animation;

import haxeon.ui.animation.Animation;

/**
 * Advances active Haxe animations whenever the host drives a UI frame, and asks for frames while one changes. An
 * animation changes the view only through what it writes: a signal or state that views read rebuilds them, a scroll
 * offset settles in layout, and custom paint that reads it paints again; the scheduler itself rebuilds nothing.
 */
class AnimationScheduler {
	final active:Array<AnimationHandle>;
	final advanceScratch:Array<AnimationHandle> = [];
	internal var onFrameRequested:Null<Void->Void>;
	var hostReadsWaitAfterFrame = false;
	var skippedFrameRequest = false;
	var deferFreshAnimations = false;

	internal function new() {
		active = [];
		onFrameRequested = null;
	}

	/**
	 * Registers an animation and returns a stable handle for its lifetime. Re-tracking an already active animation
	 * preserves its existing handle, marks a waiting delayed animation fresh so prior idle wall time is not subtracted
	 * on the next host frame (leaving continuous animations untouched), and schedules a frame (or defers it to the
	 * host's wait scope).
	 */
	public function track(animation:Animation):AnimationHandle {
		if (animation == null)
			throw new Exception("Cannot track a null animation");
		var existing:Null<AnimationHandle> = null;
		for (handle in active)
			if (handle.matches(animation)) {
				existing = handle;
				break;
			}
		var delayed = (animation is DelayedAnimation) && (cast animation:DelayedAnimation).delaySeconds() > 0.0;
		var handle:AnimationHandle;
		if (existing != null) {
			if (delayed)
				existing.fresh = true;
			handle = existing;
		} else {
			handle = new AnimationHandle(this, animation);
			active.push(handle);
		}
		if (!hostReadsWaitAfterFrame || !delayed)
			requestFrame();
		else
			skippedFrameRequest = true;
		return handle;
	}

	/** Stops advancing `animation`, as cancelling the handle `track` returned for it does. */
	public function remove(animation:Animation):Void {
		if (animation == null || active.length == 0)
			return;
		var i = active.length - 1;
		while (i >= 0) {
			var handle = active[i];
			if (handle.matches(animation)) removeHandle(handle);
			i--;
		}
	}

	@:allow(haxeon.ui.animation.AnimationHandle)
	function removeHandle(handle:AnimationHandle):Void {
		if (handle == null)
			return;
		if (active.remove(handle)) handle.deactivate();
	}

	internal function advance(deltaSeconds:Float):Void {
		if (!finite(deltaSeconds) || deltaSeconds < 0.0)
			throw new Exception("Animation time must be finite and non-negative");
		if (active.length == 0) return;
		var deferFresh = deferFreshAnimations;
		var current = advanceScratch;
		current.truncate(0);
		for (handle in active) current.push(handle);
		for (handle in current) {
			if (!handle.active) continue;
			var step = deferFresh && handle.fresh ? 0.0 : deltaSeconds;
			handle.fresh = false;
			if (!handle.advance(step)) removeHandle(handle);
		}
		current.truncate(0);
		if (needsFrame)
			requestFrame();
	}

	internal function cancelAll():Void {
		if (active.length == 0)
			return;
		for (handle in active)
			handle.deactivate();
		active.truncate(0);
	}

	/** How many animations it is advancing. */
	public var activeCount(get, never):Int;
	inline function get_activeCount():Int
		return active.length;

	/** Whether some animation changes on every frame, as opposed to only waiting for a deadline. */
	public var needsFrame(get, never):Bool;
	function get_needsFrame():Bool {
		for (handle in active)
			if (handle.delaySeconds() <= 0.0)
				return true;
		return false;
	}

	/**
	 * Seconds until the earliest deadline when every active animation is waiting, or -1 when
	 * nothing is active or some animation needs frames now.
	 */
	public function waitSeconds():Float {
		var earliest = -1.0;
		for (handle in active) {
			var delay = handle.delaySeconds();
			if (delay <= 0.0)
				return -1.0;
			if (earliest < 0.0 || delay < earliest)
				earliest = delay;
		}
		return earliest;
	}

	/**
	 * Begins a host frame whose delta covers wall time since the previous frame. Returns the earliest wait among
	 * animations already settled before this frame (or -1), while deferring newly tracked or re-tracked animations to
	 * receive 0 on this frame so prior idle time is not subtracted from them. Pair with `endHostFrame`.
	 */
	internal function beginHostFrame():Float {
		deferFreshAnimations = true;
		return settledWaitSeconds();
	}

	/** Ends a host frame started by `beginHostFrame`, marking every active animation settled as of this frame. */
	internal function endHostFrame():Void {
		deferFreshAnimations = false;
		settleFresh();
	}

	/** Whether any active delayed animation is still waiting for a settling host frame before its deadline starts. */
	internal function hasFreshDelayed():Bool {
		for (handle in active)
			if (handle.fresh && handle.delaySeconds() > 0.0)
				return true;
		return false;
	}

	/**
	 * Marks a render scope after which the host reads `waitSeconds()` to schedule its next wake: a delayed animation
	 * tracked during this scope skips its immediate frame request, reported by `endHostWaitScope`.
	 */
	internal function beginHostWaitScope():Void {
		hostReadsWaitAfterFrame = true;
		skippedFrameRequest = false;
	}

	/** Ends a scope started by `beginHostWaitScope`, returning whether any delayed animation skipped a frame request. */
	internal function endHostWaitScope():Bool {
		var skipped = skippedFrameRequest;
		hostReadsWaitAfterFrame = false;
		skippedFrameRequest = false;
		return skipped;
	}

	function settledWaitSeconds():Float {
		var earliest = -1.0;
		for (handle in active) {
			if (handle.fresh)
				continue;
			var delay = handle.delaySeconds();
			if (delay <= 0.0)
				return -1.0;
			if (earliest < 0.0 || delay < earliest)
				earliest = delay;
		}
		return earliest;
	}

	function settleFresh():Void {
		for (handle in active)
			handle.fresh = false;
	}

	function requestFrame():Void {
		if (onFrameRequested != null)
			onFrameRequested();
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/** Stable registration returned by AnimationScheduler.track. */
class AnimationHandle {
	final scheduler:AnimationScheduler;
	final animation:Animation;

	/** Whether the animation is still being advanced. */
	public var active(default, null):Bool;

	@:allow(haxeon.ui.animation.AnimationScheduler)
	var fresh:Bool;

	@:allow(haxeon.ui.animation.AnimationScheduler)
	private function new(scheduler:AnimationScheduler, animation:Animation) {
		this.scheduler = scheduler;
		this.animation = animation;
		active = true;
		fresh = true;
	}

	/** Removes this animation from its scheduler. Repeated cancellation is safe. */
	public function cancel():Void {
		if (active)
			scheduler.removeHandle(this);
	}

	@:allow(haxeon.ui.animation.AnimationScheduler)
	function advance(deltaSeconds:Float):Bool
		return animation.advance(deltaSeconds);

	/** Time before this animation next changes anything visible; 0 when it changes every frame. */
	@:allow(haxeon.ui.animation.AnimationScheduler)
	function delaySeconds():Float {
		if (!(animation is DelayedAnimation))
			return 0.0;
		var delayed:DelayedAnimation = cast animation;
		return delayed.delaySeconds();
	}

	@:allow(haxeon.ui.animation.AnimationScheduler)
	function deactivate():Void
		active = false;

	@:allow(haxeon.ui.animation.AnimationScheduler)
	function matches(candidate:Animation):Bool
		return animation == candidate;
}
