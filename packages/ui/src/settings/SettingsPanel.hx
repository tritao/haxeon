package haxeon.ui.settings;
import haxeon.ui.core.ViewRoot;
import std.json.JsonValue;

import haxeon.ui.core.UiEvent;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Child;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyInspector;
import haxeon.ui.settings.SettingsCatalog;
import haxeon.ui.settings.SettingsStore;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.text.Text;

/**
 * Editor-settings browser: a filter and Advanced switch over a category tree,
 * with the selected category's settings in a sectioned inspector.
 */
struct SettingsPanel implements View implements Equatable {
	/** The settings and where the user is in them, kept by the caller while the dialog is open. */
	public final controller:Shared<SettingsPanelController>;

	/** The width of the settings' label column, unless `compact`. */
	public final labelWidth:Float;

	/** Whether it lays out for a narrow window: the header stacked, and labels above their controls. */
	public final compact:Bool;

	/** A panel over `controller`. */
	public function new(controller:SettingsPanelController, labelWidth:Float = 260.0, compact:Bool = false) {
		this.controller = Shared(controller);
		this.labelWidth = labelWidth;
		this.compact = compact;
	}

	public function build(context:BuildContext):ViewRoot {
		var panel = controller.value;
		panel.follow();
		var headerStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 12.0
		};
		var searchStyle = LayoutStyle();
		searchStyle.width = LayoutAxis.grow();
		var searchNode:Null<ViewRoot> = null,
			categoryNode:Null<ViewRoot> = null,
			inspectorNode:Null<ViewRoot> = null;
		function firstControl(node:Null<ViewRoot>):Null<haxeon.ui.core.NodeId> {
			var first:Null<haxeon.ui.core.NodeId> = null;
			if (node != null) node.walk((child:haxeon.ui.core.NodeInfo) -> {
				if (first == null && child.focusable && child.enabled
					&& !child.hasStyleClass(PropertyInspector.SectionHeaderClass)
					&& child.styleType != "scrollbar-thumb"
					&& child.role != haxeon.ui.semantics.Semantics.AccessibilityRole.ScrollArea) first = child.id;
			});
			return first;
		}
		function focusRegion(node:Null<ViewRoot>):Bool {
			var target = firstControl(node);
			return target != null && context.requestFocus(target);
		}
		var search = SearchField(panel.filter, panel.setFilter, searchStyle, "Filter Settings",
			onSubmit: _ -> focusRegion(inspectorNode));
		var headerChildren:Array<Keyed> = [
			Keyed("filter", SettingsFocusRegion(search, node -> searchNode = node)),
			Keyed("modified", Toggle("Modified only", panel.modifiedOnly, panel.setModifiedOnly)),
			Keyed("advanced", Toggle("Advanced Settings", panel.showAdvanced, panel.setShowAdvanced))
		];
		if (compact) headerStyle.direction = LayoutDirection.TopToBottom;
		var header:View = compact ? Column(headerChildren, headerStyle) : Row(headerChildren,
			headerStyle);

		var treeStyle = fill();
		var tree = TreeView(panel.treeModel,
			treeStyle,
			null,
			400.0,
			panel.selectedCategory,
			panel.treeModel.groups(),
			panel.select);

		var inspectorView:View;
		var shown = panel.currentSections(), selected = panel.selectedCategory;
		if (shown == null || selected == null) {
			inspectorView = Text(panel.filter.isEmpty()
				? (panel.modifiedOnly ? "No modified settings." : "No settings.") : "No settings match \""
				+ panel.filter + "\".");
		} else {
			var inspectorStyle = fill();
			inspectorStyle.padding = Insets(12.0, 0.0, 4.0, 0.0);
			inspectorView = PropertyInspector(null, inspectorStyle, panel.editorRegistry,
				shown, null, SettingsCatalog.labelOf(selected) + " settings", labelWidth: compact ? 100 : labelWidth,
				stackedRows: compact, searchQuery: panel.filter);
		}

