import LspClient;
import PlaygroundFile.PanelTab;
import PlaygroundState;
import haxeon.ui.Image;
import haxeon.ui.Rect;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.UiEvent;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** What a pointer did over the preview, numbered as the worker's host takes it. */
enum PreviewPointer:Int {
	Move = 0;
	Down = 1;
	Up = 2;
	Enter = 3;
	Leave = 4;
}

/** The running UI program as the playground shows it: its frames, where it lies, and the input sent to it. */
class PlaygroundPreview implements Observable {
	/** Whether the page holds a UI program's preview, which shows the `Preview` tab. */
	public var active:Bool = false;
	public var status:String = "";
	/** Whether the preview runs in a worker and is drawn here, rather than in the page's frame above the canvas. */
	public var inCanvas:Bool = false;
	/** The frame shown, one of the two `images`; kept until the next arrives, so a restart shows no gap. */
	public var frame:Null<Image> = null;
	/** The pointer shape the running program asks for. */
	public var cursor:CursorShape = CursorShape.Arrow;
	/** Frames received, for browser checks. */
	@:unobservable public var frameCount:Int = 0;
	/**
	 * Whether `PreviewSurface` has been built for the frames held, so a pointer over the preview reaches the program.
	 * A frame counts before the rebuild that shows it; browser checks wait for this before clicking.
	 */
	@:unobservable public var surfaceBuilt:Bool = false;
	/** Where the preview body last resolved, in viewport units, and the last layout message sent. */
	@:unobservable var rect:Null<Rect> = null;
	@:unobservable var layoutSent:String = "";
	@:unobservable final images:Array<Null<Image>> = [null, null];
	@:unobservable final lsp:LspClient;

	public function new(lsp:LspClient)
		this.lsp = lsp;

	public function setRect(app:PlaygroundState, next:Rect):Void {
		rect = next;
		syncLayout(app);
	}

	/** Tells the page where the preview goes and whether to show it. */
	public function syncLayout(app:PlaygroundState):Void {
		final at = rect;
		// A frame drawn in the canvas lies under the popups. Only the page's own frame, DOM above the canvas, gives way.
		final visible = active && (app.embedMode || app.activeTab == PanelTab.Preview) && at != null
			&& (inCanvas || !popupCovers(app, at.x));
		final fields = [
			JsonField("type", Text("previewLayout")),
			JsonField("visible", Bool(visible)),
			JsonField("light", Bool(app.lightTheme))
		];
		if (at != null) {
			fields.push(JsonField("x", Number(at.x)));
			fields.push(JsonField("y", Number(at.y)));
			fields.push(JsonField("width", Number(at.width)));
			fields.push(JsonField("height", Number(at.height)));
		}
		final message:JsonValue = Object(JsonObject.of(fields));
		final encoded = Json.print(message);
		if (encoded == layoutSent)
			return;
		layoutSent = encoded;
		lsp.sendBridge(message);
	}

	/** The page changed how it shows the preview, and needs the layout again for it. */
	public function setMode(app:PlaygroundState, drawnInCanvas:Bool):Void {
		inCanvas = drawnInCanvas;
		if (!inCanvas)
			releaseFrames();
		layoutSent = "";
		syncLayout(app);
	}

	/**
	 * Shows the frame the page holds in its source `slot` (0 or 1, alternating), of `width` by `height` pixels. The other
	 * image stays as it was, so what is on screen never changes under its own display list.
	 */
	public function showFrame(slot:Int, width:Int, height:Int):Void {
		#if wasm
		if (slot < 0 || slot >= images.length || width <= 0 || height <= 0 || !active)
			return;
		var image = images[slot];
		if (image == null || image.width != width || image.height != height) {
			image?.dispose();
			image = Image.webSource(width, height, slot + 1);
			images[slot] = image;
		}
		image.refresh();
		frameCount++;
		frame = image;
		#end
	}

	public function setCursor(css:String):Void {
		cursor = switch css {
			case "text": CursorShape.Text;
			case "crosshair": CursorShape.Crosshair;
			case "pointer": CursorShape.Hand;
			case "ew-resize": CursorShape.HorizontalResize;
			case "ns-resize": CursorShape.VerticalResize;
			case "nwse-resize": CursorShape.NwseResize;
			case "nesw-resize": CursorShape.NeswResize;
			case "move": CursorShape.Move;
			case "not-allowed": CursorShape.NotAllowed;
			case _: CursorShape.Arrow;
		}
	}

	/** Forgets the program without telling the page, which has already dropped it. */
	public function drop():Void {
		active = false;
		status = "";
		releaseFrames();
	}

	public function restart():Void
		lsp.sendBridge(Object(JsonObject.of([JsonField("type", Text("previewRestart"))])));

	public function sendPointer(kind:PreviewPointer, event:UiEvent):Void {
		// The browser's button numbers: the middle and secondary buttons are the other way round.
		final button = event.button == 1 ? 2 : event.button == 2 ? 1 : event.button;
		send(input([
			JsonField("input", Text("pointer")),
			JsonField("kind", Integer(kind.rawValue)),
			JsonField("x", Number(event.localX)),
			JsonField("y", Number(event.localY)),
			JsonField("button", Integer(button)),
			JsonField("mods", Integer(event.modifiers.rawValue))
		]));
	}

	public function sendWheel(event:UiEvent):Void
		send(input([
			JsonField("input", Text("wheel")),
			JsonField("x", Number(event.localX)),
			JsonField("y", Number(event.localY)),
			JsonField("dx", Number(event.deltaX)),
			JsonField("dy", Number(event.deltaY)),
			JsonField("mods", Integer(event.modifiers.rawValue))
		]));

	public function setFocus(focused:Bool):Void
		send(input([JsonField("input", Text("focus")), JsonField("focused", Bool(focused))]));

	function send(message:JsonValue):Void
		lsp.sendBridge(message);

	static function input(fields:Array<JsonField>):JsonValue {
		fields.push(JsonField("type", Text("previewInput")));
		return Object(JsonObject.of(fields));
	}

	function releaseFrames():Void {
		frame = null;
		surfaceBuilt = false;
		for (index in 0...images.length) {
			images[index]?.dispose();
			images[index] = null;
		}
		cursor = CursorShape.Arrow;
	}

	/** Whether an open popup may draw right of `left`. Caret popups count only when their widest form reaches there. */
	static function popupCovers(app:PlaygroundState, left:Float):Bool {
		final popups = app.popups;
		if (popups.optionsOpen || popups.codeActionsOpen || popups.renameOpen || app.nav.outlineOpen)
			return true;
		final caretX = app.caretRect?.x ?? 120.0;
		if (popups.completionOpen && (popups.completionItems.length > 0 || popups.completionLoading)
			&& caretX + 460.0 > left) {
			return true;
		}
		if (popups.signatureHelp != null && caretX + 440.0 > left)
			return true;
		final hover = popups.hover;
		return hover != null && !popups.pointerDown && app.workspace.selectionStart == app.workspace.selectionEnd
			&& hover.x + 440.0 > left;
	}
}
