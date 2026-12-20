package shell;

import ExplorerCatalog;
import ExplorerPage;
import UiExplorer;
import components.SectionHeader;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollView;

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
			childGap = 8.0
		};
		searchStyle.radiusTopLeft = searchStyle.radiusTopRight = 6.0;
		searchStyle.radiusBottomLeft = searchStyle.radiusBottomRight = 6.0;
		searchStyle.background = explorer.state.lightTheme ? UiExplorer.color(0.91, 0.93, 0.97) : UiExplorer.color(0.09,
			0.12,
			0.18);
		var search = SearchField(explorer.state.searchText, value -> {
			explorer.state.searchText = value;
		}, searchStyle, "Search…", label: "Search components");
		children.push(explorer.keyed("search", search));
		var navItems:Array<Keyed> = [];
		var lastGroup:Null<String> = null;
		for (page in ExplorerCatalog.all()) {
			if (explorer.state.searchText.length > 0
				&& !ExplorerCatalog.matches(page, explorer.state.searchText)) continue;
			if (lastGroup != page.group) {
				lastGroup = page.group;
				navItems.push(SectionHeader.build("group-" + page.group, ExplorerCatalog.groupTitle(page.group)));
			}
			appendNav(explorer, navItems, page);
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
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(36.0),
			padding = Insets(10.0, 8.0, 10.0, 8.0)
		};
		var navigationTitle = explorer.width < 760.0 ? page.compactTitle : page.title;
		var item = Button(navigationTitle, style, () -> {
			explorer.openPage(page.id);
		}, variant: ButtonVariant.Navigation, selected: explorer.state.selectedPage == page.id);
		children.push(explorer.keyed("nav-" + page.id, item));
	}
}
