package haxeon.ui.docking;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleType;

import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.Stateful;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.theme.TextRole;
import haxeon.ui.docking.DockWorkspaceInteraction;
import haxeon.platform.app.PlatformClock;

/** Renders a DockWorkspaceModel using split panes, tab groups, and lazy panels. */
struct DockWorkspace implements Stateful<DockWorkspaceState> implements Equatable {
	/** The kind of component it is, "dock-workspace". */
	public static final Kind = StyleType("dock-workspace");

	/** The style type of the node it draws, "dock-drop-preview". */
	public static final DropPreviewType = StyleType("dock-drop-preview");

	/** The draggable thickness of the dividers between panes, in logical pixels. */
	public static inline final DividerExtent = 8.0;

	/** The narrowest a pane in a side-by-side split can be dragged to, in logical pixels. */
	public static inline final MinimumHorizontalExtent = 190.0;

	/** The shortest a pane in a stacked split can be dragged to, in logical pixels. */
	public static inline final MinimumVerticalExtent = 80.0;

	/** The layout: the panels and how they are split and grouped. */
	public final model:DockWorkspaceModel;
	/** The workspace's box. */
	public final style:LayoutStyle;
	/** Available content height when the workspace sits below application chrome. */
	public final availableHeight:Null<Float>;
	/** Available content width when the workspace sits beside application chrome. */
	public final availableWidth:Null<Float>;
	/** Optional fixed actions for a dock tab group, including single dock headers. */
	public final headerActions:Null<(Array<String>, String) -> Null<View>>;
	/** Application-owned action state included in retained pane keys. */
	public final headerActionsRevision:String;
	/** Expand a matching group vertically without changing the persisted dock tree. */
	public final expandedGroup:Null<Array<String>>;
	/** Presentation-only suppression; preserves the model, split paths and saved layout. */
	public final hiddenPanels:Array<String>;
	/** Presentation-only zoom onto one panel's pane; preserves the full underlying split tree. */
	public final zoomedPanel:Null<String>;
	internal final panelContents:Map<String, DockPanelContent>;

