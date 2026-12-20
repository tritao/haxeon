package shell;

import haxeon.ui.Length;
import haxeon.ui.style.StyleType;
import UiExplorer;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Component;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.layout.AppShell;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.DefaultTextStyle;
import shell.CatalogSidebar;
import shell.TopBar;

/** Persistent resizable catalog/content/inspector shell around Explorer pages. */
class ExplorerShell {
	/** The selected page's content. */
	public static function page(explorer:UiExplorer):View
		return explorer.buildPage();

	public static function build(explorer:UiExplorer):View {
		// The right padding is the page's own (`buildPage`), inside the scroll view: the overlay scrollbar draws in it, beside
		// the content rather than over its edge.
		var mainStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(22.0, 18.0, 0.0, 18.0)
		};
		var scrollStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			clipVertical = true
		};
		var pageScroll = ScrollView(PageView(explorer), scrollStyle,
			ScrollAxis.Vertical);
		var tokens = explorer.context.buildContext.theme.tokens;
		var main:View = Column([explorer.keyed("page", pageScroll)], mainStyle);
		if (explorer.state.inspector.open && explorer.width >= 880.0) {
			var dividerStyle = LayoutStyle {
				background = tokens.border
			};
			main = SplitView(main, explorer.buildInspector(), resizableSide: SplitSide.Trailing,
				extent: explorer.state.inspector.width, minimumExtent: 220.0, maximumExtent: 420.0, dividerExtent: 8.0,
				dividerStyle:, onResize: value -> {
					explorer.state.inspector.width = value;
				});
		}

		var shellContent:View = main;
		if (explorer.width >= 800.0) {
			var catalogDividerStyle = LayoutStyle {
				background = tokens.border
			};
			shellContent = SplitView(CatalogSidebar(explorer), main, resizableSide: SplitSide.Leading,
				extent: explorer.state.catalogWidth > 0.0 ? explorer.state.catalogWidth : 244.0,
				minimumExtent: 176.0, maximumExtent: 300.0, dividerExtent: 8.0,
				dividerStyle: catalogDividerStyle, onResize: value -> {
					explorer.state.catalogWidth = value;
				});
		}

		var shellStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = explorer.paletteBackground()
		};
		var shell = AppShell(shellContent, TopBar.build(explorer),
			null, null, shellStyle);
		return DefaultTextStyle(shell, TextStyleOverride.text(Length.rem(0.9375)));
	}
}

/**
 * The selected page as a component of its own: it reads the selected page, so opening one builds the page again and not
 * the shell around it.
 */
struct PageView implements Component implements Equatable {
	public static final Kind = StyleType("page");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return ExplorerShell.page(explorer.value).build(context);
}
