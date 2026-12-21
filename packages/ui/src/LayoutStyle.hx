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
	@:nullSafety(Off) public var width:LayoutAxis {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.width);
			return width = value;
		}
	}

	/** The box's height. */
	@:nullSafety(Off) public var height:LayoutAxis {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.height);
			return height = value;
		}
	}
	/** Width divided by height; zero disables aspect-ratio sizing. */
	public var aspectRatio:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.aspectRatio);
			return aspectRatio = value;
		}
	}

	/** Whether children are laid out top to bottom or left to right. */
	@:nullSafety(Off) public var direction:LayoutDirection {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.direction);
			return direction = value;
		}
	}

	/** Where children sit horizontally. */
	@:nullSafety(Off) public var childAlignX:LayoutAlignmentX {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.childAlignX);
			return childAlignX = value;
		}
	}

	/** Where children sit vertically. */
	@:nullSafety(Off) public var childAlignY:LayoutAlignmentY {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.childAlignY);
			return childAlignY = value;
		}
	}
	/** Main-axis free-space distribution policy. */
	@:nullSafety(Off) public var childDistribution:LayoutDistribution {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.childDistribution);
			return childDistribution = value;
		}
	}

	/** Whether the box flows with its siblings or is placed at its position. */
	@:nullSafety(Off) public var positioning:LayoutPositioning {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.positioning);
			return positioning = value;
		}
	}
	/** Controls whether children flow onto additional rows or columns. */
	@:nullSafety(Off) public var wrapMode:LayoutWrapMode {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.wrapMode);
			return wrapMode = value;
		}
	}
	/** How a wrapping flow shares the room its lines leave across it; inside a line, children align as `childAlign` says. */
	@:nullSafety(Off) public var lineDistribution:LayoutDistribution {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.lineDistribution);
			return lineDistribution = value;
		}
	}
	/** Vertical gap between wrapped rows or grid rows; `childGap` when zero. */
	public var rowGap:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.rowGap);
			return rowGap = value;
		}
	}
	/** Horizontal gap between wrapped columns or grid columns; `childGap` when zero. */
	public var columnGap:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.columnGap);
			return columnGap = value;
		}
	}
	/** How it aligns horizontally in its grid cell, as its parent aligns its children by default. */
	@:nullSafety(Off) public var alignSelfX:LayoutSelfAlignment {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.alignSelfX);
			return alignSelfX = value;
		}
	}

	/** How it aligns vertically in its grid cell, or across a flow, as its parent aligns its children by default. */
	@:nullSafety(Off) public var alignSelfY:LayoutSelfAlignment {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.alignSelfY);
			return alignSelfY = value;
		}
	}

	/** Its grid tracks, which make it a grid container (ADR 0049); null for a flow container. */
	public var grid:Null<GridTemplate> = null {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.grid);
			return grid = value;
		}
	}

	/** Where it goes in a grid container: the next free cell by default. */
	@:nullSafety(Off) public var gridItem:GridItem {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.gridItem);
			return gridItem = value;
		}
	}

	/** Its left edge within its parent, when placed. */
	public var positionX:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.positionX);
			return positionX = value;
		}
	}

	/** Its top edge within its parent, when placed. */
	public var positionY:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.positionY);
			return positionY = value;
		}
	}

	/** Its stacking order among siblings. */
	public var zIndex:Int = 0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.zIndex);
			return zIndex = value;
		}
	}

	/** Whether its parent's clip applies to it. */
	public var clipToParent:Bool = true {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.clipToParent);
			return clipToParent = value;
		}
	}
	/** Paint above ordinary content, scoped to the nearest enclosing overlay. Requires Absolute positioning. */
	public var overlay:Bool = false {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.overlay);
			return overlay = value;
		}
	}

	/** Space between its edges and its children. */
	@:nullSafety(Off) public var padding:Insets {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.padding);
			return padding = value;
		}
	}

	/** Space between consecutive children. */
	public var childGap:Float = 0.0 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.childGap);
			return childGap = value;
		}
	}

	/** Its fill. */
	@:nullSafety(Off) public var background:Color {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.background);
			return background = value;
		}
	}

	/** Its corner radii. */
	@:nullSafety(Off) public var radius:CornerRadii {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.radius);
			return radius = value;
		}
	}

	/** Whether children are clipped at its left and right edges. */
	public var clipHorizontal:Bool = false {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.clipHorizontal);
			return clipHorizontal = value;
		}
	}

	/** Whether children are clipped at its top and bottom edges. */
	public var clipVertical:Bool = false {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.clipVertical);
			return clipVertical = value;
		}
	}

	/** Whether it is drawn and hit tested; hidden, it keeps its place in layout. */
	public var visible:Bool = true {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.visible);
			return visible = value;
		}
	}

	/** A transform applied when compositing; layout is unaffected. */
	@:nullSafety(Off) public var transform:Transform2D {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.transform);
			return transform = value;
		}
	}
	/** Normalized horizontal pivot used after layout resolves the node width. */
	public var transformOriginX:Float = 0.5 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.transformOriginX);
			return transformOriginX = value;
		}
	}
	/** Normalized vertical pivot used after layout resolves the node height. */
	public var transformOriginY:Float = 0.5 {
		get;
		inline set(value) {
			assigned |= std.Diff.bit(\LayoutStyle.transformOriginY);
			return transformOriginY = value;
		}
	}

	/** The fields assigned since the style was made, as Diff bits; a copy keeps them. */
	public private(set) var assigned:Int = 0;

	/** The Diff bits of the fields that describe the box: every field but `assigned`, which records them. */
	public static final valueFields:Int = std.Diff.all<LayoutStyle>() & ~std.Diff.bit(\LayoutStyle.assigned);

	/** LayoutAxis, Insets, Color and Transform2D are immutable, so every style can start from the same default values. */
	static final DefaultAxis:LayoutAxis = LayoutAxis.fit();

	static final DefaultPadding:Insets = Insets(0.0, 0.0, 0.0, 0.0);

	static final DefaultGridItem:GridItem = GridItem();

	static final DefaultRadius:CornerRadii = CornerRadii.all(0.0);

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
		lineDistribution = LayoutDistribution.Start;
		alignSelfX = LayoutSelfAlignment.Inherit;
		alignSelfY = LayoutSelfAlignment.Inherit;
		gridItem = DefaultGridItem;
		padding = DefaultPadding;
		background = DefaultBackground;
		radius = DefaultRadius;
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
			std.Diff.assign(result, overrides, overrides.assigned);
		return result;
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
