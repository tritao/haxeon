package haxeon.ui.widgets.collections;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Dependencies;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import std.reactive.Signal;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.NodeId;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

/**
 * Model-backed virtual tree with lazy visible-branch indexing. Its selection and expansion live in a `TreeController`:
 * the caller's, which outlives the tree's mount, or else the tree's own, which lives as long as its mount.
 */
struct TreeView implements Stateful<TreeViewState> implements Equatable {
	static final SlotKey = new haxeon.ui.core.Key("tree-view");

	/** The kind of component it is, "tree-view". */
	public static final Kind = new StyleType("tree-view");

	/**
	 * Identifies the tree among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */

	/** Where the hierarchy comes from: its roots, children, expansion defaults and item views. */
	public final model:TreeViewModel;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/**
	 * The caller's scroll position, to read or move it. Without one the tree keeps its own, which lives as long as its
	 * mount.
	 */
	public final controller:Null<ScrollController>;

	/**
	 * The caller's selection and expansion, and its way to change them or scroll to an item. Without one the tree keeps
	 * its own, which lives as long as its mount.
	 */
	public final treeController:Null<TreeController>;

	/**
	 * The item the caller selects, or null for none. The tree takes it when the caller gives a different one; the
	 * user's selection lasts until then.
	 */
	public final selectedKey:Null<String>;

	/**
	 * The item the caller selects, after its ancestors, root first, in place of `selectedKey`: when the caller gives a
	 * different path the tree expands the ancestors, selects the item and scrolls it into view, as an editor's tree follows
	 * a selection made elsewhere. The user's selection lasts until then.
	 */
	public final selectedPath:Null<Array<String>>;

	/** The items expanded when the tree's controller starts, besides those the model expands. */
	public final expandedKeys:Null<Array<String>>;

	/** Called with the newly selected key when the user selects an item. */
	public final onSelectionChanged:Null<String->Void>;
	/**
	 * Synchronizes external state once the selection and expansion have loaded: called with the tree's controller once
	 * per mount, after the first build that gives it, as `BuildContext.afterBuild` runs.
	 */
	public final onStateReady:Null<TreeController->Void>;

	/**
	 * Called with a leaf's key when the user activates it, by Enter or a double click, and `onActivate` did not take
	 * the activation. Activating a branch expands or collapses it instead.
	 */
	public final onItemActivated:Null<String->Void>;
	/**
	 * Offered every activation first, on any row, with its event (for modifiers or the pointer position). Return true
	 * to take it over; otherwise a branch expands or collapses and a leaf goes to `onItemActivated`.
	 */
	public final onActivate:Null<(String, UiEvent) -> Bool>;
	/**
	 * Called on each plain primary click with the row's key and the click count (2 for a double click), after the row
	 * is selected and before any activation. Shift, Control and Super clicks in a `multiSelect` tree are not reported.
	 */
	public final onItemClicked:Null<String->Int->Void>;
	/** Optional non-blocking hint used to draw expand controls without loading children. */
	public final hasChildrenHint:Null<String->Bool>;
	/** Toggle branches on every primary row click; otherwise toggle only on double-click. */
	public final expandOnSingleClick:Bool;

	/** Called with an item's key and the event when the user asks for its context menu. */
	public final onItemContextMenu:Null<String->UiEvent->Void>;

	/** Called with the selected item's key when the user presses F2. */
	public final onItemRename:Null<String->Void>;
	/** Optional intra-tree drag/drop policy. Drops use stable model keys. */
	public final canDragItem:Null<String->Bool>;

	/**
	 * Whether the dragged item (the first key) may be dropped on the target (the second); without it, no drop is
	 * accepted.
	 */
	public final canDropItem:Null<(String, String) -> Bool>;

	/** Called with the dragged item's key and the target's when the user drops one on the other. */
	public final onItemDrop:Null<(String, String) -> Void>;
	/** Optional row builder receiving the current expansion state. */
	public final itemBuilder:Null<(String, Bool) -> View>;
	/**
	 * Offered each expand or collapse of a branch with its key, the requested state, and whether it came from
	 * `toggleExpanded` (a click, Enter or the disclosure arrow) rather than `setExpanded` (the arrow keys, or code).
	 * Return false to defer it; the tree then stays as it is and `onExpandedChanged` is not called.
	 */
	public final onExpansionRequested:Null<(String, Bool, Bool) -> Bool>;
	/**
	 * Called first by every `collapseAll`, even one with nothing to collapse, so an owner can cancel expansions it
	 * deferred through `onExpansionRequested`.
	 */
	public final onCollapseAll:Null<Void->Void>;

	/** Called with an item's key and whether it is now expanded, when the user expands or collapses it. */
	public final onExpandedChanged:Null<String->Bool->Void>;
	/** Horizontal indentation between tree hierarchy levels. */
	public final indentWidth:Float;
	/** Draw vertical indentation guides through all rows inside expanded branches. */
	public final verticalGuidesOnly:Bool;
	/** Reveal indentation guides while the tree is hovered or any descendant has focus. */
	public final guidesOnInteraction:Bool;
	/** Align leaf content in the disclosure column instead of reserving arrow space. */
	public final compactLeafIndent:Bool;
	/** Shift-click selects a range and Control/Super-click toggles rows; plain clicks select one row. */
	public final multiSelect:Bool;
	internal final fallbackViewportHeight:Float;

