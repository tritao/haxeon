package haxeon.ui.widgets.scroll;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.platform.PlatformClock;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutPlacer;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.gestures.GestureRecognizer;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;

/** Clipped Haxe scroll container translated from its persistent controller offset. */
class ScrollView implements View {
	/** The style type of ScrollView's nodes, "scroll-view". */
	public static final WidgetType = new StyleType("scroll-view");

	/** The style type of a scrollbar's track, "scrollbar-track". */
	public static final ScrollbarTrackType = new StyleType("scrollbar-track");

	/** The style type of a scrollbar's thumb, "scrollbar-thumb". */
	public static final ScrollbarThumbType = new StyleType("scrollbar-thumb");

	static inline var ScrollbarHitWidth:Float = 12.0;
	// Extend only the thumb inward. Keep the painted strip and the rest of the track narrow.
	static inline var ThumbPadding:Float = 12.0;
	static inline var ScrollbarInset:Float = 2.0;
	/** Distance a touch must travel before it becomes a scroll rather than a tap. */
	static inline var TouchSlop:Float = 8.0;
	/** Downward touch pull distance at the top edge required to trigger `onPullRefresh`. */
	static inline var PullRefreshThreshold:Float = 64.0;
	final key:Key;
	final child:View;
	final axis:ScrollAxis;
	final suppliedController:Bool;

	/** The viewport's box, which clips the content. */
	public final style:LayoutStyle;

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(get, never):ScrollController;
	var controllerValue:Null<ScrollController>;

	function get_controller():ScrollController {
		var current = controllerValue;
		if (current == null) {
			current = new ScrollController();
			controllerValue = current;
		}
		return current;
	}

	/** Called with each scroll event the view handles. */
	public final onScroll:Null<UiEvent->Void>;
	/** Shows an interactive overlay scrollbar when vertical content overflows. */
	public final showScrollbar:Bool;

	/** The scroll area's accessible name. */
	public final label:Null<String>;
	/**
	 * Set when the content builds from the scroll offset, as virtualized rows do: scrolling then rebuilds the view. Otherwise
	 * the content is moved in place and nothing is rebuilt.
	 */
	public final contentFollowsOffset:Bool;
	/** Expand content to fill a short viewport while retaining intrinsic scroll overflow. */
	public final fillViewport:Bool;
	/** Optional intrinsic content dimensions for clipped or virtualized document widgets. */
	public final contentExtentProvider:Null<(Float, Float) -> {width:Float, height:Float}>;
	/** Null inherits the application environment policy. */
	public final scrollbarVisibility:Null<ScrollbarVisibility>;
	/** Optional non-scrolling ancestor with the same vertical extent. */
	public final scrollbarOverlayHost:Null<RenderNode>;
	/** Optional callback invoked when the user pulls down past the top edge (>= 64 dp) and releases. */
	public final onPullRefresh:Null<Void->Void>;
	/** Optional callback invoked once when a vertical touch drag passes scroll slop. */
	public final onTouchScrollStart:Null<Void->Void>;