		var columnStyle = fill();
		columnStyle.childGap = 8.0;
		var children:Array<Keyed> = [
			Keyed("header", header),
			Keyed("body",
				compact ? compactBody(panel, SettingsFocusRegion(inspectorView, node -> inspectorNode = node),
				node -> categoryNode = node) : SplitView(SettingsFocusRegion(tree, node -> categoryNode = node),
				SettingsFocusRegion(inspectorView, node -> inspectorNode = node),
				resizableSide: SplitSide.Leading, extent: panel.treeWidth, minimumExtent: 140.0, maximumExtent: 420.0,
				dividerVisualExtent: 1.0, style: fill(), onResize: panel.setTreeWidth)),
			Keyed("status",
				Text(panel.catalog.store.lastError != null
				? panel.catalog.store.lastError
				: (shown == null ? 0 : countDescriptors(shown)) + " settings"
				+ " · Changes save automatically"))
		];
		var restart = panel.catalog.store.restartChanges();
		if (restart.length > 0 || panel.restartOnly) {
			var summaryStyle = LayoutStyle();
			summaryStyle.width = LayoutAxis.grow();
			if (restart.length > 0) children.push(Keyed("restart-summary",
				Text("Restart required for " + restart.length + (restart.length
				== 1 ? " changed setting: " : " changed settings: ")
				+ [for (setting in restart) setting.label].join(", "),
				summaryStyle,
				null,
				haxeon.ui.core.TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter))));
		}
		if (restart.length > 0 || panel.restartOnly) children.push(Keyed("restart-action",
			haxeon.ui.widgets.controls.Button(panel.restartOnly ? "Show all settings" : "Show changed settings",
			null,
			panel.restartOnly ? panel.showAllSettings : panel.showRestartChanges)));
		children.push(Keyed("keyboard-help",
			Text("F6 / Shift+F6: move between search, categories, and settings",
			null,
			context.theme.tokens.textSecondary,
			null,
			haxeon.ui.theme.TextRole.Caption)));
		var keys = haxeon.ui.core.RootModifier();
		keys.on(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, event -> {
			if (event.key == haxeon.ui.core.UiKey.F
				&& (event.modifiers.contains(haxeon.ui.core.UiEvent.UiModifier.Control)
				|| event.modifiers.contains(haxeon.ui.core.UiEvent.UiModifier.Super))) {
				if (focusRegion(searchNode)) {
					event.preventDefault();
					event.stopPropagation();
				}
				return;
			}
			var searchRoot = searchNode;
			var inSearch = searchRoot != null && searchRoot.contains(event.target);
			if (inSearch && event.key == haxeon.ui.core.UiKey.Down && event.modifiers.isEmpty()) {
				if (focusRegion(categoryNode)) {
					event.preventDefault();
					event.stopPropagation();
				}
				return;
			}
			if (event.key != haxeon.ui.core.UiKey.F6
				|| !event.modifiers.remove(haxeon.ui.core.UiEvent.UiModifier.Shift).isEmpty()) return;
			var regions = [searchNode, categoryNode, inspectorNode];
			var index = 0;
			for (i in 0...regions.length) {
				var region = regions[i];
				if (region != null && region.contains(event.target)) index = i;
			}
			var step = event.modifiers.contains(haxeon.ui.core.UiEvent.UiModifier.Shift) ? -1 : 1;
			for (offset in 1...4) if (focusRegion(regions[(index + step * offset + 6) % 3])) {
				event.preventDefault();
				event.stopPropagation();
				break;
			}
		}, UiEventPhase.Capture);
		var root = context.build(Column(children, columnStyle), keys);
		if (panel.focusSearchPending) {
			var target = firstControl(searchNode);
			if (target != null) {
				context.requestFocusAfterLayout(target);
				panel.focusSearchPending = false;
			}
		}
		return root;
	}

	static function countDescriptors(sections:Array<PropertyInspectorSection>):Int {
		var count = 0;
		for (section in sections) count += section.descriptors.length;
		return count;
	}

	function compactBody(panel:SettingsPanelController, inspector:View, escaping onCategory:ViewRoot->Void):View {
		var options = [for (category in panel.categories()) haxeon.ui.widgets.controls.Select.SelectOption(category,
			[for (part in category.split("/")) SettingsCatalog.labelOf(part)].join(" › ")
			+ " (" + panel.categoryCount(category) + ")",
			category)];
		var children:Array<Keyed> = [];
		var selected = panel.selectedCategory;
		if (options.length > 0 && selected != null) children.push(Keyed("category",
			SettingsFocusRegion(haxeon.ui.widgets.controls.Select(options, selected,
			panel.select),
			onCategory)));
		children.push(Keyed("inspector", inspector));
		var style = fill();
		style.childGap = 8;
		return Column(children, style);
	}

	static function fill():LayoutStyle {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.TopToBottom
		};
		return style;
	}
}

/**
 * What a `SettingsPanel` shows and where the user is in it: the filter, the switches, the selected category and the inspector's
 * sections. Keep one for as long as the dialog is open; every change calls `onChanged` so the host rebuilds.
 */
class SettingsPanelController implements Observable implements Disposable {

	/** The settings, their categories and their store. */
	public final catalog:SettingsCatalog;

	/** The search text; set with `setFilter`. */
	public private(set) var filter:String;

	/** Whether advanced settings are listed; set with `setShowAdvanced`. */
	public private(set) var showAdvanced:Bool;

	/** Whether only settings changed from their defaults are listed; set with `setModifiedOnly`. */
	public private(set) var modifiedOnly:Bool = false;