	/**
	 * A tree of `model`'s items, `viewportHeight` pixels tall unless `viewportStyle` says otherwise, with
	 * `selectedKey` selected and `expandedKeys` expanded. The later inputs are given by name
	 * (`new TreeView(model, onItemClicked: open, multiSelect: true)`); none changes after.
	 */
	public function new(model:TreeViewModel,
			?viewportStyle:LayoutStyle,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?selectedKey:String,
			?expandedKeys:Array<String>,
			?onSelectionChanged:String->Void,
			?onItemActivated:String->Void,
			?onExpandedChanged:String->Bool->Void,
			?virtualization:VirtualizationPolicy,
			?onStateReady:TreeController->Void,
			?onActivate:(String, UiEvent) -> Bool,
			?onItemClicked:String->Int->Void,
			?hasChildrenHint:String->Bool,
			expandOnSingleClick:Bool = false,
			?onItemContextMenu:String->UiEvent->Void,
			?onItemRename:String->Void,
			?canDragItem:String->Bool,
			?canDropItem:(String, String) -> Bool,
			?onItemDrop:(String, String) -> Void,
			?itemBuilder:(String, Bool) -> View,
			?onExpansionRequested:(String, Bool, Bool) -> Bool,
			?onCollapseAll:Void->Void,
			indentWidth:Float = 16.0,
			verticalGuidesOnly:Bool = false,
			guidesOnInteraction:Bool = false,
			compactLeafIndent:Bool = false,
			multiSelect:Bool = false,
			?treeController:TreeController,
			?selectedPath:Array<String>) {
		if (model == null || viewportHeight <= 0.0 || !finite(viewportHeight)
			|| (selectedKey != null
			&& selectedKey.isEmpty()))
			throw new Exception("TreeView requires a model and a valid viewport height");
		if (selectedPath != null && (selectedKey != null || selectedPath.length == 0))
			throw new Exception("TreeView takes a non-empty selectedPath in place of selectedKey");
		if (selectedPath != null) for (pathKey in selectedPath) if (pathKey == null || pathKey.isEmpty())
			throw new Exception("TreeView selected path keys must be non-empty");
		this.selectedPath = selectedPath == null ? null : selectedPath.copy();
		this.model = model;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller;
		this.treeController = treeController;
		this.fallbackViewportHeight = viewportHeight;
		this.selectedKey = selectedKey;
		this.onSelectionChanged = onSelectionChanged;
		this.onItemActivated = onItemActivated;
		this.onExpandedChanged = onExpandedChanged;
		this.onStateReady = onStateReady;
		this.onActivate = onActivate;
		this.onItemClicked = onItemClicked;
		this.hasChildrenHint = hasChildrenHint;
		this.expandOnSingleClick = expandOnSingleClick;
		this.onItemContextMenu = onItemContextMenu;
		this.onItemRename = onItemRename;
		this.canDragItem = canDragItem;
		this.canDropItem = canDropItem;
		this.onItemDrop = onItemDrop;
		this.itemBuilder = itemBuilder;
		this.onExpansionRequested = onExpansionRequested;
		this.onCollapseAll = onCollapseAll;
		this.indentWidth = indentWidth;
		this.verticalGuidesOnly = verticalGuidesOnly;
		this.guidesOnInteraction = guidesOnInteraction;
		this.compactLeafIndent = compactLeafIndent;
		this.multiSelect = multiSelect;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		if (expandedKeys != null) for (expandedKey in expandedKeys) if (expandedKey == null || expandedKey.isEmpty())
			throw new Exception("TreeView expanded keys must be non-empty");
		this.expandedKeys = expandedKeys == null ? null : expandedKeys.copy();
	}


	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same TreeView. */
	public function equals(other:TreeView):Bool {
		return model == other.model && controller == other.controller
			&& treeController == other.treeController && selectedKey == other.selectedKey
			&& sameKeys(selectedPath, other.selectedPath)
			&& sameKeys(expandedKeys, other.expandedKeys) && onSelectionChanged == other.onSelectionChanged
			&& onStateReady == other.onStateReady && onItemActivated == other.onItemActivated
			&& onActivate == other.onActivate && onItemClicked == other.onItemClicked
			&& hasChildrenHint == other.hasChildrenHint && expandOnSingleClick == other.expandOnSingleClick
			&& onItemContextMenu == other.onItemContextMenu && onItemRename == other.onItemRename
			&& canDragItem == other.canDragItem && canDropItem == other.canDropItem && onItemDrop == other.onItemDrop
			&& itemBuilder == other.itemBuilder && onExpansionRequested == other.onExpansionRequested
			&& onCollapseAll == other.onCollapseAll && onExpandedChanged == other.onExpandedChanged
			&& indentWidth == other.indentWidth && verticalGuidesOnly == other.verticalGuidesOnly
			&& guidesOnInteraction == other.guidesOnInteraction && compactLeafIndent == other.compactLeafIndent
			&& multiSelect == other.multiSelect && virtualization == other.virtualization
			&& fallbackViewportHeight == other.fallbackViewportHeight
			&& std.Diff.mask(viewportStyle, other.viewportStyle) == 0;
	}

	internal static function sameKeys(a:Null<Array<String>>, b:Null<Array<String>>):Bool {
		if (a == null || b == null) return a == b;
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (a[index] != b[index]) return false;
		return true;
	}

	public function createState(context:BuildContext):TreeViewState
		return new TreeViewState(context);

