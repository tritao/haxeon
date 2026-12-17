package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.platform.PlatformClock;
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
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

/** Model-backed virtual tree with lazy visible-branch indexing and stable selection state. */
class TreeView implements Component {
	/**
	 * Identifies the tree among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */
	public final key:String;

	/** Where the hierarchy comes from: its roots, children, expansion defaults and item views. */
	public final model:TreeViewModel;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(default, null):ScrollController;

	/** The index of the first item built in the last frame: the first visible one, less the overscan. */
	public var materializedFirst(default, null):Int;

	/** The index after the last item built in the last frame. */
	public var materializedLast(default, null):Int;

	/** The selected item's key, or null for none. */
	public var selectedKey(default, null):Null<String>;

	/** Called with the newly selected key when the user selects an item. */
	public final onSelectionChanged:Null<String->Void>;
	/**
	 * Synchronizes external state once the retained selection and expansion have loaded: called once for this
	 * description, after its first build, as `BuildContext.afterBuild` runs.
	 */
	public final onStateReady:Null<TreeView->Void>;

	/** Whether `onStateReady` ran: once for this description, after its first build has loaded its state. */
	var stateReadyCalled = false;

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
	var drag = new TreeItemDrag();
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
	/** Optional observed primary selection. Null clears selection; absent keys render unselected. Only input notifies the owner. */
	public final selectionProvider:Null<Void->Null<String>>;


	final fallbackViewportHeight:Float;
	/** Rows selected besides selectedKey, which stays the focused row of a multi-selection. */
	final extraSelected:Map<String, Bool> = new Map();
	var selectionAnchor:Null<String>;
	var expandedKeys:Map<String, Bool>;
	var expandedState:Null<State<Map<String, Bool>>>;
	var selectedState:Null<State<String>>;
	/**
	 * Read by the body, bumped when the selection set or the row to focus changes without the focused key changing,
	 * so the tree's scope runs again for them.
	 */
	var selectionRevision:Null<State<Int>>;
	/**
	 * Read by the body and bumped whenever expansion changes in-place on `expandedKeys`, so the tree's scope
	 * runs again even though `expandedState` keeps the same map reference.
	 */
	var expansionRevisionState:Null<State<Int>>;
	var expansionRevision:Int;
	var cachedExpansionRevision:Int;
	final modelDependencies:Dependencies = new Dependencies();
	var rootKeys:Array<String>;
	var rootOffsets:Array<Int>;
	var visibleCount:Int;
	var cachedEstimatedExtent:Float;
	var rootInitialExpansion:Map<String, Bool>;
	var expandedBranches:Map<String, TreeBranch>;
	var branchByKey:Map<String, TreeBranch>;
	var cachedUniform:Bool;
	var extentIndex:Null<VirtualExtentIndex>;
	var itemIds:Map<String, WidgetId>;
	/** Counts the tree's builds: a window over an earlier one describes its rows again. */
	var generation = 0;
	/** What the rows of the current build use; set by the build, read when the window describes a row. */
	var buildContext:Null<BuildContext> = null;
	var clicks:Null<State<PointerClickSequence>> = null;
	var guideOpacity = 1.0;
	/** Whether this run measured a new extent for a row the last window showed. */
	var shownRowMeasured = false;
	/** Row to focus when it is next built; a rebuild of the whole tree (its owner was re-keyed) would drop focus otherwise. */
	var pendingFocusKey:Null<String>;
	var pendingFocusUntil = 0.0;

