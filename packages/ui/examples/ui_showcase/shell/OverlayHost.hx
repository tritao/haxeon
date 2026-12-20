package shell;

import UiExplorer;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.widgets.commands.CommandPalette;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.overlays.Popup;
import shell.CatalogSidebar;

/** Builds global popup, menu, drawer, command palette and dialog layers above the Explorer shell. */
class OverlayHost {
	public static function appendLayers(explorer:UiExplorer,
			layers:Array<StackChild>):Void {
		if (explorer.state.overlays.dialogOpen) {
			var contentStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 12.0};
			var dialog = Dialog("Haxeon dialog",
				Column([explorer.keyed("copy",
				explorer.caption("A modal overlay rendered in the same resolved UI tree.")),
				explorer.keyed("close", explorer.button("Done", "dialog-done", () -> {
					explorer.state.overlays.dialogOpen = false;
				}))], contentStyle), () -> {
				explorer.state.overlays.dialogOpen = false;
			}, 390.0);
			layers.push(StackChild("dialog-layer", dialog, 0.0, 0.0, 30));
		} else if (explorer.state.overlays.popupOpen) {
			var popupWidth = 266.0;
			var popupHeight = 164.0;
			var edge = 8.0;
			var anchorX = explorer.state.overlays.popupAnchorX;
			var anchorTop = explorer.state.overlays.popupAnchorTop;
			var anchorBottom = explorer.state.overlays.popupAnchorBottom;
			if (anchorX < 0.0 || anchorTop < 0.0 || anchorBottom < anchorTop) {
				anchorX = (explorer.width * 0.42).max(270.0);
				anchorTop = 142.0;
				anchorBottom = 142.0;
			}
			var popupX = anchorX.clamp(edge, edge.max(explorer.width - edge - popupWidth));
			var belowY = anchorBottom + 6.0;
			var popupY = belowY + popupHeight <= explorer.height - edge
				? belowY : edge.max(anchorTop - 6.0 - popupHeight);
			var popupContent = Column([explorer.keyed("title", explorer.heading("Quick actions")),
				explorer.keyed("copy", explorer.caption("This popup escapes the page clip.")),
				explorer.keyed("dismiss", explorer.button("Close popup", "popup-close", () -> {
					explorer.state.overlays.popupOpen = false;
				}))], explorer.panelStyle(250.0));
			var popup = Popup(popupContent,
				popupX, popupY, null, () -> {
					explorer.state.overlays.popupOpen = false;
				}, label: "Quick actions", modal: false);
			layers.push(StackChild("popup-layer", popup, 0.0, 0.0, 20));
		} else if (explorer.state.overlays.menuOpen) {
			var menuWidth = 236.0;
			var menuHeight = 132.0;
			var edge = 8.0;
			var anchorX = explorer.state.overlays.menuAnchorX;
			var anchorTop = explorer.state.overlays.menuAnchorTop;
			var anchorBottom = explorer.state.overlays.menuAnchorBottom;
			if (anchorX < 0.0 || anchorTop < 0.0 || anchorBottom < anchorTop) {
				anchorX = 330.0;
				anchorTop = 159.0;
				anchorBottom = 159.0;
			}
			var openedWithoutPointer = explorer.state.overlays.menuAnchorX < 0.0;
			var menuX = anchorX.clamp(edge, edge.max(explorer.width - edge - menuWidth));
			var belowY = anchorBottom + 6.0;
			var menuY = belowY + menuHeight <= explorer.height - edge
				? belowY : edge.max(anchorTop - 6.0 - menuHeight);
			var menu = Menu([MenuItem("menu-new", "New document", () -> {
				explorer.state.controls.menuSelection = "New document";
			}),
				MenuItem("menu-copy", "Copy selection", () -> {
				explorer.state.controls.menuSelection = "Copy selection";
			}),
				MenuItem("menu-disabled", "Unavailable action", null, false)], menuX, menuY, () -> {
				explorer.state.overlays.menuOpen = false;
			}, selectFirstOnOpen: openedWithoutPointer);
			layers.push(StackChild("menu-layer", menu, 0.0, 0.0, 20));
		}

		if (explorer.width < 800.0 && explorer.state.sidebarOpen) {
			var drawerWidth = (explorer.width * 0.78).clamp(220.0, 280.0);
			var drawerHeight = (explorer.height - 66.0).max(160.0);
			var drawerStyle = LayoutStyle {
				width = LayoutAxis.fixed(drawerWidth),
				height = LayoutAxis.fixed(drawerHeight),
				padding = Insets(0.0, 0.0, 0.0, 0.0),
				background = explorer.paletteSidebar()
			};
			var drawer = Popup(CatalogSidebar(explorer), 0.0, 66.0, drawerStyle, () -> {
				explorer.state.sidebarOpen = false;
			}, label: "Component catalog", modal: false, dimBackdrop: true, dismissOnOutside: true,
				dismissOnEscape: true, layerZIndex: 25);
			layers.push(StackChild("sidebar-drawer-layer", drawer, 0.0, 0.0, 25));
		}

		if (explorer.width < 880.0 && explorer.state.inspector.open) {
			var drawerWidth = (explorer.width * 0.84).clamp(260.0, 340.0).min(explorer.width);
			var drawerHeight = (explorer.height - 66.0).max(160.0);
			var drawerX = (explorer.width - drawerWidth).max(0.0);
			var drawerStyle = LayoutStyle {
				width = LayoutAxis.fixed(drawerWidth),
				height = LayoutAxis.fixed(drawerHeight),
				padding = Insets(0.0, 0.0, 0.0, 0.0),
				background = explorer.paletteSidebar()
			};
			var drawer = Popup(explorer.buildInspector(), drawerX, 66.0, drawerStyle, explorer.closeInspector,
				label: "Inspector", modal: false, dimBackdrop: true, dismissOnOutside: true,
				dismissOnEscape: true, layerZIndex: 28);
			layers.push(StackChild("inspector-drawer-layer", drawer, 0.0, 0.0, 28));
		}

		if (explorer.state.commandPaletteOpen) {
			var palette = CommandPalette(explorer.paletteCommands, null, 0.0, 0.0, "", () -> {
				explorer.closeCommandPalette();
			}, null, true);
			layers.push(StackChild("command-palette-layer", palette, 0.0, 0.0, 40));
		}
	}
}