	public function body(context:BuildContext, state:TreeViewState):ViewRoot {
		var scroll = this.controller ?? state.scroll;
		scroll.seedViewport(0.0, viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		var tree = state.attach(this, scroll, context);
		var guideVisibility = state.guides;
		var treeId = context.rootId("tree");
		// Hover and focus matter only to guides shown on interaction; reading them otherwise would make the whole tree
		// depend on them.
		var activeGuides = guidesOnInteraction
			&& ((context.interactionStates.get(treeId)).contains(StyleState.Hovered)
			|| guideVisibility.hasFocus(context));
		guideVisibility.configure(!guidesOnInteraction || activeGuides,
			!guidesOnInteraction || context.environment.reducedMotion, guidesOnInteraction ? 0.65 : 1.0);
		tree.prepare(context, selectedKey, selectedPath, expandedKeys);
		// A path given anew reveals its item once the build has made its row: the scroll is not written during the build.
		if (tree.revealing())
			context.afterBuild(() -> if (tree.revealGiven()) context.requestBuildFeedbackBeforeLayout());
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var viewport = new ScrollView(new VirtualWindow(new TreeRows(tree), tree.generation), viewportStyle,
			ScrollAxis.Vertical, scroll);
		var root = context.createNode(treeId, LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Tree,
			actions: AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward, setSize: tree.visibleCount,
			orientation: AccessibilityOrientation.Vertical);
		root.semantics = semantics;
		root.add(context.buildKeyed(new Key("scroll-view"), viewport));
		if (canDragItem != null && canDropItem != null && onItemDrop != null) state.drag.attach(root, tree, context);
		else state.drag.clear();
		root.states = context.interactionStates.peek(root.id);
		guideVisibility.root = root;
		// The selection and expansion have loaded; a synchronization callback may change them, so it runs after the build.
		var ready = onStateReady;
		if (ready != null && !state.readyCalled) context.afterBuild(() -> {
			if (state.readyCalled) return;
			state.readyCalled = true;
			var callback = ready;
			if (callback != null && tree.syncedBy(callback)) context.requestBuildFeedbackBeforeLayout();
		});
		return root;
	}

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/**
 * The state of one mounted `TreeView` (ADR 0044): its own scroll position and controller, used when the caller gives
 * none, and what lives only while it is mounted: the guides' fade, the drag gesture and the click sequence.
 */
class TreeViewState implements Disposable {
	internal final scroll:ScrollController = new ScrollController();
	internal final guides:TreeGuideVisibility;
	internal final drag:TreeItemDrag = new TreeItemDrag();
	internal final clicks:PointerClickSequence = new PointerClickSequence();
	/** Whether `onStateReady` ran for this mount. */
	internal var readyCalled:Bool = false;
	/** What the rows of the current build use: set by the build, read when the window describes a row. */
	internal var context:Null<BuildContext> = null;
	var own:Null<TreeController> = null;
	var attached:Null<TreeController> = null;

	internal function new(context:BuildContext) guides = new TreeGuideVisibility(context);

	/** Attaches the tree's controller, the caller's or its own, to `view` and `scroll`. */
	internal function attach(view:TreeView, scroll:ScrollController, context:BuildContext):TreeController {
		this.context = context;
		var tree = view.treeController;
		if (tree == null) {
			tree = own;
			if (tree == null) {
				tree = new TreeController();
				own = tree;
			}
		}
		var previous = attached;
		if (previous != null && previous != tree) previous.detach(this);
		attached = tree;
		tree.attach(this, view, scroll, context);
		return tree;
	}

	public function dispose():Void {
		var tree = attached;
		if (tree != null) tree.detach(this);
		attached = null;
		context = null;
		guides.dispose();
		drag.dispose();
	}
}

/**
 * The selection and expansion of a `TreeView`, and the way to change them or scroll to an item. A caller that gives
 * one keeps it: the selection and expansion outlive the tree's mount, and a tree mounted again with it shows them. It
 * serves one mounted tree at a time; what reads the tree's items (`select`, `setExpanded`, `scrollTo` and the rest)
 * needs that tree mounted.
 */
class TreeController {
	/** The selected item's key, the focused row of a multi-selection, or null for none. */
	public var selectedKey(get, never):Null<String>;

	/** Changes when the user or the caller changes the selection or expansion, outside a build: the body reads it. */
	final revision:Signal<Int> = new Signal(0);
	var selected:Null<String> = null;
	/** The selection the tree's caller last gave, which only a different one replaces. */
	var given:Null<String> = null;
	var givenPath:Null<Array<String>> = null;
	var pendingReveal:Null<String> = null;
	var givenSeen:Bool = false;
	/** Whether the caller's expanded keys were taken, once, when the controller started. */
	var seeded:Bool = false;
	var mount:Null<TreeViewState> = null;
	var attachedContext:Null<BuildContext> = null;
	var attachedFrame:Int = -1;
	var described:Null<TreeView> = null;
	var scrolled:Null<ScrollController> = null;
	/** Rows selected besides `selected`, which stays the focused row of a multi-selection. */
	final extraSelected:Map<String, Bool> = new Map();
	var selectionAnchor:Null<String> = null;
	final expandedKeys:Map<String, Bool> = new Map();
	/** Counts expansion changes: the branch index is built again for a count it was not built for. */
	var expansionRevision:Int = 0;
	var cachedExpansionRevision:Int = -1;
	final modelDependencies:Dependencies = new Dependencies();
	var rootKeys:Array<String> = [];
	var rootOffsets:Array<Int> = [0];
	internal var visibleCount:Int = 0;
	var cachedEstimatedExtent:Float = 0.0;
	var rootInitialExpansion:Map<String, Bool> = new Map();
	var expandedBranches:Map<String, TreeBranch> = new Map();
	var branchByKey:Map<String, TreeBranch> = new Map();
	var cachedUniform:Bool = false;
	var extentIndex:Null<VirtualExtentIndex> = null;
	var itemIds:Map<String, NodeId> = new Map();
	/** Counts the tree's builds: a window over an earlier one describes its rows again. */
	internal var generation:Int = 0;
	/** The window the rows were last built for. */
	var shownFirst:Int = 0;
	var shownLast:Int = 0;
	/** Whether this run measured a new extent for a row the last window showed. */
	var shownRowMeasured:Bool = false;
	/** Row to focus when it is next built; a rebuild of the whole tree (its owner was re-keyed) would drop focus otherwise. */
	var pendingFocusKey:Null<String> = null;
	var pendingFocusUntil:Float = 0.0;

	/** A controller with nothing selected or expanded, for one tree to attach. */
	public function new() {}

	function get_selectedKey():Null<String> {
		revision.value;
		return selected;
	}

	var view(get, never):TreeView;

	function get_view():TreeView {
		var result = described;
		if (result == null) throw new Exception("The TreeController's tree is not mounted");
		return result;
	}

	var scroll(get, never):ScrollController;

	function get_scroll():ScrollController {
		var result = scrolled;
		if (result == null) throw new Exception("The TreeController's tree is not mounted");
		return result;
	}

	function requiredMount():TreeViewState {
		var result = mount;
		if (result == null) throw new Exception("The TreeController's tree is not mounted");
		return result;
	}

	/** Tells the tree's body, outside a build, that the selection or expansion changed. */
	function changed():Void revision.value++;

	internal function attach(mount:TreeViewState, view:TreeView, scroll:ScrollController, context:BuildContext):Void {
		// Another mount that attached in this frame shows the tree too. One from an earlier frame is a tree that moved:
		// it mounts in its new place before its old mount is released, and the new mount takes the controller over.
		var current = this.mount;
		var frame = context.frameSerial;
		if (current != null && current != mount && attachedContext == context && attachedFrame == frame)
			throw new Exception("A TreeController serves one mounted tree at a time");
		var previous = described;
		if (previous != null && previous.model != view.model) {
			// Another model's items: the branch index is built again for it.
			extentIndex = null;
			itemIds = new Map();
		}
		this.mount = mount;
		attachedContext = context;
		attachedFrame = frame;
		described = view;
		scrolled = scroll;
	}

	internal function detach(mount:TreeViewState):Void {
		if (this.mount != mount) return;
		this.mount = null;
		attachedContext = null;
		attachedFrame = -1;
		described = null;
		scrolled = null;
		itemIds = new Map();
	}

	/**
	 * Brings the controller up to the build: takes the caller's selection where it differs from the last one given and
	 * its expanded keys once, then indexes the branches the expansion shows.
	 */
	internal function prepare(context:BuildContext, givenKey:Null<String>, path:Null<Array<String>>,
			givenExpanded:Null<Array<String>>):Void {
		revision.value;
		if (!seeded) {
			seeded = true;
			if (givenExpanded != null) {
				for (key in givenExpanded) expandedKeys.set(key, true);
				expansionRevision++;
			}
		}
		if (path != null) {
			givenKey = path[path.length - 1];
			if (!givenSeen || !TreeView.sameKeys(path, givenPath)) {
				givenPath = path;
				// The ancestors open as the model's own expansion does, without a request or notification: they are given.
				for (index in 0...path.length - 1) expandedKeys.set(path[index], true);
				if (path.length > 1) expansionRevision++;
				pendingReveal = givenKey;
				givenSeen = false;
			}
		} else
			givenPath = null;
		if (!givenSeen || givenKey != given) {
			givenSeen = true;
			given = givenKey;
			if (givenKey != selected || hasExtraSelection()) {
				extraSelected.clear();
				selectionAnchor = givenKey;
				selected = givenKey;
			}
		}
		ensureTreeMetrics(context);
		if (selected != null && !branchByKey.exists(selected)) selected = null;
		for (hidden in [for (extra in extraSelected.keys()) if (!branchByKey.exists(extra)) extra])
			extraSelected.remove(hidden);
		itemIds = new Map();
		requiredMount().drag.rows.clear();
		generation++;
	}

	/** Whether a given path's item waits to be scrolled into view (`revealGiven`). */
	internal function revealing():Bool
		return pendingReveal != null;

	/** Scrolls the given path's item into view when it has a row, reporting whether it asked the scroll to move. */
	internal function revealGiven():Bool {
		var key = pendingReveal;
		pendingReveal = null;
		if (key == null || indexOfKey(key) == null) return false;
		scrollIntoView(key);
		return true;
	}

	/** Runs `ready` on this controller; returns whether it moved the selection, expansion or offset. */
	internal function syncedBy(ready:TreeController->Void):Bool {
		var scroll = this.scroll;
		var selectedBefore = selected, expansionBefore = expansionRevision, offsetBefore = scroll.offsetY;
		ready(this);
		return selected != selectedBefore || expansionRevision != expansionBefore || scroll.offsetY != offsetBefore
			|| scroll.revealPending;
	}

	/** The scroll position of the mounted tree. */
	internal function scrollController():ScrollController return scroll;

	/** The mounted tree's description. */
	internal function tree():TreeView return view;

	/** Cancel an in-flight drag when the owning workspace changes. */
	public function cancelDrag():Void {
		var current = mount;
		if (current != null) current.drag.clear();
	}

	/** Selects a visible node. Null clears selection; notify=false synchronizes without a callback. */
	public function select(nextKey:Null<String>, notify:Bool = true):Bool {
		final view = this.view;
		ensureTreeMetrics();
		if (nextKey != null
			&& (nextKey.isEmpty() || !branchByKey.exists(nextKey)))
			throw new Exception("TreeView selection key is not visible");
		if (nextKey == selected && !hasExtraSelection()) return false;
		extraSelected.clear();
		selectionAnchor = nextKey;
		selected = nextKey;
		changed();
		if (notify && nextKey != null && view.onSelectionChanged != null) view.onSelectionChanged(nextKey);
		return true;
	}

	/**
		Gives the row keyboard focus when the tree next builds it. The owner may re-key the tree's whole subtree in the
		same frame (a context switch), which drops focus from the old row nodes; the new ones take it. Null cancels the
		focus a row asked for, as when the user chose another row before it was built.
	**/
	public function focusItem(nodeKey:Null<String>):Void {
		pendingFocusKey = nodeKey;
		pendingFocusUntil = PlatformClock.now() + 2.0;
		changed();
	}

	/** True for the focused row and every row a multi-selection added. */
	public function isSelected(nodeKey:String):Bool return nodeKey == selected || extraSelected.exists(nodeKey);

	/** Selected visible keys in tree order. */
	public function selectedKeys():Array<String> {
		ensureTreeMetrics();
		var keys = [for (key in extraSelected.keys()) if (branchByKey.exists(key)) key];
		if (selected != null && branchByKey.exists(selected)) keys.push(selected);
		var rows:Array<{key:String, index:Int}> = [for (key in keys) {
			key: key, index: cast indexOfKey(key)
		}];
		rows.sort((a, b) -> a.index - b.index);
		return [for (row in rows) row.key];
	}

	/** Selects the visible rows from the anchor to a row; the anchor stays for later ranges. */
	public function extendSelection(nodeKey:String, notify:Bool = true):Bool {
		final view = this.view;
		ensureTreeMetrics();
		var end = indexOfKey(nodeKey);
		if (end == null) throw new Exception("TreeView selection key is not visible");
		var anchor = selectionAnchor != null && branchByKey.exists(selectionAnchor) ? selectionAnchor : selected;
		var start = anchor == null ? null : indexOfKey(anchor);
		if (start == null) return select(nodeKey, notify);
		var first:Int = cast start, last:Int = cast end;
		if (first > last) {
			var swap = first;
			first = last;
			last = swap;
		}
		extraSelected.clear();
		for (index in first...last + 1) extraSelected.set(entryAt(index).key, true);
		extraSelected.remove(nodeKey);
		selectionAnchor = anchor;
		selected = nodeKey;
		changed();
		if (notify && view.onSelectionChanged != null) view.onSelectionChanged(nodeKey);
		return true;
	}

	/** Adds or removes one row, keeping the rest of the selection. */
	public function toggleSelection(nodeKey:String, notify:Bool = true):Bool {
		final view = this.view;
		ensureTreeMetrics();
		if (!branchByKey.exists(nodeKey)) throw new Exception("TreeView selection key is not visible");
		if (nodeKey == selected) {
			selected = null;
			for (key in extraSelected.keys()) {
				selected = key;
				break;
			}
			if (selected != null) extraSelected.remove(selected);
		} else if (extraSelected.exists(nodeKey)) {
			extraSelected.remove(nodeKey);
		} else {
			if (selected != null) extraSelected.set(selected, true);
			selected = nodeKey;
		}
		selectionAnchor = nodeKey;
		changed();
		if (notify && selected != null && view.onSelectionChanged != null) view.onSelectionChanged(selected);
		return true;
	}

	/** Shift extends and Control/Super toggles a multi-selection; returns whether the click was used. */
	function selectWithModifiers(nodeKey:String, modifiers:UiModifier):Bool {
		final view = this.view;
		if (!view.multiSelect) return false;
		if (modifiers.contains(UiModifier.Shift)) {
			extendSelection(nodeKey);
			return true;
		}
		if (modifiers.contains(UiModifier.Control) || modifiers.contains(UiModifier.Super)) {
			toggleSelection(nodeKey);
			return true;
		}
		return false;
	}

	function hasExtraSelection():Bool {
		for (_ in extraSelected.keys()) return true;
		return false;
	}

	/** Expands or collapses a visible node. */
	public function setExpanded(nodeKey:String, expanded:Bool, toggle:Bool = false):Bool {
		final view = this.view;
		ensureTreeMetrics();
		var entry = branchByKey.get(nodeKey);
		if (entry == null) return false;
		ensureEntryDetails(entry);
		if (!entry.hasChildren) return false;
		if (view.onExpansionRequested != null && !view.onExpansionRequested(nodeKey, expanded, toggle)) return true;
		if (entry.expanded == expanded) return false;
		expandedKeys.set(nodeKey, expanded);
		changed();
		if (expanded) expandBranch(entry);
		else collapseBranch(entry);
		expansionRevision++;
		cachedExpansionRevision = expansionRevision;
		updateVisibleMetrics();
		if (selected != null && !branchByKey.exists(selected)) {
			selected = null;
		}
		if (view.onExpandedChanged != null) view.onExpandedChanged(nodeKey, expanded);
		return true;
	}

	/** Collapse known branches in one rebuild; optionally retain one open root level. */
	public function collapseAll(keepRootsExpanded:Bool = false):Bool {
		final view = this.view;
		if (view.onCollapseAll != null) view.onCollapseAll();
		ensureTreeMetrics();
		var collapsed:Map<String, Bool> = [];
		for (key => value in expandedKeys) if (value) collapsed.set(key, true);
		for (branch in branchByKey) if (branch.expanded) collapsed.set(branch.key, true);
		var changed = false;
		var opened:Array<String> = [];
		if (keepRootsExpanded) for (key in rootKeys) {
			collapsed.remove(key);
			if (!expansionFor(key)) {
				opened.push(key);
				changed = true;
			}
			expandedKeys.set(key, true);
		}
		for (key in collapsed.keys()) {
			expandedKeys.set(key, false);
			changed = true;
		}
		if (!changed) return false;
		this.changed();
		expansionRevision++;
		ensureTreeMetrics();
		scroll.jumpTo(scroll.offsetX, 0);
		var notify = view.onExpandedChanged;
		if (notify != null) {
			for (key in collapsed.keys()) notify(key, false);
			for (key in opened) notify(key, true);
		}
		return true;
	}

	/** Expands the item `nodeKey` if collapsed, or collapses it. Returns whether it changed. */
	public function toggleExpanded(nodeKey:String):Bool {
		ensureTreeMetrics();
		var entry = branchByKey.get(nodeKey);
		if (entry == null) return false;
		return setExpanded(nodeKey, !entry.expanded, true);
	}

	/** Whether the item `nodeKey` is expanded. */
	public function isExpanded(nodeKey:String):Bool {
		ensureTreeMetrics();
		var entry = branchByKey.get(nodeKey);
		return entry != null && entry.expanded;
	}

	/** Scrolls a visible node to the top of the viewport. */
	public function scrollTo(nodeKey:String):Bool {
		ensureTreeMetrics();
		var index = indexOfKey(nodeKey);
		if (index == null) throw new Exception("TreeView scroll key is not visible");
		return scroll.jumpTo(scroll.offsetX, extentOffset(cast index));
	}

	/**
	 * Reveals a visible row with the smallest scroll change, leaving an already visible row alone, when layout next
	 * settles the offset: against the viewport and content that layout then has, so a row an expansion just added counts.
	 */
	public function scrollIntoView(nodeKey:String):Void {
		final view = this.view;
		ensureTreeMetrics();
		var index = indexOfKey(nodeKey);
		if (index == null) throw new Exception("TreeView scroll key is not visible");
		var start = extentOffset(cast index);
		scroll.revealRange(true, start, start + (cachedUniform ? cachedEstimatedExtent : view.model.extentAt(nodeKey)));
	}

	function handleNodeKey(context:BuildContext, entry:TreeEntry, event:UiEvent):Void {
		final view = this.view;
		var menu = view.onItemContextMenu;
		if (event.isContextMenuRequest() && menu != null) {
			if (!isSelected(entry.key)) select(entry.key);
			menu(entry.key, event);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		var rename = view.onItemRename;
		if (event.key == UiKey.F2 && rename != null) {
			event.preventDefault();
			rename(entry.key);
			return;
		}
		var nextKey:Null<String> = null;
		switch (event.key) {
			case UiKey.Up:
				nextKey = adjacentKey(entry.key, -1);
			case UiKey.Down:
				nextKey = adjacentKey(entry.key, 1);
			case UiKey.Home:
				nextKey = visibleCount == 0 ? null : entryAt(0).key;
			case UiKey.End:
				nextKey = visibleCount == 0 ? null : entryAt(visibleCount - 1).key;
			case UiKey.PageUp:
				nextKey = adjacentKey(entry.key, -visibleNodeCount());
			case UiKey.PageDown:
				nextKey = adjacentKey(entry.key, visibleNodeCount());
			case UiKey.Left:
				if (entry.hasChildren && entry.expanded) {
					event.preventDefault();
					setExpanded(entry.key, false);
					return;
				}
				// Also cancel a deferred expansion whose branch is still visually closed.
				if (entry.hasChildren) setExpanded(entry.key, false);
				if (entry.parentKey != null) nextKey = entry.parentKey;
			case UiKey.Right:
				if (entry.hasChildren && !entry.expanded) {
					event.preventDefault();
					setExpanded(entry.key, true);
					return;
				}
				if (entry.expanded && entry.hasChildren) nextKey = firstChildKey(entry.key);
			default:
				return;
		}
		if (nextKey == null || nextKey == entry.key) return;
		event.preventDefault();
		if (view.multiSelect && event.modifiers.contains(UiModifier.Shift)) extendSelection(nextKey);
		else select(nextKey);
		scrollTo(nextKey);
		var target = itemIds.get(nextKey);
		if (target != null) {
			pendingFocusKey = null;
			context.requestFocus(target);
		} else {
			focusItem(nextKey);
		}
	}

	function requestActivate(nodeKey:String, event:UiEvent):Bool {
		final view = this.view;
		var handler = view.onActivate;
		return handler != null && handler(nodeKey, event);
	}

	function activateItem(nodeKey:String):Void {
		final view = this.view;
		if (view.onItemActivated != null) view.onItemActivated(nodeKey);
	}

	function adjacentKey(nodeKey:String, delta:Int):Null<String> {
		var current = indexOfKey(nodeKey);
		if (current == null || visibleCount == 0) return null;
		var currentIndex:Int = cast current;
		var next = (visibleCount - 1).min(currentIndex + delta).max(0);
		return entryAt(next).key;
	}

	function firstChildKey(parentKey:String):Null<String> {
		var parent = indexOfKey(parentKey);
		if (parent == null || parent + 1 >= visibleCount) return null;
		var parentIndex:Int = cast parent;
		var child = entryAt(parentIndex + 1);
		return child.parentKey == parentKey ? child.key : null;
	}

	function indexOfKey(nodeKey:String):Null<Int> {
		var branch = branchByKey.get(nodeKey);
		if (branch == null) return null;
		var offset = 0;
		var current = branch;
		while (current.parentBranch != null) {
			var parent:TreeBranch = cast current.parentBranch;
			offset += 1 + parent.childOffsets[current.siblingIndex];
			current = parent;
		}
		if (current.rootIndex < 0 || current.rootIndex >= rootKeys.length) return null;
		return rootOffsets[current.rootIndex] + offset;
	}

	function visibleNodeCount():Int {
		if (extentIndex == null) return 1;
		var window = requiredExtentIndex();
		if (window.count == 0) return 1;
		return (window.viewportExtent / window.extentAt(window.first).max(1.0)).ceil().toInt().max(1);
	}

	function ensureTreeMetrics(?context:BuildContext):Void {
		final view = this.view;
		if (modelDependencies.current() && cachedExpansionRevision == expansionRevision && extentIndex != null) {
			if (context != null) context.retainDependencies(modelDependencies);
			return;
		}
		var dependencyMark = context == null ? -1 : context.dependencyMarker();
		var estimatedExtent = view.model.estimatedExtent();
		if (estimatedExtent <= 0.0
			|| !finite(estimatedExtent)) throw new Exception("TreeView estimated extent must be finite and positive");
		cachedUniform = view.model.extentIsUniform();
		var rootCount = view.model.rootCount();
		if (rootCount < 0) throw new Exception("TreeView root count must be non-negative");
		var roots:Array<String> = [];
		var rootMetadata = view.model.rootRange(0, rootCount);
		if (rootMetadata == null
			|| rootMetadata.length != rootCount)
			throw new Exception("TreeView root range returned an invalid number of entries");
		rootInitialExpansion = new Map();
		for (index in 0...rootCount) {
			var metadata = rootMetadata[index];
			if (metadata == null) throw new Exception('TreeView root $index returned null metadata');
			var rootKey = metadata.key;
			if (rootKey == null || rootKey.isEmpty()) throw new Exception('TreeView root $index has an empty key');
			rootInitialExpansion.set(rootKey, metadata.initiallyExpanded);
			roots.push(rootKey);
		}

		cachedEstimatedExtent = estimatedExtent;
		rootKeys = roots;
		rootOffsets = [0];
		expandedBranches = new Map();
		branchByKey = new Map();
		visibleCount = 0;
		for (rootIndex in 0...roots.length) {
			var rootKey = roots[rootIndex];
			var branch = buildBranch(rootKey, null, 0, [], rootIndex < roots.length - 1, rootIndex, rootIndex, null);
			expandedBranches.set(rootKey, branch);
			visibleCount += branch.visibleCount;
			rootOffsets.push(visibleCount);
		}

		cachedExpansionRevision = expansionRevision;
		extentIndex = new VirtualExtentIndex(visibleCount,
			estimatedExtent,
			view.fallbackViewportHeight,
			scroll.offsetY,
			view.virtualization.leadingOverscan,
			view.virtualization.trailingOverscan);
		if (selected != null && !branchByKey.exists(selected)) {
			selected = null;
		}
		if (context != null && dependencyMark >= 0) context.dependenciesSince(dependencyMark, modelDependencies);
	}

	function buildBranch(nodeKey:String,
			parentKey:Null<String>,
			depth:Int,
			guideContinuation:Array<Bool>,
			hasNextSibling:Bool,
			rootIndex:Int,
			siblingIndex:Int,
			parentBranch:Null<TreeBranch>):TreeBranch {
		if (branchByKey.exists(nodeKey)) throw new Exception('TreeView contains a duplicate visible key $nodeKey');
		var branch = new TreeBranch(nodeKey,
			parentKey,
			depth,
			cachedEstimatedExtent,
			guideContinuation,
			hasNextSibling,
			parentBranch,
			rootIndex,
			siblingIndex);
		branchByKey.set(nodeKey, branch);
		if (expansionFor(nodeKey)) populateExpandedBranch(branch);
		return branch;
	}

	function populateExpandedBranch(branch:TreeBranch):Void {
		final view = this.view;
		var childCount = view.model.childCount(branch.key);
		if (childCount < 0) throw new Exception('TreeView child count for ${branch.key} must be non-negative');
		branch.detailsKnown = true;
		branch.hasChildren = childCount > 0 || (view.hasChildrenHint != null && view.hasChildrenHint(branch.key));
		if (!branch.hasChildren) {
			branch.expanded = false;
			branch.visibleCount = 1;
			return;
		}
		branch.expanded = true;
		branch.children.truncate(0);
		branch.childOffsets.truncate(0);
		branch.childOffsets.push(0);
		branch.visibleCount = 1;
		var childGuides = childCount > 0
			? branch.guideContinuation.concat([view.verticalGuidesOnly || branch.hasNextSibling])
			: branch.guideContinuation;
		for (childIndex in 0...childCount) {
			var childKey = view.model.childKeyAt(branch.key, childIndex);
			if (childKey == null
				|| childKey.isEmpty()) throw new Exception('TreeView child ${branch.key}:$childIndex has an empty key');
			var child = buildBranch(childKey,
				branch.key,
				branch.depth + 1,
				childGuides,
				childIndex < childCount - 1,
				branch.rootIndex,
				childIndex,
				branch);
			branch.children.push(child);
			branch.visibleCount += child.visibleCount;
			branch.childOffsets.push(branch.visibleCount - 1);
		}
	}

	function expandBranch(branch:TreeBranch):Void {
		populateExpandedBranch(branch);
		updateAncestorVisibleCounts(branch.parentBranch);
	}

	function collapseBranch(branch:TreeBranch):Void {
		for (child in branch.children) removeBranch(child);
		branch.children.truncate(0);
		branch.childOffsets.truncate(0);
		branch.expanded = false;
		branch.visibleCount = 1;
		updateAncestorVisibleCounts(branch.parentBranch);
	}

	function removeBranch(branch:TreeBranch):Void {
		for (child in branch.children) removeBranch(child);
		branchByKey.remove(branch.key);
	}

	function updateAncestorVisibleCounts(branch:Null<TreeBranch>):Void {
		var current = branch;
		while (current != null) {
			var count = 1;
			if (current.expanded) {
				var offsets = current.childOffsets;
				offsets.truncate(0);
				offsets.push(0);
				for (child in current.children) {
					count += child.visibleCount;
					offsets.push(count - 1);
				}
			}
			current.visibleCount = count;
			current = current.parentBranch;
		}
	}

	function updateVisibleMetrics():Void {
		final view = this.view;
		visibleCount = 0;
		rootOffsets = [0];
		for (rootKey in rootKeys) {
			var branch = expandedBranches.get(rootKey);
			if (branch != null) visibleCount += branch.visibleCount;
			rootOffsets.push(visibleCount);
		}
		var viewportHeight = scroll.viewportHeight > 0.0 ? scroll.viewportHeight : view.fallbackViewportHeight;
		extentIndex = new VirtualExtentIndex(visibleCount,
			cachedEstimatedExtent,
			viewportHeight,
			scroll.offsetY,
			view.virtualization.leadingOverscan,
			view.virtualization.trailingOverscan);
	}

	internal function entryAt(index:Int):TreeEntry {
		if (index < 0 || index >= visibleCount) throw new Exception("TreeView visible index is out of range");
		var low = 0;
		var high = rootKeys.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (rootOffsets[middle + 1] <= index) low = middle + 1;
			else high = middle;
		}
		var rootIndex = low;
		var rootKey = rootKeys[rootIndex];
		var rootBranch = expandedBranches.get(rootKey);
		if (rootBranch == null) throw new Exception("TreeView visible index is out of range");
		var localIndex = index - rootOffsets[rootIndex];
		return branchEntryAt(rootBranch, localIndex);
	}

	function branchEntryAt(branch:TreeBranch, index:Int):TreeEntry {
		if (index == 0) return branch;
		var remaining = index - 1;
		var children = branch.children;
		var offsets = branch.childOffsets;
		var low = 0;
		var high = children.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (offsets[middle + 1] <= remaining) low = middle + 1;
			else high = middle;
		}
		if (low >= children.length) throw new Exception("TreeView branch index is out of range");
		return branchEntryAt(children[low], remaining - offsets[low]);
	}

	function ensureEntryDetails(entry:TreeEntry):Void {
		final view = this.view;
		if (entry.detailsKnown) return;
		if (view.hasChildrenHint != null) {
			entry.hasChildren = view.hasChildrenHint(entry.key);
			entry.detailsKnown = true;
			return;
		}
		var childCount = view.model.childCount(entry.key);
		if (childCount < 0) throw new Exception('TreeView child count for ${entry.key} must be non-negative');
		entry.hasChildren = childCount > 0;
		entry.detailsKnown = true;
	}

	function measureWindow(first:Int, last:Int):Bool {
		final view = this.view;
		if (extentIndex == null || cachedUniform) return false;
		var indexMetrics = requiredExtentIndex();
		var changed = false;
		for (index in first...last) {
			var entry = entryAt(index);
			ensureEntryDetails(entry);
			var extent = view.model.extentAt(entry.key);
			if (extent <= 0.0
				|| !finite(extent)) throw new Exception('TreeView extent for ${entry.key} must be finite and positive');
			entry.extent = extent;
			if (indexMetrics.setExtent(index, extent)) {
				changed = true;
				if (index >= shownFirst && index < shownLast) shownRowMeasured = true;
			}
		}
		return changed;
	}

	/** The rows the offset and viewport need, with spacers for the rest of the tree. */
	internal function measureRows(context:BuildContext, range:VirtualRange):Void {
		final view = this.view;
		var viewportHeight = scroll.viewportHeight > 0.0 ? scroll.viewportHeight
			: (view.viewportStyle.height.sizing == LayoutSizing.Fixed
			? view.viewportStyle.height.value : view.fallbackViewportHeight);
		// A range revealed since the last frame moves the offset now, so the window is built where it lands.
		scroll.revealBeforeBuild();
		var window = requiredExtentIndex();
		shownRowMeasured = false;
		window.measurePreservingAnchor(viewportHeight, scroll, view.virtualization.leadingOverscan,
			view.virtualization.trailingOverscan, cachedUniform, measureWindow);
		// Follow the offset as the measurement left it: a scroll runs the window again, but keeping the anchor row in
		// place does not.
		scroll.follow();
		shownFirst = window.first;
		shownLast = window.last;
		// Rows that left the window are no longer focus or drop targets; kept rows keep their entries.
		var shown = new Map<String, Bool>();
		for (index in window.first...window.last) shown.set(entryAt(index).key, true);
		for (rowKey in [for (rowKey in itemIds.keys()) rowKey]) if (!shown.exists(rowKey)) {
			itemIds.remove(rowKey);
			requiredMount().drag.rows.remove(rowKey);
		}
		range.first = window.first;
		range.last = window.last;
		range.before = window.count > 0 ? window.startOffset(window.first) : 0.0;
		range.after = window.count > 0 ? window.totalExtent - window.startOffset(window.last) : 0.0;
		range.contentStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(window.totalExtent)};
		// Only a row the last window showed can be described with an old extent; a row entering is built as measured.
		range.rowsChanged = shownRowMeasured;
	}

