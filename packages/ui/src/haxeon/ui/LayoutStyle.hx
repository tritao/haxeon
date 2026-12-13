package haxeon.ui;


/**
 * Haxe-owned layout, paint, visibility, and transform inputs: a struct, so binding one copies it, and two are equal when
 * every field is, `assigned` included (a style that sets a field overrides the theme there, so it differs from one that
 * leaves the same value unset). Field masks are generated from the declaration; the scalar cache fingerprint is explicit
 * and is not a map-key hash.
 *
 * A style records which fields were assigned since it was made (`assigned`), so a widget's style overrides the theme in
 * exactly those fields, a value equal to the default included: a transparent background or zero padding over a theme
 * rule that sets one.
 */
struct LayoutStyle implements Diffable implements Equatable {
	/** The box's width. */
	@:nullSafety(Off) public var width(default, set):LayoutAxis;

	/** The box's height. */
	@:nullSafety(Off) public var height(default, set):LayoutAxis;
	/** Width divided by height; zero disables aspect-ratio sizing. */
	public var aspectRatio(default, set):Float = 0.0;

	/** Whether children are laid out top to bottom or left to right. */
	@:nullSafety(Off) public var direction(default, set):LayoutDirection;

	/** Where children sit horizontally. */
	@:nullSafety(Off) public var childAlignX(default, set):LayoutAlignmentX;

	/** Where children sit vertically. */
	@:nullSafety(Off) public var childAlignY(default, set):LayoutAlignmentY;
	/** Main-axis free-space distribution policy. */
	@:nullSafety(Off) public var childDistribution(default, set):LayoutDistribution;

	/** Whether the box flows with its siblings or is placed at its position. */
	@:nullSafety(Off) public var positioning(default, set):LayoutPositioning;
	/** Controls whether children flow onto additional rows or columns. */
	@:nullSafety(Off) public var wrapMode(default, set):LayoutWrapMode;
	/** Vertical gap between wrapped rows. */
	public var rowGap(default, set):Float = 0.0;
	/** Horizontal gap between wrapped columns. */
	public var columnGap(default, set):Float = 0.0;
	/** Cross-axis alignment override when this node is a child. */
	@:nullSafety(Off) public var alignSelf(default, set):LayoutSelfAlignment;

	/** Its left edge within its parent, when placed. */
	public var positionX(default, set):Float = 0.0;

	/** Its top edge within its parent, when placed. */
	public var positionY(default, set):Float = 0.0;

	/** Its stacking order among siblings. */
	public var zIndex(default, set):Int = 0;

	/** Whether its parent's clip applies to it. */
	public var clipToParent(default, set):Bool = true;
	/** Paint above ordinary content, scoped to the nearest enclosing overlay. Requires Absolute positioning. */
	public var overlay(default, set):Bool = false;

	/** Space between its edges and its children. */
	@:nullSafety(Off) public var padding(default, set):Insets;

	/** Space between consecutive children. */
	public var childGap(default, set):Float = 0.0;

	/** Its fill. */
	@:nullSafety(Off) public var background(default, set):Color;

	/** Its top-left corner radius. */
	public var radiusTopLeft(default, set):Float = 0.0;

	/** Its top-right corner radius. */
	public var radiusTopRight(default, set):Float = 0.0;

	/** Its bottom-left corner radius. */
	public var radiusBottomLeft(default, set):Float = 0.0;

	/** Its bottom-right corner radius. */
	public var radiusBottomRight(default, set):Float = 0.0;

	/** Whether children are clipped at its left and right edges. */
	public var clipHorizontal(default, set):Bool = false;

	/** Whether children are clipped at its top and bottom edges. */
	public var clipVertical(default, set):Bool = false;

	/** Whether it is drawn and hit tested; hidden, it keeps its place in layout. */
	public var visible(default, set):Bool = true;

	/** A transform applied when compositing; layout is unaffected. */
	@:nullSafety(Off) public var transform(default, set):Transform2D;
	/** Normalized horizontal pivot used after layout resolves the node width. */
	public var transformOriginX(default, set):Float = 0.5;
	/** Normalized vertical pivot used after layout resolves the node height. */
	public var transformOriginY(default, set):Float = 0.5;

