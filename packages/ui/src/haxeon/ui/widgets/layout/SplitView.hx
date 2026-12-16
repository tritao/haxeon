package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.AdoptedValue;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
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
class SplitView implements View {
	/** The style type of the divider, "split-divider". */
	public static final DividerType = new StyleType("split-divider");

	/** The theme's rules for the divider, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.background(DividerType, \ThemeTokens.separator),
		ThemeRules.background(DividerType, \ThemeTokens.accent, null, StyleState.Focused),
		ThemeRules.background(DividerType, \ThemeTokens.accentHover, null, StyleState.Hovered),
		ThemeRules.background(DividerType, \ThemeTokens.accentPressed, null, StyleState.Pressed)
	];

	final key:Key;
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
	 * (`new SplitView("split", list, detail, extent: width, onResize: next -> width = next)`). Throws when a pane is
	 * missing or the extents are invalid.
	 */
	public function new(key:String, leading:View, trailing:View,
			orientation:SplitOrientation = SplitOrientation.Horizontal,
			resizableSide:SplitSide = SplitSide.Trailing, extent:Float = 280.0, minimumExtent:Float = 160.0,
			maximumExtent:Float = 480.0, collapsed:Bool = false, dividerExtent:Float = 8.0, ?dividerVisualExtent:Float,
			dividerHairline:Bool = false, ?style:LayoutStyle, ?dividerStyle:LayoutStyle, ?onResize:Float->Void,
			?onCollapsedChanged:Bool->Void) {
		if (leading == null || trailing == null) throw "SplitView requires leading and trailing views";
		if (!finite(extent)
			|| !finite(minimumExtent) || !finite(maximumExtent) || !finite(dividerExtent)
			|| minimumExtent < 0.0 || maximumExtent < minimumExtent
			|| dividerExtent < 0.0
			|| (dividerVisualExtent != null
			&& (!finite(dividerVisualExtent) || dividerVisualExtent < 0.0 || dividerVisualExtent > dividerExtent)))
			throw "SplitView extent policy is invalid";
		this.key = new Key(key);
		this.leading = leading;
		this.trailing = trailing;
		this.orientation = orientation;
		this.resizableSide = resizableSide;
		this.minimumExtent = minimumExtent;
		this.maximumExtent = maximumExtent;
		this.dividerExtent = dividerExtent;
		this.dividerVisualExtent = dividerVisualExtent == null ? dividerExtent : dividerVisualExtent;
		this.dividerHairline = dividerHairline;
		this.extent = clamp(extent, minimumExtent, maximumExtent);
		this.collapsed = collapsed;
		this.onResize = onResize;
		this.onCollapsedChanged = onCollapsedChanged;
		this.style = defaultStyle().overriddenBy(style);
		this.dividerStyle = defaultDividerStyle().overriddenBy(dividerStyle);
	}

	public function body(context:BuildContext):ViewRoot {
		return context.withScope(key, () -> {
			var horizontal = orientation == SplitOrientation.Horizontal;
			var rootStyle = style;
			rootStyle.direction = horizontal ? LayoutDirection.LeftToRight : LayoutDirection.TopToBottom;
			rootStyle.childGap = 0.0;
			rootStyle.childDistribution = LayoutDistribution.Start;
			rootStyle.wrapMode = LayoutWrapMode.NoWrap;
			var root = context.createNode(context.rootId("split-view"), LayoutVisualKind.Box, rootStyle);
			// The user's last drag, until the caller gives a different extent or collapse.
			var pane = new SplitPane(context.adopted("extent", extent), context.adopted("collapsed", collapsed));
			var collapsed = pane.collapsed.value;
			var paneExtent = collapsed ? 0.0 : bounded(pane.extent.value);

			var leadingPane = context.createNode(context.rootId("leading-pane"),
				LayoutVisualKind.Box,
				paneStyle(horizontal, resizableSide == SplitSide.Leading, paneExtent));
			var leadingPaneStyle = leadingPane.style;
			leadingPaneStyle.visible = !collapsed || resizableSide != SplitSide.Leading;
			leadingPane.style = leadingPaneStyle;
			var leadingNode = context.withScope(new Key("leading"), () -> {
				return leading.build(context);
			});
			leadingPane.add(paneContent(context, "leading-content", leadingNode));
			root.add(leadingPane);

			if (dividerExtent > 0.0) {
				var dividerId = context.id("divider");
				var dividerIdentity = new StyleIdentity(DividerType, key.rawValue, key.rawValue + ":divider");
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
						var device = (horizontal ? transform.transformedX(geometry.x + center,
							geometry.y) : transform.transformedY(geometry.x,
							geometry.y + center)) * density;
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
					numericValue = bounded(pane.extent.value),
					numericMinimum = minimumExtent,
					numericMaximum = maximumExtent
				};
				divider.semantics = dividerSemantics;
				var drag = context.lazyState(divider.id, () -> new SplitDragState()).value;
				installDividerHandlers(divider, horizontal, drag, pane);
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
			var trailingNode = context.withScope(new Key("trailing"), () -> {
				return trailing.build(context);
			});
			trailingPane.add(paneContent(context, "trailing-content", trailingNode));
			root.add(trailingPane);
			return root;
		});
	}

