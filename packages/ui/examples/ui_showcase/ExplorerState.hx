import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.TextEditorState;
import state.ControlsDemoState;
import state.GestureDemoState;
import state.InspectorState;
import state.OverlayState;

/** Typed, persistent showcase state, separate from runtime/render ownership. */
class ExplorerState {
	public final inspector:InspectorState;
	public final controls:ControlsDemoState;
	public final gestures:GestureDemoState;
	public final overlays:OverlayState;
	public final listController:ScrollController;
	public var lightTheme:Bool = true;
	public var selectedPage:String = "overview";
	/** Rows of static labels the lists page shows below its list, for measuring scrolling within a larger scene. */
	public var scrollMeasureFillerRows:Int = 0;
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
	public var textDiagnostics:Null<TextEditorDiagnostics> = null;
	public var textLastClipboardAction:String = "No clipboard command requested";
	public var textLastSubmit:String = "No editor submitted yet";
	/** Translation applied to the retained rendering stress preview. */
	public var retainedLayerOffset:Float = 0.0;
	public var textArabicValue:String = "مرحبا بالعالم";
	public var textHebrewValue:String = "שלום עולם";
	public var textJapaneseValue:String = "こんにちは世界";
	public var textEmojiValue:String = "Haxeon 👋 🌍 ✨";

	public function new() {
		inspector = new InspectorState();
		controls = new ControlsDemoState();
		gestures = new GestureDemoState();
		overlays = new OverlayState();
		listController = new ScrollController();
	}
}