	/**
	 * A tree of `model`'s items, `viewportHeight` pixels tall unless `viewportStyle` says otherwise, with
	 * `selectedKey` selected and `expandedKeys` expanded. Throws when `key` is empty. The later inputs are given by name
	 * (`new TreeView("files", model, onItemClicked: open, multiSelect: true)`); none changes after.
	 */
	public function new(key:String,
			model:TreeViewModel,
			?viewportStyle:LayoutStyle,
			?controller:ScrollController,
			viewportHeight:Float = 300.0,
			?selectedKey:String,
			?expandedKeys:Array<String>,
			?onSelectionChanged:String->Void,
			?onItemActivated:String->Void,
			?onExpandedChanged:String->Bool->Void,
			?virtualization:VirtualizationPolicy,
			?onStateReady:TreeView->Void,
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
			?selectionProvider:Void->Null<String>) {
		if (key == null
			|| key.isEmpty() || model == null || viewportHeight <= 0.0 || !finite(viewportHeight)
			|| (selectedKey != null
			&& selectedKey.isEmpty()))
			throw new Exception("TreeView requires a stable key, model, and valid viewport height");
		this.key = key;
		this.model = model;
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportHeight);
		this.controller = controller == null ? new ScrollController() : controller;
		this.controller.seedViewport(0.0,
			this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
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
		this.selectionProvider = selectionProvider;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		materializedFirst = 0;
		materializedLast = 0;
		this.expandedKeys = new Map();
		if (expandedKeys != null) for (expandedKey in expandedKeys) {
			if (expandedKey == null
				|| expandedKey.isEmpty()) throw new Exception("TreeView expanded keys must be non-empty");
			this.expandedKeys.set(expandedKey, true);
		}
		expandedState = null;
		selectedState = null;
		selectionRevision = null;
		expansionRevisionState = null;
		expansionRevision = 0;
		cachedExpansionRevision = -1;
		rootKeys = [];
		rootOffsets = [0];
		visibleCount = 0;
		cachedEstimatedExtent = 0.0;
		rootInitialExpansion = new Map();
		expandedBranches = new Map();
		branchByKey = new Map();
		cachedUniform = false;
		extentIndex = null;
		itemIds = new Map();
	}

	/** Cancel an in-flight drag when the owning workspace changes. */
	public function cancelDrag():Void drag.clear();

	/** Selects a visible node. Null clears selection; notify=false synchronizes without a callback. */
	public function select(nextKey:Null<String>, notify:Bool = true):Bool {
		ensureTreeMetrics();
		if (nextKey != null
			&& (nextKey.isEmpty() || !branchByKey.exists(nextKey)))
			throw new Exception("TreeView selection key is not visible");
		if (nextKey == selectedKey && !hasExtraSelection()) return false;
		extraSelected.clear();
		selectionAnchor = nextKey;
		selectedKey = nextKey;
		updateSelectedState(nextKey);
		if (notify && nextKey != null && onSelectionChanged != null) onSelectionChanged(nextKey);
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
		bumpSelectionRevision();
	}

	/** True for the focused row and every row a multi-selection added. */
	public function isSelected(nodeKey:String):Bool return nodeKey == selectedKey || extraSelected.exists(nodeKey);

	/** Selected visible keys in tree order. */
	public function selectedKeys():Array<String> {
		ensureTreeMetrics();
		var keys = [for (key in extraSelected.keys()) if (branchByKey.exists(key)) key];
		if (selectedKey != null && branchByKey.exists(selectedKey)) keys.push(selectedKey);
		var rows:Array<{key:String, index:Int}> = [for (key in keys) {
			key: key, index: cast indexOfKey(key)
		}];
		rows.sort((a, b) -> a.index - b.index);
		return [for (row in rows) row.key];
	}

	/** Selects the visible rows from the anchor to a row; the anchor stays for later ranges. */
	public function extendSelection(nodeKey:String, notify:Bool = true):Bool {
		ensureTreeMetrics();
		var end = indexOfKey(nodeKey);
		if (end == null) throw new Exception("TreeView selection key is not visible");
		var anchor = selectionAnchor != null && branchByKey.exists(selectionAnchor) ? selectionAnchor : selectedKey;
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
		selectedKey = nodeKey;
		updateSelectedState(nodeKey);
		if (notify && onSelectionChanged != null) onSelectionChanged(nodeKey);
		return true;
	}

	/** Adds or removes one row, keeping the rest of the selection. */
	public function toggleSelection(nodeKey:String, notify:Bool = true):Bool {
		ensureTreeMetrics();
		if (!branchByKey.exists(nodeKey)) throw new Exception("TreeView selection key is not visible");
		if (nodeKey == selectedKey) {
			selectedKey = null;
			for (key in extraSelected.keys()) {
				selectedKey = key;
				break;
			}
			if (selectedKey != null) extraSelected.remove(selectedKey);
		} else if (extraSelected.exists(nodeKey)) {
			extraSelected.remove(nodeKey);
		} else {
			if (selectedKey != null) extraSelected.set(selectedKey, true);
			selectedKey = nodeKey;
		}
		selectionAnchor = nodeKey;
		updateSelectedState(selectedKey);
		if (notify && selectedKey != null && onSelectionChanged != null) onSelectionChanged(selectedKey);
		return true;
	}

