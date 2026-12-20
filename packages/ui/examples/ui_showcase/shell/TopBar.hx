package shell;

import UiExplorer;
import components.ShowcaseKit;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.Density;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.WindowChrome;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Row;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;

/** Top-level branding and global Explorer actions. */
class TopBar {
	public static function build(explorer:UiExplorer):View {
		var compact = explorer.width < 800.0;
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(66.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.SpaceBetween,
			padding = Insets(compact ? 12.0 : 22.0, 0.0, compact ? 12.0 : 22.0, 0.0),
			background = explorer.paletteSidebar()
		};
		var brandItems:Array<Keyed> = [];
		if (compact) {
			var sidebarButton = ShowcaseKit.button(explorer, "Catalog", "sidebar-toggle", () -> {
				explorer.toggleSidebar();
			}, explorer.state.sidebarOpen, true, IconName.Hierarchy, null, "Toggle catalog sidebar");
			brandItems.push(explorer.keyed("sidebar-toggle",
				WindowChrome(WindowDecorationRegionKind.Client, sidebarButton)));
		}
		brandItems.push(explorer.keyed("brand-mark",
			explorer.text("HX", explorer.context.buildContext.theme.tokens.accent)));
		brandItems.push(explorer.keyed("brand",
			explorer.heading(explorer.width < 720.0 ? "UI Explorer" : "Haxeon UI Explorer")));
		var brand = Row(brandItems, clusterStyle(compact ? 8.0 : 12.0));

		var paletteButton = ShowcaseKit.button(explorer,
			explorer.width < 920.0 ? "Search" : "Ctrl+K", "command-palette-toggle", () -> {
				explorer.toggleCommandPalette();
			}, explorer.state.commandPaletteOpen, true, IconName.Search, null, "Open command palette");

		var touchDensity = explorer.state.density == Density.Touch;
		var densityButton = ShowcaseKit.button(explorer,
			touchDensity ? "Touch" : "Pointer", "density-toggle", () -> {
				explorer.toggleDensity();
			}, touchDensity, true, IconName.Sliders, null, "Toggle input density");

		var percent = (explorer.state.textScale * 100.0 + 0.5).toInt();
		var textSizeButton = ShowcaseKit.button(explorer, explorer.width < 920.0 ? "Aa" : 'Text $percent%',
			"text-size-toggle", () -> explorer.cycleTextScale(), explorer.state.textScale != 1.0, true, null, null,
			'Text size $percent%');

		var themeLabel = explorer.width < 720.0
			? (explorer.state.lightTheme ? "Dark" : "Light")
			: (explorer.state.lightTheme ? "Dark mode" : "Light mode");
		var themeButton = ShowcaseKit.button(explorer, themeLabel, "theme-toggle", () -> {
			explorer.toggleTheme();
		}, false, true, explorer.state.lightTheme ? IconName.Moon : IconName.Sun, null, "Toggle color theme");

		var actions:Array<Keyed> = [
			explorer.keyed("command-palette", WindowChrome(WindowDecorationRegionKind.Client, paletteButton)),
			explorer.keyed("density", WindowChrome(WindowDecorationRegionKind.Client, densityButton)),
			explorer.keyed("text-size", WindowChrome(WindowDecorationRegionKind.Client, textSizeButton)),
			explorer.keyed("theme", WindowChrome(WindowDecorationRegionKind.Client, themeButton)),
			explorer.keyed("inspect", WindowChrome(WindowDecorationRegionKind.Client, inspectButton(explorer)))
		];
		return WindowChrome(WindowDecorationRegionKind.Drag,
			Row([
				explorer.keyed("brand-cluster", brand),
				explorer.keyed("action-cluster", Row(actions, clusterStyle(compact ? 6.0 : 8.0)))
			],
			style));
	}

	static function inspectButton(explorer:UiExplorer):Button return ShowcaseKit.button(explorer,
		explorer.state.inspector.picking ? "Cancel inspect" : "Inspect", "inspector-toggle", () -> {
			explorer.toggleInspector();
		}, explorer.state.inspector.open || explorer.state.inspector.picking, true, IconName.Inspect);

	static function clusterStyle(gap:Float):LayoutStyle
		return LayoutStyle {
			width = LayoutAxis.fit(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = gap
		};
}