	/** A viewport scrolling `child` along `axis`. Throws without a child or with an unknown axis. */
	public function new(key:String,
			child:View,
			?style:LayoutStyle,
			axis:ScrollAxis = ScrollAxis.Vertical,
			?controller:ScrollController,
			?onScroll:UiEvent->Void,
			showScrollbar:Bool = true,
			?label:String,
			contentFollowsOffset:Bool = false,
			fillViewport:Bool = false,
			?contentExtentProvider:(Float, Float) -> {width:Float, height:Float},
			?scrollbarVisibility:ScrollbarVisibility,
			?scrollbarOverlayHost:RenderNode,
			?onPullRefresh:Void->Void,
			?onTouchScrollStart:Void->Void) {
		if (child == null || (axis != ScrollAxis.Vertical && axis != ScrollAxis.Horizontal
			&& axis != ScrollAxis.Both)) throw new Exception("ScrollView requires a child and a supported axis");
		this.key = new Key(key);
		this.child = child;
		this.axis = axis;
		this.style = style ?? new LayoutStyle();
		suppliedController = controller != null;
		controllerValue = controller;
		this.onScroll = onScroll;
		this.showScrollbar = showScrollbar;
		this.label = label;
		this.contentFollowsOffset = contentFollowsOffset;
		this.fillViewport = fillViewport;
		this.contentExtentProvider = contentExtentProvider;
		this.scrollbarVisibility = scrollbarVisibility;
		this.scrollbarOverlayHost = scrollbarOverlayHost;
		this.onPullRefresh = onPullRefresh;
		this.onTouchScrollStart = onTouchScrollStart;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(key, () -> {
			var id = context.rootId("scroll");
			var viewport = context.styled(id, LayoutVisualKind.Box,
				new StyleIdentity(WidgetType, key.rawValue, key.rawValue), style);
			var computed = viewport.computedStyle;
			// The scrollbars follow hover through the listeners below; a build only starts them from the current state.
			var hovered = context.interactionStates.peek(id).contains(StyleState.Hovered);
			viewport.focusable = true;
			var semantics = new Semantics(AccessibilityRole.ScrollArea, label);
			semantics.actions = AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward;
			viewport.semantics = semantics;
			var viewportStyle = viewport.style;
			viewportStyle.clipHorizontal = viewportStyle.clipHorizontal || axis == ScrollAxis.Horizontal
				|| axis == ScrollAxis.Both;
			viewportStyle.clipVertical = viewportStyle.clipVertical || axis == ScrollAxis.Vertical
				|| axis == ScrollAxis.Both;
			viewport.style = viewportStyle;
			var resolvedController = controllerValue;
			if (!suppliedController) {
				var stored:State<ScrollController> = context.scopedState(viewport.id,
					() -> resolvedController != null ? resolvedController : new ScrollController());
				resolvedController = stored.value;
				controllerValue = resolvedController;
			}
			var controller:ScrollController = resolvedController != null ? resolvedController : this.controller;
			// Virtual content is built by the surrounding owner before ScrollView builds. Subscribe that owner to
			// offset changes, so translating retained rows cannot leave an obsolete materialization window on screen.
			if (contentFollowsOffset) controller.follow();
			// Fully materialized content only moves in place; it reads no scroll-dependent signal.
			var binding = context.resourceState(context.id("controller-binding"),
				() -> new ScrollBinding(),
				value -> value.dispose());
			var visibility = context.resourceState(context.id("scrollbar-visibility"),
				() -> new ScrollbarVisibilityController(),
				value -> value.dispose());
			var policy:ScrollbarVisibility = scrollbarVisibility == null
				? context.environment.scrollbarVisibility : scrollbarVisibility;
			var scrollbar = showScrollbar && policy != ScrollbarVisibility.Hidden && axis != ScrollAxis.Horizontal;
			var horizontal = showScrollbar && policy != ScrollbarVisibility.Hidden && axis != ScrollAxis.Vertical;
			visibility.value.syncWithBuild(context.animations, controller,
				showScrollbar ? policy : ScrollbarVisibility.Hidden, context.environment.reducedMotion, hovered,
				context.afterBuild);
			final horizontalVisibility:Null<ScrollbarVisibilityController> = horizontal
				? context.resourceState(context.id("horizontal-scrollbar-visibility"),
				() -> new ScrollbarVisibilityController(),
				value -> value.dispose()).value : null;
			if (horizontalVisibility != null)
				horizontalVisibility.syncWithBuild(context.animations, controller,
					policy, context.environment.reducedMotion, hovered, context.afterBuild);
			viewport.onTargetBubble(UiEventKind.HoverEnter, event -> {
				if (event.target.equals(viewport.id)) {
					visibility.value.setViewportHovered(true);
					var h = horizontalVisibility;
					if (h != null) h.setViewportHovered(true);
				}
			});
			viewport.onTargetBubble(UiEventKind.HoverLeave, event -> {
				if (event.target.equals(viewport.id)) {
					visibility.value.setViewportHovered(false);
					var h = horizontalVisibility;
					if (h != null) h.setViewportHovered(false);
				}
			});

			var contentStyle = new LayoutStyle();
			// Explicit document extents must not become the viewport's minimum layout size.
			// Keep that content outside parent flow; its provider owns the scroll range.
			if (contentExtentProvider != null) contentStyle.positioning = LayoutPositioning.Absolute;
			contentStyle.width = axis
				== ScrollAxis.Vertical ? LayoutAxis.stretch() : fillViewport ? LayoutAxis.grow() : LayoutAxis.fit();
			contentStyle.height = axis == ScrollAxis.Horizontal || fillViewport ? LayoutAxis.grow() : LayoutAxis.fit();
			var translatedContent = context.createNode(context.rootId("scroll-content"), LayoutVisualKind.Box,
				contentStyle);
			var content = context.withStyleParent(computed, () -> {
				return context.withScope(new Key("content"), () -> child.build(context));
			});
			translatedContent.add(content);
			viewport.add(translatedContent);
			var overlayHost = scrollbarOverlayHost == null ? viewport : scrollbarOverlayHost;
			// Layout settles the offset against the viewport and the content, and moves the content by it. Once it has,
			// a virtual window built for another viewport or offset (`ScrollController.follow`) is built again before
			// the frame is published, and the scrollbars learn whether there is anything to scroll.
			function settled():Void {
				var viewportChanged = (axis != ScrollAxis.Horizontal
					&& controller.builtViewportHeight != controller.viewportHeight)
					|| (axis != ScrollAxis.Vertical && controller.builtViewportWidth != controller.viewportWidth);
				var offsetChanged = (axis != ScrollAxis.Horizontal && controller.builtOffsetY != controller.offsetY)
					|| (axis != ScrollAxis.Vertical && controller.builtOffsetX != controller.offsetX);
				// Content whose size depends on its own window (a viewport that fits its rows) can disagree again after
				// that rebuild; it settles on the next frame rather than by unbounded rebuilds.
				if (context.buildFeedbackPass == 0 && (offsetChanged || viewportChanged) && controller.followed()) {
					controller.moved();
					context.requestBuildFeedbackBeforeLayout();
				}
				visibility.value.setAvailable(scrollbar && controller.maxScrollY > 0 && controller.viewportHeight > 0);
				var h = horizontalVisibility;
				if (h != null) h.setAvailable(controller.maxScrollX > 0 && controller.viewportWidth > 0);
			}
			translatedContent.scroll = new ContentScroll(controller, contentExtentProvider, settled);
			var lastOffsetX = controller.offsetX, lastOffsetY = controller.offsetY;
			binding.value.attach(controller, context.animations, visibility.value, horizontalVisibility, _ -> {
				// A scroll from input or an animation moves the window: tell the owner. An offset set while a view is
				// building (an owner keeping its anchor or a selection in view) is already in the window being built,
				// and writing state there is forbidden; the resolved-geometry check below covers any later change.
				if (!std.reactive.ReactiveRuntime.isTracking()
					&& (lastOffsetX != controller.offsetX || lastOffsetY != controller.offsetY)) {
					lastOffsetX = controller.offsetX;
					lastOffsetY = controller.offsetY;
					controller.moved();
				}
				// Layout moves the content, and places the scrollbars, from the new offset.
				context.requestLayout();
				visibility.value.reveal();
				var h = horizontalVisibility;
				if (h != null) h.reveal();
			});

			viewport.on(UiEventKind.Scroll, event -> {
				if (onScroll != null) onScroll(event);
				if (event.defaultPrevented) return;
				var dx = axis == ScrollAxis.Horizontal || axis == ScrollAxis.Both ? event.deltaX : 0.0;
				var dy = axis == ScrollAxis.Vertical || axis == ScrollAxis.Both ? event.deltaY : 0.0;
				if (axis != ScrollAxis.Vertical && event.modifiers.contains(UiModifier.Shift) && dx == 0) {
					dx = event.deltaY;
					dy = 0;
				}
				if (dy != 0) visibility.value.reveal();
				if (dx != 0) {
					var h = horizontalVisibility;
					if (h != null) h.reveal();
				}
				if (controller.scrollBy(dx, dy)) event.stopPropagation();
			});
			// A touch drag scrolls 1:1 and flings on release. Mouse input has no UiTouchData and keeps its wheel and
			// scrollbar behaviour. The drag claims the pointer (capture and preventDefault) only once it passes the
			// slop, so taps reach their buttons and an inner scroll view keeps a drag from the outer one.
			var touch = context.scopedState(context.id("touch-scroll"), () -> new TouchScrollState()).value;
			viewport.on(UiEventKind.PointerDown, event -> {
				if (event.button != 0 || !(event.data is UiTouchData)) return;
				if (touch.tracking && (touch.scrolling || touch.pulling) && touch.pointer != event.pointerId) return;
				var wasFlinging = controller.isFlinging;
				controller.cancelAnimation();
				touch.begin(event.pointerId, event.x, event.y, controller.offsetY <= 0.0);
				// Stopping a momentum fling consumes the tap so releasing does not click a child beneath.
				if (wasFlinging) event.preventDefault();
			});
			viewport.on(UiEventKind.PointerMove, event -> {
				if (!touch.tracking || touch.pointer != event.pointerId) return;
				if (!touch.scrolling && !touch.pulling) {
					if (event.defaultPrevented) {
						touch.tracking = false;
						return;
					}
					var movedX = event.x - touch.startX;
					var movedY = event.y - touch.startY;
					var absX = movedX.abs();
					var absY = movedY.abs();
					if (movedX * movedX + movedY * movedY < TouchSlop * TouchSlop) return;
					var verticalDrag = axis != ScrollAxis.Horizontal && absY >= absX;
					var canPull = onPullRefresh != null && verticalDrag && touch.startedAtTop
						&& controller.offsetY <= 0.0 && movedY > 0.0;
					if (canPull) {
						if (onTouchScrollStart != null) onTouchScrollStart();
						touch.pulling = true;
						touch.lastX = event.x;
						touch.lastY = event.y;
						event.capturePointer();
						event.preventDefault();
						return;
					}
					var canX = axis != ScrollAxis.Vertical && controller.maxScrollX > 0.0;
					var canY = axis != ScrollAxis.Horizontal && controller.maxScrollY > 0.0;
					var claims = axis == ScrollAxis.Both ? canX || canY : axis == ScrollAxis.Vertical ? canY
						&& absY >= absX : canX && absX >= absY;
					if (!claims) {
						touch.tracking = false;
						return;
					}
					if (verticalDrag && onTouchScrollStart != null) onTouchScrollStart();
					// Keep the full first delta even when the browser batches a fast swipe into one move.
					touch.scrolling = true;
					event.capturePointer();
				}
				if (touch.pulling) {
					var pulled = event.y - touch.startY;
					if (pulled < 0.0 && controller.maxScrollY > 0.0) {
						touch.pulling = false;
						touch.scrolling = true;
						touch.lastX = event.x;
						touch.lastY = event.y;
						touch.velocity.reset();
						touch.velocity.add(PlatformClock.now(), event.x, event.y);
						event.preventDefault();
						return;
					} else {
						touch.lastX = event.x;
						touch.lastY = event.y;
						event.preventDefault();
						return;
					}
				}
				var deltaX = axis != ScrollAxis.Vertical ? touch.lastX - event.x : 0.0;
				var deltaY = axis != ScrollAxis.Horizontal ? touch.lastY - event.y : 0.0;
				touch.lastX = event.x;
				touch.lastY = event.y;
				touch.velocity.add(PlatformClock.now(), event.x, event.y);
				controller.jumpTo(controller.offsetX + deltaX, controller.offsetY + deltaY);
				event.preventDefault();
			});
			viewport.on(UiEventKind.PointerUp, event -> {
				if (!touch.tracking || touch.pointer != event.pointerId) return;
				var wasScrolling = touch.scrolling;
				var wasPulling = touch.pulling;
				var pullDistance = (event.y - touch.startY).max(0.0);
				touch.tracking = false;
				touch.scrolling = false;
				touch.pulling = false;
				if (wasPulling) {
					if (pullDistance >= PullRefreshThreshold && controller.offsetY <= 0.0 && onPullRefresh != null)
						onPullRefresh();
					event.preventDefault();
					return;
				}
				if (!wasScrolling) return;
				// A stationary lift adds no motion. Let the tracker expire a held gesture.
				var now = PlatformClock.now();
				if (event.x != touch.lastX || event.y != touch.lastY) {
					var dx = axis != ScrollAxis.Vertical ? touch.lastX - event.x : 0.0;
					var dy = axis != ScrollAxis.Horizontal ? touch.lastY - event.y : 0.0;
					controller.jumpTo(controller.offsetX + dx, controller.offsetY + dy);
					touch.velocity.add(now, event.x, event.y);
				}
				touch.velocity.compute(now, TouchSlop);
				controller.fling(axis != ScrollAxis.Vertical ? -touch.velocity.velocityX : 0.0,
					axis != ScrollAxis.Horizontal ? -touch.velocity.velocityY : 0.0);
				event.preventDefault();
			});
			viewport.on(UiEventKind.PointerCancel, event -> {
				if (!touch.tracking || touch.pointer != event.pointerId) return;
				touch.tracking = false;
				touch.scrolling = false;
				touch.pulling = false;
			});
			var handleKey = (event:UiEvent) -> {
				if (event.defaultPrevented) return;
				var allowY = axis != ScrollAxis.Horizontal;
				var allowX = axis != ScrollAxis.Vertical;
				if (allowY) {
					if (event.key == UiKey.Down) {
						if (controller.scrollBy(0.0, 40.0)) event.preventDefault();
						return;
					} else if (event.key == UiKey.Up) {
						if (controller.scrollBy(0.0, -40.0)) event.preventDefault();
						return;
					} else if (event.key == UiKey.PageDown) {
						if (controller.scrollBy(0.0, controller.viewportHeight * 0.9)) event.preventDefault();
						return;
					} else if (event.key == UiKey.PageUp) {
						if (controller.scrollBy(0.0, -controller.viewportHeight * 0.9)) event.preventDefault();
						return;
					} else if (event.key == UiKey.Home) {
						if (controller.jumpTo(controller.offsetX, 0.0)) event.preventDefault();
						return;
					} else if (event.key == UiKey.End) {
						if (controller.jumpTo(controller.offsetX, controller.maxScrollY)) event.preventDefault();
						return;
					}
				}
				if (allowX) {
					if (event.key == UiKey.Right) {
						if (controller.scrollBy(40.0, 0.0)) event.preventDefault();
					} else if (event.key == UiKey.Left) {
						if (controller.scrollBy(-40.0, 0.0)) event.preventDefault();
					} else if (!allowY && event.key == UiKey.Home) {
						if (controller.jumpTo(0.0, controller.offsetY)) event.preventDefault();
					} else if (!allowY && event.key == UiKey.End) {
						if (controller.jumpTo(controller.maxScrollX, controller.offsetY)) event.preventDefault();
					}
				}
			};
			viewport.on(UiEventKind.KeyDown, handleKey);
			viewport.on(UiEventKind.KeyRepeat, handleKey);
			// A scrollbar hosted outside the viewport forwards its keys and wheel to the scroll view.
			var forwardedKey = overlayHost == viewport ? null : new Handler(handleKey);
			if (scrollbar)
				overlayHost.add(context.build(new Scrollbar(key.rawValue, controller, visibility.value, true,
					forwardedKey)));
			if (horizontalVisibility != null)
				overlayHost.add(context.build(new Scrollbar(key.rawValue, controller, horizontalVisibility, false,
					forwardedKey)));
			return viewport;
		});
	}

