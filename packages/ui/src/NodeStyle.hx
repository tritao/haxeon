package haxeon.ui;

import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.LayoutStyle.LayoutSelfAlignment;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.LayoutStyle.LayoutPositioning;

/**
 * The style a node is laid out and painted with: every field resolved, as the solver, the encoder and the frame's
 * comparisons read it. `LayoutStyle` is what a widget and its caller write, recording which fields they set so the theme
 * keeps the rest; `NodeStyle.of` resolves one into this. Its fields are `LayoutStyle`'s; code that relates the two names
 * each field by its key path (`Diff.bit(\LayoutStyle.width)`), never by its position.
 */
struct NodeStyle implements Diffable implements Equatable {
	/** The box's width. */
	public var width:LayoutAxis;

	/** The box's height. */
	public var height:LayoutAxis;

	/** Width divided by height; zero disables aspect-ratio sizing. */
	public var aspectRatio:Float;

	/** Whether children are laid out top to bottom or left to right. */
	public var direction:LayoutDirection;

	/** Where children sit horizontally. */
	public var childAlignX:LayoutAlignmentX;

	/** Where children sit vertically. */
	public var childAlignY:LayoutAlignmentY;

	/** Main-axis free-space distribution policy. */
	public var childDistribution:LayoutDistribution;

	/** Whether the box flows with its siblings or is placed at its position. */
	public var positioning:LayoutPositioning;

	/** Controls whether children flow onto additional rows or columns. */
	public var wrapMode:LayoutWrapMode;

	/** How a wrapping flow shares the room its lines leave across it. */
	public var lineDistribution:LayoutDistribution;

	/** Vertical gap between wrapped rows or grid rows; `childGap` when zero. */
	public var rowGap:Float;

	/** Horizontal gap between wrapped columns or grid columns; `childGap` when zero. */
	public var columnGap:Float;

	/** How it aligns horizontally in its grid cell. */
	public var alignSelfX:LayoutSelfAlignment;

	/** How it aligns vertically in its grid cell, or across a flow. */
	public var alignSelfY:LayoutSelfAlignment;

	/** Its grid tracks; null for a flow container. */
	public var grid:Null<GridTemplate>;

	/** Where it goes in a grid container. */
	public var gridItem:GridItem;

	/** Its left edge within its parent, when placed. */
	public var positionX:Float;

	/** Its top edge within its parent, when placed. */
	public var positionY:Float;

	/** Its stacking order among siblings. */
	public var zIndex:Int;

	/** Whether its parent's clip applies to it. */
	public var clipToParent:Bool;

	/** Paint above ordinary content, scoped to the nearest enclosing overlay. Requires Absolute positioning. */
	public var overlay:Bool;

	/** Space between its edges and its children. */
	public var padding:Insets;

	/** Space between consecutive children. */
	public var childGap:Float;

	/** Its fill. */
	public var background:Color;

	/** Its corner radii. */
	public var radius:CornerRadii;

	/** Whether children are clipped at its left and right edges. */
	public var clipHorizontal:Bool;

	/** Whether children are clipped at its top and bottom edges. */
	public var clipVertical:Bool;

	/** Whether it is drawn and hit tested; hidden, it keeps its place in layout. */
	public var visible:Bool;

	/** A transform applied when compositing; layout is unaffected. */
	public var transform:Transform2D;

	/** Normalized horizontal pivot used after layout resolves the node width. */
	public var transformOriginX:Float;

	/** Normalized vertical pivot used after layout resolves the node height. */
	public var transformOriginY:Float;

	static final DefaultAxis:LayoutAxis = LayoutAxis.fit();

	static final DefaultPadding:Insets = Insets(0.0, 0.0, 0.0, 0.0);

	static final DefaultGridItem:GridItem = GridItem();

	static final DefaultRadius:CornerRadii = CornerRadii.all(0.0);

