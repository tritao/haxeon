import haxeon.ui.style.Density;
import haxeon.ui.widgets.collections.ListView.ListController;
import haxeon.ui.widgets.scroll.ScrollController;
import state.ControlsDemoState;
import state.GestureDemoState;
import state.InspectorState;
import state.LiveReadings;
import state.OverlayState;

/**
 * Typed, persistent showcase state, separate from runtime/render ownership. Observed, as its parts are: the explorer's root
 * is a component (ExplorerRoot) whose body runs again only when state it read changes.
 */
class ExplorerState implements Observable {
	public final inspector:InspectorState;
	public final controls:ControlsDemoState;
	public final gestures:GestureDemoState;
	public final overlays:OverlayState;
	public final live:LiveReadings;
	public final listScroll:ScrollController;
	public final listController:ListController;
	public var lightTheme:Bool = true;
	public var density:Density = Density.Pointer;
	/** The Explorer's own text size over the user's system setting, which it scales the theme's root size by. */
	public var textSize:Float = 1.0;
	public var commandPaletteOpen:Bool = false;
	public var sidebarOpen:Bool = false;
	public var selectedPage:String = "overview";
	/** Rows of static labels the lists page shows below its list, for measuring scrolling within a larger scene. */
	public var scrollMeasureFillerRows:Int = 0;
	/** The frame of the styled-text measurement, which shifts the styles of its long paragraph; -1 when not measuring. */
	public var styledMeasureFrame:Int = -1;
	/** What the Styled Text page's links last followed. */
	public var styledLastLink:String = "No link followed yet";
	public var searchText:String = "";
	/** User override; a non-positive value selects the responsive default. */
	public var catalogWidth:Float = -1.0;
	public var smokeFocusTextField:Bool = false;
	public var smokeSelectManaged:Bool = false;
	public var smokeOpenSelect:Bool = false;
	public var visualFocusLabel:Null<String> = null;
	public var visualTextAreaSelection:Bool = false;
	public var visualTextComposition:Bool = false;
	public var visualPropertyInputs:Bool = false;
	public var textLastClipboardAction:String = "No clipboard command requested";
	public var textLastSubmit:String = "No editor submitted yet";
	/** Translation applied to the retained rendering stress preview. */
	public var retainedLayerOffset:Float = 0.0;
	public var textArabicValue:String = "مرحبا بالعالم";
	public var textHebrewValue:String = "שלום עולם";
	public var textJapaneseValue:String = "こんにちは世界";
	public var textEmojiValue:String = "Haxeon 👋 🌍 ✨";
	public var windowChromeStatus:String = "Open a second window to interact with custom chrome.";

	public function new() {
		inspector = InspectorState();
		controls = ControlsDemoState();
		gestures = GestureDemoState();
		overlays = OverlayState();
		live = LiveReadings();
		listScroll = ScrollController();
		listController = ListController();
	}
}