	/** The track and thumb of a scrollbar of the scroll view keyed `owner`; one implementation for both axes. */
	@:allow(haxeon.ui.widgets.scroll.Scrollbar)
	static function buildScrollbar(context:BuildContext, owner:String, controller:ScrollController,
			visibility:ScrollbarVisibilityController, vertical:Bool):RenderNode {
		var name = vertical ? "vertical" : "horizontal";
		var trackStyle = new LayoutStyle();
		trackStyle.positioning = LayoutPositioning.Absolute;
		// Above ordinary content, below selection popups (z-index 10).
		trackStyle.zIndex = 4;

		var track = context.createNode(context.rootId(name + "-scrollbar-track"), LayoutVisualKind.Box, trackStyle);
		// Layout places the track and the thumb from the controller, once the viewport and its content are laid out.
		track.placer = new ScrollbarPlacer(controller, vertical, false, ScrollbarHitWidth + ThumbPadding,
			ScrollbarInset);
		track.setStyleIdentity(new StyleIdentity(ScrollbarTrackType, owner, owner));
		var thumbStyle = new LayoutStyle {positioning = LayoutPositioning.Absolute, zIndex = 5};
		var thumbId = context.id(name + "-scrollbar-thumb");
		var thumb = context.createNode(thumbId, LayoutVisualKind.Box, thumbStyle);
		thumb.placer = new ScrollbarPlacer(controller, vertical, true, ScrollbarHitWidth + ThumbPadding,
			ScrollbarInset);
		// Focus skips it while its placer hides it, when there is nothing to scroll.
		thumb.focusable = true;
		thumb.setStyleIdentity(new StyleIdentity(ScrollbarThumbType, owner, owner));
		var semantics = new Semantics(AccessibilityRole.Slider,
			vertical ? "Vertical scroll position" : "Horizontal scroll position") {
				actions = AccessibilityAction.Increment | AccessibilityAction.Decrement,
				numericMinimum = 0.0
			};
		// The position and its range follow the offset and metrics layout settles.
		semantics.setRangeSource(new ScrollbarRange(controller, vertical));
		semantics.orientation = vertical ? AccessibilityOrientation.Vertical : AccessibilityOrientation.Horizontal;
		thumb.semantics = semantics;
		var visualStyle = new LayoutStyle();
		visualStyle.positioning = LayoutPositioning.Absolute;
		visualStyle.radiusTopLeft = visualStyle.radiusTopRight = 5.0;
		visualStyle.radiusBottomLeft = visualStyle.radiusBottomRight = 5.0;
		var visual = context.createNode(context.rootId(name + "-scrollbar-thumb-visual"),
			LayoutVisualKind.Box, visualStyle);
		visual.hitTestSelf = false;
		thumb.add(visual);
		track.add(thumb);
		// The parent bounds contain the padded thumb. Only the narrow rail behind it
		// takes input elsewhere, so buttons beside the scrollbar remain reachable.
		track.hitTestSelf = false;
		var railStyle = new LayoutStyle {positioning = LayoutPositioning.Absolute};
		railStyle.radiusTopLeft = railStyle.radiusTopRight = ScrollbarHitWidth * 0.5;
		railStyle.radiusBottomLeft = railStyle.radiusBottomRight = ScrollbarHitWidth * 0.5;
		railStyle.width = vertical ? LayoutAxis.fixed(ScrollbarHitWidth) : LayoutAxis.grow();
		railStyle.height = vertical ? LayoutAxis.grow() : LayoutAxis.fixed(ScrollbarHitWidth);
		if (vertical) railStyle.positionX = ThumbPadding;
		else railStyle.positionY = ThumbPadding;
		var rail = context.createNode(context.rootId(name + "-scrollbar-rail"), LayoutVisualKind.Box, railStyle);
		track.add(rail);
		var color = context.theme.tokens.textSecondary;
		// The fade, hover, drag and focus restyle the track and thumb in place (ADR 0027); the body runs again only when the
		// scrollbar shows or hides, which hit testing follows.
		context.bindStyle(rail, style -> {
			visibility.changes.value;
			var active = visibility.hovered || visibility.dragging || visibility.focused;
			style.value.background = Color.rgba(color.red, color.green, color.blue,
				color.alpha * visibility.opacity * (active ? 0.06 : 0.0));
		});
		context.bindStyle(visual, style -> {
			visibility.changes.value;
			var active = visibility.hovered || visibility.dragging || visibility.focused;
			if (vertical) {
				style.value.width = LayoutAxis.fixed(active ? 10.0 : 8.0);
				style.value.height = LayoutAxis.grow();
				style.value.positionX = ThumbPadding + (active ? 1.0 : 2.0);
			} else {
				style.value.height = LayoutAxis.fixed(active ? 10.0 : 8.0);
				style.value.width = LayoutAxis.grow();
				style.value.positionY = ThumbPadding + (active ? 1.0 : 2.0);
			}
			style.value.background = Color.rgba(color.red, color.green, color.blue,
				color.alpha * visibility.opacity * (visibility.dragging ? 0.85 : active ? 0.65 : 0.4));
		});
		thumb.hitTestSelf = visibility.shown.value;
		track.onTargetBubble(UiEventKind.HoverEnter, event -> {
			if (event.target.equals(track.id)) visibility.setHovered(true);
		});
		track.onTargetBubble(UiEventKind.HoverLeave, event -> {
			if (event.target.equals(track.id)) visibility.setHovered(false);
		});
		thumb.on(UiEventKind.Focus, _ -> visibility.setFocused(true));
		var unfocus = (_:UiEvent) -> visibility.setFocused(false);
		thumb.on(UiEventKind.Blur, unfocus);
		thumb.on(UiEventKind.FocusLost, unfocus);
		var dragState:State<ScrollbarDragState> = context.scopedState(thumbId, () -> new ScrollbarDragState());
		function beginDrag(event:UiEvent):Void {
			var drag = dragState.value;
			if (drag.dragging && !visibility.dragging) drag.dragging = false;
			if (event.button != 0 || drag.dragging) return;
			controller.cancelAnimation();
			drag.dragging = true;
			drag.pointerId = event.pointerId;
			drag.pointer = drag.lastPointer = vertical ? event.y : event.x;
			drag.offset = axisOffset(controller, vertical);
			drag.maximum = axisMax(controller, vertical);
			drag.travel = axisTravel(track, thumb, vertical);
			visibility.setFocused(false);
			visibility.setDragging(true);
			event.capturePointer();
			event.stopPropagation();
			event.preventDefault();
		}
		thumb.on(UiEventKind.PointerDown, beginDrag);
		track.onResolved(_ -> {
			var drag = dragState.value;
			var max = axisMax(controller, vertical), span = axisTravel(track, thumb, vertical);
			if (drag.dragging && (drag.maximum != max || drag.travel != span)) {
				drag.pointer = drag.lastPointer;
				drag.offset = axisOffset(controller, vertical);
				drag.maximum = max;
				drag.travel = span;
			}
		});
		track.on(UiEventKind.PointerMove, event -> {
			var drag = dragState.value;
			var span = axisTravel(track, thumb, vertical);
			if (!drag.dragging || drag.pointerId != event.pointerId || span <= 0.0) return;
			drag.lastPointer = vertical ? event.y : event.x;
			axisJump(controller, vertical,
				drag.offset + (drag.lastPointer - drag.pointer) * axisMax(controller, vertical) / span);
			event.preventDefault();
		});
		var finish = (event:UiEvent) -> {
			if (!dragState.value.dragging || dragState.value.pointerId != event.pointerId) return;
			dragState.value.dragging = false;
			visibility.setDragging(false);
			event.releasePointer();
			event.preventDefault();
		};
		track.on(UiEventKind.PointerUp, finish);
		track.on(UiEventKind.PointerCancel, finish);
		thumb.on(UiEventKind.PointerCancel, finish);
		thumb.on(UiEventKind.AccessibilityIncrement, event -> {
			if (axisJump(controller, vertical,
				axisOffset(controller, vertical) + (axisExtent(controller, vertical) * 0.1).max(40.0)))
				event.preventDefault();
		});
		thumb.on(UiEventKind.AccessibilityDecrement, event -> {
			if (axisJump(controller, vertical,
				axisOffset(controller, vertical) - (axisExtent(controller, vertical) * 0.1).max(40.0)))
				event.preventDefault();
		});
		track.on(UiEventKind.PointerDown, event -> {
			if (event.button != 0 || track.resolved == null || !visibility.shown.value) return;
			// A finger on the visible track scrubs from the current position. Never jump
			// thousands of rows because it landed just beyond the thumb.
			if (event.data is UiTouchData) {
				beginDrag(event);
				return;
			}
			visibility.reveal();
			var geometry:ResolvedLayoutItem = cast track.resolved;
			var local = geometry.viewportToLayout(event.x, event.y);
			var pointer = vertical ? local.y - geometry.y : local.x - geometry.x;
			var thumbGeometry = thumb.resolved;
			var thumbExtent = thumbGeometry == null ? 0.0 : vertical ? thumbGeometry.height : thumbGeometry.width;
			var span = axisTravel(track, thumb, vertical);
			axisJump(controller, vertical,
				span <= 0 ? 0 : span.min(pointer - thumbExtent * 0.5).max(0.0) / span * axisMax(controller, vertical));
			event.preventDefault();
		});
		return track;
	}