	/**
	 * A workspace laying out `model`'s panels, `panelContents` building their views. Throws when `key` is empty or
	 * there is no model.
	 */
	public function new(model:DockWorkspaceModel,
			?panelContents:Array<DockPanelContent>,
			?style:LayoutStyle,
			?availableHeight:Float,
			?availableWidth:Float,
			?headerActions:(Array<String>, String) -> Null<View>,
			headerActionsRevision:String = "",
			?expandedGroup:Array<String>,
			?hiddenPanels:Array<String>,
			?zoomedPanel:String) {
		if (model == null) throw Exception("Dock workspaces require model");
		this.model = model;
		this.style = defaultStyle().overriddenBy(style);
		this.panelContents = Map();
		if (panelContents != null) {
			for (content in panelContents) {
				if (content == null
					|| this.panelContents.exists(content.panelId)) {
					throw Exception("Dock workspace panel content IDs must be unique");
				}
				this.panelContents.set(content.panelId, content);
			}
		}
		this.availableHeight = availableHeight;
		this.availableWidth = availableWidth;
		this.headerActions = headerActions;
		this.headerActionsRevision = headerActionsRevision;
		this.expandedGroup = expandedGroup;
		this.hiddenPanels = hiddenPanels == null ? [] : hiddenPanels.copy();
		this.zoomedPanel = zoomedPanel;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same DockWorkspace. */
	public function equals(other:DockWorkspace):Bool {
		if (model != other.model || availableHeight != other.availableHeight || availableWidth != other.availableWidth
			|| headerActions != other.headerActions || headerActionsRevision != other.headerActionsRevision
			|| zoomedPanel != other.zoomedPanel || !sameIds(expandedGroup, other.expandedGroup)
			|| !sameIds(hiddenPanels, other.hiddenPanels) || std.Diff.mask(style, other.style) != 0) {
			return false;
		}
		for (id => content in panelContents) {
			if (other.panelContents.get(id) != content) return false;
		}
		for (id in other.panelContents.keys()) {
			if (!panelContents.exists(id)) return false;
		}
		return true;
	}

	static function sameIds(a:Null<Array<String>>, b:Null<Array<String>>):Bool {
		if (a == null || b == null) return a == b;
		if (a.length != b.length) return false;
		for (index in 0...a.length) {
			if (a[index] != b[index]) return false;
		}
		return true;
	}

	public function createState(context:BuildContext):DockWorkspaceState
		return DockWorkspaceState(model);

	public function body(context:BuildContext, mount:DockWorkspaceState):ViewRoot {
		mount.bind(model);
		return DockWorkspaceBuild(this, mount.interaction, context.currentSlot()).build(context, mount.labelWidths);
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

}

/**
 * One run of a workspace's body: the description, its mount's drag and the slot it builds in. Its panes build their
 * content with it again when they run by themselves.
 */
private class DockWorkspaceBuild {
	/** Where the workspace keeps its panels, apart from the split path to their panes. */
	static final PanelsKey = Key("dock-panels");

	internal final model:DockWorkspaceModel;
	final style:LayoutStyle;
	final availableHeight:Null<Float>;
	final availableWidth:Null<Float>;
	final headerActions:Null<(Array<String>, String) -> Null<View>>;
	final headerActionsRevision:String;
	final expandedGroup:Null<Array<String>>;
	final hiddenPanels:Array<String>;
	final zoomedPanel:Null<String>;
	final panelContents:Map<String, DockPanelContent>;
	/** The drag in progress over the model, its mount's. */
	internal final interaction:DockWorkspaceInteraction;
	/** The scope the workspace builds in: panels are keyed under it, by panel ID (see DockPanelView). */
	final workspaceSlot:Slot;
	/** Scratch for `paneView`'s key; read straight after it fills, before any other pane's key is built. */
	final paneKeyHash = KeyHash();

	public function new(workspace:DockWorkspace, interaction:DockWorkspaceInteraction, workspaceSlot:Slot) {
		model = workspace.model;
		style = workspace.style;
		availableHeight = workspace.availableHeight;
		availableWidth = workspace.availableWidth;
		headerActions = workspace.headerActions;
		headerActionsRevision = workspace.headerActionsRevision;
		expandedGroup = workspace.expandedGroup;
		hiddenPanels = workspace.hiddenPanels;
		zoomedPanel = workspace.zoomedPanel;
		panelContents = workspace.panelContents;
		this.interaction = interaction;
		this.workspaceSlot = workspaceSlot;
	}

	internal function build(context:BuildContext, labelWidths:DockTextWidthCache):ViewRoot {
		var observed = context.buildProbe != null;
		var started = observed ? PlatformClock.now() : 0.0;
		var baseSlot = workspaceSlot;
		var effectiveRoot = model.root;
		var isZoomed = false;
		var zoomed = zoomedPanel;
		if (zoomed != null && model.isOpen(zoomed) && !hiddenPanels.contains(zoomed)) {
			var leaf = model.root.subtreeFor(zoomed);
			if (leaf != null) {
				effectiveRoot = leaf;
				isZoomed = true;
			}
		}
		if (isZoomed) {
			context.withSlotAt(baseSlot.child(PanelsKey), () -> {
				for (id in model.root.panelIds()) {
					if (!effectiveRoot.contains(id)) context.keepAliveAt(Key("panel:" + id), DockPanelView.Kind);
				}
			});
		}
		var content = buildNode(effectiveRoot,
			context,
			[],
			"layout",
			availableWidth ?? context.viewportWidth,
			availableHeight ?? context.viewportHeight,
			labelWidths);
		var layout = SizedBox(content, LayoutAxis.grow(), LayoutAxis.grow());
		var columnChildren:Array<Keyed> = [Keyed("content", layout)];
		if (interaction.draggingPanelId != null)
			columnChildren.push(Keyed("outer-drop-preview", DockOuterDropOverlay(interaction)));
		var root = Column(columnChildren, style).build(context);
		var rootNode = root.node();
		interaction.dropTargets.setRoot(rootNode);
		// Includes the panels built inside it; subtract their own probes to get the chrome.
		if (observed) context.reportBuild("dock-workspace", 0.0, PlatformClock.now() - started, root);
		return root;
	}

	function buildNode(node:DockNode,
			context:BuildContext,
			path:Array<Int>,
			nodeKey:String,
			availableWidth:Float,
			availableHeight:Float,
			labelWidths:DockTextWidthCache):View {
		if (node == null) return Text("No dock layout");
		switch (node) {
			case DockNode.Empty:
				return Text("No panels");
			case DockNode.Panel(panelId):
				if (hiddenPanels.contains(panelId)) {
					return haxeon.ui.widgets.layout.Spacer(LayoutAxis.fixed(0),
						LayoutAxis.fixed(0));
				}
				return paneView([panelId], panelId, nodeKey, availableWidth, labelWidths);
			case DockNode.Tabs(panelIds, activePanelId):
				if (hiddenPanels.length > 0) {
					panelIds = panelIds == null ? [] : [for (id in panelIds) if (!hiddenPanels.contains(id)) id];
					if (panelIds.length == 0) {
						return haxeon.ui.widgets.layout.Spacer(LayoutAxis.fixed(0),
							LayoutAxis.fixed(0));
					}
					if (!panelIds.contains(activePanelId)) activePanelId = panelIds[0];
				}
				return paneView(panelIds, activePanelId, nodeKey, availableWidth, labelWidths);
			case DockNode.Split(axis, ratio, first, second):
				return buildSplit(axis,
					ratio,
					first,
					second,
					context,
					path,
					nodeKey,
					availableWidth,
					availableHeight,
					labelWidths);
		}
	}

	/** The pane's content: its tab strip over the selected panel, as a drop target when a panel is selected. */
	internal function paneContent(panelIds:Array<String>,
			activePanelId:Null<String>,
			context:BuildContext,
			nodeKey:String,
			availableWidth:Float,
			labelWidths:DockTextWidthCache,
			targets:DockPaneTargets):View {
		var selected = selectedPanel(panelIds, activePanelId);
		var tabs = buildTabs(panelIds, activePanelId, context, nodeKey, availableWidth, labelWidths, targets);
		return selected == null ? tabs : DockDropTargetView(tabs, interaction, selected, targets);
	}

	function buildTabs(panelIds:Array<String>,
			activePanelId:Null<String>,
			context:BuildContext,
			nodeKey:String,
			availableWidth:Float,
			labelWidths:DockTextWidthCache,
			targets:DockPaneTargets):View {
		var items:Array<TabItem> = [];
		var visiblePanels:Array<DockPanelDescriptor> = [];
		if (panelIds != null) {
			for (panelId in panelIds) {
				var descriptor = model.get(panelId);
				if (descriptor != null) visiblePanels.push(descriptor);
			}
		}
		var selectedId = activePanelId == null && visiblePanels.length > 0 ? visiblePanels[0].id : activePanelId;
		if (visiblePanels.length == 1
			&& visiblePanels[0].headerMode == DockPanelHeaderMode.Content) {
			return panelView(visiblePanels[0].id, availableWidth);
		}
		var allWidth = (visiblePanels.length - 1).max(0) * 4.0;
		var selectedWidth = allWidth;
		for (descriptor in visiblePanels) {
			// A closable tab's header keeps room for its close button, shown or not.
			var closeWidth = descriptor.closable ? context.rem(1.75) : 0.0;
			var iconWidth = 20.0 + (descriptor.icon == null ? 0.0 : 14.0) + closeWidth;
			var labelWidth = tabLabelWidth(descriptor.title, context, labelWidths);
			var badgeWidth = descriptor.badgeCount > 0
				? 28.0 + '${descriptor.badgeCount}'.codePointCount() * 6 : 0.0;
			var labelledWidth = badgeWidth + iconWidth + (descriptor.icon == null ? 0.0 : 8.0) + labelWidth;
			allWidth += labelledWidth;
			selectedWidth += (descriptor.id == selectedId
				|| descriptor.icon == null) ? labelledWidth : iconWidth + badgeWidth;
		}
		var showAllLabels = visiblePanels.length <= 1 || allWidth <= availableWidth;
		var showSelectedLabel = showAllLabels || selectedWidth <= availableWidth;
		for (descriptor in visiblePanels) {
			items.push(TabItem(descriptor.id,
				descriptor.title,
				panelView(descriptor.id, availableWidth),
				descriptor.enabled,
				descriptor.icon,
				(!showAllLabels && descriptor.icon != null
				&& (descriptor.id != selectedId || !showSelectedLabel)) ? "" : null,
				descriptor.badgeCount,
				onClose: descriptor.closable ? () -> {
					model.close(descriptor.id);
				} : null));
		}
		var onTabHeaderBuilt:(String, RenderNode) -> Void = (panelId, node) -> {
			targets.addTabTarget(DockTabDropTarget(panelId, node));
			// Clicking an already-selected tab in another pane must still make that panel the workspace's active panel.
			// It bubbles, so a press on the close button, which stops there, closes the tab without activating it first.
			// An unselected tab waits for the click: selecting it swaps the pane, which would end a drag the press starts.
			node.on(UiEventKind.PointerDown, event -> {
				if (event.button == 0 && panelId == selectedId
					&& model.activePanelId != panelId) {
					model.activate(panelId);
				}
			});
			// Preview changes invalidate the pane through the tracked interaction fields. A node that has nothing to paint
			// until then does not need its own layout, style and paint callback in every idle tab header.
			var tabPreview = interaction.preview;
			if (tabPreview == null || tabPreview.targetPanelId != panelId
				|| (tabPreview.zone != DockDropZone.TabBefore && tabPreview.zone != DockDropZone.TabAfter)) {
				return;
			}
			var indicatorStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 2
			};
			var indicator = context.createNode(context.id("tab-drop-indicator:" + panelId),
				LayoutVisualKind.Custom,
				indicatorStyle);
			indicator.hitTestSelf = false;
			indicator.onPaint((canvas, geometry) -> {
				var preview = interaction.preview;
				if (preview == null || preview.targetPanelId != panelId
					|| (preview.zone != DockDropZone.TabBefore && preview.zone != DockDropZone.TabAfter)) {
					return;
				}
				var indicatorWidth = (geometry.width * 0.08).clamp(2.0, 4.0);
				var x = preview.zone == DockDropZone.TabBefore ? 0.0 : (geometry.width - indicatorWidth).max(0.0);
				canvas.fillRectIfPositive(Rect(x, 0.0, indicatorWidth, geometry.height),
					Color.rgba(0.18, 0.52, 0.95, 0.9));
			});
			node.add(indicator);
		};
		// The panel follows its split pane even when the active content has a larger intrinsic width.
		var tabsStyle = LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 0.0
		};
		return Tabs(items, activePanelId ?? "", next -> model.activate(next),
			tabsStyle,
			onTabDragStart: (panelId, event) -> interaction.beginTabDrag(panelId, event.pointerId, event.x, event.y),
			onTabDragMove: (panelId, event) -> interaction.moveTabDrag(panelId, event.pointerId, event.x, event.y),
			onTabDragEnd: (panelId, event) -> interaction.endTabDrag(panelId, event.pointerId, event.x, event.y),
			onTabDragCancel: (panelId, event) -> interaction.cancelTabDrag(panelId, event.pointerId),
			selectionMode: TabsSelectionMode.Controlled, onTabHeaderBuilt:,
			headerTrailing: headerActions == null ? null : headerActions([for (panel in visiblePanels) panel.id],
			selectedId ?? ""));
	}