	/** Shift extends and Control/Super toggles a multi-selection; returns whether the click was used. */
	function selectWithModifiers(nodeKey:String, modifiers:UiModifier):Bool {
		if (!multiSelect) return false;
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
		ensureTreeMetrics();
		var entry = branchByKey.get(nodeKey);
		if (entry == null) return false;
		ensureEntryDetails(entry);
		if (!entry.hasChildren) return false;
		if (onExpansionRequested != null && !onExpansionRequested(nodeKey, expanded, toggle)) return true;
		if (entry.expanded == expanded) return false;
		expandedKeys.set(nodeKey, expanded);
		if (expandedState != null) {
			var state:State<Map<String, Bool>> = cast expandedState;
			state.update(expandedKeys);
		}
		bumpExpansionRevision();
		if (expanded) expandBranch(entry);
		else collapseBranch(entry);
		expansionRevision++;
		cachedExpansionRevision = expansionRevision;
		updateVisibleMetrics();
		if (selectedKey != null && !branchByKey.exists(selectedKey)) {
			selectedKey = null;
		}
		if (onExpandedChanged != null) onExpandedChanged(nodeKey, expanded);
		return true;
	}

	/** Collapse known branches in one rebuild; optionally retain one open root level. */
	public function collapseAll(keepRootsExpanded:Bool = false):Bool {
		if (onCollapseAll != null) onCollapseAll();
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
		if (expandedState != null) {
			var state:State<Map<String, Bool>> = cast expandedState;
			state.update(expandedKeys);
		}
		bumpExpansionRevision();
		expansionRevision++;
		ensureTreeMetrics();
		controller.jumpTo(controller.offsetX, 0);
		var notify = onExpandedChanged;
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
		return controller.jumpTo(controller.offsetX, extentOffset(cast index));
	}

	/**
	 * Reveals a visible row with the smallest scroll change, leaving an already visible row alone, when layout next
	 * settles the offset: against the viewport and content that layout then has, so a row an expansion just added counts.
	 */
	public function scrollIntoView(nodeKey:String):Void {
		ensureTreeMetrics();
		var index = indexOfKey(nodeKey);
		if (index == null) throw new Exception("TreeView scroll key is not visible");
		var start = extentOffset(cast index);
		controller.revealRange(true, start, start + (cachedUniform ? cachedEstimatedExtent : model.extentAt(nodeKey)));
	}

	public function scopeKey():String return key;

	/** One instance is one tree: what it shows changes only through the state, controller and model its body reads. */
	public function inputsEqual(previous:View):Bool return previous == this;