	static inline function axisMax(controller:ScrollController, vertical:Bool):Float
		return vertical ? controller.maxScrollY : controller.maxScrollX;

	static inline function axisOffset(controller:ScrollController, vertical:Bool):Float
		return vertical ? controller.offsetY : controller.offsetX;

	static inline function axisExtent(controller:ScrollController, vertical:Bool):Float
		return vertical ? controller.viewportHeight : controller.viewportWidth;

	static inline function axisJump(controller:ScrollController, vertical:Bool, value:Float):Bool
		return vertical ? controller.jumpTo(controller.offsetX, value) : controller.jumpTo(value, controller.offsetY);

	static inline function axisTravel(track:RenderNode, thumb:RenderNode, vertical:Bool):Float {
		var trackGeometry = track.resolved, thumbGeometry = thumb.resolved;
		if (trackGeometry == null || thumbGeometry == null) return 0.0;
		return (vertical ? trackGeometry.height - thumbGeometry.height : trackGeometry.width
			- thumbGeometry.width).max(0.0);
	}

}

/**
 * A scroll view's scrollbar, a value component in a scope of its own: its fade and hover restyle it through style
 * bindings, it runs again only when it shows or hides, and a scroll view built again with the same controller, visibility
 * and axis keeps it. Hosted outside
 * the viewport, it forwards its keys (through the newest description's handler) and its wheel to the scroll view.
 */