	function matchesExpandedGroup(node:DockNode):Bool {
		var group = expandedGroup;
		if (group == null) return false;
		return hasAnyPanel(node) && allPanelsInGroup(node, group);
	}

	static function hasAnyPanel(node:DockNode):Bool {
		return switch (node) {
			case Empty: false;
			case Panel(_): true;
			case Tabs(ids, _): ids != null && ids.length > 0;
			case Split(_, _, first, second): hasAnyPanel(first) || hasAnyPanel(second);
		};
	}

	static function allPanelsInGroup(node:DockNode, group:Array<String>):Bool {
		return switch (node) {
			case Empty: true;
			case Panel(id): group.contains(id);
			case Tabs(ids, _):
				if (ids != null) {
					for (id in ids) {
						if (!group.contains(id)) return false;
					}
				}
				true;
			case Split(_, _, first, second): allPanelsInGroup(first, group) && allPanelsInGroup(second, group);
		};
	}

	static final TabHeaderTarget = StyleTarget(Button.Kind, null, [Tabs.HeaderClass]);

	function tabLabelWidth(label:String, context:BuildContext, labelWidths:DockTextWidthCache):Float {
		var fonts = context.fonts;
		if (fonts == null) return label.codePointCount() * 8.0;
		// The label as a tab header styles it, so its rules' sizes and units count as they do on screen.
		var header = context.resolveStyle(TabHeaderTarget, null);
		var style = context.resolveStyle(Text.roleTarget(TextRole.Button), null, null, header);
		return labelWidths.measure(fonts, label, style.textStyle(), style.paragraphStyle());
	}

