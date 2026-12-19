package haxeon.ui.docking;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.widgets.Keyed;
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
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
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
	public static final Kind = new StyleType("dock-workspace");

	/** The style type of the node it draws, "dock-drop-preview". */
	public static final DropPreviewType = new StyleType("dock-drop-preview");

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
	public final headerActions:Null<Array<String>->String->Null<View>>;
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
			?headerActions:Array<String>->String->Null<View>,
			headerActionsRevision:String = "",
			?expandedGroup:Array<String>,
			?hiddenPanels:Array<String>,
			?zoomedPanel:String) {
		if (model == null) throw new Exception("Dock workspaces require model");
		this.model = model;
		this.style = defaultStyle().overriddenBy(style);
		this.panelContents = new Map();
		if (panelContents != null) for (content in panelContents) {
			if (content == null
				|| this.panelContents.exists(content.panelId))
				throw new Exception("Dock workspace panel content IDs must be unique");
			this.panelContents.set(content.panelId, content);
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
			|| !sameIds(hiddenPanels, other.hiddenPanels) || std.Diff.mask(style, other.style) != 0) return false;
		for (id => content in panelContents) if (other.panelContents.get(id) != content) return false;
		for (id in other.panelContents.keys()) if (!panelContents.exists(id)) return false;
		return true;
	}

	static function sameIds(a:Null<Array<String>>, b:Null<Array<String>>):Bool {
		if (a == null || b == null) return a == b;
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (a[index] != b[index]) return false;
		return true;
	}

	public function createState(context:BuildContext):DockWorkspaceState
		return new DockWorkspaceState(model);

	public function body(context:BuildContext, mount:DockWorkspaceState):ViewRoot {
		mount.bind(model);
		return new DockWorkspaceBuild(this, mount.interaction, context.currentSlot()).build(context, mount.labelWidths);
	}

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

}

/**
 * One run of a workspace's body: the description, its mount's drag and the slot it builds in. Its panes build their
 * content with it again when they run by themselves.
 */
private class DockWorkspaceBuild {
	/** Where the workspace keeps its panels, apart from the split path to their panes. */
	static final PanelsKey = new Key("dock-panels");