internal struct Scrollbar implements Component implements Equatable {
	final owner:String;
	final controller:Shared<ScrollController>;
	final visibility:Shared<ScrollbarVisibilityController>;
	final vertical:Bool;
	final forwardKey:Null<Handler<UiEvent->Void>>;

	public function new(owner:String, controller:ScrollController, visibility:ScrollbarVisibilityController,
			vertical:Bool, forwardKey:Null<Handler<UiEvent->Void>>) {
		this.owner = owner;
		this.controller = new Shared(controller);
		this.visibility = new Shared(visibility);
		this.vertical = vertical;
		this.forwardKey = forwardKey;
	}

	public function scopeKey():String
		return vertical ? "vertical-scrollbar" : "horizontal-scrollbar";

	public function body(context:BuildContext):ViewRoot {
		var controller = this.controller.value, visibility = this.visibility.value;
		var track = ScrollView.buildScrollbar(context, owner, controller, visibility, vertical);
		if (forwardKey != null) {
			var latest:Void->Scrollbar = context.latestDescription();
			function key(event:UiEvent):Void {
				var handler = latest().forwardKey;
				if (handler != null)
					handler.call(event);
			}
			track.on(UiEventKind.KeyDown, key);
			track.on(UiEventKind.KeyRepeat, key);
			track.on(UiEventKind.Scroll, event -> {
				visibility.reveal();
				var moved = vertical ? controller.scrollBy(0, event.deltaY) : controller.scrollBy(event.deltaX, 0);
				if (moved) event.stopPropagation();
			});
		}
		return track;
	}
}

