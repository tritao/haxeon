package haxeon.ui.widgets.navigation;
import haxeon.ui.core.Component;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Transform2D;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.gestures.GestureRecognizer.VelocityTracker;
import haxeon.ui.semantics.Semantics;
import std.reactive.Signal;

import haxeon.ui.widgets.navigation.NavigationController;
/**
 * A stack of screens; the top one is shown full size. Pushes slide the new screen in from the right and pops slide the
 * old one out (220 ms) via style bindings so neither screen rebuilds during the slide. Dragging right from the left
 * edge interactively pops the top screen. Back is `NavigationController.handleBack`.
 */
struct NavigationStack implements Stateful<NavigationStackState> implements Equatable {
	/** The style type of its root, "navigation-stack". */
	public static final Kind = new StyleType("navigation-stack");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its navigation entry, "navigation-entry". */
	public static final EntryType = new StyleType("navigation-entry");

	/** Maximum distance from the left edge where an interactive swipe-back drag can begin. */
	static inline var EdgeSwipeWidth:Float = 24.0;
	/** Distance a pointer must move horizontally before claiming an edge swipe. */
	static inline var EdgeSwipeSlop:Float = 8.0;
	/** Fraction of stack width past which releasing a swipe-back pops the top screen. */
	static inline var EdgeSwipePopFraction:Float = 0.35;
	/** Rightward release velocity (px/s) past which a swipe-back pops even before the distance threshold. */
	static inline var EdgeSwipePopVelocity:Float = 500.0;
	/** Duration in seconds for springing the top screen back after a cancelled swipe. */
	static inline var SpringBackSeconds:Float = 0.18;


	/** The screens and their changes. */
	public final controller:NavigationController;

	/** The stack's box. */
	public final style:LayoutStyle;

	/** Optional back callback invoked when an interactive edge swipe commits; defaults to `controller.pop()`. */
	public final onBack:Null<Void->Void>;

	/** Whether dragging rightward from the left edge interactively pops the top screen. */
	public final swipeBackEnabled:Bool;