	function hasPresentedPanel(node:DockNode):Bool {
		return switch (node) {
			case Empty: false;
			case Panel(id): !hiddenPanels.contains(id);
			case Tabs(ids, _):
				if (ids != null) {
					for (id in ids) {
						if (!hiddenPanels.contains(id)) return true;
					}
				}
				false;
			case Split(_, _, first, second): hasPresentedPanel(first) || hasPresentedPanel(second);
		};
	}

	function buildSplit(axis:DockSplitAxis,
			ratio:Float,
			first:DockNode,
			second:DockNode,
			context:BuildContext,
			path:Array<Int>,
			nodeKey:String,
			availableWidth:Float,
			availableHeight:Float,
			labelWidths:DockTextWidthCache):View {
		var firstPath = path.copy();
		firstPath.push(0);
		var secondPath = path.copy();
		secondPath.push(1);
		if (hiddenPanels.length > 0) {
			if (!hasPresentedPanel(first)) {
				return buildNode(second,
					context,
					secondPath,
					nodeKey + ":second",
					availableWidth,
					availableHeight,
					labelWidths);
			}
			if (!hasPresentedPanel(second)) {
				return buildNode(first,
					context,
					firstPath,
					nodeKey + ":first",
					availableWidth,
					availableHeight,
					labelWidths);
			}
		}
		if (axis == DockSplitAxis.Vertical && expandedGroup != null) {
			var firstMatches = matchesExpandedGroup(first);
			var secondMatches = matchesExpandedGroup(second);
			if (secondMatches && !firstMatches) {
				return buildNode(second,
					context,
					secondPath,
					nodeKey + ":second",
					availableWidth,
					availableHeight,
					labelWidths);
			}
			if (firstMatches && !secondMatches) {
				return buildNode(first,
					context,
					firstPath,
					nodeKey + ":first",
					availableWidth,
					availableHeight,
					labelWidths);
			}
		}
		var horizontal = axis == DockSplitAxis.Horizontal;
		var available = horizontal ? availableWidth : availableHeight;
		if (available <= 0.0) available = 1000.0;
		var minimum = horizontal ? DockWorkspace.MinimumHorizontalExtent : DockWorkspace.MinimumVerticalExtent;
		var divider = DockWorkspace.DividerExtent;
		var maximum = available - minimum;
		if (maximum < minimum) maximum = minimum;
		var extent = (ratio * available).clamp(minimum, maximum);
		var remaining = (available - extent).max(0.0);
		var firstWidth = horizontal ? extent : availableWidth;
		var firstHeight = horizontal ? availableHeight : extent;
		var secondWidth = horizontal ? remaining : availableWidth;
		var secondHeight = horizontal ? availableHeight : remaining;
		return SplitView(buildNode(first,
			context,
			firstPath,
			nodeKey + ":first",
			firstWidth,
			firstHeight,
			labelWidths),
			buildNode(second,
			context,
			secondPath,
			nodeKey + ":second",
			secondWidth,
			secondHeight,
			labelWidths),
			horizontal ? SplitOrientation.Horizontal : SplitOrientation.Vertical, SplitSide.Leading, extent, minimum,
			maximum, dividerExtent: divider, dividerHairline: true,
			onResize: next -> model.setSplitRatio(path, next / available));
	}