	internal function rowView(index:Int):View {
		final view = this.view;
		var current = requiredMount(), builtIn = current.context;
		if (builtIn == null) throw new Exception("TreeView rows are built only inside its build");
		// Final, so the row's handlers capture them as they are now.
		final context:BuildContext = builtIn;
		final clicks:PointerClickSequence = current.clicks;
		var entry = entryAt(index);
		ensureEntryDetails(entry);
		var nodeKey = entry.key;
		var item = view.itemBuilder == null ? view.model.buildItem(nodeKey) : view.itemBuilder(nodeKey, entry.expanded);
		if (item == null) throw new Exception('TreeView model returned null for key $nodeKey');
		return new TreeViewRow(nodeKey, item,
			entry, view.indentWidth, view.verticalGuidesOnly, view.compactLeafIndent, isSelected(nodeKey),
			current.guides,
			() -> {
				select(nodeKey);
			}, event -> {
			if (requestActivate(nodeKey, event)) return;
			if (entry.hasChildren) toggleExpanded(nodeKey);
			else activateItem(nodeKey);
		}, () -> {
			toggleExpanded(nodeKey);
		}, event -> {
			// Modified clicks only change the selection; they neither open nor expand.
			if (selectWithModifiers(nodeKey, event.modifiers)) return;
			select(nodeKey);
			var count = clicks.register(nodeKey, event);
			if (view.onItemClicked != null) view.onItemClicked(nodeKey, count);
			if (count == 2 && requestActivate(nodeKey, event)) return;
			if (entry.hasChildren) {
				// Single-click expansion applies to every click, including the
				// second click recognized as part of a double-click sequence.
				if (view.expandOnSingleClick || count == 2) toggleExpanded(nodeKey);
			} else if (count == 2) activateItem(nodeKey);
		}, event -> {
			handleNodeKey(context, entry, event);
		}, node -> {
			itemIds.set(nodeKey, node.id);
			requiredMount().drag.rows.set(nodeKey, node);
			// Asked again on every build for a moment: the tree can be rebuilt more than once before it settles.
			if (pendingFocusKey == nodeKey) {
				if (PlatformClock.now() > pendingFocusUntil
					|| context.interactionStates.get(node.id).contains(StyleState.Focused))
					pendingFocusKey = null;
				else context.requestFocusAfterLayout(node.id, nodeKey);
			}
		}, event -> {
			// A menu on a selected row applies to the whole selection.
			if (!isSelected(nodeKey)) select(nodeKey);
			var handler = view.onItemContextMenu;
			if (handler != null) handler(nodeKey, event);
		});
	}

