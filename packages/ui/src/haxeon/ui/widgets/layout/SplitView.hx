package haxeon.ui.widgets.layout;
import haxeon.ui.core.Child;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;

/**
	Two-pane composition with a controlled, draggable leading or trailing
	pane. The caller owns persistence, routing, and responsive collapse policy.
*/
class SplitView implements Stateful<SplitState> {
	/** The kind of component it is, "split-view". */
	public static final Kind = new StyleType("split-view");

	/** The style type of the divider, "split-divider". */
	public static final DividerType = new StyleType("split-divider");

	/** The theme's rules for the divider, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.background(DividerType, \ThemeTokens.separator),
		ThemeRules.background(DividerType, \ThemeTokens.accent, null, StyleState.Focused),
		ThemeRules.background(DividerType, \ThemeTokens.accentHover, null, StyleState.Hovered),
		ThemeRules.background(DividerType, \ThemeTokens.accentPressed, null, StyleState.Pressed)
	];

	final leading:View;
	final trailing:View;

	/** Whether the panes are side by side or stacked. */
	public final orientation:SplitOrientation;

	/** Which pane has the set extent; the other takes the rest. */
	public final resizableSide:SplitSide;

	/** The smallest extent the user can drag it to. */
	public final minimumExtent:Float;

	/** The largest extent the user can drag it to. */
	public final maximumExtent:Float;

	/** The divider's draggable thickness, in logical pixels. */
	public final dividerExtent:Float;

	/** The divider's drawn thickness. */
	public final dividerVisualExtent:Float;
	final dividerHairline:Bool;

	/** Called with the new extent as the user drags the divider. */
	public final onResize:Null<Float->Void>;

	/** Called when the user collapses or restores the resizable pane. */
	public final onCollapsedChanged:Null<Bool->Void>;

	/** The split's box. */
	public final style:LayoutStyle;

	/** The divider's box. */
	public final dividerStyle:LayoutStyle;

	/**
	 * The resizable pane's extent, in logical pixels. The view shows the user's last drag until this changes, and tells
	 * `onResize` of each drag.
	 */
	public final extent:Float;

	/**
	 * Whether the resizable pane is collapsed. The view expands it when the user drags it open, until this changes, and
	 * tells `onCollapsedChanged`.
	 */
	public final collapsed:Bool;

