package shell;

import ExplorerCatalog;
import ExplorerPage;
import UiExplorer;
import components.SectionHeader;
import components.ShowcaseKit;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;

/**
 * Search and navigation surface for the Explorer's page catalog, as a component of its own: it reads the selected page and
 * the search text, so opening a page builds it again (keeping the entries whose selection is unchanged) and not the
 * explorer's root.
 */
struct CatalogSidebar implements Component implements Equatable {
	public static final Kind = StyleType("catalog-sidebar");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return content(explorer.value).build(context);

	static function content(explorer:UiExplorer):Column {
		var tokens = explorer.context.buildContext.theme.tokens;
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(14.0, 18.0, 14.0, 18.0),
			childGap = 8.0,
			background = explorer.paletteSidebar()
		};
		var children:Array<Keyed> = [explorer.keyed("catalog-label", explorer.label("COMPONENT CATALOG"))];
		var searchStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(38.0),
			padding = Insets(10.0, 7.0, 10.0, 7.0),
			childGap = 8.0,
			background = tokens.surfaceSunken
		};
		searchStyle.radius = CornerRadii.all(6.0);
		var search = SearchField(explorer.state.searchText, value -> {
			explorer.state.searchText = value;
		}, searchStyle, "Search…", label: "Search components");
		children.push(explorer.keyed("search", search));
		var navItems:Array<Keyed> = [];
		var lastGroup:Null<String> = null;
		for (page in ExplorerCatalog.all()) {
			if (!explorer.state.searchText.isEmpty()
				&& !ExplorerCatalog.matches(page, explorer.state.searchText)) {
				continue;
			}
			if (lastGroup != page.group) {
				lastGroup = page.group;
				navItems.push(SectionHeader.build("group-" + page.group, ExplorerCatalog.groupTitle(page.group)));
			}
			appendNav(explorer, navItems, page);
		}
		if (navItems.length == 0) {
			var emptyStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(8.0, 16.0, 8.0, 16.0),
				childGap = 8.0
			};
			var clearStyle = LayoutStyle {height = LayoutAxis.fixed(32.0), padding = Insets(10.0, 6.0, 10.0, 6.0)};
			navItems.push(explorer.keyed("empty-search",
				Column([explorer.keyed("empty-title", explorer.text("No matching pages", tokens.textPrimary)),
				explorer.keyed("empty-copy",
				explorer.caption('No catalog entries match "${explorer.state.searchText}".')),
				explorer.keyed("empty-clear", ShowcaseKit.button(explorer, "Clear search", "clear-search", () -> {
					explorer.state.searchText = "";
				}, false, true, null, clearStyle))], emptyStyle)));
		}
		var navStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 6.0};
		var navScrollStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			clipVertical = true
		};
		children.push(explorer.keyed("catalog-navigation",
			ScrollView(Column(navItems, navStyle),
			navScrollStyle,
			ScrollAxis.Vertical)));
		return Column(children, style);
	}

	static function appendNav(explorer:UiExplorer, children:Array<Keyed>, page:ExplorerPage):Void {
		children.push(explorer.keyed("nav-" + page.id,
			CatalogNavItem(explorer, page, explorer.state.selectedPage == page.id, explorer.width < 760.0)));
	}

	internal static function buildNavButton(explorer:UiExplorer, page:ExplorerPage, selected:Bool,
			compact:Bool):Button {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(36.0),
			padding = Insets(10.0, 8.0, 10.0, 8.0)
		};
		var navigationTitle = compact ? page.compactTitle : page.title;
		var badge:Null<View> = isDesktopOnlyOnWeb(explorer, page.id) ? desktopBadge(explorer) : null;
		if (badge != null) {
			style.childGap = 6.0;
			style.childDistribution = LayoutDistribution.SpaceBetween;
		}
		return Button(navigationTitle, style, () -> {
			explorer.openPage(page.id);
		}, variant: ButtonVariant.Navigation, selected:, trailingView: badge, ellipsizeLabel: true);
	}

	static function isDesktopOnlyOnWeb(explorer:UiExplorer, pageId:String):Bool {
		#if wasm
		if (pageId == "window-chrome")
			return true;
		if (pageId == "webview")
			return !explorer.webViewAvailable();
		#end
		return false;
	}

	static function desktopBadge(explorer:UiExplorer):View {
		var tokens = explorer.context.buildContext.theme.tokens;
		var badgeStyle = LayoutStyle {
			width = LayoutAxis.fit(),
			height = LayoutAxis.fit(),
			background = tokens.surfaceSunken
		};
		badgeStyle.radius = CornerRadii.all(4.0);
		return Padding(Text("Desktop", null, tokens.textSecondary, null, TextRole.Caption),
			Insets(6.0, 2.0, 6.0, 2.0), badgeStyle);
	}
}

/** Thin equatable wrapper so unchanged sidebar entries skip constructing a full `Button` description on page switches. */
private struct CatalogNavItem implements Component implements Equatable {
	public static final Kind = StyleType("catalog-nav-item");

	final explorer:Shared<UiExplorer>;
	final page:Shared<ExplorerPage>;
	final selected:Bool;
	final compact:Bool;

	public function new(explorer:UiExplorer, page:ExplorerPage, selected:Bool, compact:Bool) {
		this.explorer = Shared(explorer);
		this.page = Shared(page);
		this.selected = selected;
		this.compact = compact;
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return context.build(CatalogSidebar.buildNavButton(explorer.value, page.value, selected, compact));
}
