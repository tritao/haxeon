package haxeon.ui.widgets.layout;

import haxeon.ui.GridTemplate;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;

/**
 * Children in a grid of columns and rows (ADR 0049): fixed tracks, tracks as large as their largest item, and tracks
 * sharing what is left. A child goes in the next free cell unless its style's `gridItem` places it, or a `GridCell`
 * around it does; it aligns in its cell by its own `alignSelfX` and `alignSelfY`, else by the grid's child alignment.
 */
struct Grid implements View implements Equatable {
	/** The style type of its node, "grid". */
	public static final Kind = StyleType("grid");

	static final SlotKey = Key("grid");
	static final EmptyChildren:Array<Keyed> = [];
	static final NoClasses:Array<StyleClass> = [];

	final children:Array<Keyed>;
	final styleId:Null<String>;
	final classes:Array<StyleClass>;

	/** The grid's box: its tracks, gaps, padding and the alignment its children take in their cells. */
	public final style:LayoutStyle;

	/**
	 * A grid of `children` in the tracks of `template`, each child keyed so its state survives reordering; `styleId`
	 * and `classes` are what style rules select it by. The grid keeps `children` as its own, as `Row` does.
	 */
	public function new(children:Array<Keyed>, template:GridTemplate, ?style:LayoutStyle, ?styleId:String,
			?classes:Array<StyleClass>) {
		this.styleId = styleId;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		this.children = children ?? EmptyChildren;
		this.style = style ?? LayoutStyle();
		this.style.grid = template;
	}

	public function build(context:BuildContext):ViewRoot
		return LinearLayout.build(context, SlotKey, Kind, styleId, style, children, null, classes);
}