	/**
	 * Two panes, `leading` and `trailing`, split by a draggable divider; the rest is given by name
	 * (`new SplitView(list, detail, extent: width, onResize: next -> width = next)`). Throws when a pane is
	 * missing or the extents are invalid.
	 */
	public function new(leading:View, trailing:View,
			orientation:SplitOrientation = SplitOrientation.Horizontal,
			resizableSide:SplitSide = SplitSide.Trailing, extent:Float = 280.0, minimumExtent:Float = 160.0,
			maximumExtent:Float = 480.0, collapsed:Bool = false, dividerExtent:Float = 8.0, ?dividerVisualExtent:Float,
			dividerHairline:Bool = false, ?style:LayoutStyle, ?dividerStyle:LayoutStyle, ?onResize:Float->Void,
			?onCollapsedChanged:Bool->Void) {
		if (leading == null || trailing == null) throw new Exception("SplitView requires leading and trailing views");
		if (!finite(extent)
			|| !finite(minimumExtent) || !finite(maximumExtent) || !finite(dividerExtent)
			|| minimumExtent < 0.0 || maximumExtent < minimumExtent
			|| dividerExtent < 0.0
			|| (dividerVisualExtent != null
			&& (!finite(dividerVisualExtent) || dividerVisualExtent < 0.0 || dividerVisualExtent > dividerExtent)))
			throw new Exception("SplitView extent policy is invalid");
		this.leading = leading;
		this.trailing = trailing;
		this.orientation = orientation;
		this.resizableSide = resizableSide;
		this.minimumExtent = minimumExtent;
		this.maximumExtent = maximumExtent;
		this.dividerExtent = dividerExtent;
		this.dividerVisualExtent = dividerVisualExtent == null ? dividerExtent : dividerVisualExtent;
		this.dividerHairline = dividerHairline;
		this.extent = extent.clamp(minimumExtent, maximumExtent);
		this.collapsed = collapsed;
		this.onResize = onResize;
		this.onCollapsedChanged = onCollapsedChanged;
		this.style = defaultStyle().overriddenBy(style);
		this.dividerStyle = defaultDividerStyle().overriddenBy(dividerStyle);
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is SplitView)) return false;
		var other:SplitView = cast previous;
		return Child.same(leading, other.leading) && Child.same(trailing, other.trailing)
			&& orientation == other.orientation && resizableSide == other.resizableSide && extent == other.extent
			&& minimumExtent == other.minimumExtent && maximumExtent == other.maximumExtent
			&& collapsed == other.collapsed && dividerExtent == other.dividerExtent
			&& dividerVisualExtent == other.dividerVisualExtent && dividerHairline == other.dividerHairline
			&& (onResize == null) == (other.onResize == null)
			&& (onCollapsedChanged == null) == (other.onCollapsedChanged == null)
			&& haxeon.Diff.mask(style, other.style) == 0 && haxeon.Diff.mask(dividerStyle, other.dividerStyle) == 0;
	}

	public function createState(context:BuildContext):SplitState
		return new SplitState(extent, collapsed);

	public function updateState(pane:SplitState):Void
		pane.adopt(extent, collapsed);

	public function body(context:BuildContext, pane:SplitState):ViewRoot {
		var horizontal = orientation == SplitOrientation.Horizontal;
		var rootStyle = style;
		rootStyle.direction = horizontal ? LayoutDirection.LeftToRight : LayoutDirection.TopToBottom;
		rootStyle.childGap = 0.0;
		rootStyle.childDistribution = LayoutDistribution.Start;
		rootStyle.wrapMode = LayoutWrapMode.NoWrap;
		var root = context.createNode(context.rootId("split-view"), LayoutVisualKind.Box, rootStyle);
		var collapsed = pane.collapsed;
		var paneExtent = collapsed ? 0.0 : bounded(pane.extent);

		var leadingPane = context.createNode(context.rootId("leading-pane"),
			LayoutVisualKind.Box,
			paneStyle(horizontal, resizableSide == SplitSide.Leading, paneExtent));
		var leadingPaneStyle = leadingPane.style;
		leadingPaneStyle.visible = !collapsed || resizableSide != SplitSide.Leading;
		leadingPane.style = leadingPaneStyle;
		var leadingNode = context.withSlot(new Key("leading"), () -> {
			return leading.build(context);
		});
		leadingPane.add(paneContent(context, "leading-content", leadingNode));
		root.add(leadingPane);

		if (dividerExtent > 0.0) {
			var dividerId = context.id("divider");
			var dividerIdentity = new StyleIdentity(DividerType);
			var dividerComputed = context.resolveStyled(dividerId, dividerIdentity, dividerLayoutStyle(horizontal));
			var divider = context.createResolvedNode(dividerId, LayoutVisualKind.Box,
				dividerComputed.toNodeStyle());
			context.applyStyled(divider, dividerIdentity, dividerComputed);
			if (dividerHairline) {
				var color = divider.style.background;
				var dividerStyle = divider.style;
				dividerStyle.background = Color.rgba(0, 0, 0, 0);
				divider.style = dividerStyle;
				var lineStyle = new LayoutStyle {
					width = horizontal ? LayoutAxis.fixed(dividerExtent) : LayoutAxis.stretch(),
					height = horizontal ? LayoutAxis.stretch() : LayoutAxis.fixed(dividerExtent)
				};
				var line = context.createNode(context.rootId("divider-visual"), LayoutVisualKind.Custom, lineStyle);
				line.hitTestSelf = false;
				line.cachePolicy = haxeon.ui.core.RenderNode.CachePolicy.None;
				line.onPaint((canvas, geometry) -> {
					var density = context.environment.pixelDensity;
					var transform = geometry.transform;
					var scale = (horizontal ? transform.a : transform.d) * density;
					if (scale == 0) return;
					var center = horizontal ? geometry.width / 2 : geometry.height / 2;
					// Snapped to device pixels where it is, which it maps to the viewport for, so it paints again as it moves.
					var placed = geometry.localToViewport(horizontal ? new Point(center, 0.0) : new Point(0.0,
						center));
					var device = (horizontal ? placed.x : placed.y) * density;
					var start = center + (device.round().toInt() - device) / scale;
					var thickness = 1.0 / scale.abs();
					// The border primitive uses a solid device mesh, avoiding path-fill
					// antialias fringes. A tiny outset survives float conversion before
					// its inward pixel snap; the resulting narrow rectangle is one pixel.
					var epsilon = thickness * 0.001;
					canvas.drawRectBorder(horizontal ? new haxeon.ui.Rect(start - epsilon,
						0, thickness + 2 * epsilon, geometry.height) : new haxeon.ui.Rect(0,
						start - epsilon,
						geometry.width,
						thickness + 2 * epsilon),
						0,
						color);
				});
				divider.add(line);
			} else if (dividerVisualExtent < dividerExtent) {
				var visualStyle = new LayoutStyle {
					width = horizontal ? LayoutAxis.fixed(dividerVisualExtent) : LayoutAxis.grow(),
					height = horizontal ? LayoutAxis.grow() : LayoutAxis.fixed(dividerVisualExtent),
					background = divider.style.background
				};
				var dividerStyle = divider.style;
				dividerStyle.background = Color.rgba(0.0, 0.0, 0.0, 0.0);
				dividerStyle.childAlignX = LayoutAlignmentX.Center;
				dividerStyle.childAlignY = LayoutAlignmentY.Center;
				divider.style = dividerStyle;
				// Main-axis centering uses distribution; alignment centers the cross axis.
				var dividerStyle = divider.style;
				dividerStyle.childDistribution = LayoutDistribution.Center;
				divider.style = dividerStyle;
				var visual = context.createNode(context.rootId("divider-visual"), LayoutVisualKind.Box,
					visualStyle);
				visual.hitTestSelf = false;
				divider.add(visual);
			}
			divider.focusable = true;
			divider.cursor = horizontal ? CursorShape.HorizontalResize : CursorShape.VerticalResize;
			var sideName = resizableSide == SplitSide.Leading ? "Leading" : "Trailing";
			var dividerSemantics = new Semantics(AccessibilityRole.Separator, '$sideName pane divider') {
				actions = AccessibilityAction.Increment | AccessibilityAction.Decrement,
				numericValue = bounded(pane.extent),
				numericMinimum = minimumExtent,
				numericMaximum = maximumExtent
			};
			divider.semantics = dividerSemantics;
			installDividerHandlers(divider, horizontal, pane, context.latestOf(this));
			if (dividerHairline) {
				// A zero-sized flow anchor marks the shared pane edge. Only the
				// absolute hit target overlaps the panes; no resize gutter is reserved.
				var anchorStyle = new LayoutStyle {
					width = horizontal ? LayoutAxis.percent(0) : LayoutAxis.grow(),
					height = horizontal ? LayoutAxis.grow() : LayoutAxis.percent(0)
				};
				var anchor = context.createNode(context.rootId("divider-anchor"), LayoutVisualKind.Box,
					anchorStyle);
				anchor.hitTestSelf = false;
				var dividerStyle = divider.style;
				dividerStyle.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
				dividerStyle.positionX = horizontal ? -dividerExtent / 2 : 0;
				dividerStyle.positionY = horizontal ? 0 : -dividerExtent / 2;
				dividerStyle.zIndex = 1;
				dividerStyle.clipToParent = false;
				divider.style = dividerStyle;
				anchor.add(divider);
				root.add(anchor);
			} else root.add(divider);
		}

		var trailingPane = context.createNode(context.rootId("trailing-pane"),
			LayoutVisualKind.Box,
			paneStyle(horizontal, resizableSide == SplitSide.Trailing, paneExtent));
		var trailingPaneStyle = trailingPane.style;
		trailingPaneStyle.visible = !collapsed || resizableSide != SplitSide.Trailing;
		trailingPane.style = trailingPaneStyle;
		var trailingNode = context.withSlot(new Key("trailing"), () -> {
			return trailing.build(context);
		});
		trailingPane.add(paneContent(context, "trailing-content", trailingNode));
		root.add(trailingPane);
		return root;
	}

	/** Installs the divider's drag and keys; `latest` is the newest description, whose callbacks a kept body calls. */
	function installDividerHandlers(divider:RenderNode, horizontal:Bool, pane:SplitState,
			@:escaping latest:Void->SplitView):Void {
		divider.on(UiEventKind.PointerDown, (event:UiEvent) -> {
			if (event.button != 0) return;
			event.capturePointer();
			pane.dragging = true;
			pane.startPointer = horizontal ? event.x : event.y;
			pane.startExtent = pane.collapsed ? minimumExtent : bounded(pane.extent);
			event.preventDefault();
		});
		divider.on(UiEventKind.PointerMove, (event:UiEvent) -> {
			if (!pane.dragging) return;
			var pointer = horizontal ? event.x : event.y;
			var delta = pointer - pane.startPointer;
			var direction = resizableSide == SplitSide.Leading ? 1.0 : -1.0;
			updateExtent(pane, latest(), pane.startExtent + delta * direction);
			event.preventDefault();
		});
		var handleKey = (event:UiEvent) -> {
			var delta = 0.0;
			var positive = horizontal ? (resizableSide
				== SplitSide.Leading ? UiKey.Right : UiKey.Left)
				: (resizableSide == SplitSide.Leading ? UiKey.Down : UiKey.Up);
			var negative = horizontal ? (resizableSide
				== SplitSide.Leading ? UiKey.Left : UiKey.Right)
				: (resizableSide == SplitSide.Leading ? UiKey.Up : UiKey.Down);
			if (event.key == positive) delta = keyboardStep();
			else if (event.key == negative) delta = -keyboardStep();
			else if (event.key == UiKey.Home) updateExtent(pane, latest(), minimumExtent);
			else if (event.key == UiKey.End) updateExtent(pane, latest(), maximumExtent);
			else return;
			if (delta != 0.0) updateExtent(pane, latest(), pane.extent + delta);
			event.preventDefault();
		};
		divider.on(UiEventKind.KeyDown, handleKey);
		divider.on(UiEventKind.KeyRepeat, handleKey);
		divider.on(UiEventKind.AccessibilityIncrement, event -> {
			updateExtent(pane, latest(), pane.extent + keyboardStep() * event.accessibilitySteps());
		});
		divider.on(UiEventKind.AccessibilityDecrement, event -> {
			updateExtent(pane, latest(), pane.extent - keyboardStep() * event.accessibilitySteps());
		});
		divider.on(UiEventKind.PointerUp, _ -> pane.dragging = false);
		divider.on(UiEventKind.PointerCancel, _ -> pane.dragging = false);
	}

	/** Moves the pane to `next`, expanding it if collapsed, shown at once, and tells `latest`'s callbacks. */
	function updateExtent(pane:SplitState, latest:SplitView, next:Float):Void {
		if (!finite(next)) return;
		var target = bounded(next);
		var changed = target != bounded(pane.extent);
		pane.extent = target;
		if (pane.collapsed && target > 0.0) {
			pane.collapsed = false;
			var handler = latest.onCollapsedChanged;
			if (handler != null) handler(false);
		}
		var handler = latest.onResize;
		if (changed && handler != null) handler(target);
	}

	static inline function keyboardStep():Float return 8.0;


	/** Keep nested floating content in its pane's layer, below the resize chrome. */
	function paneContent(context:BuildContext, key:String, content:ViewRoot):RenderNode {
		var style = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute,
			clipToParent = true
		};
		var root = context.createNode(context.rootId(key), LayoutVisualKind.Box, style);
		root.hitTestSelf = false;
		root.add(content);
		return root;
	}

	function paneStyle(horizontal:Bool, resizable:Bool, paneExtent:Float):LayoutStyle {
		var result = new LayoutStyle();
		if (horizontal) {
			result.width = resizable ? extentAxis(paneExtent) : LayoutAxis.grow();
			result.height = LayoutAxis.grow();
		} else {
			result.width = LayoutAxis.grow();
			result.height = resizable ? extentAxis(paneExtent) : LayoutAxis.grow();
		}
		return result;
	}

	static function extentAxis(paneExtent:Float):LayoutAxis {
		return LayoutAxis.fixed(paneExtent.max(0.0));
	}

	function bounded(value:Float):Float {
		if (!finite(value)) return minimumExtent;
		return value.clamp(minimumExtent, maximumExtent);
	}

	function dividerLayoutStyle(horizontal:Bool):LayoutStyle {
		var result = dividerStyle;
		if (horizontal) {
			result.width = LayoutAxis.fixed(dividerExtent);
			result.height = LayoutAxis.grow();
		} else {
			result.width = LayoutAxis.grow();
			result.height = LayoutAxis.fixed(dividerExtent);
		}
		return result;
	}

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

	static function defaultDividerStyle():LayoutStyle {
		return new LayoutStyle();
	}


	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/**
 * The state of one mounted `SplitView` (ADR 0044): the extent and collapse shown, which are the user's last drag until the
 * caller gives different ones, and the divider's drag.
 */