	/** The fields assigned since the style was made, as Diff bits; a copy keeps them. */
	public var assigned(default, null):Int = 0;

	/** The Diff bits of the fields that describe the box: every field but `assigned`, which records them. */
	public static final valueFields:Int = haxeon.Diff.all<LayoutStyle>() & ~haxeon.Diff.bit(\LayoutStyle.assigned);

	/** LayoutAxis, Insets, Color and Transform2D are immutable, so every style can start from the same default values. */
	static final DefaultAxis:LayoutAxis = LayoutAxis.fit();

	static final DefaultPadding:Insets = new Insets(0.0, 0.0, 0.0, 0.0);

	static final DefaultBackground:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);

	static final DefaultTransform:Transform2D = Transform2D.identity();

	/** The default style: fit to content, top to bottom, transparent. */
	public function new() {
		width = DefaultAxis;
		height = DefaultAxis;
		direction = LayoutDirection.TopToBottom;
		childAlignX = LayoutAlignmentX.Start;
		childAlignY = LayoutAlignmentY.Start;
		childDistribution = LayoutDistribution.Start;
		positioning = LayoutPositioning.Flow;
		wrapMode = LayoutWrapMode.NoWrap;
		alignSelf = LayoutSelfAlignment.Inherit;
		padding = DefaultPadding;
		background = DefaultBackground;
		transform = DefaultTransform;
		// The defaults are not assignments.
		assigned = 0;
	}

	/**
	 * This style with the fields `overrides` assigned laid over it: a widget's defaults under the style its caller passed, so the
	 * caller sets only what it means and the defaults keep the rest. The result has both styles' fields assigned, so all of them
	 * override the theme, as the defaults alone do.
	 */
	public function overriddenBy(overrides:Null<LayoutStyle>):LayoutStyle {
		var result = this;
		if (overrides != null)
			haxeon.Diff.assign(result, overrides, overrides.assigned);
		return result;
	}

	inline function set_width(value:LayoutAxis):LayoutAxis {
		assigned |= haxeon.Diff.bit(\LayoutStyle.width);
		return width = value;
	}

	inline function set_height(value:LayoutAxis):LayoutAxis {
		assigned |= haxeon.Diff.bit(\LayoutStyle.height);
		return height = value;
	}

	inline function set_aspectRatio(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.aspectRatio);
		return aspectRatio = value;
	}

	inline function set_direction(value:LayoutDirection):LayoutDirection {
		assigned |= haxeon.Diff.bit(\LayoutStyle.direction);
		return direction = value;
	}

	inline function set_childAlignX(value:LayoutAlignmentX):LayoutAlignmentX {
		assigned |= haxeon.Diff.bit(\LayoutStyle.childAlignX);
		return childAlignX = value;
	}

	inline function set_childAlignY(value:LayoutAlignmentY):LayoutAlignmentY {
		assigned |= haxeon.Diff.bit(\LayoutStyle.childAlignY);
		return childAlignY = value;
	}

	inline function set_childDistribution(value:LayoutDistribution):LayoutDistribution {
		assigned |= haxeon.Diff.bit(\LayoutStyle.childDistribution);
		return childDistribution = value;
	}

	inline function set_positioning(value:LayoutPositioning):LayoutPositioning {
		assigned |= haxeon.Diff.bit(\LayoutStyle.positioning);
		return positioning = value;
	}

	inline function set_wrapMode(value:LayoutWrapMode):LayoutWrapMode {
		assigned |= haxeon.Diff.bit(\LayoutStyle.wrapMode);
		return wrapMode = value;
	}

	inline function set_rowGap(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.rowGap);
		return rowGap = value;
	}

	inline function set_columnGap(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.columnGap);
		return columnGap = value;
	}

	inline function set_alignSelf(value:LayoutSelfAlignment):LayoutSelfAlignment {
		assigned |= haxeon.Diff.bit(\LayoutStyle.alignSelf);
		return alignSelf = value;
	}

	inline function set_positionX(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.positionX);
		return positionX = value;
	}

	inline function set_positionY(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.positionY);
		return positionY = value;
	}

	inline function set_zIndex(value:Int):Int {
		assigned |= haxeon.Diff.bit(\LayoutStyle.zIndex);
		return zIndex = value;
	}

	inline function set_clipToParent(value:Bool):Bool {
		assigned |= haxeon.Diff.bit(\LayoutStyle.clipToParent);
		return clipToParent = value;
	}

	inline function set_overlay(value:Bool):Bool {
		assigned |= haxeon.Diff.bit(\LayoutStyle.overlay);
		return overlay = value;
	}

	inline function set_padding(value:Insets):Insets {
		assigned |= haxeon.Diff.bit(\LayoutStyle.padding);
		return padding = value;
	}

	inline function set_childGap(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.childGap);
		return childGap = value;
	}

	inline function set_background(value:Color):Color {
		assigned |= haxeon.Diff.bit(\LayoutStyle.background);
		return background = value;
	}

	inline function set_radiusTopLeft(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.radiusTopLeft);
		return radiusTopLeft = value;
	}

	inline function set_radiusTopRight(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.radiusTopRight);
		return radiusTopRight = value;
	}

	inline function set_radiusBottomLeft(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft);
		return radiusBottomLeft = value;
	}

	inline function set_radiusBottomRight(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.radiusBottomRight);
		return radiusBottomRight = value;
	}

	inline function set_clipHorizontal(value:Bool):Bool {
		assigned |= haxeon.Diff.bit(\LayoutStyle.clipHorizontal);
		return clipHorizontal = value;
	}

	inline function set_clipVertical(value:Bool):Bool {
		assigned |= haxeon.Diff.bit(\LayoutStyle.clipVertical);
		return clipVertical = value;
	}

	inline function set_visible(value:Bool):Bool {
		assigned |= haxeon.Diff.bit(\LayoutStyle.visible);
		return visible = value;
	}

	inline function set_transform(value:Transform2D):Transform2D {
		assigned |= haxeon.Diff.bit(\LayoutStyle.transform);
		return transform = value;
	}

	inline function set_transformOriginX(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.transformOriginX);
		return transformOriginX = value;
	}

	inline function set_transformOriginY(value:Float):Float {
		assigned |= haxeon.Diff.bit(\LayoutStyle.transformOriginY);
		return transformOriginY = value;
	}

}