	function expansionFor(nodeKey:String):Bool {
		final view = this.view;
		if (expandedKeys.exists(nodeKey)) return expandedKeys.get(nodeKey);
		if (rootInitialExpansion.exists(nodeKey)) return rootInitialExpansion.get(nodeKey);
		var expanded = view.model.initiallyExpanded(nodeKey);
		if (expanded) expandedKeys.set(nodeKey, true);
		return expanded;
	}

	function extentOffset(index:Int):Float {
		if (extentIndex == null) return 0.0;
		var window = requiredExtentIndex();
		return window.startOffset(index);
	}

	function requiredExtentIndex():VirtualExtentIndex {
		var result = extentIndex;
		if (result == null) throw new Exception("TreeView extent metrics are not initialized");
		return result;
	}


	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

internal class TreeEntry {
	public final key:String;
	public final parentKey:Null<String>;
	public final depth:Int;
	public var hasChildren:Bool;
	public var expanded:Bool;
	public var extent:Float;
	public var detailsKnown:Bool;
	public final guideContinuation:Array<Bool>;
	public final hasNextSibling:Bool;

	public function new(key:String,
			parentKey:Null<String>,
			depth:Int,
			hasChildren:Bool,
			expanded:Bool,
			extent:Float,
			detailsKnown:Bool = true,
			?guideContinuation:Array<Bool>,
			hasNextSibling:Bool = false) {
		this.key = key;
		this.parentKey = parentKey;
		this.depth = depth;
		this.hasChildren = hasChildren;
		this.expanded = expanded;
		this.extent = extent;
		this.detailsKnown = detailsKnown;
		this.guideContinuation = guideContinuation == null ? [] : guideContinuation;
		this.hasNextSibling = hasNextSibling;
	}
}

internal class TreeBranch extends TreeEntry {
	public final children:Array<TreeBranch>;
	public final childOffsets:Array<Int>;
	public final rootIndex:Int;
	public final siblingIndex:Int;
	public var parentBranch:Null<TreeBranch>;
	public var visibleCount:Int;