	internal final model:DockWorkspaceModel;
	final style:LayoutStyle;
	final availableHeight:Null<Float>;
	final availableWidth:Null<Float>;
	final headerActions:Null<Array<String>->String->Null<View>>;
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
	final paneKeyHash = new KeyHash();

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
		if (zoomed != null && model.isOpen(zoomed) && hiddenPanels.indexOf(zoomed) < 0) {
			var leaf = model.root.subtreeFor(zoomed);
			if (leaf != null) {
				effectiveRoot = leaf;
				isZoomed = true;
			}
		}
		if (isZoomed) {
			context.withSlotAt(baseSlot.child(PanelsKey), () -> {
				for (id in model.root.panelIds())
					if (!effectiveRoot.contains(id)) context.keepAliveAt(new Key("panel:" + id), DockPanelView.Kind);
			});
		}
		var content = buildNode(effectiveRoot,
			context,
			[],
			"layout",
			availableWidth == null ? context.viewportWidth : availableWidth,
			availableHeight == null ? context.viewportHeight : availableHeight,
			labelWidths);
		var layout = new SizedBox(content, LayoutAxis.grow(), LayoutAxis.grow());
		var columnChildren:Array<Keyed> = [new Keyed("content", layout)];
		if (interaction.draggingPanelId != null)
			columnChildren.push(new Keyed("outer-drop-preview", new DockOuterDropOverlay(interaction)));
		var root = new Column(columnChildren, style).build(context);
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
		if (node == null) return new Text("No dock layout");
		switch (node) {
			case DockNode.Empty:
				return new Text("No panels");
			case DockNode.Panel(panelId):
				if (hiddenPanels.indexOf(panelId) >= 0) return new haxeon.ui.widgets.layout.Spacer(LayoutAxis.fixed(0),
					LayoutAxis.fixed(0));
				return paneView([panelId], panelId, nodeKey, availableWidth, labelWidths);
			case DockNode.Tabs(panelIds, activePanelId):
				if (hiddenPanels.length > 0) {
					panelIds = panelIds == null ? [] : [for (id in panelIds) if (hiddenPanels.indexOf(id) < 0) id];
					if (panelIds.length == 0) return new haxeon.ui.widgets.layout.Spacer(LayoutAxis.fixed(0),
						LayoutAxis.fixed(0));
					if (panelIds.indexOf(activePanelId) < 0) activePanelId = panelIds[0];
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
		return selected == null ? tabs : new DockDropTargetView(tabs, interaction, selected, targets);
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
		if (panelIds != null) for (panelId in panelIds) {
			var descriptor = model.get(panelId);
			if (descriptor != null) visiblePanels.push(descriptor);
		}
		var selectedId = activePanelId == null && visiblePanels.length > 0 ? visiblePanels[0].id : activePanelId;
		if (visiblePanels.length == 1
			&& visiblePanels[0].headerMode == DockPanelHeaderMode.Content)
			return panelView(visiblePanels[0].id, availableWidth);
		var allWidth = (visiblePanels.length - 1).max(0) * 4.0;
		var selectedWidth = allWidth;
		for (descriptor in visiblePanels) {
			var iconWidth = 20.0 + (descriptor.icon == null ? 0.0 : 14.0);
			var labelWidth = tabLabelWidth(descriptor.title, context, labelWidths);
			var badgeWidth = descriptor.badgeCount > 0
				? 28.0 + '${descriptor.badgeCount}'.codePointCount() * 6 : 0.0;
			var labelledWidth = badgeWidth + iconWidth + (descriptor.icon == null ? 0.0 : 8.0) + labelWidth;
			allWidth += labelledWidth;
			selectedWidth += descriptor.id == selectedId
				|| descriptor.icon == null ? labelledWidth : iconWidth + badgeWidth;
		}
		var showAllLabels = visiblePanels.length <= 1 || allWidth <= availableWidth;
		var showSelectedLabel = showAllLabels || selectedWidth <= availableWidth;
		for (descriptor in visiblePanels) {
			items.push(new TabItem(descriptor.id,
				descriptor.title,
				panelView(descriptor.id, availableWidth),
				descriptor.enabled,
				descriptor.icon,
				!showAllLabels && descriptor.icon != null
				&& (descriptor.id != selectedId || !showSelectedLabel) ? "" : null,
				descriptor.badgeCount));
		}
		var onTabHeaderBuilt:String->RenderNode->Void = (panelId, node) -> {
			targets.addTabTarget(new DockTabDropTarget(panelId, node));
			// Preview changes invalidate the pane through the tracked interaction fields. A node that has nothing to paint
			// until then does not need its own layout, style and paint callback in every idle tab header.
			var tabPreview = interaction.preview;
			if (tabPreview == null || tabPreview.targetPanelId != panelId
				|| (tabPreview.zone != DockDropZone.TabBefore && tabPreview.zone != DockDropZone.TabAfter)) return;
			var indicatorStyle = new LayoutStyle {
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
					|| (preview.zone != DockDropZone.TabBefore && preview.zone != DockDropZone.TabAfter)) return;
				var indicatorWidth = (geometry.width * 0.08).clamp(2.0, 4.0);
				var x = preview.zone == DockDropZone.TabBefore ? 0.0 : (geometry.width - indicatorWidth).max(0.0);
				canvas.fillRectIfPositive(new Rect(x, 0.0, indicatorWidth, geometry.height),
					Color.rgba(0.18, 0.52, 0.95, 0.9));
			});
			node.add(indicator);
		};
		// The panel follows its split pane even when the active content has a larger intrinsic width.
		var tabsStyle = new LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom,
			childGap = 0.0
		};
		return new haxeon.ui.widgets.controls.Tabs(items, activePanelId ?? "", next -> model.activate(next),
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
			case Panel(id): group.indexOf(id) >= 0;
			case Tabs(ids, _):
				if (ids != null) for (id in ids) if (group.indexOf(id) < 0) return false;
				true;
			case Split(_, _, first, second): allPanelsInGroup(first, group) && allPanelsInGroup(second, group);
		};
	}

	function tabLabelWidth(label:String, context:BuildContext, labelWidths:DockTextWidthCache):Float {
		var fonts = context.fonts;
		if (fonts == null) return label.codePointCount() * 8.0;
		var style = context.resolveStyle(Text.roleTarget(TextRole.Button), null);
		return labelWidths.measure(fonts, label, style.textStyle().withFontSize(context.theme.tokens.tabHeaderFontSize),
			style.paragraphStyle());
	}

	function hasPresentedPanel(node:DockNode):Bool {
		return switch (node) {
			case Empty: false;
			case Panel(id): hiddenPanels.indexOf(id) < 0;
			case Tabs(ids, _):
				if (ids != null) for (id in ids) if (hiddenPanels.indexOf(id) < 0) return true;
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
			if (!hasPresentedPanel(first)) return buildNode(second,
				context,
				secondPath,
				nodeKey + ":second",
				availableWidth,
				availableHeight,
				labelWidths);
			if (!hasPresentedPanel(second)) return buildNode(first,
				context,
				firstPath,
				nodeKey + ":first",
				availableWidth,
				availableHeight,
				labelWidths);
		}
		if (axis == DockSplitAxis.Vertical && expandedGroup != null) {
			var firstMatches = matchesExpandedGroup(first);
			var secondMatches = matchesExpandedGroup(second);
			if (secondMatches && !firstMatches) return buildNode(second,
				context,
				secondPath,
				nodeKey + ":second",
				availableWidth,
				availableHeight,
				labelWidths);
			if (firstMatches && !secondMatches) return buildNode(first,
				context,
				firstPath,
				nodeKey + ":first",
				availableWidth,
				availableHeight,
				labelWidths);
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
		return new SplitView(buildNode(first,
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
				if (descriptor != null) hash.addString(panelId)
					.addString(descriptor.title).addInt(descriptor.badgeCount).addInt(descriptor.icon == null ? -1
					: std.Hashing.hash(descriptor.icon)).addBool(descriptor.enabled)
					.addInt(std.Hashing.hash(descriptor.headerMode));
			}
		}
		return new DockPanePlacement(new DockPaneView(this, panelIds, activePanelId, selected, nodeKey, availableWidth,
			labelWidths, keepable, paneKeyHash.a, paneKeyHash.b));
	}

	function panelView(panelId:String, availableWidth:Float):View {
		var scope = workspaceSlot;
		var descriptor = model.get(panelId);
		var content = panelContents.get(panelId);
		return descriptor == null ? new Text("Missing panel: " + panelId)
			: content == null ? new Text("Missing panel content: " + panelId)
			: new DockPanelPlacement(new DockPanelView(model, descriptor, content, availableWidth, scope, PanelsKey));
	}
}