private class ScrollbarDragState {
	public var pointerId:Int = 0;
	public var dragging:Bool = false;
	public var pointer:Float = 0.0;
	public var lastPointer:Float = 0.0;
	public var offset:Float = 0.0;
	public var maximum:Float = 0.0;
	public var travel:Float = 0.0;
	public function new() {}
}

private class TouchScrollState {
	public var tracking:Bool = false;
	public var scrolling:Bool = false;
	public var pulling:Bool = false;
	public var startedAtTop:Bool = false;
	public var pointer:Int = 0;
	public var startX:Float = 0.0;
	public var startY:Float = 0.0;
	public var lastX:Float = 0.0;
	public var lastY:Float = 0.0;
	public final velocity:VelocityTracker = new VelocityTracker();
	public function new() {}

	public function begin(pointer:Int, x:Float, y:Float, atTop:Bool):Void {
		this.pointer = pointer;
		tracking = true;
		scrolling = false;
		pulling = false;
		startedAtTop = atTop;
		startX = lastX = x;
		startY = lastY = y;
		velocity.reset();
		velocity.add(PlatformClock.now(), x, y);
	}
}

/** Axes whose content may move inside a ScrollView viewport. */
enum ScrollAxis {
	/** Content scrolls up and down. */
	Vertical;
	/** Content scrolls left and right. */
	Horizontal;
	/** Content scrolls both ways. */
	Both;
}

