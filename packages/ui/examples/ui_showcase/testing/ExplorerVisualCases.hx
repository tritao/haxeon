package testing;

import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.text.Text;


import UiExplorer;
import testing.ExplorerVisualCase;

/** Deterministic screenshot setup, keeping numeric IDs at the host boundary. */
class ExplorerVisualCases {
	public static function apply(explorer:UiExplorer, caseId:Int):Bool {
		var state = explorer.state;
		state.overlays.dialogOpen = false;
		state.overlays.popupOpen = false;
		state.overlays.menuOpen = false;
		state.searchText = "";
		state.catalogWidth = -1.0;
		state.inspector.open = true;
		state.inspector.tab = "preview";
		state.inspector.selectedNodeId = 0;
		state.inspector.hoveredNodeId = 0;
		state.lightTheme = false;
		explorer.context.setTheme(UiExplorer.makeTheme(false));
		explorer.setTextScale(1.0);
		state.controls.checked = true;
		state.controls.enabled = true;
		state.controls.volume = 0.68;
		state.controls.progress = 0.72;
		state.controls.spinnerRunning = true;
		state.controls.radioValue = "comfortable";
		state.controls.selectValue = "comfortable";
		state.controls.comboValue = "comfortable";
		state.controls.selectedTab = "preview";
		state.controls.nameValue = "Haxeon UI";
		state.controls.notesValue = "مرحبا Haxeon — שלום — こんにちは 👋";
		state.textArabicValue = "مرحبا بالعالم";
		state.textHebrewValue = "שלום עולם";
		state.textJapaneseValue = "こんにちは世界";
		state.textEmojiValue = "Haxeon 👋 🌍 ✨";
		state.controls.menuSelection = "No command selected";
		state.listScroll.jumpTo(0.0, 0.0);
		state.visualFocusLabel = null;
		state.visualTextAreaSelection = false;
		state.visualTextComposition = false;
		state.visualPropertyInputs = false;
		state.selectedPage = "overview";
		var visualCase = ExplorerVisualCase.fromRaw(caseId);
		switch visualCase {
			case ExplorerVisualCase.Overview, ExplorerVisualCase.OverviewCompact:
				state.selectedPage = "overview";
			case ExplorerVisualCase.Controls: state.selectedPage = "controls";
			case ExplorerVisualCase.ControlsLargeText:
				state.selectedPage = "controls";
				explorer.setTextScale(1.5);
			case ExplorerVisualCase.ControlsLight:
				state.selectedPage = "controls";
				state.lightTheme = true;
				explorer.context.setTheme(UiExplorer.makeTheme(true));
			case ExplorerVisualCase.InspectorFieldsLight:
				state.selectedPage = "controls";
				state.lightTheme = true;
				state.visualPropertyInputs = true;
				explorer.context.setTheme(haxeon.ui.theme.Theme.light());
			case ExplorerVisualCase.ControlsFocused:
				state.selectedPage = "controls";
				state.visualFocusLabel = "Primary action";
			case ExplorerVisualCase.Text:
				state.selectedPage = "text";
			case ExplorerVisualCase.TextFocused:
				state.selectedPage = "text";
				state.visualFocusLabel = "Display name";
			case ExplorerVisualCase.Layout, ExplorerVisualCase.LayoutCompact:
				state.selectedPage = "layout";
			case ExplorerVisualCase.Lists, ExplorerVisualCase.ListsScrolled,
				ExplorerVisualCase.ListsCompact:
				state.selectedPage = "lists";
				if (visualCase == ExplorerVisualCase.ListsScrolled)
					state.listScroll.jumpTo(0.0, 414.0 * UiExplorer.LIST_ROW_HEIGHT);
			case ExplorerVisualCase.Overlays:
				state.selectedPage = "overlays";
			case ExplorerVisualCase.Dialog:
				state.selectedPage = "overlays";
				state.overlays.dialogOpen = true;
			case ExplorerVisualCase.Popup:
				state.selectedPage = "overlays";
				state.overlays.popupOpen = true;
			case ExplorerVisualCase.Menu:
				state.selectedPage = "overlays";
				state.overlays.menuOpen = true;
			case ExplorerVisualCase.ControlsCompact: state.selectedPage = "controls";
			case ExplorerVisualCase.Gestures, ExplorerVisualCase.GesturesCompact:
				state.selectedPage = "gestures";
			case ExplorerVisualCase.ListsLight:
				state.selectedPage = "lists";
				state.lightTheme = true;
				explorer.context.setTheme(UiExplorer.makeTheme(true));
			case ExplorerVisualCase.TextAreaSelection:
				state.selectedPage = "text";
				state.visualFocusLabel = "Multilingual notes";
				state.visualTextAreaSelection = true;
			case ExplorerVisualCase.TextComposition:
				state.selectedPage = "text";
				state.visualFocusLabel = "Multilingual notes";
				state.visualTextComposition = true;
			case ExplorerVisualCase.MenuLight:
				state.selectedPage = "overlays";
				state.lightTheme = true;
				explorer.context.setTheme(UiExplorer.makeTheme(true));
				state.overlays.menuOpen = true;
			case ExplorerVisualCase.TextCompact: state.selectedPage = "text";
			case ExplorerVisualCase.OverlaysCompact: state.selectedPage = "overlays";
			case ExplorerVisualCase.Graphics, ExplorerVisualCase.GraphicsCompact:
				state.selectedPage = "graphics-paths";
			case ExplorerVisualCase.GraphicsPaths: state.selectedPage = "graphics-paths";
			case ExplorerVisualCase.GraphicsText: state.selectedPage = "graphics-text";
			case ExplorerVisualCase.GraphicsImages: state.selectedPage = "graphics-images";
			case ExplorerVisualCase.GraphicsRendering: state.selectedPage = "graphics-rendering";
			case ExplorerVisualCase.GraphicsGradients: state.selectedPage = "graphics-gradients";
			case ExplorerVisualCase.Graphics3d: state.selectedPage = "graphics-3d";
			case ExplorerVisualCase.GraphicsDecorations: state.selectedPage = "graphics-decorations";
			case ExplorerVisualCase.StyledText: state.selectedPage = "styled-text";
			case ExplorerVisualCase.StyledTextLight:
				state.selectedPage = "styled-text";
				state.lightTheme = true;
				explorer.context.setTheme(UiExplorer.makeTheme(true));
			case ExplorerVisualCase.Grid, ExplorerVisualCase.GridCompact: state.selectedPage = "grid";
			default: return false;
		}
		return true;
	}
}