/** A dock workspace's state while it is mounted: the drag in progress over its model, and its tab labels' widths. */
class DockWorkspaceState {
	internal var model(default, null):DockWorkspaceModel;
	internal var interaction(default, null):DockWorkspaceInteraction;
	internal final labelWidths = new DockTextWidthCache();

	internal function new(model:DockWorkspaceModel) {
		this.model = model;
		interaction = new DockWorkspaceInteraction(model);
	}

	/** Follows the workspace's model: a new one starts a new interaction. */
	internal function bind(nextModel:DockWorkspaceModel):Void {
		if (model == nextModel) return;
		model = nextModel;
		interaction = new DockWorkspaceInteraction(nextModel);
	}
}

/**
 * A panel's content, as a component keyed under the workspace rather than the split path to its pane, so a panel keeps
 * its state when the layout around it changes: a neighbour closing, or the panel moving to another split.
 */
private struct DockPanelView implements Component implements Equatable {
	/** The kind of component it is, "dock-panel". */
	public static final Kind = new StyleType("dock-panel");

	final model:DockWorkspaceModel;
	final descriptor:DockPanelDescriptor;
	final content:DockPanelContent;
	final availableWidth:Float;
	final workspaceSlot:Slot;
	final panelsKey:Key;
	final slot:Key;

	public function new(model:DockWorkspaceModel,
			descriptor:DockPanelDescriptor,
			content:DockPanelContent,
			availableWidth:Float,
			workspaceSlot:Slot,
			panelsKey:Key) {
		this.model = model;
		this.descriptor = descriptor;
		this.content = content;
		this.availableWidth = availableWidth;
		this.workspaceSlot = workspaceSlot;
		this.panelsKey = panelsKey;
		slot = new Key("panel:" + descriptor.id);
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
		if (view == null) view = new Text("Panel returned no content: " + descriptor.id);
		var buildStarted = observed ? PlatformClock.now() : 0.0;
		var root = view.build(context);
		if (observed) context.reportBuild("panel:" + descriptor.id,
			buildStarted - preparationStarted,
			PlatformClock.now() - buildStarted,
			root);
		return root;
	}
}

/** One pane showing one selected panel; kept while its tab strip, panel and interaction are the same. */
private struct DockPaneView implements Stateful<DockPaneTargets> implements Equatable {
	/** The kind of component it is, "dock-pane". */
	public static final Kind = new StyleType("dock-pane");