	static function selectedPanel(panelIds:Null<Array<String>>, activePanelId:Null<String>):Null<String>
		return activePanelId == null && panelIds != null && panelIds.length > 0 ? panelIds[0] : activePanelId;

	/**
	 * One pane: its tab strip and selected panel, as a component of its own for each selected panel. The pane keeps the
	 * others hidden, so returning to a tab finds its pane, and the panel's state, as it was.
	 */
	function paneView(panelIds:Array<String>,
			activePanelId:Null<String>,
			nodeKey:String,
			availableWidth:Float,
			labelWidths:DockTextWidthCache):View {
		var selected = selectedPanel(panelIds, activePanelId);
		var content = selected == null ? null : panelContents.get(selected);
		var keepable = content != null && content.observed;
		if (keepable) {
			var hash = paneKeyHash.reset();
			hash.addString(headerActionsRevision).addFloat(availableWidth);
			for (panelId in panelIds) {
				var descriptor = model.get(panelId);
				if (descriptor != null) {
					hash.addString(panelId)
						.addString(descriptor.title).addInt(descriptor.badgeCount).addInt(descriptor.icon == null ? -1
						: std.Hashing.hash(descriptor.icon)).addBool(descriptor.enabled)
						.addInt(std.Hashing.hash(descriptor.headerMode));
				}
			}
		}
		return DockPanePlacement(DockPaneView(this, panelIds, activePanelId, selected, nodeKey, availableWidth,
			labelWidths, keepable, paneKeyHash.a, paneKeyHash.b));
	}

	function panelView(panelId:String, availableWidth:Float):View {
		var scope = workspaceSlot;
		var descriptor = model.get(panelId);
		var content = panelContents.get(panelId);
		return descriptor == null ? Text("Missing panel: " + panelId)
			: content == null ? Text("Missing panel content: " + panelId)
			: DockPanelPlacement(DockPanelView(model, descriptor, content, availableWidth, scope, PanelsKey));
	}
}

/** A dock workspace's state while it is mounted: the drag in progress over its model, and its tab labels' widths. */
class DockWorkspaceState {
	internal private(set) var interaction:DockWorkspaceInteraction;
	internal final labelWidths = DockTextWidthCache();

	internal function new(internal private(set) var model:DockWorkspaceModel) {
		interaction = DockWorkspaceInteraction(model);
	}

	/** Follows the workspace's model: a new one starts a new interaction. */
	internal function bind(nextModel:DockWorkspaceModel):Void {
		if (model == nextModel) return;
		model = nextModel;
		interaction = DockWorkspaceInteraction(nextModel);
	}
}