	function installDividerHandlers(divider:RenderNode, horizontal:Bool, drag:SplitDragState,
			pane:SplitPane):Void {
		divider.on(UiEventKind.PointerDown, (event:UiEvent) -> {
			if (event.button != 0) return;
			event.capturePointer();
			drag.dragging = true;
			drag.startPointer = horizontal ? event.x : event.y;
			drag.startExtent = pane.collapsed.value ? minimumExtent : bounded(pane.extent.value);
			event.preventDefault();
		});
		divider.on(UiEventKind.PointerMove, (event:UiEvent) -> {
			if (!drag.dragging) return;
			var pointer = horizontal ? event.x : event.y;
			var delta = pointer - drag.startPointer;
			var direction = resizableSide == SplitSide.Leading ? 1.0 : -1.0;
			updateExtent(pane, drag.startExtent + delta * direction, true);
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
			else if (event.key == UiKey.Home) updateExtent(pane, minimumExtent, true);
			else if (event.key == UiKey.End) updateExtent(pane, maximumExtent, true);
			else return;
			if (delta != 0.0) updateExtent(pane, pane.extent.value + delta, true);
			event.preventDefault();
		};
		divider.on(UiEventKind.KeyDown, handleKey);
		divider.on(UiEventKind.KeyRepeat, handleKey);
		divider.on(UiEventKind.AccessibilityIncrement, event -> {
			updateExtent(pane, pane.extent.value + keyboardStep() * actionGranularity(event), true);
		});
		divider.on(UiEventKind.AccessibilityDecrement, event -> {
			updateExtent(pane, pane.extent.value - keyboardStep() * actionGranularity(event), true);
		});
		divider.on(UiEventKind.PointerUp, _ -> drag.dragging = false);
		divider.on(UiEventKind.PointerCancel, _ -> drag.dragging = false);
	}

	/** Moves the pane to `next`, shown at once, and tells the caller. */
	function updateExtent(pane:SplitPane, next:Float, expandCollapsed:Bool):Bool {
		if (!finite(next)) return false;
		var target = bounded(next);
		var changed = target != bounded(pane.extent.value);
		pane.extent.set(target);
		if (pane.collapsed.value && expandCollapsed && target > 0.0) {
			pane.collapsed.set(false);
			if (onCollapsedChanged != null) onCollapsedChanged(false);
		}
		if (changed && onResize != null) onResize(target);
		return changed;
	}

	static inline function keyboardStep():Float return 8.0;

	static function actionGranularity(event:UiEvent):Int {
		var action:AccessibilityActionData = cast event.data;
		return action != null && action.granularity > 1 ? action.granularity : 1;
	}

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
		return clamp(value, minimumExtent, maximumExtent);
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

	static inline function clamp(value:Float,
			minimum:Float, maximum:Float):Float return value < minimum ? minimum : value > maximum ? maximum : value;

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** Pointer-drag state that survives the frame-local view rebuild. */
private class SplitDragState {
	public var dragging:Bool;
	public var startPointer:Float;
	public var startExtent:Float;

	public function new() {
		dragging = false;
		startPointer = 0.0;
		startExtent = 0.0;
	}
}

/** The pane's extent and collapse as shown: the user's last drag, until the caller gives different ones. */
private class SplitPane {
	public final extent:AdoptedValue<Float>;
	public final collapsed:AdoptedValue<Bool>;

	public function new(extent:AdoptedValue<Float>, collapsed:AdoptedValue<Bool>) {
		this.extent = extent;
		this.collapsed = collapsed;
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