	final workspace:DockWorkspaceBuild;
	final panelIds:Array<String>;
	final activePanelId:Null<String>;
	final selected:Null<String>;
	final nodeKey:String;
	final availableWidth:Float;
	final labelWidths:DockTextWidthCache;
	/** Whether the selected panel observes what it reads, so the pane can be kept by its inputs. */
	final keepable:Bool;
	final keyA:Int;
	final keyB:Int;

	public function new(workspace:DockWorkspaceBuild,
			panelIds:Array<String>,
			activePanelId:Null<String>,
			selected:Null<String>,
			nodeKey:String,
			availableWidth:Float,
			labelWidths:DockTextWidthCache,
			keepable:Bool,
			keyA:Int,
			keyB:Int) {
		this.workspace = workspace;
		this.panelIds = panelIds;
		this.activePanelId = activePanelId;
		this.selected = selected;
		this.nodeKey = nodeKey;
		this.availableWidth = availableWidth;
		this.labelWidths = labelWidths;
		this.keepable = keepable;
		this.keyA = keyA;
		this.keyB = keyB;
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
		if (panelIds != null) for (panelId in panelIds) if (panelId != selected)
			context.keepAliveAt(new Key(keyFor(nodeKey, panelId)), Kind);
		return context.buildKeyed(new Key(keyFor(nodeKey, selected)), this);
	}

	public function createState(context:BuildContext):DockPaneTargets
		return new DockPaneTargets();

	public function body(context:BuildContext, targets:DockPaneTargets):ViewRoot {
		targets.reset();
		workspace.interaction.dropTargets.addPane(targets);
		return workspace.paneContent(panelIds, activePanelId, context, nodeKey, availableWidth, labelWidths, targets)
			.build(context);
	}
}

private class DockDropTargetView implements View {
	final child:View;
	final interaction:DockWorkspaceInteraction;
	final targetPanelId:String;
	final targets:DockPaneTargets;

	public function new(child:View, interaction:DockWorkspaceInteraction, targetPanelId:String,
			targets:DockPaneTargets) {
		if (child == null || interaction == null
			|| targetPanelId == null)
			throw new Exception("Dock drop target views require a child, interaction, and target");
		this.child = child;
		this.interaction = interaction;
		this.targetPanelId = targetPanelId;
		this.targets = targets;
	}

	public function build(context:BuildContext):ViewRoot {
		// The preview overlay goes on the child's root through a modifier: the child may be a component that owns it.
		var modifier = new RootModifier();
		var activePreview = interaction.preview;
		if (activePreview != null && !activePreview.outer && activePreview.targetPanelId == targetPanelId) {
			var previewStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 2
			};
			var previewNode = context.createNode(context.id("drop-preview:" + targetPanelId),
				LayoutVisualKind.Custom,
				previewStyle);
			previewNode.setStyleIdentity(new StyleIdentity(DockWorkspace.DropPreviewType, targetPanelId));
			previewNode.hitTestSelf = false;
			previewNode.onPaint((canvas, geometry) -> {
				var preview = interaction.preview;
				if (preview == null || preview.outer || preview.targetPanelId != targetPanelId) return;
				paintDropOverlay(canvas, preview.zone, geometry.width, geometry.height);
			});
			modifier.add(previewNode);
		}
		var node = context.build(child, modifier);
		targets.setTarget(new DockDropTarget(targetPanelId, node.node()));
		return node;
	}

	public static function paintDropOverlay(canvas:haxeon.ui.Canvas, zone:DockDropZone, width:Float,
			height:Float):Void {
		var rect = previewRect(zone, width, height);
		canvas.fillRectIfPositive(rect, Color.rgba(0.18, 0.52, 0.95, 0.22));
		var border = 2.0;
		var accent = Color.rgba(0.24, 0.60, 1.0, 0.85);
		canvas.fillRectIfPositive(new Rect(rect.x, rect.y, rect.width, border), accent);
		canvas.fillRectIfPositive(new Rect(rect.x, (rect.y + rect.height - border).max(rect.y), rect.width, border),
			accent);
		canvas.fillRectIfPositive(new Rect(rect.x, rect.y, border, rect.height), accent);
		canvas.fillRectIfPositive(new Rect((rect.x + rect.width - border).max(rect.x), rect.y, border, rect.height),
			accent);
	}

	static function previewRect(zone:DockDropZone, width:Float, height:Float):Rect {
		return switch (zone) {
			case DockDropZone.Center:
				new Rect(width * 0.2, height * 0.2, width * 0.6, height * 0.6);
			case DockDropZone.TabBefore:
				new Rect(0.0, 0.0, (width * 0.08).max(3.0), height);
			case DockDropZone.TabAfter:
				new Rect((width * 0.92).max(0.0), 0.0, (width * 0.08).max(3.0), height);
			case DockDropZone.Left:
				new Rect(0.0, 0.0, width * 0.25, height);
			case DockDropZone.Right:
				new Rect(width * 0.75, 0.0, width * 0.25, height);
			case DockDropZone.Top:
				new Rect(0.0, 0.0, width, height * 0.25);
			case DockDropZone.Bottom:
				new Rect(0.0, height * 0.75, width, height * 0.25);
		};
	}
}