	static final DefaultBackground:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);

	static final DefaultTransform:Transform2D = Transform2D.identity();

	/** The default style: fit to content, top to bottom, transparent; `LayoutStyle`'s defaults. */
	public function new() {
		width = DefaultAxis;
		height = DefaultAxis;
		aspectRatio = 0.0;
		direction = LayoutDirection.TopToBottom;
		childAlignX = LayoutAlignmentX.Start;
		childAlignY = LayoutAlignmentY.Start;
		childDistribution = LayoutDistribution.Start;
		positioning = LayoutPositioning.Flow;
		wrapMode = LayoutWrapMode.NoWrap;
		lineDistribution = LayoutDistribution.Start;
		rowGap = 0.0;
		columnGap = 0.0;
		alignSelfX = LayoutSelfAlignment.Inherit;
		alignSelfY = LayoutSelfAlignment.Inherit;
		grid = null;
		gridItem = DefaultGridItem;
		positionX = 0.0;
		positionY = 0.0;
		zIndex = 0;
		clipToParent = true;
		overlay = false;
		padding = DefaultPadding;
		childGap = 0.0;
		background = DefaultBackground;
		radius = DefaultRadius;
		clipHorizontal = false;
		clipVertical = false;
		visible = true;
		transform = DefaultTransform;
		transformOriginX = 0.5;
		transformOriginY = 0.5;
	}

	/** `style` resolved: every field, as it holds it. */
	public static function of(style:LayoutStyle):NodeStyle {
		var result = NodeStyle {
			width = style.width,
			height = style.height,
			aspectRatio = style.aspectRatio,
			direction = style.direction,
			childAlignX = style.childAlignX,
			childAlignY = style.childAlignY,
			childDistribution = style.childDistribution,
			positioning = style.positioning,
			wrapMode = style.wrapMode,
			lineDistribution = style.lineDistribution,
			rowGap = style.rowGap,
			columnGap = style.columnGap,
			alignSelfX = style.alignSelfX,
			alignSelfY = style.alignSelfY,
			grid = style.grid,
			gridItem = style.gridItem,
			positionX = style.positionX,
			positionY = style.positionY,
			zIndex = style.zIndex,
			clipToParent = style.clipToParent,
			overlay = style.overlay,
			padding = style.padding,
			childGap = style.childGap,
			background = style.background,
			radius = style.radius,
			clipHorizontal = style.clipHorizontal,
			clipVertical = style.clipVertical,
			visible = style.visible,
			transform = style.transform,
			transformOriginX = style.transformOriginX,
			transformOriginY = style.transformOriginY
		};
		return result;
	}

	/**
	 * This style with the fields `overrides` assigned laid over it: a caller's style over what a body built, field by field
	 * as it set them (a value equal to this one's included).
	 */
	public function overriddenBy(overrides:LayoutStyle):NodeStyle {
		var result = this, set = overrides.assigned;
		if ((set & std.Diff.bit(\LayoutStyle.width)) != 0)
			result.width = overrides.width;
		if ((set & std.Diff.bit(\LayoutStyle.height)) != 0)
			result.height = overrides.height;
		if ((set & std.Diff.bit(\LayoutStyle.aspectRatio)) != 0)
			result.aspectRatio = overrides.aspectRatio;
		if ((set & std.Diff.bit(\LayoutStyle.direction)) != 0)
			result.direction = overrides.direction;
		if ((set & std.Diff.bit(\LayoutStyle.childAlignX)) != 0)
			result.childAlignX = overrides.childAlignX;
		if ((set & std.Diff.bit(\LayoutStyle.childAlignY)) != 0)
			result.childAlignY = overrides.childAlignY;
		if ((set & std.Diff.bit(\LayoutStyle.childDistribution)) != 0)
			result.childDistribution = overrides.childDistribution;
		if ((set & std.Diff.bit(\LayoutStyle.positioning)) != 0)
			result.positioning = overrides.positioning;
		if ((set & std.Diff.bit(\LayoutStyle.wrapMode)) != 0)
			result.wrapMode = overrides.wrapMode;
		if ((set & std.Diff.bit(\LayoutStyle.lineDistribution)) != 0)
			result.lineDistribution = overrides.lineDistribution;
		if ((set & std.Diff.bit(\LayoutStyle.rowGap)) != 0)
			result.rowGap = overrides.rowGap;
		if ((set & std.Diff.bit(\LayoutStyle.columnGap)) != 0)
			result.columnGap = overrides.columnGap;
		if ((set & std.Diff.bit(\LayoutStyle.alignSelfX)) != 0)
			result.alignSelfX = overrides.alignSelfX;
		if ((set & std.Diff.bit(\LayoutStyle.alignSelfY)) != 0)
			result.alignSelfY = overrides.alignSelfY;
		if ((set & std.Diff.bit(\LayoutStyle.grid)) != 0)
			result.grid = overrides.grid;
		if ((set & std.Diff.bit(\LayoutStyle.gridItem)) != 0)
			result.gridItem = overrides.gridItem;
		if ((set & std.Diff.bit(\LayoutStyle.positionX)) != 0)
			result.positionX = overrides.positionX;
		if ((set & std.Diff.bit(\LayoutStyle.positionY)) != 0)
			result.positionY = overrides.positionY;
		if ((set & std.Diff.bit(\LayoutStyle.zIndex)) != 0)
			result.zIndex = overrides.zIndex;
		if ((set & std.Diff.bit(\LayoutStyle.clipToParent)) != 0)
			result.clipToParent = overrides.clipToParent;
		if ((set & std.Diff.bit(\LayoutStyle.overlay)) != 0)
			result.overlay = overrides.overlay;
		if ((set & std.Diff.bit(\LayoutStyle.padding)) != 0)
			result.padding = overrides.padding;
		if ((set & std.Diff.bit(\LayoutStyle.childGap)) != 0)
			result.childGap = overrides.childGap;
		if ((set & std.Diff.bit(\LayoutStyle.background)) != 0)
			result.background = overrides.background;
		if ((set & std.Diff.bit(\LayoutStyle.radius)) != 0)
			result.radius = overrides.radius;
		if ((set & std.Diff.bit(\LayoutStyle.clipHorizontal)) != 0)
			result.clipHorizontal = overrides.clipHorizontal;
		if ((set & std.Diff.bit(\LayoutStyle.clipVertical)) != 0)
			result.clipVertical = overrides.clipVertical;
		if ((set & std.Diff.bit(\LayoutStyle.visible)) != 0)
			result.visible = overrides.visible;
		if ((set & std.Diff.bit(\LayoutStyle.transform)) != 0)
			result.transform = overrides.transform;
		if ((set & std.Diff.bit(\LayoutStyle.transformOriginX)) != 0)
			result.transformOriginX = overrides.transformOriginX;
		if ((set & std.Diff.bit(\LayoutStyle.transformOriginY)) != 0)
			result.transformOriginY = overrides.transformOriginY;
		return result;
	}
}