	public function new(key:String,
			parentKey:Null<String>,
			depth:Int,
			extent:Float,
			guideContinuation:Array<Bool>,
			hasNextSibling:Bool,
			parentBranch:Null<TreeBranch>,
			rootIndex:Int,
			siblingIndex:Int) {
		super(key, parentKey, depth, false, false, extent, false, guideContinuation, hasNextSibling);
		this.parentBranch = parentBranch;
		this.rootIndex = rootIndex;
		this.siblingIndex = siblingIndex;
		children = [];
		childOffsets = [];
		visibleCount = 1;
	}
}

/** One fade per tree, shared by all virtualized rows and stopped when the tree unmounts. */
internal class TreeGuideVisibility implements Disposable {
	public var root:Null<RenderNode>;
	final animation:haxeon.ui.animation.AnimationController;
	var target:Float = 0.0;
	/** The opacity of guides fully shown. */
	var scale:Float = 1.0;

	public function new(context:BuildContext) {
		animation =
			new haxeon.ui.animation.AnimationController(context.animations);
	}

	public function hasFocus(context:BuildContext):Bool {
		return root != null && focusedWithin(root, context);
	}

	function focusedWithin(node:RenderNode, context:BuildContext):Bool {
		if (context.interactionStates.get(node.id).contains(StyleState.Focused)) return true;
		for (child in node.children) if (focusedWithin(child, context)) return true;
		return false;
	}