/** The direction a node lays its flow children out in. */
enum LayoutDirection implements Hashable {
	/** A row: each child to the right of the one before. */
	LeftToRight;

	/** A column: each child below the one before. */
	TopToBottom;
}

/** Where children sit across a top-to-bottom flow. */
enum LayoutAlignmentX implements Hashable {
	/** At the left edge. */
	Start;

	/** At the right edge. */
	End;

	/** Centred. */
	Center;
}

/** Where children sit across a left-to-right flow; `Baseline` lines up their first baselines. */
enum LayoutAlignmentY implements Hashable {
	/** At the top edge. */
	Start;

	/** At the bottom edge. */
	End;

	/** Centred. */
	Center;

	/** With their first baselines on one line. */
	Baseline;
}

/** How a flow shares the room its children leave along it. */
enum LayoutDistribution implements Hashable {
	/** The children together at the start, the room after them. */
	Start;

	/** The children together in the middle, half the room on each side. */
	Center;

	/** The children together at the end, the room before them. */
	End;

	/** The room shared between the children, none before the first or after the last. */
	SpaceBetween;

	/** The room shared around each child, so the ends get half a gap. */
	SpaceAround;

	/** The room shared into equal gaps, the ends included. */
	SpaceEvenly;
}

/** A child's own alignment across its parent's flow, or the parent's (`Inherit`). */
enum LayoutSelfAlignment implements Hashable {
	/** As the parent aligns its children. */
	Inherit;

	/** At the start of the cross axis: the top of a row, the left of a column. */
	Start;

	/** At the end of the cross axis. */
	End;

	/** Centred on the cross axis. */
	Center;

	/** With its first baseline on the row's. */
	Baseline;
}

/** Whether a flow breaks onto further lines when its children do not fit. */
enum LayoutWrapMode implements Hashable {
	/** One line, whatever does not fit overflows. */
	NoWrap;

	/** A further line wherever the next child does not fit. */
	Wrap;
}

/** Whether a node participates in parent flow or floats over sibling layout. */
enum LayoutPositioning implements Hashable {
	/** Laid out with its siblings. */
	Flow;
	/** Placed at its position within its parent, outside the siblings' flow. */
	Absolute;
}
