package haxeon.ui.widgets.scroll;

import haxeon.ui.semantics.Semantics.LiveSemantics;
import haxeon.ui.semantics.Semantics.SemanticsRangeSource;
import haxeon.ui.widgets.scroll.ScrollView;

/**
 * Haxe-owned scroll offsets and resolved viewport/content metrics. Its smooth scrolling frames need no rebuild of their own: each
 * offset change goes to the bound callback, which moves content in place or asks for a rebuild itself.
 */
class ScrollController implements haxeon.ui.animation.Animation {
	/** How long a smooth scroll takes, in seconds. */
	public var animationDuration(default, null):Float = 0.12;

	/** Whether scrolls are smoothed. */
	public var animated(default, null):Bool = false;
	var targetX:Float;
	var targetY:Float;
	var boundScheduler:Null<haxeon.ui.animation.AnimationScheduler>;
	var boundOwner:Null<ScrollBinding>;
	var boundChanged:Null<ScrollController->Void>;

	/** The range its scrollbar on each axis reports, made when first asked, so a scrollbar built again reads the same one. */
	var verticalRange:Null<ScrollbarRange> = null;
	var horizontalRange:Null<ScrollbarRange> = null;

	/** How far the content is scrolled left, in logical pixels. */
	public var offsetX(default, null):Float;

	/** How far the content is scrolled up, in logical pixels. */
	public var offsetY(default, null):Float;

	/** The viewport's width, as the last layout found it. */
	public var viewportWidth(default, null):Float;

	/** The viewport's height, as the last layout found it. */
	public var viewportHeight(default, null):Float;

	/** The content's width, as the last layout found it. */
	public var contentWidth(default, null):Float;

	/** The content's height, as the last layout found it. */
	public var contentHeight(default, null):Float;

	/** Whether a layout has measured the viewport and content yet. */
	public var hasMetrics(default, null):Bool;

	/**
	 * Changes whenever a scroll or a layout moves the offset or resizes the viewport. Reading it in a build makes that
	 * view build again when they move, before the frame showing the move is published; the offset and metrics are
	 * read as plain fields after it.
	 */
	public var revision(get, never):Int;
	final revisionSignal:std.reactive.Signal<Int> = new std.reactive.Signal(0);
	var moves:Int = 0;

	inline function get_revision():Int
		return revisionSignal.value;

	/** Moves `revision`, outside a build: its scroll view does, once an input, animation or layout has moved it. */
	@:allow(haxeon.ui.widgets.scroll.ScrollView)
	function moved():Void {
		revisionSignal.update(++moves);
		var rows = rowRevision;
		if (rows != null && windowChanged()) rows.update(moves);
	}

	// Fixed rows need the exact offset for placement, but a new window only at a row
	// boundary or when the viewport changes. Other revision readers still see every move.
	var rowRevision:Null<std.reactive.Signal<Int>>;
	var rowHeight:Float = 0.0;

	internal function followRows(height:Float):Void {
		if (!height.isFinite() || height <= 0.0) throw new Exception("Row height must be finite and positive");
		var rows = rowRevision;
		if (rows == null) rowRevision = rows = new std.reactive.Signal(0);
		rows.value;
		rowHeight = height;
		rememberViewport();
	}

	function windowChanged():Bool
		return builtViewportHeight != viewportHeight
			|| rowHeight <= 0.0
			|| (builtOffsetY / rowHeight).floor() != (offsetY / rowHeight).floor();

	/**
	 * Reads `revision`, so the build reading it runs again when the offset moves, and records the offset and viewport it
	 * builds for: what virtual content, which shows only part of itself, calls as it builds.
	 */
	public function follow():Void {
		revisionSignal.value;
		rememberViewport();
	}

	function rememberViewport():Void {
		builtOffsetX = offsetX;
		builtOffsetY = offsetY;
		builtViewportWidth = viewportWidth;
		builtViewportHeight = viewportHeight;
	}

	/* The offset and viewport the content following the offset was last built for. */
	@:allow(haxeon.ui.widgets.scroll.ScrollView) var builtOffsetX:Float = 0.0;
	@:allow(haxeon.ui.widgets.scroll.ScrollView) var builtOffsetY:Float = 0.0;
	@:allow(haxeon.ui.widgets.scroll.ScrollView) var builtViewportWidth:Float = 0.0;
	@:allow(haxeon.ui.widgets.scroll.ScrollView) var builtViewportHeight:Float = 0.0;