/** Shared immutable holder for a resolved `NodeStyle`, interned across equal styles and render nodes. */
internal class NodeStyleBox {
	static final DefaultNodeStyle:NodeStyle = NodeStyle();

	public function new(public final fingerprint:Int, public final value:NodeStyle) {}

	public static final Default:NodeStyleBox = NodeStyleBox(std.Diff.fingerprint(DefaultNodeStyle), DefaultNodeStyle);

	public static function of(style:NodeStyle):NodeStyleBox {
		if (sameExact(style, Default.value)) return Default;
		return NodeStyleBox(std.Diff.fingerprint(style), style);
	}

	static inline function sameZero(left:Float, right:Float):Bool
		return left == right ? (left != 0.0 || 1.0 / left == 1.0 / right) : (left != left && right != right);

	static inline function sameAxis(a:LayoutAxis, b:LayoutAxis):Bool
		return sameZero(a.value, b.value) && sameZero(a.min, b.min) && sameZero(a.max, b.max)
			&& sameZero(a.growWeight, b.growWeight);

	static inline function sameInsets(a:Insets, b:Insets):Bool
		return sameZero(a.left, b.left) && sameZero(a.top, b.top)
			&& sameZero(a.right, b.right) && sameZero(a.bottom, b.bottom);

	static inline function sameColor(a:Color, b:Color):Bool
		return sameZero(a.red, b.red) && sameZero(a.green, b.green)
			&& sameZero(a.blue, b.blue) && sameZero(a.alpha, b.alpha);

	static inline function sameRadii(a:CornerRadii, b:CornerRadii):Bool
		return sameZero(a.topLeft, b.topLeft) && sameZero(a.topRight, b.topRight)
			&& sameZero(a.bottomRight, b.bottomRight) && sameZero(a.bottomLeft, b.bottomLeft);

	static inline function sameTransform(a:Transform2D, b:Transform2D):Bool
		return sameZero(a.a, b.a) && sameZero(a.b, b.b) && sameZero(a.c, b.c)
			&& sameZero(a.d, b.d) && sameZero(a.tx, b.tx) && sameZero(a.ty, b.ty);

	/** Bit-exact equality including signed zero (`-0.0` vs `0.0`) so interned boxes never rewrite `-0.0`. */
	public static function sameExact(a:NodeStyle, b:NodeStyle):Bool {
		if (std.Diff.mask(a, b) != 0) return false;
		return sameAxis(a.width, b.width) && sameAxis(a.height, b.height)
			&& sameZero(a.aspectRatio, b.aspectRatio) && sameZero(a.rowGap, b.rowGap)
			&& sameZero(a.columnGap, b.columnGap) && sameZero(a.positionX, b.positionX)
			&& sameZero(a.positionY, b.positionY) && sameInsets(a.padding, b.padding)
			&& sameZero(a.childGap, b.childGap) && sameColor(a.background, b.background)
			&& sameRadii(a.radius, b.radius) && sameTransform(a.transform, b.transform)
			&& sameZero(a.transformOriginX, b.transformOriginX)
			&& sameZero(a.transformOriginY, b.transformOriginY);
	}
}