/** Component-isolated outer-edge drop overlay so `interaction.preview` only invalidates this overlay, never the whole workspace. */
private struct DockOuterDropOverlay implements Component implements Equatable {
	/** The kind of component it is, "dock-outer-drop-overlay". */
	public static final Kind = new StyleType("dock-outer-drop-overlay");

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
		var style = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			zIndex = 3
		};
		var node = context.createNode(context.rootId("outer-drop-preview"),
			activeZone == null ? LayoutVisualKind.Box : LayoutVisualKind.Custom,
			style);
		node.setStyleIdentity(new StyleIdentity(DockWorkspace.DropPreviewType, "outer"));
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
	public final label:String;
	public final textStyle:TextStyle;
	public final paragraphStyle:ParagraphStyle;

	public function new(label:String, textStyle:TextStyle, paragraphStyle:ParagraphStyle) {
		this.label = label;
		this.textStyle = textStyle;
		this.paragraphStyle = paragraphStyle;
	}
}

private class DockTextWidthEntry {
	public final key:DockTextWidthKey;
	public final width:Float;

	public function new(key:DockTextWidthKey, width:Float) {
		this.key = key;
		this.width = width;
	}
}

internal class DockTextWidthCache {
	static inline var MAX_ENTRIES:Int = 128;
	var fonts:Null<FontCollection>;
	final buckets:Map<Int, Array<DockTextWidthEntry>>;
	var entryCount:Int;

	public function new() {
		fonts = null;
		buckets = new Map();
		entryCount = 0;
	}

	public function measure(fonts:FontCollection,
			label:String, textStyle:TextStyle, paragraphStyle:ParagraphStyle):Float {
		if (this.fonts != fonts) {
			this.fonts = fonts;
			buckets.clear();
			entryCount = 0;
		}
		var key = new DockTextWidthKey(label, textStyle, paragraphStyle);
		var hash = std.Hashing.hash(key);
		var bucket = buckets.get(hash);
		if (bucket != null) for (index in 0...bucket.length) if (bucket[index].key == key) return bucket[index].width;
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
		bucket.push(new DockTextWidthEntry(key, width));
		entryCount++;
		return width;
	}
}

/** Builds a panel's view. */
typedef DockPanelBuilder = BuildContext->View;

/** Builds a panel's view for the width of its pane. */
typedef WidthAwareDockPanelBuilder = BuildContext->Float->View;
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
	public static function observing(panelId:String, @:escaping build:DockPanelBuilder,
			?buildWithWidth:WidthAwareDockPanelBuilder):DockPanelContent {
		var content = new DockPanelContent(panelId, build, buildWithWidth);
		content.observed = true;
		return content;
	}

	/** Like `observing`, for a panel that is always built at its pane width. */
	public static function observingWithWidth(panelId:String,
			@:escaping buildWithWidth:WidthAwareDockPanelBuilder):DockPanelContent {
		var content = new DockPanelContent(panelId, null, buildWithWidth);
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
			throw new Exception("Dock panel content requires a stable panel ID and builder");
		this.panelId = panelId;
		this.build = build;
		this.buildWithWidth = buildWithWidth;
	}
}

/** Places a dock pane at the key of its node and selected panel (`DockPaneView.place`), not at its caller's slot. */
private class DockPanePlacement implements View {
	final pane:DockPaneView;

	public function new(pane:DockPaneView)
		this.pane = pane;

	public function build(context:BuildContext):ViewRoot
		return pane.place(context);
}

/** Places a dock panel at its slot in the workspace (`DockPanelView.place`), so it keeps its state across panes. */
private class DockPanelPlacement implements View {
	final panel:DockPanelView;

	public function new(panel:DockPanelView)
		this.panel = panel;

	public function build(context:BuildContext):ViewRoot
		return panel.place(context);
}