	/** Whether any view reads `revision`, and so needs a move announced before the frame is published. */
	@:allow(haxeon.ui.widgets.scroll.ScrollView)
	function followed():Bool {
		var rows = rowRevision;
		return revisionSignal.hasFieldReaders(0) || (rows != null && rows.hasFieldReaders(0) && windowChanged());
	}
	/** Fling decay: velocity is multiplied by this much per second, so about 2 s bring 4000 px/s to rest. */
	@:allow(haxeon.ui.widgets.text)
	static inline var FlingFriction:Float = 0.135;
	/** A fling slower than this (px/s) is not started, and one that decays below it stops. */
	@:allow(haxeon.ui.widgets.text)
	static inline var FlingMinVelocity:Float = 30.0;
	var flingX:Float = 0.0;
	var flingY:Float = 0.0;
	/** While a scrollbar is held, list owners can defer extending the range under the pointer. */
	public var isDraggingScrollbar(get, never):Bool;
	function get_isDraggingScrollbar():Bool {
		var owner = boundOwner;
		return owner != null && owner.draggingScrollbar();
	}

	/** True while momentum from `fling` is still moving the content. */
	public var isFlinging(get, never):Bool;
	inline function get_isFlinging():Bool
		return flingX != 0.0 || flingY != 0.0;

	/** A scroll position starting at (`offsetX`, `offsetY`). */
	public function new(offsetX:Float = 0.0, offsetY:Float = 0.0) {
		if (!finiteNonNegative(offsetX) || !finiteNonNegative(offsetY))
			throw new Exception("Scroll offsets must be finite and non-negative");
		this.offsetX = offsetX;
		this.offsetY = offsetY;
		targetX = offsetX;
		targetY = offsetY;
		viewportWidth = 0.0;
		viewportHeight = 0.0;
		contentWidth = 0.0;
		contentHeight = 0.0;
		hasMetrics = false;
	}

	/** The largest horizontal offset: the content's overflow. */
	public var maxScrollX(get, never):Float;
	inline function get_maxScrollX():Float
		return (contentWidth - viewportWidth).max(0.0);

	/** The largest vertical offset: the content's overflow. */
	public var maxScrollY(get, never):Float;
	inline function get_maxScrollY():Float
		return (contentHeight - viewportHeight).max(0.0);

	/** Sets an absolute offset, clamped to the latest resolved content metrics. */
	public function jumpTo(x:Float, y:Float):Bool {
		if (!x.isFinite() || !y.isFinite())
			throw new Exception("Scroll offsets must be finite");
		cancelAnimation();
		var nextX = clampX(x);
		var nextY = clampY(y);
		targetX = nextX;
		targetY = nextY;
		if (nextX == offsetX && nextY == offsetY)
			return false;
		offsetX = nextX;
		offsetY = nextY;
		notifyChanged();
		return true;
	}

	/**
	 * Scrolls `start` to `end` of the content along an axis into view when layout next settles the offset, against the
	 * viewport it has then: to its start when it does not fit or lies before, else to its end when it lies after.
	 */
	public function revealRange(vertical:Bool, start:Float, end:Float):Void {
		if (!start.isFinite() || !end.isFinite()) throw new Exception("Reveal range must be finite");
		revealKind = 1;
		revealVertical = vertical;
		revealStart = start;
		revealEnd = end;
		// The owner asks for the layout that settles it.
		notifyChanged();
	}

	/** Scrolls the content's node whose layout ID is `id` into view along an axis when layout next settles the offset. */
	public function revealNode(vertical:Bool, id:Int):Void {
		revealKind = 2;
		revealVertical = vertical;
		revealId = id;
		notifyChanged();
	}

	/**
	 * Keeps the content's node whose layout ID is `id` in view along an axis: reveals it when layout next settles the
	 * offset, and again whenever the viewport's size along that axis changes, as a resized tab strip keeps its active tab.
	 */
	public function keepInView(vertical:Bool, id:Int):Void {
		keptId = id;
		keptVertical = vertical;
		keptViewport = -1.0;
		revealNode(vertical, id);
	}