	/** Fades the guides in or out from a build, which does not depend on the fade. */
	public function configure(visible:Bool, reducedMotion:Bool, scale:Float):Void {
		this.scale = scale;
		std.reactive.ReactiveRuntime.withoutTracking(() -> fade(visible, reducedMotion));
	}

	function fade(visible:Bool, reducedMotion:Bool):Void {
		var next = visible ? 1.0 : 0.0;
		if (reducedMotion) {
			target = next;
			if (animation.active || animation.value != next) animation.play(next, next, 0.0);
		} else if (target != next) {
			target = next;
			animation.play(animation.value, next, 0.1);
		}
	}

	/** The guides' opacity now; a painter that reads it paints again as it fades. */
	public function opacity():Float return animation.value * scale;
	public function dispose():Void {
		animation.stop();
		root = null;
	}
}

private struct TreeViewRow implements Component implements Equatable {
	/** The kind of component it is, "tree-view-row". */
	public static final Kind = new StyleType("tree-view-row");

	final itemKey:String;
	final child:View;
	final entry:TreeEntry;
	final indentWidth:Float;
	final verticalGuidesOnly:Bool;
	final compactLeafIndent:Bool;
	final selected:Bool;
	final guideFade:TreeGuideVisibility;
	final onSelect:Void->Void;
	final onActivate:UiEvent->Void;
	final onToggle:Void->Void;
	final onClick:UiEvent->Void;
	final onKey:UiEvent->Void;
	final onBuilt:RenderNode->Void;
	final onContextMenu:UiEvent->Void;

	public function new(itemKey:String,
			child:View,
			entry:TreeEntry,
			indentWidth:Float,
			verticalGuidesOnly:Bool,
			compactLeafIndent:Bool,
			selected:Bool,
			guideFade:TreeGuideVisibility,
			@:escaping onSelect:Void->Void,
			@:escaping onActivate:UiEvent->Void,
			@:escaping onToggle:Void->Void,
			@:escaping onClick:UiEvent->Void,
			@:escaping onKey:UiEvent->Void,
			@:escaping onBuilt:RenderNode->Void,
			@:escaping onContextMenu:UiEvent->Void) {
		this.itemKey = itemKey;
		this.child = child;
		this.entry = entry;
		this.indentWidth = indentWidth;
		this.verticalGuidesOnly = verticalGuidesOnly;
		this.compactLeafIndent = compactLeafIndent;
		this.selected = selected;
		this.guideFade = guideFade;
		this.onSelect = onSelect;
		this.onActivate = onActivate;
		this.onToggle = onToggle;
		this.onClick = onClick;
		this.onKey = onKey;
		this.onBuilt = onBuilt;
		this.onContextMenu = onContextMenu;
	}

	/** A row is a component, so what its item reads runs it again alone; a new description always builds it again. */
	public function kind():StyleType
		return Kind;

	/** Never equal: its child and callbacks read the tree's state as it is now. */
	public function equals(other:TreeViewRow):Bool
		return false;

