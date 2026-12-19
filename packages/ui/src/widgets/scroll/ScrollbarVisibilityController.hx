package haxeon.ui.widgets.scroll;

import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.style.StyleEnvironment.ScrollbarVisibility;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;

/**
 * Mount-owned scrollbar visibility, independent of scroll geometry and paint. Its changes, at animation ticks and on
 * input, bump `changes`, which the scrollbar's style bindings read: a fade frame restyles the track and thumb alone.
 * Whether it shows at all is `shown`, which the scrollbar's body reads for hit testing.
 */
internal class ScrollbarVisibilityController implements DelayedAnimation implements Disposable implements BuildCallbacks {
	static inline var FadeInSeconds:Float = 0.3;
	static inline var IdleSeconds:Float = 0.5;
	static inline var FadeOutSeconds:Float = 0.2;

	public var opacity(default, null):Float = 0.0;
	public var viewportHovered(default, null):Bool = false;
	/** Track hover controls its stronger styling separately from pane hover. */
	public var hovered(default, null):Bool = false;
	public var dragging(default, null):Bool = false;
	public var focused(default, null):Bool = false;
	var policy:ScrollbarVisibility = ScrollbarVisibility.Auto;
	var reducedMotion:Bool = false;
	var available:Bool = false;
	var targetOpacity:Float = 0.0;
	var idleRemaining:Float = 0.0;
	var scheduler:Null<AnimationScheduler>;
	var handle:Null<AnimationHandle> = null;
	/**
	 * Bumped when its opacity or the scrollbar's styling changes; a change made during another scope's build is bumped once
	 * that build is laid out, since bumping it there would invalidate that build.
	 */
	public final changes:Signal<Int> = new Signal(0);

	/** Whether it shows at all (its opacity is above zero), signalled with `changes`: the thumb takes the pointer only then. */
	public final shown:Signal<Bool> = new Signal(false);
	var source:Null<ScrollController>;

	public function new() {}

	/**
	 * What the scroll view's build gives its scrollbar: the clock, the scroll source, the policy, whether the pane is
	 * hovered, and its context's `BuildContext.afterBuild`. A change this makes is signalled once the build is laid out,
	 * like one made during any other build: the scrollbar may be kept, and its style bindings follow the signal.
	 */
	public function syncWithBuild(clock:AnimationScheduler, source:ScrollController, policy:ScrollbarVisibility,
			reduceMotion:Bool, viewportHovered:Bool,
			@:escaping afterBuild:(@:escaping callback:Void->Void) -> Void):Void {
		this.afterBuild = afterBuild;
		attach(clock);
		bindSource(source);
		configure(policy, reduceMotion);
		setViewportHovered(viewportHovered);
		// Recover cleanly if a live release cancelled active scheduler handles while a fade or idle grace was running.
		if (animating() && (handle == null || !handle.active))
			updateAnimation();
	}

	/** Where a change made inside another scope's build is signalled from: once that build is laid out. */
	var afterBuild:Null < (@:escaping callback:Void->Void) -> Void > = null;

	var notifyQueued = false;
	var flushNotifyCallback:Null<Void->Void>;

	public function attach(clock:AnimationScheduler):Void {
		var previous = scheduler;
		if (previous == clock) return;
		detachScheduler(previous);
		scheduler = clock;
		updateAnimation();
	}

	/** Releases build callbacks and scheduler registration on live reload while preserving fade state to resume. */
	public function releaseBuild():Void {
		afterBuild = null;
		notifyQueued = false;
		detachScheduler(scheduler);
	}

	function detachScheduler(target:Null<AnimationScheduler>):Void {
		if (handle != null) cancelHandle();
		else if (target != null) target.remove(this);
	}

	function notifyChanged():Void {
		if (!ReactiveRuntime.isTracking()) {
			signal();
			return;
		}
		// Inside a build, its own scroll view's or another scope's (one that moves focus off the thumb), writing the signal
		// would invalidate that build: it is written once the build is laid out, before the frame is published, and the
		// scrollbar's bindings apply it in the same frame.
		var queue = afterBuild;
		if (notifyQueued || queue == null)
			return;
		notifyQueued = true;
		var flush = flushNotifyCallback;
		if (flush == null) {
			flush = () -> {
				if (!notifyQueued || afterBuild == null) return;
				notifyQueued = false;
				signal();
			};
			flushNotifyCallback = flush;
		}
		queue(flush);
	}

	function signal():Void {
		changes.value = changes.value + 1;
		var visible = opacity > 0.0;
		if (shown.value != visible) shown.value = visible;
	}

	public function bindSource(value:ScrollController):Void {
		if (source == value) return;
		source = value;
		// While building, not from layout: a new source starts with nothing known to scroll, and the change is signalled once
		// this build is laid out, so the scrollbar shows it in the same frame without waiting for a tick.
		applyAvailable(false);
	}

	public function configure(value:ScrollbarVisibility, reduceMotion:Bool):Void {
		if (policy == value && reducedMotion == reduceMotion) return;
		var previousPolicy = policy;
		policy = value;
		reducedMotion = reduceMotion;
		if (!available || policy == ScrollbarVisibility.Hidden) hide();
		else if (policy == ScrollbarVisibility.Always) showAlways();
		else if (held()) reveal();
		else {
			if (previousPolicy == ScrollbarVisibility.Always) {
				targetOpacity = 1.0;
				idleRemaining = IdleSeconds;
			}
			if (reducedMotion) setOpacity(targetOpacity);
			updateAnimation();
		}
	}