	var keptId:Int = 0;
	var keptVertical:Bool = false;
	var keptViewport:Float = -1.0;

	/** Whether a reveal waits for layout to settle it. */
	public var revealPending(get, never):Bool;

	inline function get_revealPending():Bool return revealKind != 0;

	var revealKind:Int = 0;
	var revealVertical:Bool = false;
	var revealStart:Float = 0.0;
	var revealEnd:Float = 0.0;
	var revealId:Int = 0;

	/**
	 * Settles the offset during layout, before the content is placed: takes the viewport's and the content's sizes,
	 * clamps the offset to them, then applies a pending reveal; `content` finds a node's box in the content.
	 */
	@:allow(haxeon.ui.widgets.scroll)
	function settle(viewportWidth:Float, viewportHeight:Float, contentWidth:Float, contentHeight:Float,
			content:haxeon.ui.LayoutScroll.LayoutLocator):Void {
		updateMetrics(viewportWidth, viewportHeight, contentWidth, contentHeight);
		if (keptId != 0) {
			var extent = keptVertical ? viewportHeight : viewportWidth;
			if (keptViewport >= 0.0 && extent != keptViewport && revealKind == 0) {
				revealKind = 2;
				revealVertical = keptVertical;
				revealId = keptId;
			}
			keptViewport = extent;
		}
		settleReveal(content);
	}

	/**
	 * Moves the offset now toward a pending range reveal, against the viewport and content the last layout settled, so a
	 * view building a window from the offset (a virtual list) builds the one the reveal lands on instead of building
	 * twice. The reveal stays pending: the content may have grown since (a tree just expanded the branch it reveals), so
	 * layout settles it against the content it has then. A node reveal waits for layout, as only layout can find the node.
	 */
	public function revealBeforeBuild():Void {
		if (revealKind == 1 && hasMetrics) settleReveal(null, false);
	}

	function settleReveal(content:Null<haxeon.ui.LayoutScroll.LayoutLocator>, finish:Bool = true):Void {
		var kind = revealKind;
		if (kind == 0 || kind == 2 && content == null) return;
		if (finish) revealKind = 0;
		var vertical = revealVertical, start = revealStart, end = revealEnd;
		if (kind == 2 && content != null) {
			if (!content.locate(revealId)) return;
			start = vertical ? content.y : content.x;
			end = start + (vertical ? content.height : content.width);
		}
		var viewport = vertical ? viewportHeight : viewportWidth;
		var current = vertical ? offsetY : offsetX, next = current;
		if (end - start > viewport || start < current) next = start;
		else if (end > current + viewport) next = end - viewport;
		if (next != current) vertical ? jumpTo(offsetX, next) : jumpTo(next, offsetY);
	}

	/**
	 * Starts momentum from a release velocity in px/s (positive scrolls toward larger offsets). The speed decays
	 * exponentially, and an axis stops at its edge. Any other offset change ends the fling.
	 */
	public function fling(velocityX:Float, velocityY:Float):Void {
		if (!velocityX.isFinite() || !velocityY.isFinite()) throw new Exception("Fling velocity must be finite");
		cancelAnimation();
		flingX = flingStartVelocity(velocityX, offsetX, maxScrollX, hasMetrics);
		flingY = flingStartVelocity(velocityY, offsetY, maxScrollY, hasMetrics);
		if (isFlinging && boundScheduler != null) boundScheduler.track(this);
	}

	/** Ends momentum where the content is now. */
	public function stopFling():Void {
		flingX = 0.0;
		flingY = 0.0;
	}

	/** The velocity an axis starts with: none when non-finite, too slow, has no room to scroll, or already sits at the edge it heads for. */
	@:allow(haxeon.ui.widgets.text)
	static function flingStartVelocity(velocity:Float, offset:Float, maxScroll:Float, hasMetrics:Bool = true):Float {
		if (!velocity.isFinite() || velocity.abs() < FlingMinVelocity) return 0.0;
		if (hasMetrics && maxScroll <= 0.0) return 0.0;
		if (velocity < 0.0 && offset <= 0.0) return 0.0;
		if (velocity > 0.0 && hasMetrics && offset >= maxScroll) return 0.0;
		return velocity;
	}