/**
 * A panel's content, as a component keyed under the workspace rather than the split path to its pane, so a panel keeps
 * its state when the layout around it changes: a neighbour closing, or the panel moving to another split.
 */
private struct DockPanelView implements Component implements Equatable {
	/** The kind of component it is, "dock-panel". */
	public static final Kind = StyleType("dock-panel");

	final slot:Key;

	public function new(final model:DockWorkspaceModel,
			final descriptor:DockPanelDescriptor,
			final content:DockPanelContent,
			final availableWidth:Float,
			final workspaceSlot:Slot,
			final panelsKey:Key) {
		slot = Key("panel:" + descriptor.id);
	}

	public function kind():StyleType
		return Kind;

	/**
	 * A panel that observes what it reads is kept while its model and width are the same; any other builds again. Its
	 * callbacks belong to its model, even when another has a panel of the same ID.
	 */
	public function equals(other:DockPanelView):Bool {
		return content.observed && other.content.observed && model == other.model
			&& descriptor.id == other.descriptor.id && availableWidth == other.availableWidth;
	}

	/** Mounts the panel at its slot in the workspace, the same in whichever pane shows it. */
	internal function place(context:BuildContext):ViewRoot
		return context.withSlotAt(workspaceSlot.child(panelsKey), () -> context.buildKeyed(slot, this));

	public function body(context:BuildContext):ViewRoot {
		var observed = context.buildProbe != null;
		var preparationStarted = observed ? PlatformClock.now() : 0.0;
		var widthBuilder = content.buildWithWidth, builder = content.build;
		var view = widthBuilder != null ? widthBuilder(context,
			availableWidth) : builder != null ? builder(context) : null;
		if (view == null) view = Text("Panel returned no content: " + descriptor.id);
		var buildStarted = observed ? PlatformClock.now() : 0.0;
		var root = view.build(context);
		if (observed) {
			context.reportBuild("panel:" + descriptor.id,
				buildStarted - preparationStarted,
				PlatformClock.now() - buildStarted,
				root);
		}
		return root;
	}
}

/** One pane showing one selected panel; kept while its tab strip, panel and interaction are the same. */
private struct DockPaneView implements Stateful<DockPaneTargets> implements Equatable {
	/** The kind of component it is, "dock-pane". */
	public static final Kind = StyleType("dock-pane");

	/** Whether the selected panel observes what it reads, so the pane can be kept by its inputs. */
	final keepable:Bool;

	public function new(final workspace:DockWorkspaceBuild,
			final panelIds:Array<String>,
			final activePanelId:Null<String>,
			final selected:Null<String>,
			final nodeKey:String,
			final availableWidth:Float,
			final labelWidths:DockTextWidthCache,
			keepable:Bool,
			final keyA:Int,
			final keyB:Int) {
		this.keepable = keepable;
	}

	/** Length prefixes keep arbitrary panel IDs distinct from split-path components. */
	static function keyFor(nodeKey:String, selected:Null<String>):String
		return "pane:" + nodeKey.byteLength() + ":" + nodeKey + ":"
			+ (selected == null ? "-1:" : selected.byteLength() + ":" + selected);

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same DockPaneView. */
	public function equals(other:DockPaneView):Bool {
		return keepable && other.keepable && keyA == other.keyA && keyB == other.keyB
			&& activePanelId == other.activePanelId && workspace.model == other.workspace.model
			&& workspace.interaction == other.workspace.interaction;
	}

	/** Mounts the pane at the key of its node and selected panel, keeping its other panels' panes alive. */
	internal function place(context:BuildContext):ViewRoot {
		if (panelIds != null) {
			for (panelId in panelIds) {
				if (panelId != selected)
					context.keepAliveAt(Key(keyFor(nodeKey, panelId)), Kind);
			}
		}
		return context.buildKeyed(Key(keyFor(nodeKey, selected)), this);
	}

	public function createState(context:BuildContext):DockPaneTargets
		return DockPaneTargets();

	public function body(context:BuildContext, targets:DockPaneTargets):ViewRoot {
		targets.reset();
		workspace.interaction.dropTargets.addPane(targets);
		return workspace.paneContent(panelIds, activePanelId, context, nodeKey, availableWidth, labelWidths, targets)
			.build(context);
	}
}

private struct DockDropTargetView implements View implements Equatable {
	final child:Child;
	final interaction:Shared<DockWorkspaceInteraction>;
	final targets:Shared<DockPaneTargets>;