	/** Whether only changes waiting for a restart are listed; set with `showRestartChanges`. */
	public private(set) var restartOnly:Bool = false;
	@:unobservable internal var focusSearchPending:Bool = false;
	@:unobservable var storeRevision:Int = -1;
	@:unobservable var visibleCounts:Map<String, Int> = Map();
	/** The category shown on the right, or null when nothing matches. */
	public private(set) var selectedCategory:Null<String>;

	/** Called after every change of the panel's state, so the host rebuilds. */
	public final onChanged:Null<Void->Void>;

	/** The width of the category tree, which the user can drag; set with `setTreeWidth`. */
	@:unobservable public private(set) var treeWidth:Float;

	/** Which control edits each kind of setting; register the application's own here. */
	public final editorRegistry = haxeon.ui.properties.PropertyEditorRegistry();

	/** The store state where a settings panel remembers whether advanced settings are listed. */
	static inline var AdvancedState = "settings-panel:advanced";

	/** The store state where it remembers the selected category. */
	static inline var CategoryState = "settings-panel:category";

	@:unobservable internal final treeModel:SettingsTreeModel;
	@:unobservable var sections:Null<Array<PropertyInspectorSection>>;
	@:unobservable var sectionsKey:String;
	@:unobservable var unsubscribeStore:Null<Void->Void>;

	/** A controller over the settings in `store`. */
	public function new(store:SettingsStore, ?onChanged:Void->Void) {
		catalog = SettingsCatalog(store);
		filter = "";
		var advanced = store.getState(AdvancedState);
		showAdvanced = advanced != null && advanced.asBool() == true;
		selectedCategory = null;
		this.onChanged = onChanged;
		treeWidth = 220.0;
		treeModel = SettingsTreeModel();
		sections = null;
		sectionsKey = "";
		refresh();
		var saved = store.getState(CategoryState);
		var savedCategory = saved == null ? null : saved.asText();
		if (savedCategory != null) {
			var target = treeModel.categoryFor(savedCategory);
			if (target != null) selectedCategory = target;
		}
		unsubscribeStore = store.onChanged("", _ -> refresh());
	}

	/** Stops following the store; call when the panel closes. */
	public function dispose():Void {
		if (unsubscribeStore != null) {
			unsubscribeStore();
			unsubscribeStore = null;
		}
	}

	/** Moves keyboard focus to the search field in the next frame. */
	public function requestSearchFocus():Void {
		focusSearchPending = true;
		changed();
	}

	/** Include advanced restart changes and resets back to a default value. */
	public function showRestartChanges():Void {
		filter = "";
		modifiedOnly = false;
		showAdvanced = true;
		restartOnly = true;
		refresh();
	}

	/** Lists every setting again, after `showRestartChanges`. */
	public function showAllSettings():Void {
		restartOnly = false;
		refresh();
	}

	/** Filters the settings by `value`. */
	public function setFilter(value:String):Void {
		var next = value == null ? "" : value;
		if (next == filter) return;
		filter = next;
		refresh();
	}

	/** Lists or hides the advanced settings, remembering the choice in the store. */
	public function setShowAdvanced(value:Bool):Void {
		if (value == showAdvanced) return;
		showAdvanced = value;
		catalog.store.setState(AdvancedState, JsonValue.Bool(value));
		refresh();
	}

	/** Lists only the settings changed from their defaults, or all of them. */
	public function setModifiedOnly(value:Bool):Void {
		if (modifiedOnly == value) return;
		modifiedOnly = value;
		refresh();
	}

	/** Sets the width of the category tree, as the user drags its divider. */
	public function setTreeWidth(width:Float):Void {
		treeWidth = width;
		changed();
	}

	/** Selects a category, or the first category under a tree group such as "interface". */
	public function select(key:String):Void {
		var target = treeModel.categoryFor(key);
		if (target == null || target == selectedCategory) return;
		selectedCategory = target;
		catalog.store.setState(CategoryState, JsonValue.Text(target));
		changed();
	}

	/** Categories the tree lists for the current filter, in order. */
	public function categories():Array<String> return treeModel.categories.copy();

	/** How many of `category`'s settings the current filter shows. */
	public function categoryCount(category:String):Int {
		follow();
		var count = visibleCounts.get(category);
		return count == null ? 0 : count;
	}

	/**
	 * The inspector's sections for the selected category, or for every category while searching; made again only when the
	 * category, filter or switches change. Null when nothing is selected.
	 */
	public function currentSections():Null<Array<PropertyInspectorSection>> {
		follow();
		var selected = selectedCategory;
		if (selected == null) return null;
		var searching = !filter.trim().isEmpty() || restartOnly;
		var nextKey = selected + "|" + filter + "|" + showAdvanced
			+ "|" + modifiedOnly + "|" + restartOnly + "|"
			+ ((modifiedOnly || restartOnly) ? catalog.store.revision : 0);
		var current = sections;
		if (current == null || sectionsKey != nextKey) {
			var made:Array<PropertyInspectorSection> = [];
			for (category in searching ? categories() : [selected]) {
				for (section in catalog.sections(category, filter, showAdvanced, modifiedOnly)) {
					made.push(searching
						? PropertyInspectorSection(section.id,
						[for (part in category.split("/")) SettingsCatalog.labelOf(part)].join(" › ") + " — "
						+ section.label,
						section.descriptors) : section);
				}
			}
			current = made;
			sections = made;
			sectionsKey = nextKey;
		}
		return current.length == 0 ? null : current;
	}