	/** Exponential velocity multiplier over `deltaSeconds`. */
	@:allow(haxeon.ui.widgets.text)
	static inline function flingDecay(deltaSeconds:Float):Float
		return FlingFriction.pow(deltaSeconds);

	static final InvNegLogFlingFriction:Float = 1.0 / -FlingFriction.log();

	/** Distance factor (`distance = velocity * factor`) covered while velocity decays exponentially by `decay`. */
	@:allow(haxeon.ui.widgets.text)
	static inline function flingTravel(decay:Float):Float
		return (1.0 - decay) * InvNegLogFlingFriction;

	/** Velocity remaining after applying `decay`, clamped to zero below `FlingMinVelocity`. */
	@:allow(haxeon.ui.widgets.text)
	static inline function flingNextVelocity(velocity:Float, decay:Float):Float {
		var next = velocity * decay;
		return next.abs() < FlingMinVelocity ? 0.0 : next;
	}

	/** Moves the content by this frame's share of the fling; returns whether momentum remains. */
	function advanceFling(deltaSeconds:Float):Bool {
		if (!isFlinging || deltaSeconds <= 0.0) return isFlinging;
		var decay = flingDecay(deltaSeconds);
		// The distance covered while v decays exponentially: v * (1 - decay) / -ln(friction).
		var travel = flingTravel(decay);
		var nextX = clampX(offsetX + flingX * travel);
		var nextY = clampY(offsetY + flingY * travel);
		if (nextX == offsetX || (flingX < 0.0 && nextX <= 0.0)
			|| (flingX > 0.0 && hasMetrics && nextX >= maxScrollX)) flingX = 0.0;
		if (nextY == offsetY || (flingY < 0.0 && nextY <= 0.0)
			|| (flingY > 0.0 && hasMetrics && nextY >= maxScrollY)) flingY = 0.0;
		flingX = flingNextVelocity(flingX, decay);
		flingY = flingNextVelocity(flingY, decay);
		targetX = nextX;
		targetY = nextY;
		if (nextX != offsetX || nextY != offsetY) {
			offsetX = nextX;
			offsetY = nextY;
			notifyChanged();
		}
		return isFlinging;
	}

	/** Enables time-based exponential movement; jumpTo always remains immediate. */
	public function configureAnimation(enabled:Bool, duration:Float = 0.12):Void {
		if (!duration.isFinite()
			|| duration < 0) throw new Exception("Scroll duration must be finite and non-negative");
		animated = enabled;
		animationDuration = duration;
		if (!enabled || duration == 0) jumpTo(targetX, targetY);
	}