	public function new(child:View, interaction:DockWorkspaceInteraction, final targetPanelId:String,
			targets:DockPaneTargets) {
		if (child == null || interaction == null
			|| targetPanelId == null) {
			throw Exception("Dock drop target views require a child, interaction, and target");
		}
		this.child = Child(child);
		this.interaction = Shared(interaction);
		this.targets = Shared(targets);
	}

	public function build(context:BuildContext):ViewRoot {
		// The preview overlay goes on the child's root through a modifier: the child may be a component that owns it.
		var modifier = RootModifier();
		var interaction = this.interaction.value;
		var activePreview = interaction.preview;
		if (activePreview != null && !activePreview.outer && activePreview.targetPanelId == targetPanelId) {
			var previewStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 2
			};
			var previewNode = context.createNode(context.id("drop-preview:" + targetPanelId),
				LayoutVisualKind.Custom,
				previewStyle);
			previewNode.setStyleIdentity(StyleIdentity(DockWorkspace.DropPreviewType, targetPanelId));
			previewNode.hitTestSelf = false;
			previewNode.onPaint((canvas, geometry) -> {
				var preview = interaction.preview;
				if (preview == null || preview.outer || preview.targetPanelId != targetPanelId) return;
				paintDropOverlay(canvas, preview.zone, geometry.width, geometry.height);
			});
			modifier.add(previewNode);
		}
		var node = context.build(child.view, modifier);
		targets.value.setTarget(DockDropTarget(targetPanelId, node.node()));
		return node;
	}

	public static function paintDropOverlay(canvas:haxeon.ui.Canvas, zone:DockDropZone, width:Float,
			height:Float):Void {
		var rect = previewRect(zone, width, height);
		canvas.fillRectIfPositive(rect, Color.rgba(0.18, 0.52, 0.95, 0.22));
		var border = 2.0;
		var accent = Color.rgba(0.24, 0.60, 1.0, 0.85);
		canvas.fillRectIfPositive(Rect(rect.x, rect.y, rect.width, border), accent);
		canvas.fillRectIfPositive(Rect(rect.x, (rect.y + rect.height - border).max(rect.y), rect.width, border),
			accent);
		canvas.fillRectIfPositive(Rect(rect.x, rect.y, border, rect.height), accent);
		canvas.fillRectIfPositive(Rect((rect.x + rect.width - border).max(rect.x), rect.y, border, rect.height),
			accent);
	}

	static function previewRect(zone:DockDropZone, width:Float, height:Float):Rect {
		return switch (zone) {
			case DockDropZone.Center:
				Rect(width * 0.2, height * 0.2, width * 0.6, height * 0.6);
			case DockDropZone.TabBefore:
				Rect(0.0, 0.0, (width * 0.08).max(3.0), height);
			case DockDropZone.TabAfter:
				Rect((width * 0.92).max(0.0), 0.0, (width * 0.08).max(3.0), height);
			case DockDropZone.Left:
				Rect(0.0, 0.0, width * 0.25, height);
			case DockDropZone.Right:
				Rect(width * 0.75, 0.0, width * 0.25, height);
			case DockDropZone.Top:
				Rect(0.0, 0.0, width, height * 0.25);
			case DockDropZone.Bottom:
				Rect(0.0, height * 0.75, width, height * 0.25);
		};
	}
}

/** Component-isolated outer-edge drop overlay so `interaction.preview` only invalidates this overlay, never the whole workspace. */
private struct DockOuterDropOverlay implements Component implements Equatable {
	/** The kind of component it is, "dock-outer-drop-overlay". */
	public static final Kind = StyleType("dock-outer-drop-overlay");

	final interaction:DockWorkspaceInteraction;

	public function new(interaction:DockWorkspaceInteraction) this.interaction = interaction;

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same DockOuterDropOverlay. */
	public function equals(other:DockOuterDropOverlay):Bool {
		return interaction == other.interaction;
	}

	public function body(context:BuildContext):ViewRoot {
		var preview = interaction.preview;
		var activeZone:Null<DockDropZone> = preview != null && preview.outer ? preview.zone : null;
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			zIndex = 3
		};
		var node = context.createNode(context.rootId("outer-drop-preview"),
			activeZone == null ? LayoutVisualKind.Box : LayoutVisualKind.Custom,
			style);
		node.setStyleIdentity(StyleIdentity(DockWorkspace.DropPreviewType, "outer"));
		node.hitTestSelf = false;
		if (activeZone != null) {
			final paintedZone:DockDropZone = activeZone;
			node.onPaint((canvas, geometry) -> {
				DockDropTargetView.paintDropOverlay(canvas, paintedZone, geometry.width, geometry.height);
			});
		}
		return node;
	}
}