	public function body(context:BuildContext):ViewRoot {
		// Model reads are tracked at their fields; child rows retain only the fields they actually read.
		var guideVisibility = context.resourceState(context.id("guide-visibility"),
			() -> new TreeGuideVisibility(context),
			value -> value.dispose()).value;
		var treeId = context.rootId("tree");
		drag = context.resourceState(context.id("tree-drag"),
			() -> new TreeItemDrag(),
			value -> value.dispose()).value;
		// Hover and focus matter only to guides shown on interaction; reading them otherwise would make the whole tree
		// depend on them.
		var activeGuides = guidesOnInteraction
			&& ((context.interactionStates.get(treeId)).contains(StyleState.Hovered)
			|| guideVisibility.hasFocus(context));
		guideVisibility.configure(!guidesOnInteraction || activeGuides,
			!guidesOnInteraction || context.environment.reducedMotion);
		guideOpacity = guideVisibility.opacity() * (guidesOnInteraction ? 0.65 : 1.0);
		clicks = context.lazyState(context.id("click-sequence"), () -> new PointerClickSequence());
		buildContext = context;
		var expansion:State<Map<String, Bool>> = context.state(context.id("expanded-state"), expandedKeys);
		expandedState = expansion;
		if (expansion.value != expandedKeys) {
			expandedKeys = expansion.value;
			expansionRevision++;
		}
		var selection:State<String> = context.state(context.id("selected-key"),
			selectedKey == null ? "" : selectedKey);
		selectedState = selection;
		var revision:State<Int> = context.state(context.id("selection-revision"), 0);
		selectionRevision = revision;
		revision.value;
		var expRevision:State<Int> = context.state(context.id("expansion-revision"), 0);
		expansionRevisionState = expRevision;
		expRevision.value;
		var provider = selectionProvider;
		if (provider == null) selectedKey = selection.value == "" ? null : selection.value;
		ensureTreeMetrics(context);
		if (selectedKey != null && !branchByKey.exists(selectedKey)) {
			selectedKey = null;
		}
		if (provider != null) {
			var desired = provider();
			if (desired != null && !branchByKey.exists(desired)) desired = null;
			if (selectedKey != desired) {
				extraSelected.clear();
				selectionAnchor = desired;
				selectedKey = desired;
			}
		}
		for (hidden in [for (extra in extraSelected.keys()) if (!branchByKey.exists(extra)) extra])
			extraSelected.remove(hidden);
		itemIds = new Map();
		drag.rows.clear();

		generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var scroll = new ScrollView("viewport", new VirtualWindow(new TreeRows(this), generation), viewportStyle,
			ScrollAxis.Vertical, controller);
		var root = context.createNode(treeId, LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Tree) {
			setSize = visibleCount,
			orientation = AccessibilityOrientation.Vertical,
			actions = AccessibilityAction.ScrollForward | AccessibilityAction.ScrollBackward
		};
		root.semantics = semantics;
		var viewport = context.withScope(new Key("scroll-view"), () -> scroll.build(context));
		root.add(viewport);
		if (canDragItem != null && canDropItem != null && onItemDrop != null) drag.attach(root, this, context);
		else drag.clear();
		root.states = context.interactionStates.peek(root.id);
		guideVisibility.root = root;
		// State hydration is complete, but synchronization callbacks may write State: run them after the build.
		var ready = onStateReady;
		if (ready != null || provider == null) context.afterBuild(() -> {
			// Reconcile invalid or hidden uncontrolled selection after the tracked build has settled.
			if (provider == null) {
				var stored = selectedKey == null ? "" : selectedKey;
				if (selection.value != stored) selection.update(stored);
			}
			var callback = ready;
			if (callback != null && !stateReadyCalled) {
				stateReadyCalled = true;
				var selectedBefore = selectedKey,
					expansionBefore = expansionRevision,
					offsetBefore = controller.offsetY;
				callback(this);
				var changed = selectedKey != selectedBefore
					|| expansionRevision != expansionBefore || controller.offsetY != offsetBefore
					|| controller.revealPending;
				if (changed) context.requestBuildFeedbackBeforeLayout();
			}
		});
		return root;
	}