class SplitState implements Observable {
	internal var extent:Float;
	internal var collapsed:Bool;

	/** The caller's last extent and collapse, which only a different value replaces. */
	@:unobservable internal var givenExtent:Float;
	@:unobservable internal var givenCollapsed:Bool;

	@:unobservable internal var dragging:Bool = false;
	@:unobservable internal var startPointer:Float = 0.0;
	@:unobservable internal var startExtent:Float = 0.0;

	internal function new(extent:Float, collapsed:Bool) {
		this.extent = extent;
		this.collapsed = collapsed;
		givenExtent = extent;
		givenCollapsed = collapsed;
	}

	/** Takes the caller's `extent` and `collapsed` where they differ from the last ones it gave. */
	internal function adopt(extent:Float, collapsed:Bool):Void {
		if (extent != givenExtent) {
			givenExtent = extent;
			this.extent = extent;
		}
		if (collapsed != givenCollapsed) {
			givenCollapsed = collapsed;
			this.collapsed = collapsed;
		}
	}
}

/** Main axis used by a SplitView. */
enum SplitOrientation implements Hashable {
	/** Panes side by side, divided by a vertical bar. */
	Horizontal;
	/** Panes one above the other, divided by a horizontal bar. */
	Vertical;
}

/** Which edge contains a SplitView's resizable pane. */
enum SplitSide implements Hashable {
	/** The first pane (left or top) has the set extent; the second takes the rest. */
	Leading;
	/** The second pane (right or bottom) has the set extent; the first takes the rest. */
	Trailing;
}