/** Bounded measured-width cache for tab labels during repeated workspace builds. */
/** What a tab label's measured width depends on; hashed and compared by field, so a new style field joins the key. */
private struct DockTextWidthKey implements Hashable {

	public function new(public final label:String, public final textStyle:TextStyle,
			public final paragraphStyle:ParagraphStyle) {}
}

private class DockTextWidthEntry {

	public function new(public final key:DockTextWidthKey, public final width:Float) {}
}

internal class DockTextWidthCache {
	static inline final MAX_ENTRIES:Int = 128;
	var fonts:Null<FontCollection>;
	final buckets:Map<Int, Array<DockTextWidthEntry>>;
	var entryCount:Int;

	public function new() {
		fonts = null;
		buckets = Map();
		entryCount = 0;
	}

	public function measure(fonts:FontCollection,
			label:String, textStyle:TextStyle, paragraphStyle:ParagraphStyle):Float {
		if (this.fonts != fonts) {
			this.fonts = fonts;
			buckets.clear();
			entryCount = 0;
		}
		var key = DockTextWidthKey(label, textStyle, paragraphStyle);
		var hash = std.Hashing.hash(key);
		var bucket = buckets.get(hash);
		if (bucket != null) {
			for (index in 0...bucket.length) {
				if (bucket[index].key == key) return bucket[index].width;
			}
		}
		var layout = TextLayout.create(fonts, label, 100000.0, textStyle, paragraphStyle);
		var width = layout.measure().width;
		layout.dispose();
		if (entryCount >= MAX_ENTRIES) {
			buckets.clear();
			entryCount = 0;
			bucket = null;
		}
		if (bucket == null) {
			bucket = [];
			buckets.set(hash, bucket);
		}
		bucket.push(DockTextWidthEntry(key, width));
		entryCount++;
		return width;
	}
}

/** Builds a panel's view. */
typedef DockPanelBuilder = (BuildContext) -> View;

/** Builds a panel's view for the width of its pane. */
typedef WidthAwareDockPanelBuilder = (BuildContext, Float) -> View;
/** Lazy view factory kept separate from the view-independent dock model. */
class DockPanelContent {
	/** The panel in the dock model whose view this builds. */
	public final panelId:String;
	/** Builds the panel when it has no `buildWithWidth`. */
	public final build:Null<DockPanelBuilder>;
	/** Builder for panels that adapt to their dock pane width; used in place of `build` when given. */
	public final buildWithWidth:Null<WidthAwareDockPanelBuilder>;
	/**
	 * Retain the panel by the observable fields and signals its build reads (and the widget state it uses),
	 * with no key: a read cannot be left out of a key that does not exist. See `observing`.
	 */
	public var observed:Bool = false;

	/** A panel retained by what its build observes; the preferred way to make a panel retained. */
	public static function observing(panelId:String, escaping build:DockPanelBuilder,
			?buildWithWidth:WidthAwareDockPanelBuilder):DockPanelContent {
		var content = DockPanelContent(panelId, build, buildWithWidth);
		content.observed = true;
		return content;
	}

	/** Like `observing`, for a panel that is always built at its pane width. */
	public static function observingWithWidth(panelId:String,
			escaping buildWithWidth:WidthAwareDockPanelBuilder):DockPanelContent {
		var content = DockPanelContent(panelId, null, buildWithWidth);
		content.observed = true;
		return content;
	}

	/**
	 * Content for the panel `panelId`, built by `build` or `buildWithWidth`. Throws when `panelId` is empty or there
	 * is no builder.
	 */
	public function new(panelId:String, build:Null<DockPanelBuilder>,
			?buildWithWidth:WidthAwareDockPanelBuilder) {
		if (panelId == null || panelId.isEmpty() || (build == null && buildWithWidth == null))
			throw Exception("Dock panel content requires a stable panel ID and builder");
		this.panelId = panelId;
		this.build = build;
		this.buildWithWidth = buildWithWidth;
	}
}

/** Places a dock pane at the key of its node and selected panel (`DockPaneView.place`), not at its caller's slot. */
private struct DockPanePlacement implements View implements Equatable {
	final pane:DockPaneView;

	public function new(pane:DockPaneView)
		this.pane = pane;

	public function build(context:BuildContext):ViewRoot
		return pane.place(context);
}

/** Places a dock panel at its slot in the workspace (`DockPanelView.place`), so it keeps its state across panes. */
private struct DockPanelPlacement implements View implements Equatable {
	final panel:DockPanelView;

	public function new(panel:DockPanelView)
		this.panel = panel;

	public function build(context:BuildContext):ViewRoot
		return panel.place(context);
}
