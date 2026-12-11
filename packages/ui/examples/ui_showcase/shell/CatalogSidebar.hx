package shell;

import ExplorerCatalog;
import ExplorerPage;
import UiExplorer;
import components.SectionHeader;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ValueView;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollView;

/**
 * Search and navigation surface for the Explorer's page catalog, as a component of its own: it reads the selected page and
 * the search text, so opening a page builds it again (keeping the entries whose selection is unchanged) and not the
 * explorer's root.
 */
struct CatalogSidebar implements ValueView {
	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function scopeKey():Null<String>
		return "catalog-sidebar";

	public function body(context:BuildContext):ViewRoot
		return content(explorer.value).build(context);

	static function content(explorer:UiExplorer):Column {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		style.padding = new Insets(14.0, 18.0, 14.0, 18.0);
		style.childGap = 8.0;
		style.background = explorer.paletteSidebar();
		var children:Array<KeyedView> = [explorer.keyed("catalog-label", explorer.label("COMPONENT CATALOG"))];
		var searchStyle = new LayoutStyle();
		searchStyle.width = LayoutAxis.grow();
		searchStyle.height = LayoutAxis.fixed(38.0);
		searchStyle.padding = new Insets(10.0, 7.0, 10.0, 7.0);
		searchStyle.childGap = 8.0;
		searchStyle.radiusTopLeft = searchStyle.radiusTopRight = 6.0;
		searchStyle.radiusBottomLeft = searchStyle.radiusBottomRight = 6.0;
		searchStyle.background = explorer.state.lightTheme ? UiExplorer.color(0.91, 0.93, 0.97) : UiExplorer.color(0.09,
			0.12,
			0.18);
		var search = new SearchField("catalog-search", explorer.state.searchText, value -> {
			explorer.state.searchText = value;
		}, searchStyle, "Search…", label: "Search components");
		children.push(explorer.keyed("search", search));
		var navItems:Array<KeyedView> = [];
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
		var navStyle = new LayoutStyle();
		navStyle.width = LayoutAxis.grow();
		navStyle.height = LayoutAxis.fit();
		navStyle.childGap = 6.0;
		var navScrollStyle = new LayoutStyle();
		navScrollStyle.width = LayoutAxis.grow();
		navScrollStyle.height = LayoutAxis.grow();
		navScrollStyle.clipVertical = true;
		children.push(explorer.keyed("catalog-navigation",
			new ScrollView("catalog-navigation-scroll",
			new Column("catalog-navigation-items", navItems, navStyle),
			navScrollStyle,
			ScrollAxis.Vertical)));
		return new Column("component-catalog", children, style);
	}

	static function appendNav(explorer:UiExplorer, children:Array<KeyedView>, page:ExplorerPage):Void {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(36.0);
		style.padding = new Insets(10.0, 8.0, 10.0, 8.0);
		var navigationTitle = explorer.width < 760.0 ? page.compactTitle : page.title;
		var item = new Button(navigationTitle, style, () -> {
			explorer.openPage(page.id);
		}, "nav-" + page.id, variant: ButtonVariant.Navigation, selected: explorer.state.selectedPage == page.id);
		children.push(explorer.keyed("nav-" + page.id, item));
	}
}