	function handleNodeKey(context:BuildContext, entry:TreeEntry, event:UiEvent):Void {
		var menu = onItemContextMenu;
		if (event.isContextMenuRequest() && menu != null) {
			if (!isSelected(entry.key)) select(entry.key);
			menu(entry.key, event);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		var rename = onItemRename;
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
		if (multiSelect && event.modifiers.contains(UiModifier.Shift)) extendSelection(nextKey);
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
		var handler = onActivate;
		return handler != null && handler(nodeKey, event);
	}

	function activateItem(nodeKey:String):Void {
		if (onItemActivated != null) onItemActivated(nodeKey);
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
		if (modelDependencies.current() && cachedExpansionRevision == expansionRevision && extentIndex != null) {
			if (context != null) context.retainDependencies(modelDependencies);
			return;
		}
		var dependencyMark = context == null ? -1 : context.dependencyMarker();
		var estimatedExtent = model.estimatedExtent();
		if (estimatedExtent <= 0.0
			|| !finite(estimatedExtent)) throw new Exception("TreeView estimated extent must be finite and positive");
		cachedUniform = model.extentIsUniform();
		var rootCount = model.rootCount();
		if (rootCount < 0) throw new Exception("TreeView root count must be non-negative");
		var roots:Array<String> = [];
		var rootMetadata = model.rootRange(0, rootCount);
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
			fallbackViewportHeight,
			controller.offsetY,
			virtualization.leadingOverscan,
			virtualization.trailingOverscan);
		if (selectedKey != null && !branchByKey.exists(selectedKey)) {
			selectedKey = null;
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
		var childCount = model.childCount(branch.key);
		if (childCount < 0) throw new Exception('TreeView child count for ${branch.key} must be non-negative');
		branch.detailsKnown = true;
		branch.hasChildren = childCount > 0 || (hasChildrenHint != null && hasChildrenHint(branch.key));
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
			? branch.guideContinuation.concat([verticalGuidesOnly || branch.hasNextSibling])
			: branch.guideContinuation;
		for (childIndex in 0...childCount) {
			var childKey = model.childKeyAt(branch.key, childIndex);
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
		visibleCount = 0;
		rootOffsets = [0];
		for (rootKey in rootKeys) {
			var branch = expandedBranches.get(rootKey);
			if (branch != null) visibleCount += branch.visibleCount;
			rootOffsets.push(visibleCount);
		}
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight : fallbackViewportHeight;
		extentIndex = new VirtualExtentIndex(visibleCount,
			cachedEstimatedExtent,
			viewportHeight,
			controller.offsetY,
			virtualization.leadingOverscan,
			virtualization.trailingOverscan);
	}

	function entryAt(index:Int):TreeEntry {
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
		if (entry.detailsKnown) return;
		if (hasChildrenHint != null) {
			entry.hasChildren = hasChildrenHint(entry.key);
			entry.detailsKnown = true;
			return;
		}
		var childCount = model.childCount(entry.key);
		if (childCount < 0) throw new Exception('TreeView child count for ${entry.key} must be non-negative');
		entry.hasChildren = childCount > 0;
		entry.detailsKnown = true;
	}

	function measureWindow(first:Int, last:Int):Bool {
		if (extentIndex == null || cachedUniform) return false;
		var indexMetrics = requiredExtentIndex();
		var changed = false;
		for (index in first...last) {
			var entry = entryAt(index);
			ensureEntryDetails(entry);
			var extent = model.extentAt(entry.key);
			if (extent <= 0.0
				|| !finite(extent)) throw new Exception('TreeView extent for ${entry.key} must be finite and positive');
			entry.extent = extent;
			if (indexMetrics.setExtent(index, extent)) {
				changed = true;
				if (index >= materializedFirst && index < materializedLast) shownRowMeasured = true;
			}
		}
		return changed;
	}

	/** The rows the offset and viewport need, with spacers for the rest of the tree. */
	function measureRows(context:BuildContext, range:VirtualRange):Void {
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		// A range revealed since the last frame moves the offset now, so the window is built where it lands.
		controller.revealBeforeBuild();
		var window = requiredExtentIndex();
		shownRowMeasured = false;
		window.measurePreservingAnchor(viewportHeight, controller, virtualization.leadingOverscan,
			virtualization.trailingOverscan, cachedUniform, measureWindow);
		// Follow the offset as the measurement left it: a scroll runs the window again, but keeping the anchor row in
		// place does not.
		controller.follow();
		materializedFirst = window.first;
		materializedLast = window.last;
		// Rows that left the window are no longer focus or drop targets; kept rows keep their entries.
		var shown = new Map<String, Bool>();
		for (index in window.first...window.last) shown.set(entryAt(index).key, true);
		for (rowKey in [for (rowKey in itemIds.keys()) rowKey]) if (!shown.exists(rowKey)) {
			itemIds.remove(rowKey);
			drag.rows.remove(rowKey);
		}
		range.first = window.first;
		range.last = window.last;
		range.before = window.count > 0 ? window.startOffset(window.first) : 0.0;
		range.after = window.count > 0 ? window.totalExtent - window.startOffset(window.last) : 0.0;
		range.contentStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(window.totalExtent)};
		// Only a row the last window showed can be described with an old extent; a row entering is built as measured.
		range.rowsChanged = shownRowMeasured;
	}

	function rowView(index:Int):View {
		var builtIn = buildContext, sequence = clicks;
		if (builtIn == null || sequence == null) throw new Exception("TreeView rows are built only inside its build");
		// Final, so the row's handlers capture them as they are now.
		final context:BuildContext = builtIn;
		final clicks:State<PointerClickSequence> = sequence;
		var entry = entryAt(index);
		ensureEntryDetails(entry);
		var nodeKey = entry.key;
		var item = itemBuilder == null ? model.buildItem(nodeKey) : itemBuilder(nodeKey, entry.expanded);
		if (item == null) throw 'TreeView model returned null for key $nodeKey';
		return new TreeViewRow("row", nodeKey, item,
			entry, indentWidth, verticalGuidesOnly, compactLeafIndent, isSelected(nodeKey), guideOpacity,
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
			var count = clicks.value.register(nodeKey, event);
			if (onItemClicked != null) onItemClicked(nodeKey, count);
			if (count == 2 && requestActivate(nodeKey, event)) return;
			if (entry.hasChildren) {
				// Single-click expansion applies to every click, including the
				// second click recognized as part of a double-click sequence.
				if (expandOnSingleClick || count == 2) toggleExpanded(nodeKey);
			} else if (count == 2) activateItem(nodeKey);
		}, event -> {
			handleNodeKey(context, entry, event);
		}, node -> {
			itemIds.set(nodeKey, node.id);
			drag.rows.set(nodeKey, node);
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
			var handler = onItemContextMenu;
			if (handler != null) handler(nodeKey, event);
		});
	}