	public function body(context:BuildContext):ViewRoot {
		{
			var id = context.rootId("tree-item");
			var flags = context.interactionStates.peek(id);
			var style = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(entry.extent),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 2.0,
				padding = new Insets(entry.depth * indentWidth, 0.0, 0.0, 0.0)
			};
			// Row width follows the viewport, independent of the custom painter's intrinsic width.
			style.width = LayoutAxis.stretch();
			var node = context.createNode(id, LayoutVisualKind.Custom, style);
			node.states = flags;
			// Hover is read as the row paints, so a hover change repaints it (UiContext) without rebuilding anything.
			var normalHover = context.theme.tokens.surfaceHover;
			var selectedColor = context.theme.tokens.selection;
			node.onPaint((canvas, geometry) -> {
				var hovered = context.interactionStates.read(id, StyleState.Hovered).contains(StyleState.Hovered);
				if (selected
					|| hovered) canvas.fillRectIfPositive(new haxeon.ui.Rect(0.0, 0.0, geometry.width, geometry.height),
					selected ? selectedColor : normalHover);
			});
			node.focusable = true;
			var actions = AccessibilityAction.Activate | AccessibilityAction.Select;
			if (entry.hasChildren) actions |= entry.expanded
				? AccessibilityAction.Collapse : AccessibilityAction.Expand;
			var states = AccessibilityState.Focusable;
			if (selected) states |= AccessibilityState.Selected;
			if (entry.expanded) states |= AccessibilityState.Expanded;
			var branchEntry:Null<TreeBranch> = Std.isOfType(entry, TreeBranch) ? cast entry : null;
			node.semantics = new Semantics(AccessibilityRole.TreeItem, itemKey, states:, actions:,
				positionInSet: branchEntry != null
				? (branchEntry.parentBranch == null ? branchEntry.rootIndex + 1 : branchEntry.siblingIndex + 1)
				: entry.depth + 1, hierarchyLevel: entry.depth + 1);
			// The tree applies click and menu selection itself, so modifiers can extend it.
			node.on(UiEventKind.Click, event -> {
				if (event.button == 0) onClick(event);
			});
			node.on(UiEventKind.Activate, event -> {
				onSelect();
				onActivate(event);
			});
			node.on(UiEventKind.KeyDown, onKey);
			node.on(UiEventKind.KeyRepeat, onKey);
			node.on(UiEventKind.PointerDown, event -> {
				if (event.button == 1) {
					onContextMenu(event);
					event.preventDefault();
					event.stopPropagation();
				}
			});
			// Keep the outermost tree level open; draw guides only within nested branches.
			if (entry.depth > 1) {
				var guides = new LayoutStyle {
					positioning = LayoutPositioning.Absolute,
					width = LayoutAxis.grow(),
					height = LayoutAxis.grow()
				};
				var guideNode = context.createNode(context.rootId("branch-guides"), LayoutVisualKind.Custom, guides);
				guideNode.hitTestSelf = false;
				var depth = entry.depth;
				var continuation = entry.guideContinuation;
				var hasNext = entry.hasNextSibling;
				var border = context.theme.tokens.border;
				guideNode.onPaint((canvas, geometry) -> {
					// Read as it paints, so a fade repaints the guides without building the rows.
					var guideColor = Color.rgba(border.red, border.green, border.blue,
						border.alpha * guideFade.opacity());
					var path = new PathBuilder();
					var hasSegments = false;
					var centerY = geometry.height * 0.5;
					for (level in 2...depth) if (continuation[level]) {
						var x = (level - 1) * indentWidth + indentWidth * 0.5;
						path.moveTo(x, 0.0).lineTo(x, geometry.height);
						hasSegments = true;
					}
					if (verticalGuidesOnly) {
						var x = (depth - 1) * indentWidth + indentWidth * 0.5;
						path.moveTo(x, 0.0).lineTo(x, geometry.height);
						hasSegments = true;
					} else {
						var x = (depth - 1) * indentWidth + indentWidth * 0.5;
						path.moveTo(x, 0.0).lineTo(x, hasNext ? geometry.height : centerY);
						path.moveTo(x, centerY).lineTo(x + 10.0, centerY);
						hasSegments = true;
					}
					if (hasSegments && guideColor.alpha > 0.0) canvas.strokeTransient(path.build(),
						guideColor,
						1.0,
						LineCap.Butt,
						LineJoin.Miter);
				});
				node.add(guideNode);
			}

			var disclosure:View = entry.hasChildren ? new TreeDisclosure(entry.expanded,
				entry.extent,
				onToggle) : new Spacer(LayoutAxis.fixed(compactLeafIndent ? 0.0 : 20.0),
				LayoutAxis.fixed(entry.extent));
			node.add(context.buildKeyed(new Key("disclosure"), disclosure));
			node.add(context.buildKeyed(new Key('item:$itemKey'), child));
			onBuilt(node);
			return node;
		}
	}
}

private class TreeDisclosure implements View {
	static final SlotKey = new Key("disclosure-control");

	final expanded:Bool;
	final rowHeight:Float;
	final onToggle:Void->Void;

	public function new(expanded:Bool, rowHeight:Float, @:escaping onToggle:Void->Void) {
		this.expanded = expanded;
		this.rowHeight = rowHeight;
		this.onToggle = onToggle;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var style = new LayoutStyle {
				width = LayoutAxis.fixed(20.0),
				height = LayoutAxis.fixed(rowHeight),
				direction = LayoutDirection.LeftToRight,
				childAlignX = LayoutAlignmentX.Center,
				childAlignY = LayoutAlignmentY.Center,
				padding = new Insets(0.0, 0.0, 0.0, 0.0),
				background = Color.rgba(0.0, 0.0, 0.0, 0.0)
			};
			var node = context.createNode(context.rootId("disclosure"), LayoutVisualKind.Box, style);
			node.focusable = true;
			node.semantics = new Semantics(AccessibilityRole.Button, expanded ? "Collapse" : "Expand",
				actions: AccessibilityAction.Activate);
			var activate = (event:UiEvent) -> {
				onToggle();
				event.stopPropagation();
			};
			node.on(UiEventKind.Click, event -> {
				if (event.button == 0) activate(event);
			});
			node.on(UiEventKind.Activate, activate);
			node.add(new Icon(expanded ? IconName.ChevronDown : IconName.ChevronRight,
				16.0,
				context.theme.tokens.textPrimary).build(context));
			return node;
		});
	}
}

/** Bulk metadata for one TreeView root. */
class TreeRootMetadata {
	/** The root's key. */
	public final key:String;
	/** Whether it starts expanded. */
	public final initiallyExpanded:Bool;

	/** A root's metadata, for `TreeViewModel.rootRange`. */
	public function new(key:String, initiallyExpanded:Bool = false) {
		this.key = key;
		this.initiallyExpanded = initiallyExpanded;
	}
}

/**
 * Application-owned hierarchy data source for TreeView.
 *
 * Collapsed branches are not traversed during index construction. Root keys
 * and their default expansion state are supplied in one bulk range call so a
 * large root set does not cross the model boundary once per root.
 */
interface TreeViewModel {
	/** How many roots there are. */
	function rootCount():Int;
	/** The keys and expansion defaults of `count` roots from `start`, in one call. */
	function rootRange(start:Int, count:Int):Array<TreeRootMetadata>;
	/** How many children the item `parentKey` has. */
	function childCount(parentKey:String):Int;
	/** The key of the child at `index` of the item `parentKey`. */
	function childKeyAt(parentKey:String, index:Int):String;
	/** Whether the item `key` starts expanded. */
	function initiallyExpanded(key:String):Bool;
	/** Estimate used for branches that have not entered the materialization window. */
	function estimatedExtent():Float;
	/** Allows TreeView to skip all extent callbacks for uniform rows. */
	function extentIsUniform():Bool;
	/** The height of the item `key`. */
	function extentAt(key:String):Float;
	/** The view of the item `key`. */
	function buildItem(key:String):View;
}

/** Recognizes a primary double click on the same item across UI rebuilds. */
internal class PointerClickSequence {
	var previousKey:String = "";
	var previousTime:Float = -1.0;
	var previousX:Float = 0.0;
	var previousY:Float = 0.0;

	public function new() {}

	public function register(key:String, event:UiEvent):Int {
		var now = event.timestamp >= 0 ? event.timestamp : PlatformClock.now();
		var dx = event.x - previousX, dy = event.y - previousY;
		var doubleClick = event.button == 0 && key == previousKey && previousTime >= 0
			&& now >= previousTime && now - previousTime <= 0.5 && dx * dx + dy * dy <= 25;
		previousKey = doubleClick || event.button != 0 ? "" : key;
		previousTime = now;
		previousX = event.x;
		previousY = event.y;
		return doubleClick ? 2 : 1;
	}
}

/** A tree's rows, as its window asks for them. */
private class TreeRows implements VirtualRows {
	final tree:TreeController;

	public function new(tree:TreeController) this.tree = tree;

	public function measureRows(context:BuildContext, range:VirtualRange):Void tree.measureRows(context, range);

	public function rowKey(index:Int):String return tree.entryAt(index).key;

	public function rowView(index:Int, scopeKey:String):View return tree.rowView(index);
}