/** When scrollbars show; `Auto` reveals them on pane hover or scroll activity. */
enum ScrollbarVisibility {
	/** Scrollbars show while the pane is hovered or scrolling. */
	Auto;
	/** Scrollbars always show. */
	Always;
	/** Scrollbars never show; the content still scrolls. */
	Hidden;
}

/**
 * Mount-owned binding; replacing or unmounting a viewport retires its animation, and so does a release: the controller's
 * callback is the scroll view's, and the next build binds it again.
 */
internal class ScrollBinding implements Disposable implements BuildCallbacks {
	var controller:Null<ScrollController>;
	public function new() {}
	var vertical:Null<ScrollbarVisibilityController>;
	var horizontal:Null<ScrollbarVisibilityController>;
	public function draggingScrollbar():Bool
		return (vertical != null && vertical.dragging) || (horizontal != null && horizontal.dragging);

	public function attach(value:ScrollController, scheduler:AnimationScheduler,
			vertical:ScrollbarVisibilityController, horizontal:Null<ScrollbarVisibilityController>,
			@:escaping changed:ScrollController->Void):Void {
		if (controller != value) {
			dispose();
			controller = value;
		}
		this.vertical = vertical;
		this.horizontal = horizontal;
		value.bind(changed, scheduler, this);
	}
	public function dispose():Void {
		if (controller != null) controller.unbind(this);
		controller = null;
	}