	/** Queues logical-pixel movement. Reversals discard the previous pending direction. */
	public function scrollBy(x:Float, y:Float):Bool {
		if (!x.isFinite() || !y.isFinite()) throw new Exception("Scroll movement must be finite");
		if (!animated || animationDuration == 0) return jumpTo(offsetX + x, offsetY + y);
		stopFling();
		var nextX = clampX((x * (targetX - offsetX) < 0 ? offsetX : targetX) + x);
		var nextY = clampY((y * (targetY - offsetY) < 0 ? offsetY : targetY) + y);
		if (nextX == targetX && nextY == targetY) return false;
		targetX = nextX;
		targetY = nextY;
		if (boundScheduler != null) boundScheduler.track(this);
		notifyChanged();
		return true;
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!deltaSeconds.isFinite()
			|| deltaSeconds < 0) throw new Exception("Scroll time must be finite and non-negative");
		var flinging = advanceFling(deltaSeconds);
		if (deltaSeconds == 0 || (offsetX == targetX && offsetY == targetY))
			return flinging || offsetX != targetX || offsetY != targetY;
		var remaining = animationDuration == 0 ? 0 : (0.01).pow(deltaSeconds / animationDuration);
		var nextX = targetX + (offsetX - targetX) * remaining;
		var nextY = targetY + (offsetY - targetY) * remaining;
		if ((nextX - targetX).abs() < 0.5) nextX = targetX;
		if ((nextY - targetY).abs() < 0.5) nextY = targetY;
		if (nextX != offsetX || nextY != offsetY) {
			offsetX = nextX;
			offsetY = nextY;
			notifyChanged();
		}
		return flinging || offsetX != targetX || offsetY != targetY;
	}

	/** Stops a smooth scroll or a fling where it is. */
	public function cancelAnimation():Void {
		stopFling();
		if (boundScheduler != null) boundScheduler.remove(this);
		targetX = offsetX;
		targetY = offsetY;
	}

	inline function clampX(value:Float):Float return (hasMetrics ? value.min(maxScrollX) : value).max(0);
	inline function clampY(value:Float):Float return (hasMetrics ? value.min(maxScrollY) : value).max(0);

	@:allow(haxeon.ui.widgets.scroll.ScrollBinding)
	function bind(@:escaping callback:ScrollController->Void, ?clock:haxeon.ui.animation.AnimationScheduler,
			?owner:ScrollBinding):Void {
		if (boundScheduler != null && boundScheduler != clock) boundScheduler.remove(this);
		boundChanged = callback;
		boundScheduler = clock;
		boundOwner = owner;
		if (clock != null
			&& (offsetX != targetX || offsetY != targetY || isFlinging)) clock.track(this);
	}

	@:allow(haxeon.ui.widgets.scroll.ScrollBinding)
	function unbind(owner:ScrollBinding):Void {
		if (boundOwner != owner) return;
		cancelAnimation();
		boundChanged = null;
		boundScheduler = null;
		boundOwner = null;
	}

	@:allow(haxeon.ui.widgets.collections.ListView)
	@:allow(haxeon.ui.widgets.collections.TreeView)
	@:allow(haxeon.ui.widgets.collections.VirtualGrid)
	@:allow(haxeon.ui.widgets.collections.VirtualList)
	/** Seeds known fixed viewport axes without making content metrics available or clamping initial offsets. */
	function seedViewport(viewportWidth:Float, viewportHeight:Float):Void {
		if (hasMetrics) return;
		if (viewportWidth > 0.0) this.viewportWidth = viewportWidth;
		if (viewportHeight > 0.0) this.viewportHeight = viewportHeight;
	}

	function updateMetrics(viewportWidth:Float, viewportHeight:Float,
			contentWidth:Float, contentHeight:Float):Void {
		if (!finiteNonNegative(viewportWidth) || !finiteNonNegative(viewportHeight) || !finiteNonNegative(contentWidth)
			|| !finiteNonNegative(contentHeight))
			throw new Exception("Scroll metrics must be finite and non-negative");
		this.viewportWidth = viewportWidth;
		this.viewportHeight = viewportHeight;
		this.contentWidth = contentWidth;
		this.contentHeight = contentHeight;
		hasMetrics = true;
		targetX = targetX.min(maxScrollX);
		targetY = targetY.min(maxScrollY);
		var nextX = offsetX.min(maxScrollX);
		var nextY = offsetY.min(maxScrollY);
		if (nextX != offsetX || nextY != offsetY) {
			offsetX = nextX;
			offsetY = nextY;
			notifyChanged();
		}
	}

	function notifyChanged():Void {
		var callback = boundChanged;
		if (callback != null)
			callback(this);
	}

	static function finiteNonNegative(value:Float):Bool
		return value.isFinite() && value >= 0.0;

	/** What the scrollbar on the `vertical` or horizontal axis reads while it is shown: the offset, out of how far it goes. */
	internal function scrollbarSemantics(vertical:Bool):LiveSemantics {
		var range = vertical ? verticalRange : horizontalRange;
		if (range == null) {
			range = new ScrollbarRange(this, vertical);
			if (vertical) verticalRange = range;
			else horizontalRange = range;
		}
		return LiveSemantics.ofRange(range);
	}
}

/** A scrollbar's accessible position: its controller's offset along one axis, out of how far it can scroll. */
private class ScrollbarRange implements SemanticsRangeSource {
	final controller:ScrollController;
	final vertical:Bool;

	public function new(controller:ScrollController, vertical:Bool) {
		this.controller = controller;
		this.vertical = vertical;
	}

	public function semanticsRangeValue():Float return vertical ? controller.offsetY : controller.offsetX;

	public function semanticsRangeMaximum():Float return vertical ? controller.maxScrollY : controller.maxScrollX;
}
