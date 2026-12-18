package haxeon.ui.widgets.collections;

import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.LinearLayout;
import haxeon.ui.widgets.layout.Spacer;

/** The rows a virtual window shows for the offset now, and the space before and after them. Its owner fills it. */
internal class VirtualRange {
	/** The first row shown. */
	public var first:Int = 0;

	/** The row after the last one shown. */
	public var last:Int = 0;

	/** The extent of the rows before `first`. */
	public var before:Float = 0.0;

	/** The extent of the rows from `last` on. */
	public var after:Float = 0.0;

	/** The content's box, as large as every row: the window shows a part of it. */
	public var contentStyle:LayoutStyle = new LayoutStyle();

	/** Set when a row kept under its key may show something else, such as a new extent: the window describes every row. */
	public var rowsChanged:Bool = false;

	public function new() {}
}

/** A collection a virtual window shows: it chooses the rows for the offset, and describes each. */
internal interface VirtualRows {
	/**
	 * Fills `range` with the rows for the offset now. The window runs again when what this reads changes, the offset
	 * among it.
	 */
	function measureRows(context:BuildContext, range:VirtualRange):Void;

	/** The key of the row at `index`: unique in the window, and the same while the row shows the same item. */
	function rowKey(index:Int):String;

	/** The row at `index`, built when it enters the window under `scopeKey`, the window's scope key for it. */
	function rowView(index:Int, scopeKey:String):View;

	/** The row with the same key, kept from the last run, is now at `index`. */
	function keepRow(context:BuildContext, index:Int, node:RenderNode):Void {}
}

/**
 * The part of a virtual collection that reads the offset: a column of the rows in view, with spacers for the rest. A
 * scroll runs it alone; while its collection's generation is the same, it moves the rows it has, builds only the rows
 * that enter and lets go of those that leave.
 */
internal class VirtualWindow implements Stateful<VirtualWindowState> {
	/** The kind of component it is, "virtual-window". */
	public static final Kind = new StyleType("virtual-window");

	static final ContentKey = new Key("virtual-content");
	static final BeforeKey = new Key("before");
	static final AfterKey = new Key("after");

	final rows:VirtualRows;
	final generation:Int;

	/** A window over `rows`; a new `generation` describes rows that may differ, so the window builds them all. */
	public function new(rows:VirtualRows, generation:Int) {
		this.rows = rows;
		this.generation = generation;
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is VirtualWindow)) return false;
		var other:VirtualWindow = cast previous;
		return other.rows == rows && other.generation == generation;
	}

	public function createState(context:BuildContext):VirtualWindowState
		return new VirtualWindowState();

	public function body(context:BuildContext, state:VirtualWindowState):ViewRoot {
		var range = state.range;
		range.rowsChanged = false;
		rows.measureRows(context, range);
		var keys = state.nextKeys;
		keys.truncate(0);
		state.seen.clear();
		for (index in range.first...range.last) {
			// Prefixed, so a row's key never meets the spacers'.
			var key = "item:" + rows.rowKey(index);
			if (state.seen.exists(key)) throw new Exception('A virtual collection has two rows with the key $key');
			state.seen.set(key, true);
			keys.push(key);
		}
		// The column is the scope's root: the state keeps no node, so a released tree is not kept alive by it.
		var owner = context.activeScopeFor(this);
		var column = owner == null ? null : owner.root;
		var root = column != null && !context.bypassRetention && !range.rowsChanged && state.generation == generation
			&& state.styleRevision == context.styleRevision
			&& column.children.length == state.keys.length + 2 ? patch(context, state, column) : buildAll(context,
			state);
		state.nextKeys = state.keys;
		state.keys = keys;
		state.before = range.before;
		state.after = range.after;
		state.generation = generation;
		state.styleRevision = context.styleRevision;
		return root;
	}

	function buildAll(context:BuildContext, state:VirtualWindowState):RenderNode {
		var range = state.range;
		var views:Array<KeyedView> = [new KeyedView("before", spacer(range.before))];
		for (offset in 0...state.nextKeys.length) {
			var key = state.nextKeys[offset];
			views.push(new KeyedView(key, rows.rowView(range.first + offset, key)));
		}
		views.push(new KeyedView("after", spacer(range.after)));
		var style = range.contentStyle;
		style.direction = LayoutDirection.TopToBottom;
		// The column sits at the slot `patch` keeps it in, so a fresh build and a patched one name the same nodes.
		return LinearLayout.build(context, ContentKey, Column.Kind, null, style, views);
	}

	/** Moves the rows the window keeps, builds those that enter and detaches those that left, in the column as it is. */
	function patch(context:BuildContext, state:VirtualWindowState, column:RenderNode):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(ContentKey);
		defer context.scope = previousScope;
		// The window's reserved root is the column it keeps; rows that enter claim their own IDs.
		_ = context.rootId("column");
		var previousStyle = context.styleParent;
		context.styleParent = column.computedStyle;
		defer context.styleParent = previousStyle;
		var range = state.range;
		if (column.style.height != range.contentStyle.height || column.style.width != range.contentStyle.width) {
			var style = column.style;
			style.width = range.contentStyle.width;
			style.height = range.contentStyle.height;
			column.style = style;
			context.touch(column);
		}
		if (range.before != state.before) resize(context, column.children[0], range.before);
		if (range.after != state.after) resize(context, column.children[column.children.length - 1], range.after);
		var kept = state.kept;
		kept.clear();
		var previous = state.previousRows;
		previous.truncate(0);
		for (offset in 0...state.keys.length) previous.push(column.children[offset + 1]);
		// Detach the rows that left first, so the ones kept keep their order.
		for (offset in 0...previous.length) {
			var key = state.keys[offset];
			if (state.seen.exists(key)) kept.set(key, previous[offset]);
			else previous[offset].detach();
		}
		previous.truncate(0);
		var keys = state.nextKeys;
		for (offset in 0...keys.length) {
			var index = range.first + offset;
			var node = kept.get(keys[offset]);
			if (node != null) rows.keepRow(context, index, node);
			else node = @:privateAccess context.buildKeyed(new Key(keys[offset]),
				rows.rowView(index, keys[offset])).node();
			var at = offset + 1;
			if (column.children[at] == node) continue;
			if (node.parent == column) node.detach();
			column.insertChild(at, node);
		}
		kept.clear();
		return column;
	}

	static function spacer(extent:Float):Spacer
		return new Spacer(LayoutAxis.grow(), LayoutAxis.fixed(extent));

	static function resize(context:BuildContext, spacer:RenderNode, extent:Float):Void {
		var style = spacer.style;
		style.height = LayoutAxis.fixed(extent);
		spacer.style = style;
		context.touch(spacer);
	}
}

/** What a window keeps between its runs, to patch its column. */
internal class VirtualWindowState {
	public final range:VirtualRange = new VirtualRange();
	/** The keys of the rows in the column, in order. */
	public var keys:Array<String> = [];
	/** The keys of the rows this run shows; swapped with `keys` once it is done. */
	public var nextKeys:Array<String> = [];
	public final seen:Map<String, Bool> = new Map();
	/** Scratch: the rows a patch keeps, by key; empty between runs. */
	public final kept:Map<String, RenderNode> = new Map();
	/** Scratch: the column's rows as the last run left them. */
	public final previousRows:Array<RenderNode> = [];
	public var before:Float = 0.0;
	public var after:Float = 0.0;
	public var generation:Int = -1;
	public var styleRevision:Int = -1;

	public function new() {}
}