	public function releaseBuild():Void
		dispose();
}

/**
 * A scroll view's content offset, settled by layout: the controller learns the viewport's size and the content's (or the
 * extent its provider gives for virtual content) and clamps its offset to them before the content is placed.
 */
private class ContentScroll implements LayoutScroll {
	final controller:ScrollController;
	final extent:Null<(Float, Float) -> {width:Float, height:Float}>;
	/** What the scroll view does once the offset is settled. */
	final settled:Void->Void;

	public function new(controller:ScrollController, extent:Null<(Float, Float) -> {width:Float, height:Float}>,
			@:escaping settled:Void->Void) {
		this.controller = controller;
		this.extent = extent;
		this.settled = settled;
	}

	public function settle(viewportWidth:Float, viewportHeight:Float, contentWidth:Float, contentHeight:Float,
			content:haxeon.ui.LayoutScroll.LayoutLocator):Void {
		var provider = extent;
		if (provider != null) {
			var intrinsic = provider(viewportWidth, viewportHeight);
			contentWidth = viewportWidth.max(intrinsic.width);
			contentHeight = viewportHeight.max(intrinsic.height);
		}
		controller.settle(viewportWidth, viewportHeight, contentWidth, contentHeight, content);
		settled();
	}

	public function scrollX():Float return controller.offsetX;

	public function scrollY():Float return controller.offsetY;
}

/**
 * Places a scrollbar's track along its viewport's edge, or its thumb along the track, from the scroll controller's
 * settled metrics; both hide when there is nothing to scroll.
 */
private class ScrollbarPlacer implements LayoutPlacer {
	final controller:ScrollController;
	final vertical:Bool;
	final thumb:Bool;
	/** How thick the bar is, and how far it keeps from the viewport's edges. */
	final hitWidth:Float;
	final inset:Float;

	public function new(controller:ScrollController, vertical:Bool, thumb:Bool, hitWidth:Float, inset:Float) {
		this.controller = controller;
		this.vertical = vertical;
		this.thumb = thumb;
		this.hitWidth = hitWidth;
		this.inset = inset;
	}

	public function place(parentWidth:Float, parentHeight:Float, out:LayoutPlacement):Void {
		var viewportExtent = vertical ? controller.viewportHeight : controller.viewportWidth;
		var contentExtent = vertical ? controller.contentHeight : controller.contentWidth;
		var maximum = vertical ? controller.maxScrollY : controller.maxScrollX;
		var length = (viewportExtent - inset * 2.0).max(0.0);
		out.shown = maximum > 0 && viewportExtent > 0;
		if (!thumb) {
			var cross = ((vertical ? parentWidth : parentHeight) - hitWidth - inset).max(0);
			out.x = vertical ? cross : inset;
			out.y = vertical ? inset : cross;
			out.width = vertical ? hitWidth : length;
			out.height = vertical ? length : hitWidth;
			return;
		}
		var thumbLength = contentExtent <= 0 ? 0 : length.min((length * viewportExtent / contentExtent).max(24.0));
		var offset = vertical ? controller.offsetY : controller.offsetX;
		var along = maximum <= 0 ? 0 : offset / maximum * (length - thumbLength).max(0);
		out.x = vertical ? 0 : along;
		out.y = vertical ? along : 0;
		out.width = vertical ? hitWidth : thumbLength;
		out.height = vertical ? thumbLength : hitWidth;
	}
}

/** A scrollbar's accessible position: its controller's offset along one axis, out of how far it can scroll. */
private class ScrollbarRange implements haxeon.ui.semantics.Semantics.SemanticsRangeSource {
	final controller:ScrollController;
	final vertical:Bool;

	public function new(controller:ScrollController, vertical:Bool) {
		this.controller = controller;
		this.vertical = vertical;
	}

	public function semanticsRangeValue():Float return vertical ? controller.offsetY : controller.offsetX;

	public function semanticsRangeMaximum():Float return vertical ? controller.maxScrollY : controller.maxScrollX;
}

/** The scrollbar's nodes, built by the scroll view inside the scrollbar's own scope. */