	/** Catches up with changes to the store made since the last refresh. */
	internal function follow():Void
		if (storeRevision != catalog.store.revision)
			refresh();

	/** Recomputes the tree after the filter or Advanced switch changed, keeping the selection when it still matches. */
	function refresh():Void {
		storeRevision = catalog.store.revision;
		catalog.onlyPaths = restartOnly ? [for (setting in catalog.store.restartChanges()) setting.path] : null;
		visibleCounts = catalog.categoryCounts(filter, showAdvanced, modifiedOnly);
		treeModel.update(catalog.categories(filter, showAdvanced, modifiedOnly), visibleCounts, filter);
		if (selectedCategory == null || treeModel.categories.indexOf(selectedCategory)
			< 0) selectedCategory = treeModel.categories.length == 0 ? null : treeModel.categories[0];
		changed();
	}

	function changed():Void if (onChanged != null) onChanged();
}

/**
 * Two-level tree over category paths: groups are first path segments
 * ("interface"), leaves are categories ("interface/editor"). A one-segment
 * category such as "network" is a group and a category at once.
 */
private class SettingsTreeModel implements TreeViewModel {
	public private(set) var categories:Array<String>;
	var roots:Array<String>;
	var children:Map<String, Array<String>>;
	var counts:Map<String, Int> = Map();
	var query:String = "";
	var contentKey:String = "";

	public function new() {
		categories = [];
		roots = [];
		children = Map();
	}

	public function update(next:Array<String>, nextCounts:Map<String, Int>, filter:String):Void {
		var nextKey = [for (category in next) category + ":" + nextCounts.get(category)].join("\n") + "|" + filter;
		if (nextKey == contentKey) return;
		contentKey = nextKey;
		counts = nextCounts;
		query = filter;
		categories = next.copy();
		roots = [];
		children = Map();
		for (category in categories) {
			var root = category.split("/")[0];
			var members = children.get(root);
			if (members == null) {
				roots.push(root);
				members = [];
				children.set(root, members);
			}
			if (category != root) members.push(category);
		}
	}

	public function groups():Array<String> return roots.copy();

	/** The category a tree key stands for: itself, or a group's first category. */
	public function categoryFor(key:String):Null<String> {
		if (categories.indexOf(key) >= 0) return key;
		var under = children.get(key);
		return under == null || under.length == 0 ? null : under[0];
	}

	public function rootCount():Int return roots.length;

	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata> {
		var result:Array<TreeRootMetadata> = [];
		var first = start < 0 ? 0 : start;
		var last = roots.length.min(first + count);
		for (index in first...last) result.push(TreeRootMetadata(roots[index], true));
		return result;
	}

	public function rootKeyAt(index:Int):String {
		if (index < 0 || index >= roots.length) throw Exception("Settings tree root index is out of range");
		return roots[index];
	}

	public function childCount(parentKey:String):Int {
		var under = children.get(parentKey);
		return under == null ? 0 : under.length;
	}

	public function childKeyAt(parentKey:String, index:Int):String {
		var under = children.get(parentKey);
		if (under == null || index < 0
			|| index >= under.length) throw Exception("Settings tree child index is out of range");
		return under[index];
	}

	public function initiallyExpanded(_key:String):Bool return true;

	public function estimatedExtent():Float return 28.0;

	public function extentIsUniform():Bool return true;

	public function extentAt(_key:String):Float return 28.0;

	public function buildItem(key:String):View {
		var count = 0;
		for (category in categories) if (category == key || category.startsWith(key + "/")) {
			var value = counts.get(category);
			if (value != null) count += value;
		}
		return haxeon.ui.widgets.text.HighlightedText(SettingsCatalog.labelOf(key) + " (" + count + ")", query);
	}

	public function accessibleLabel(key:String):Null<String> return SettingsCatalog.labelOf(key);

	public function cacheKey():String return contentKey;
}

private struct SettingsFocusRegion implements View implements Equatable {
	final child:Child;
	final built:Builder<ViewRoot->Void>;
	public function new(child:View, escaping built:ViewRoot->Void) {
		this.child = Child(child);
		this.built = Builder(built);
	}
	public function build(context:BuildContext):ViewRoot {
		var node = child.view.build(context);
		built.call(node);
		return node;
	}
}