	function expansionFor(nodeKey:String):Bool {
		if (expandedKeys.exists(nodeKey)) return expandedKeys.get(nodeKey);
		if (rootInitialExpansion.exists(nodeKey)) return rootInitialExpansion.get(nodeKey);
		var expanded = model.initiallyExpanded(nodeKey);
		if (expanded) expandedKeys.set(nodeKey, true);
		return expanded;
	}

	function updateSelectedState(nextKey:Null<String>):Void {
		bumpSelectionRevision();
		if (selectedState == null) return;
		var state:State<String> = cast selectedState;
		state.update(nextKey == null ? "" : nextKey);
	}

	function bumpSelectionRevision():Void {
		if (selectionRevision == null) return;
		var state:State<Int> = cast selectionRevision;
		state.update(state.value + 1);
	}

	function bumpExpansionRevision():Void {
		if (expansionRevisionState == null) return;
		var state:State<Int> = cast expansionRevisionState;
		state.update(state.value + 1);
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

	static function defaultViewportStyle(height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class TreeEntry {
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

private class TreeBranch extends TreeEntry {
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
private class TreeGuideVisibility implements Disposable {
	public var root:Null<RenderNode>;
	final animation:haxeon.ui.animation.AnimationController;
	var target:Float = 0.0;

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

	public function configure(visible:Bool, reducedMotion:Bool):Void {
		var next = visible ? 1.0 : 0.0;
		if (reducedMotion) {
			target = next;
			if (animation.active || animation.value != next) animation.play(next, next, 0.0);
		} else if (target != next) {
			target = next;
			animation.play(animation.value, next, 0.1);
		}
	}

	public function opacity():Float return animation.value;
	public function dispose():Void {
		animation.stop();
		root = null;
	}
}

private class TreeViewRow implements Component {
	final key:String;
	final itemKey:String;
	final child:View;
	final entry:TreeEntry;
	final indentWidth:Float;
	final verticalGuidesOnly:Bool;
	final compactLeafIndent:Bool;
	final selected:Bool;
	final guideOpacity:Float;
	final onSelect:Void->Void;
	final onActivate:UiEvent->Void;
	final onToggle:Void->Void;
	final onClick:UiEvent->Void;
	final onKey:UiEvent->Void;
	final onBuilt:RenderNode->Void;
	final onContextMenu:UiEvent->Void;

	public function new(key:String,
			itemKey:String,
			child:View,
			entry:TreeEntry,
			indentWidth:Float,
			verticalGuidesOnly:Bool,
			compactLeafIndent:Bool,
			selected:Bool,
			guideOpacity:Float,
			@:escaping onSelect:Void->Void,
			@:escaping onActivate:UiEvent->Void,
			@:escaping onToggle:Void->Void,
			@:escaping onClick:UiEvent->Void,
			@:escaping onKey:UiEvent->Void,
			@:escaping onBuilt:RenderNode->Void,
			@:escaping onContextMenu:UiEvent->Void) {
		this.key = key;
		this.itemKey = itemKey;
		this.child = child;
		this.entry = entry;
		this.indentWidth = indentWidth;
		this.verticalGuidesOnly = verticalGuidesOnly;
		this.compactLeafIndent = compactLeafIndent;
		this.selected = selected;
		this.guideOpacity = guideOpacity;
		this.onSelect = onSelect;
		this.onActivate = onActivate;
		this.onToggle = onToggle;
		this.onClick = onClick;
		this.onKey = onKey;
		this.onBuilt = onBuilt;
		this.onContextMenu = onContextMenu;
	}

	/** A row is a component, so what its item reads runs it again alone; a new description always builds it again. */
	public function scopeKey():String return key;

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
				var hovered = (context.interactionStates.peek(id)).contains(StyleState.Hovered);
				if (selected
					|| hovered) canvas.fillRectIfPositive(new haxeon.ui.Rect(0.0, 0.0, geometry.width, geometry.height),
					selected ? selectedColor : normalHover);
			}, "tree-row-background:"
				+ selected + ":" + normalHover.red + ":" + normalHover.green + ":" + normalHover.blue + ":"
				+ normalHover.alpha
				+ ":" + selectedColor.red + ":" + selectedColor.green + ":" + selectedColor.blue + ":"
				+ selectedColor.alpha);
			node.focusable = true;
			var semantics = new Semantics(AccessibilityRole.TreeItem) {
				label = itemKey,
				actions = AccessibilityAction.Activate | AccessibilityAction.Select
			};
			if (entry.hasChildren) semantics.actions |= entry.expanded
				? AccessibilityAction.Collapse : AccessibilityAction.Expand;
			semantics.states |= AccessibilityState.Focusable;
			if (selected) semantics.states |= AccessibilityState.Selected;
			if (entry.expanded) semantics.states |= AccessibilityState.Expanded;
			var branchEntry:Null<TreeBranch> = Std.isOfType(entry, TreeBranch) ? cast entry : null;
			semantics.positionInSet = branchEntry != null
				? (branchEntry.parentBranch == null ? branchEntry.rootIndex + 1 : branchEntry.siblingIndex + 1)
				: entry.depth + 1;
			semantics.hierarchyLevel = entry.depth + 1;
			node.semantics = semantics;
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
				var guideColor = Color.rgba(border.red, border.green, border.blue, border.alpha * guideOpacity);
				var guideKey = "tree-guide:nested:" + depth + ":" + (hasNext
					? "1" : "0") + ":" + (entry.hasChildren ? "branch" : "leaf") + ":";
				for (level in 2...depth) guideKey += continuation[level] ? "1" : "0";
				guideNode.onPaint((canvas, geometry) -> {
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
				}, guideKey + ":" + indentWidth + ":" + (verticalGuidesOnly ? "vertical"
					: "branch") + ":" + guideColor.red + ":" + guideColor.green + ":" + guideColor.blue + ":"
					+ guideColor.alpha);
				node.add(guideNode);
			}

			var disclosure:View = entry.hasChildren ? new TreeDisclosure("disclosure-control",
				entry.expanded,
				entry.extent,
				onToggle) : new Spacer("disclosure-spacer",
				LayoutAxis.fixed(compactLeafIndent ? 0.0 : 20.0),
				LayoutAxis.fixed(entry.extent));
			node.add(context.withScope(new Key("disclosure"), () -> disclosure.build(context)));
			node.add(new KeyedView('item:$itemKey', child).build(context));
			onBuilt(node);
			return node;
		}
	}
}

private class TreeDisclosure implements View {
	final key:String;
	final expanded:Bool;
	final rowHeight:Float;
	final onToggle:Void->Void;

	public function new(key:String, expanded:Bool, rowHeight:Float, @:escaping onToggle:Void->Void) {
		this.key = key;
		this.expanded = expanded;
		this.rowHeight = rowHeight;
		this.onToggle = onToggle;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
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
			var semantics = new Semantics(AccessibilityRole.Button, expanded ? "Collapse" : "Expand");
			semantics.actions = AccessibilityAction.Activate;
			node.semantics = semantics;
			var activate = (event:UiEvent) -> {
				onToggle();
				event.stopPropagation();
			};
			node.on(UiEventKind.Click, event -> {
				if (event.button == 0) activate(event);
			});
			node.on(UiEventKind.Activate, activate);
			node.add(new Icon("glyph",
				expanded ? IconName.ChevronDown : IconName.ChevronRight,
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
	final tree:TreeView;

	public function new(tree:TreeView) this.tree = tree;

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		@:privateAccess tree.measureRows(context, range);

	public function rowKey(index:Int):String return @:privateAccess tree.entryAt(index).key;

	public function rowView(index:Int, scopeKey:String):View return @:privateAccess tree.rowView(index);
}