	/**
	 * Whether there is anything to scroll, which layout finds as it settles the scroll metrics. What it changes on screen
	 * shows in the frame being laid out: the scrollbar is restyled, or built again if it shows or hides, before the frame
	 * is published.
	 */
	public function setAvailable(value:Bool):Void {
		if (available == value) return;
		applyAvailable(value);
	}

	function applyAvailable(value:Bool):Void {
		available = value;
		if (!available) {
			// The pane can remain hovered while its content stops overflowing.
			// Retain that state so new overflow reveals without another pointer event.
			var wasActive = hovered || dragging || focused, previousOpacity = opacity;
			hovered = false;
			dragging = false;
			focused = false;
			hide();
			// The track and thumb are styled by these too, so clearing them is a change even when the scrollbar was
			// already transparent: a track hovered before its fade-in began would otherwise stay built wide.
			if (wasActive && opacity == previousOpacity) notifyChanged();
		} else if (policy == ScrollbarVisibility.Always) showAlways();
		else if (held()) reveal();
	}

	public function setViewportHovered(value:Bool):Void {
		if (viewportHovered == value) return;
		viewportHovered = value;
		interactionChanged();
	}

	public function setHovered(value:Bool):Void {
		if (hovered == value) return;
		hovered = value;
		interactionChanged();
	}

	public function setDragging(value:Bool):Void {
		if (dragging == value) return;
		dragging = value;
		interactionChanged();
	}

	public function setFocused(value:Bool):Void {
		if (focused == value) return;
		focused = value;
		interactionChanged();
	}

	/** Reveals from the current opacity; repeated activity never restarts the fade. */
	public function reveal():Void {
		if (!available || policy == ScrollbarVisibility.Hidden) return;
		targetOpacity = 1.0;
		idleRemaining = IdleSeconds;
		if (reducedMotion || policy == ScrollbarVisibility.Always) setOpacity(1.0);
		updateAnimation();
	}

	function interactionChanged():Void {
		var previousOpacity = opacity;
		if (policy == ScrollbarVisibility.Always && available) showAlways();
		else if (held()) reveal();
		else {
			// Leaving the pane/track or releasing the final interaction starts
			// fading immediately; scroll-only activity retains its idle grace.
			idleRemaining = 0.0;
			targetOpacity = 0.0;
			if (reducedMotion) setOpacity(0.0);
			updateAnimation();
		}
		// Track styling can change independently of the visibility animation.
		if (opacity == previousOpacity) notifyChanged();
	}

	function held():Bool return viewportHovered || hovered || dragging || focused;

	function animating():Bool {
		return available && policy == ScrollbarVisibility.Auto
			&& (opacity != targetOpacity || (!held() && targetOpacity > 0));
	}

	/** The idle grace after a fade-in changes nothing on screen, so it needs a wake, not frames. */
	public function delaySeconds():Float {
		if (!animating() || held() || targetOpacity <= 0.0 || opacity != 1.0) return 0.0;
		return idleRemaining;
	}

	function updateAnimation():Void {
		var activeScheduler = scheduler;
		if (activeScheduler == null) return;
		if (animating()) {
			handle = activeScheduler.track(this);
		} else {
			detachScheduler(activeScheduler);
		}
	}

	function cancelHandle():Void {
		if (handle != null) {
			handle.cancel();
			handle = null;
		}
	}

	function hide():Void {
		targetOpacity = 0.0;
		idleRemaining = 0.0;
		setOpacity(0.0);
		updateAnimation();
	}

	function showAlways():Void {
		targetOpacity = 1.0;
		setOpacity(1.0);
		updateAnimation();
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!available || policy != ScrollbarVisibility.Auto) return false;
		// Consume each phase in order so a long frame produces the same result
		// as several short frames. The idle delay starts after the fade-in ends.
		if (targetOpacity > 0 && opacity < 1.0) {
			var duration = (1.0 - opacity) * FadeInSeconds;
			var elapsed = deltaSeconds.min(duration);
			setOpacity(elapsed >= duration ? 1.0 : opacity + elapsed / FadeInSeconds);
			deltaSeconds -= elapsed;
		}
		if (targetOpacity > 0 && opacity == 1.0 && !held()) {
			var elapsed = deltaSeconds.min(idleRemaining);
			idleRemaining = (idleRemaining - elapsed).max(0.0);
			deltaSeconds -= elapsed;
			if (idleRemaining == 0.0) targetOpacity = 0.0;
		}
		if (targetOpacity == 0.0)
			setOpacity(reducedMotion ? 0.0 : (opacity - deltaSeconds / FadeOutSeconds).max(0.0));
		return animating();
	}

	function setOpacity(value:Float):Void {
		if (value == opacity) return;
		opacity = value;
		notifyChanged();
	}

	public function dispose():Void {
		detachScheduler(scheduler);
		afterBuild = null;
		notifyQueued = false;
		scheduler = null;
		source = null;
	}
}