	/** A stack showing `controller`'s top screen. */
	public function new(controller:NavigationController, ?style:LayoutStyle, ?onBack:Void->Void,
			swipeBackEnabled:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		if (controller == null)
			throw new Exception("Navigation stacks require a controller");
		this.controller = controller;
		this.style = style ?? new LayoutStyle();
		this.onBack = onBack;
		this.swipeBackEnabled = swipeBackEnabled;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same NavigationStack. */
	public function equals(other:NavigationStack):Bool {
		// Screens come from callbacks that may read application state, so the stack is rebuilt with its parent
		// while idle. While a push/pop slide is in flight, skip rebuilding both screens when the stack's own
		// configuration did not change; style bindings move the sliding layer in place.
		if (controller.transitionKind == 0) return false;
		return controller == other.controller && styleId == other.styleId
			&& swipeBackEnabled == other.swipeBackEnabled
			&& (onBack == null) == (other.onBack == null)
			&& std.Diff.mask(style, other.style) == 0;
	}

	public function createState(context:BuildContext):NavigationStackState
		return new NavigationStackState();

	public function body(context:BuildContext, slide:NavigationStackState):ViewRoot {
		var shown:Array<String> = [];
		var root = buildStack(context, context.rootId(Kind.name), slide, shown);
		// The screens not shown stay mounted while they are on the stack: one popped back to has its state.
		for (entry in controller.entries) if (shown.indexOf(entry.id) < 0)
			context.withSlot(new Key("entry:" + entry.id), () -> context.keepAlive(NavigationScreen.Kind));
		return root;
	}

	function buildStack(context:BuildContext, id:NodeId, slide:NavigationStackState,
			shown:Array<String>):RenderNode {
		var latest:Void->NavigationStack = context.latest();
		startTransition(context, slide);
		var rootStyle = new LayoutStyle().overriddenBy(style);
		rootStyle.width = LayoutAxis.grow();
		rootStyle.height = LayoutAxis.grow();
		rootStyle.clipHorizontal = true;
		rootStyle.clipVertical = true;
		rootStyle.background = context.theme.tokens.surface;
		var root = NavUi.box(context, id, Kind, styleId, rootStyle);
		root.semantics = new Semantics(AccessibilityRole.Group, "Screens");
		root.onResolved(geometry -> {
			slide.measuredWidth = geometry.width;
		});

		if (swipeBackEnabled) attachSwipeBack(context, root, slide, latest);

		var from = controller.transitionFrom;
		var kind = controller.transitionKind;
		var fallbackWidth = context.viewportWidth;
		var width = slide.slideWidth(fallbackWidth);
		var owner = controller;
		if (kind != 0 && from != null && width > 0.0) {
			if (kind > 0) {
				root.add(layer(context, shown, from, true, null));
				root.add(layer(context, shown, controller.top, true, node -> context.bindStyle(node, bound -> {
					var progress = owner.transitionProgress;
					bound.value.transform = Transform2D.translation((1.0 - progress) * slide.slideWidth(fallbackWidth),
						0.0);
				})));
			} else {
				root.add(layer(context, shown, controller.top, true, null));
				root.add(layer(context, shown, from, true, node -> context.bindStyle(node, bound -> {
					var progress = owner.transitionProgress;
					bound.value.transform = Transform2D.translation(progress * slide.slideWidth(fallbackWidth), 0.0);
				})));
			}
			return root;
		}
		if (swipeBackEnabled && slide.swipeActive.value && controller.depth > 1 && width > 0.0) {
			var beneath = controller.entries[controller.depth - 2];
			root.add(layer(context, shown, beneath, true, null));
			root.add(layer(context, shown, controller.top, true, node -> context.bindStyle(node, bound -> {
				bound.value.transform = Transform2D.translation(slide.swipeX.value, 0.0);
			})));
			return root;
		}
		root.add(layer(context, shown, controller.top, false, null));
		return root;
	}

	/** Installs left-edge horizontal swipe-back listeners in Capture and Target phases so children do not swallow the edge drag and captured events still reach `root`. */
	function attachSwipeBack(context:BuildContext, root:RenderNode, slide:NavigationStackState,
			@:escaping latest:Void->NavigationStack):Void {
		var owner = controller;
		listenCaptureAndTarget(root, UiEventKind.PointerDown, event -> {
			if (event.button != 0 || owner.depth <= 1 || owner.transitionKind != 0) return;
			if (slide.tracking && slide.dragging && slide.pointer != event.pointerId) return;
			var localX = event.x;
			if (root.resolved != null) {
				var geometry:ResolvedLayoutItem = cast root.resolved;
				var point = geometry.viewportToLayout(event.x, event.y);
				localX = point.x - geometry.x;
				if (geometry.width > 0.0) slide.measuredWidth = geometry.width;
			}
			var width = slide.slideWidth(context.viewportWidth);
			if (localX < 0.0 || localX > EdgeSwipeWidth) return;
			slide.tracking = true;
			slide.dragging = false;
			slide.pointer = event.pointerId;
			slide.startX = event.x;
			slide.startY = event.y;
			slide.width = width;
			slide.velocity.reset();
			slide.velocity.add(PlatformClock.now(), event.x, event.y);
		});
		listenCaptureAndTarget(root, UiEventKind.PointerMove, event -> {
			if (!slide.tracking || slide.pointer != event.pointerId) return;
			if (owner.depth <= 1 || owner.transitionKind != 0) {
				slide.cancelDrag();
				return;
			}
			var dx = event.x - slide.startX;
			var dy = event.y - slide.startY;
			if (!slide.dragging) {
				if (dx * dx + dy * dy < EdgeSwipeSlop * EdgeSwipeSlop) return;
				if (dx <= 0.0 || dx < dy.abs()) {
					slide.tracking = false;
					return;
				}
				slide.stopSpring();
				slide.dragging = true;
				slide.swipeActive.value = true;
				var clamped = slide.width > 0.0 ? dx.min(slide.width) : dx;
				slide.swipeX.value = clamped.max(0.0);
				slide.velocity.reset();
				slide.velocity.add(PlatformClock.now(), event.x, event.y);
				event.capturePointer();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			var clamped = dx.max(0.0);
			if (slide.width > 0.0) clamped = clamped.min(slide.width);
			slide.swipeX.value = clamped;
			slide.velocity.add(PlatformClock.now(), event.x, event.y);
			event.preventDefault();
			event.stopPropagation();
		});
		listenCaptureAndTarget(root, UiEventKind.PointerUp, event -> {
			if (!slide.tracking || slide.pointer != event.pointerId) return;
			var wasDragging = slide.dragging;
			slide.tracking = false;
			slide.dragging = false;
			if (!wasDragging) return;
			var now = PlatformClock.now();
			slide.velocity.add(now, event.x, event.y);
			slide.velocity.compute(now);
			var width = slide.width > 0.0 ? slide.width : slide.slideWidth(context.viewportWidth);
			var dx = (event.x - slide.startX).max(0.0);
			if (width > 0.0) dx = dx.min(width);
			var shouldPop = (width > 0.0 && dx > width * EdgeSwipePopFraction)
				|| slide.velocity.velocityX > EdgeSwipePopVelocity;
			event.preventDefault();
			event.stopPropagation();
			if (shouldPop) {
				var fraction = width > 0.0 ? (dx / width).clamp(0.0, 1.0) : 0.0;
				slide.handoffProgress = 0.0;
				slide.swipeActive.value = false;
				slide.swipeX.value = 0.0;
				var prevRevision = owner.revision;
				var back = latest().onBack;
				if (back != null) back();
				else owner.pop();
				if (owner.revision != prevRevision && owner.transitionKind < 0 && fraction > 0.0) {
					slide.handoffProgress = fraction;
					owner.transitionProgress = fraction;
				}
			} else {
				slide.springBack(context.animations, dx, SpringBackSeconds);
			}
		});
		listenCaptureAndTarget(root, UiEventKind.PointerCancel, event -> {
			if (!slide.tracking || slide.pointer != event.pointerId) return;
			var wasDragging = slide.dragging;
			slide.tracking = false;
			slide.dragging = false;
			if (wasDragging) slide.springBack(context.animations, slide.swipeX.value, SpringBackSeconds);
		});
	}

	static function listenCaptureAndTarget(node:RenderNode, kind:UiEventKind, @:escaping handler:UiEvent->Void):Void {
		node.on(kind, handler, UiEventPhase.Capture);
		node.on(kind, handler, UiEventPhase.Target);
	}

	/** Starts the slide for a revision the first time the stack sees it, stopping one still running. */
	function startTransition(context:BuildContext, slide:NavigationStackState):Void {
		if (slide.revision == controller.revision) return;
		slide.revision = controller.revision;
		slide.stopMotion();
		slide.stopSpring();
		slide.tracking = false;
		slide.dragging = false;
		if (slide.swipeActive.value || slide.swipeX.value != 0.0) {
			context.afterBuild(() -> {
				slide.swipeActive.value = false;
				slide.swipeX.value = 0.0;
			});
		}
		var startProgress = slide.handoffProgress;
		slide.handoffProgress = 0.0;
		if (controller.transitionKind == 0) return;
		var owner = controller, revision = controller.revision;
		var motion = new AnimationController(context.animations, (value:Float) -> {
			if (owner.revision == revision) owner.transitionProgress = value;
		}, () -> {
			if (owner.revision == revision) owner.endTransition();
		});
		slide.motion = motion;
		var fromValue = controller.transitionKind < 0 && startProgress > 0.0 ? startProgress : 0.0;
		var duration = fromValue > 0.0 ? (NavUi.slideSeconds * (1.0 - fromValue)).max(0.08) : NavUi.slideSeconds;
		motion.play(fromValue, 1.0, duration, Easing.EaseOut);
	}

	/** Builds `entry`'s layer, and adds its ID to `shown`. */
	function layer(context:BuildContext, shown:Array<String>, entry:NavigationEntry, sliding:Bool,
			bind:Null<RenderNode->Void>):RenderNode {
		shown.push(entry.id);
		return context.withSlot(new Key("entry:" + entry.id), () -> {
			var layerStyle = new LayoutStyle {
				width = LayoutAxis.stretch(),
				height = LayoutAxis.stretch(),
				background = context.theme.tokens.surface,
				clipHorizontal = true,
				clipVertical = true
			};
			if (sliding) layerStyle.positioning = LayoutPositioning.Absolute;
			var node = NavUi.box(context, context.rootId(EntryType.name), EntryType, entry.id, layerStyle);
			if (bind != null) bind(node);
			var screen:View = new NavigationScreen(entry);
			node.add(context.withStyleParent(node.computedStyle, () -> screen.build(context)));
			return node;
		});
	}
}

/** A screen of the stack, a component in its entry's scope so the stack can keep it alive while it is not shown. */
private struct NavigationScreen implements Component implements Equatable {
	/** The kind of component it is, "navigation-screen". */
	public static final Kind = new StyleType("navigation-screen");

	final entry:NavigationEntry;

	public function new(entry:NavigationEntry)
		this.entry = entry;

	public function kind():StyleType
		return Kind;

	/** Never equal: its entry's view reads the caller's state as it is now. */
	public function equals(other:NavigationScreen):Bool
		return false;

	public function body(context:BuildContext):ViewRoot
		return entry.build().build(context);
}

/** The state of one mounted `NavigationStack` (ADR 0044): its slide and interactive edge swipe. */
class NavigationStackState implements Disposable implements BuildCallbacks {
	internal var revision:Int = 0;
	internal var motion:Null<AnimationController> = null;
	internal var spring:Null<AnimationController> = null;
	internal var handoffProgress:Float = 0.0;

	internal final swipeActive:Signal<Bool> = new Signal(false);
	internal final swipeX:Signal<Float> = new Signal(0.0);
	internal var tracking:Bool = false;
	internal var dragging:Bool = false;
	internal var pointer:Int = 0;
	internal var startX:Float = 0.0;
	internal var startY:Float = 0.0;
	internal var measuredWidth:Float = 0.0;
	internal var width:Float = 0.0;
	internal final velocity:VelocityTracker = new VelocityTracker();

	internal function new() {}

	internal inline function slideWidth(fallback:Float):Float
		return measuredWidth > 0.0 ? measuredWidth : fallback;

	internal function stopMotion():Void {
		if (motion != null) motion.stop();
		motion = null;
	}

	internal function stopSpring():Void {
		if (spring != null) spring.stop();
		spring = null;
	}

	internal function cancelDrag():Void {
		tracking = false;
		dragging = false;
		swipeActive.value = false;
		swipeX.value = 0.0;
	}

	internal function springBack(scheduler:haxeon.ui.animation.AnimationScheduler, fromX:Float, duration:Float):Void {
		stopSpring();
		if (fromX <= 0.0) {
			swipeActive.value = false;
			swipeX.value = 0.0;
			return;
		}
		var controller = new AnimationController(scheduler, (value:Float) -> {
			swipeX.value = value;
		}, () -> {
			spring = null;
			swipeActive.value = false;
			swipeX.value = 0.0;
		});
		spring = controller;
		controller.play(fromX, 0.0, duration, Easing.EaseOut);
	}

	public function releaseBuild():Void {
		stopMotion();
		stopSpring();
		tracking = false;
		dragging = false;
		swipeActive.value = false;
		swipeX.value = 0.0;
		revision = -1;
	}

	public function dispose():Void
		releaseBuild();
}
