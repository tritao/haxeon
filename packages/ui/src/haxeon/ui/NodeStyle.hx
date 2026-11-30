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
 * keeps the rest; `NodeStyle.of` resolves one into this. Its fields are `LayoutStyle`'s, in the same order, so a `Diff`
 * bit names the same field in both (restyle-in-place checks).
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

	/** Vertical gap between wrapped rows. */
	public var rowGap:Float;

	/** Horizontal gap between wrapped columns. */
	public var columnGap:Float;

	/** Cross-axis alignment override when this node is a child. */
	public var alignSelf:LayoutSelfAlignment;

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

	/** Its top-left corner radius. */
	public var radiusTopLeft:Float;

	/** Its top-right corner radius. */
	public var radiusTopRight:Float;

	/** Its bottom-left corner radius. */
	public var radiusBottomLeft:Float;

	/** Its bottom-right corner radius. */
	public var radiusBottomRight:Float;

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

	static final DefaultPadding:Insets = new Insets(0.0, 0.0, 0.0, 0.0);

	static final DefaultBackground:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);

	static final DefaultTransform:Transform2D = Transform2D.identity();

	/** The default style: fit to content, top to bottom, transparent; `LayoutStyle`'s defaults. */
	public function new() {
		width = LayoutAxis.fit();
		height = LayoutAxis.fit();
		aspectRatio = 0.0;
		direction = LayoutDirection.TopToBottom;
		childAlignX = LayoutAlignmentX.Start;
		childAlignY = LayoutAlignmentY.Start;
		childDistribution = LayoutDistribution.Start;
		positioning = LayoutPositioning.Flow;
		wrapMode = LayoutWrapMode.NoWrap;
		rowGap = 0.0;
		columnGap = 0.0;
		alignSelf = LayoutSelfAlignment.Inherit;
		positionX = 0.0;
		positionY = 0.0;
		zIndex = 0;
		clipToParent = true;
		overlay = false;
		padding = DefaultPadding;
		childGap = 0.0;
		background = DefaultBackground;
		radiusTopLeft = 0.0;
		radiusTopRight = 0.0;
		radiusBottomLeft = 0.0;
		radiusBottomRight = 0.0;
		clipHorizontal = false;
		clipVertical = false;
		visible = true;
		transform = DefaultTransform;
		transformOriginX = 0.5;
		transformOriginY = 0.5;
	}

	/** `style` resolved: every field, as it holds it. */
	public static function of(style:LayoutStyle):NodeStyle {
		var result = new NodeStyle();
		result.width = style.width;
		result.height = style.height;
		result.aspectRatio = style.aspectRatio;
		result.direction = style.direction;
		result.childAlignX = style.childAlignX;
		result.childAlignY = style.childAlignY;
		result.childDistribution = style.childDistribution;
		result.positioning = style.positioning;
		result.wrapMode = style.wrapMode;
		result.rowGap = style.rowGap;
		result.columnGap = style.columnGap;
		result.alignSelf = style.alignSelf;
		result.positionX = style.positionX;
		result.positionY = style.positionY;
		result.zIndex = style.zIndex;
		result.clipToParent = style.clipToParent;
		result.overlay = style.overlay;
		result.padding = style.padding;
		result.childGap = style.childGap;
		result.background = style.background;
		result.radiusTopLeft = style.radiusTopLeft;
		result.radiusTopRight = style.radiusTopRight;
		result.radiusBottomLeft = style.radiusBottomLeft;
		result.radiusBottomRight = style.radiusBottomRight;
		result.clipHorizontal = style.clipHorizontal;
		result.clipVertical = style.clipVertical;
		result.visible = style.visible;
		result.transform = style.transform;
		result.transformOriginX = style.transformOriginX;
		result.transformOriginY = style.transformOriginY;
		return result;
	}

	/**
	 * This style with the fields `overrides` assigned laid over it: a caller's style over what a body built, field by field
	 * as it set them (a value equal to this one's included).
	 */
	public function overriddenBy(overrides:LayoutStyle):NodeStyle {
		var result = this, set = overrides.assigned;
		if ((set & haxeon.Diff.bit(\LayoutStyle.width)) != 0)
			result.width = overrides.width;
		if ((set & haxeon.Diff.bit(\LayoutStyle.height)) != 0)
			result.height = overrides.height;
		if ((set & haxeon.Diff.bit(\LayoutStyle.aspectRatio)) != 0)
			result.aspectRatio = overrides.aspectRatio;
		if ((set & haxeon.Diff.bit(\LayoutStyle.direction)) != 0)
			result.direction = overrides.direction;
		if ((set & haxeon.Diff.bit(\LayoutStyle.childAlignX)) != 0)
			result.childAlignX = overrides.childAlignX;
		if ((set & haxeon.Diff.bit(\LayoutStyle.childAlignY)) != 0)
			result.childAlignY = overrides.childAlignY;
		if ((set & haxeon.Diff.bit(\LayoutStyle.childDistribution)) != 0)
			result.childDistribution = overrides.childDistribution;
		if ((set & haxeon.Diff.bit(\LayoutStyle.positioning)) != 0)
			result.positioning = overrides.positioning;
		if ((set & haxeon.Diff.bit(\LayoutStyle.wrapMode)) != 0)
			result.wrapMode = overrides.wrapMode;
		if ((set & haxeon.Diff.bit(\LayoutStyle.rowGap)) != 0)
			result.rowGap = overrides.rowGap;
		if ((set & haxeon.Diff.bit(\LayoutStyle.columnGap)) != 0)
			result.columnGap = overrides.columnGap;
		if ((set & haxeon.Diff.bit(\LayoutStyle.alignSelf)) != 0)
			result.alignSelf = overrides.alignSelf;
		if ((set & haxeon.Diff.bit(\LayoutStyle.positionX)) != 0)
			result.positionX = overrides.positionX;
		if ((set & haxeon.Diff.bit(\LayoutStyle.positionY)) != 0)
			result.positionY = overrides.positionY;
		if ((set & haxeon.Diff.bit(\LayoutStyle.zIndex)) != 0)
			result.zIndex = overrides.zIndex;
		if ((set & haxeon.Diff.bit(\LayoutStyle.clipToParent)) != 0)
			result.clipToParent = overrides.clipToParent;
		if ((set & haxeon.Diff.bit(\LayoutStyle.overlay)) != 0)
			result.overlay = overrides.overlay;
		if ((set & haxeon.Diff.bit(\LayoutStyle.padding)) != 0)
			result.padding = overrides.padding;
		if ((set & haxeon.Diff.bit(\LayoutStyle.childGap)) != 0)
			result.childGap = overrides.childGap;
		if ((set & haxeon.Diff.bit(\LayoutStyle.background)) != 0)
			result.background = overrides.background;
		if ((set & haxeon.Diff.bit(\LayoutStyle.radiusTopLeft)) != 0)
			result.radiusTopLeft = overrides.radiusTopLeft;
		if ((set & haxeon.Diff.bit(\LayoutStyle.radiusTopRight)) != 0)
			result.radiusTopRight = overrides.radiusTopRight;
		if ((set & haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft)) != 0)
			result.radiusBottomLeft = overrides.radiusBottomLeft;
		if ((set & haxeon.Diff.bit(\LayoutStyle.radiusBottomRight)) != 0)
			result.radiusBottomRight = overrides.radiusBottomRight;
		if ((set & haxeon.Diff.bit(\LayoutStyle.clipHorizontal)) != 0)
			result.clipHorizontal = overrides.clipHorizontal;
		if ((set & haxeon.Diff.bit(\LayoutStyle.clipVertical)) != 0)
			result.clipVertical = overrides.clipVertical;
		if ((set & haxeon.Diff.bit(\LayoutStyle.visible)) != 0)
			result.visible = overrides.visible;
		if ((set & haxeon.Diff.bit(\LayoutStyle.transform)) != 0)
			result.transform = overrides.transform;
		if ((set & haxeon.Diff.bit(\LayoutStyle.transformOriginX)) != 0)
			result.transformOriginX = overrides.transformOriginX;
		if ((set & haxeon.Diff.bit(\LayoutStyle.transformOriginY)) != 0)
			result.transformOriginY = overrides.transformOriginY;
		return result;
	}
}
