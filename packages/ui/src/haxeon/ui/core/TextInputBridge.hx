package haxeon.ui.core;

import haxeon.editor.CodepointOffset;
import haxeon.platform.Surface;
import haxeon.platform.input.TextInput;
import haxeon.platform.input.TextInputState;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout.TextRangeRect;
import nativekit.ffi.NativeKitTypes.Result;
import nativekit.ffi.NativeKitTypes.TextInputFlags;
import nativekit.ffi.NativeKitTypes.TextInputType;

/** Synchronizes Haxe editor state with NativeKit's custom-surface IME API. */
class TextInputBridge implements Disposable {
	static final emptyWindow = new TextInputWindow("", 0, 0);
	static final emptyRects:Array<TextRangeRect> = [];

	/** Application layout to window logical coordinates for IME geometry. */
	public var coordinateScale:Float = 1.0;
	var surface:Null<Surface>;
	var requestedActive:Bool;
	var activeOwner:Null<WidgetId>;
	var nextCaretFrameAt:Float = -1.0;

	/** Whether the platform text editor (the on-screen keyboard, the input method) is active for a text control now. */
	public var platformActive(default, null):Bool;

	/** Whether the surface supports platform text input, once `platformChecked`. */
	public var platformSupported(default, null):Bool;

	/** Whether the bridge has asked the current surface, so `platformSupported` holds an answer. */
	public var platformChecked(default, null):Bool;
	var disposed:Bool;
	var publishedText:Null<String>;
	final publishedState:Array<Float> = [];
	final publishedSelection:Array<Float> = [];
	final publishedComposition:Array<Float> = [];
	var publishedGeometry:Bool = false;

	/** A bridge attached to no surface; the host attaches it to the window's. */
	public function new() {
		surface = null;
		requestedActive = false;
		activeOwner = null;
		platformActive = false;
		platformSupported = false;
		platformChecked = false;
		disposed = false;
	}

	/** Connects the bridge to `surface`, whose platform text input it drives. Throws when the surface is gone. */
	public function attach(surface:Surface):Void {
		ensureLive();
		if (surface == null || surface.isDisposed())
			throw "Text input requires a live NativeKit surface";
		if (this.surface == surface)
			return;
		deactivatePlatform();
		this.surface = surface;
		platformSupported = false;
		platformChecked = false;
		if (requestedActive)
			activatePlatform();
	}

	/** Disconnects the bridge from its surface, deactivating the platform editor. */
	public function detach():Void {
		ensureLive();
		deactivatePlatform();
		surface = null;
		platformSupported = false;
		platformChecked = false;
	}

	/** Activates the platform editor for one focused UI text control. */
	public function activate(?owner:WidgetId):Void {
		ensureLive();
		if (owner != null && activeOwner != null && !activeOwner.equals(owner)) {
			requestedActive = false;
			deactivatePlatform();
		}
		if (owner != null)
			activeOwner = owner;
		requestedActive = true;
		activatePlatform();
	}

	/** Deactivates the platform editor, unless another control owns it now. */
	public function deactivate(?owner:WidgetId):Void {
		ensureLive();
		if (owner != null && (activeOwner == null || !activeOwner.equals(owner)))
			return;
		requestedActive = false;
		activeOwner = null;
		deactivatePlatform();
	}

	/** Returns whether this control owns the current active text-editor session. */
	public function isOwner(owner:WidgetId):Bool
		return owner != null && activeOwner != null && activeOwner.equals(owner);

	/** Request one host frame when a focused caret next changes visibility. */
	public function requestCaretFrameAt(timeSeconds:Float):Void {
		if (requestedActive && timeSeconds.isFinite() && timeSeconds >= 0.0
			&& (nextCaretFrameAt < 0.0 || timeSeconds < nextCaretFrameAt))
			nextCaretFrameAt = timeSeconds;
	}

	/** Consume the deadline produced by the latest paint pass. */
	public function takeCaretFrameAt():Float {
		var result = nextCaretFrameAt;
		nextCaretFrameAt = -1.0;
		return result;
	}

	/**
		Publishes the caret of a focused text control that is not a `TextField` (a terminal, a canvas): `cursor`, in the
		UI's layout coordinates like a `TextField`'s caret, is where the platform places the input method's candidate
		window, `inputType` is the keyboard it asks for, and `flags` are optional platform text-input flags. The input
		method sees an empty document, so it composes new text rather than editing the control's. Only the control that
		activated the bridge (`activate(owner)`) publishes; for any other owner this does nothing. An unchanged caret is
		not published again.
	**/
	public function publishCaret(owner:WidgetId, cursor:Rect, inputType:TextInputType = TextInputType.Text,
			?flags:TextInputFlags):Void {
		ensureLive();
		if (!isOwner(owner))
			return;
		update(emptyWindow, 0, 0, 0, -1, -1, inputType, flags == null ? TextInputFlags.empty() : flags, cursor,
			emptyRects, emptyRects);
	}

	/** Publishes the active document, selection, composition and screen caret. */
	internal function update(window:TextInputWindow, documentLength:Int, selectionStart:Int,
			selectionEnd:Int, compositionStart:Int, compositionEnd:Int,
			inputType:TextInputType, flags:TextInputFlags, cursor:Rect,
			selectionRects:Array<TextRangeRect>, compositionRects:Array<TextRangeRect>, action:Int = 0):Void {
		ensureLive();
		if (surface == null || surface.isDisposed() || !requestedActive || cursor == null
			|| (platformChecked && !platformSupported))
			return;
		var cursorX = cursor.x;
		var cursorY = cursor.y;
		var cursorWidth = cursor.width;
		var cursorHeight = cursor.height;
		if (coordinateScale != 1.0) {
			cursorX *= coordinateScale;
			cursorY *= coordinateScale;
			cursorWidth *= coordinateScale;
			cursorHeight *= coordinateScale;
		}
		if (!Math.isFinite(cursorX) || !Math.isFinite(cursorY) || !Math.isFinite(cursorWidth)
			|| !Math.isFinite(cursorHeight))
			return;
		if (coordinateScale != 1.0) {
			selectionRects = scaleRects(selectionRects);
			compositionRects = scaleRects(compositionRects);
		}
		var windowStart:Int = window.start;
		var inputTypeRaw:Int = cast inputType;
		var stateChanged = publishedText != window.text || publishedState.length == 0 || publishedState[0]
			!= windowStart || publishedState[1] != documentLength || publishedState[2] != selectionStart
			|| publishedState[3] != selectionEnd || publishedState[4] != compositionStart
			|| publishedState[5] != compositionEnd || publishedState[6] != inputTypeRaw
			|| publishedState[7] != flags.rawValue || publishedState[8] != cursorX || publishedState[9] != cursorY
			|| publishedState[10] != cursorWidth || publishedState[11] != cursorHeight
			|| publishedState[12] != action;
		if (stateChanged) {
			var state = new TextInputState(window.text, documentLength, selectionStart, selectionEnd);
			state.textStart = window.start;
			state.compositionStart = compositionStart;
			state.compositionEnd = compositionEnd;
			state.inputType = inputType;
			state.flags = flags;
			state.action = cast action;
			state.cursorX = cursorX;
			state.cursorY = cursorY;
			state.cursorWidth = cursorWidth;
			state.cursorHeight = cursorHeight;
			var result = TextInput.updateResult(surface, state);
			if (!checkPlatformResult(result, "text-input update")) return;
			publishedText = window.text;
			publishedState[0] = windowStart;
			publishedState[1] = documentLength;
			publishedState[2] = selectionStart;
			publishedState[3] = selectionEnd;
			publishedState[4] = compositionStart;
			publishedState[5] = compositionEnd;
			publishedState[6] = inputTypeRaw;
			publishedState[7] = flags.rawValue;
			publishedState[8] = cursorX;
			publishedState[9] = cursorY;
			publishedState[10] = cursorWidth;
			publishedState[11] = cursorHeight;
			publishedState[12] = action;
		}
		if (!stateChanged && publishedGeometry && matchesRects(selectionRects, publishedSelection)
			&& matchesRects(compositionRects, publishedComposition)) return;
		var result = TextInput.updateGeometryResult(surface, selectionStart, selectionEnd,
			compositionStart, compositionEnd, encodeRangeRects(selectionRects),
			encodeRangeRects(compositionRects));
		if (checkPlatformResult(result, "text-input geometry update")) {
			rememberRects(selectionRects, publishedSelection);
			rememberRects(compositionRects, publishedComposition);
			publishedGeometry = true;
		}
	}

	function scaleRects(rects:Array<TextRangeRect>):Array<TextRangeRect> {
		if (rects == null)
			return emptyRects;
		if (rects.length == 0)
			return rects;
		return [for (rect in rects) new TextRangeRect(rect.start, rect.end,
			rect.x * coordinateScale, rect.y * coordinateScale,
			rect.width * coordinateScale, rect.height * coordinateScale, rect.visualLeftIsStart)];
	}

	public function dispose():Void {
		if (disposed)
			return;
		requestedActive = false;
		activeOwner = null;
		deactivatePlatform();
		surface = null;
		disposed = true;
	}

	function activatePlatform():Void {
		if (platformActive || (platformChecked && !platformSupported) || surface == null || surface.isDisposed())
			return;
		if (checkPlatformResult(TextInput.setActiveResult(surface, true),
			"text-input activation"))
			platformActive = true;
	}

	function deactivatePlatform():Void {
		publishedText = null;
		publishedState.resize(0);
		publishedGeometry = false;
		publishedSelection.resize(0);
		publishedComposition.resize(0);
		if (platformActive && platformSupported && surface != null && !surface.isDisposed())
			checkPlatformResult(TextInput.setActiveResult(surface, false),
				"text-input deactivation");
		platformActive = false;
	}

	function checkPlatformResult(result:Result, operation:String):Bool {
		if (result == Result.ErrorUnsupported) {
			platformSupported = false;
			platformChecked = true;
			platformActive = false;
			return false;
		}
		if (result != Result.Ok)
			throw 'NativeKit $operation failed: $result';
		platformSupported = true;
		platformChecked = true;
		return true;
	}

	function ensureLive():Void {
		if (disposed)
			throw "Text input bridge has been disposed";
	}

	// Keep values rather than caller-owned rectangles, which may change in place.
	static function matchesRects(rects:Null<Array<TextRangeRect>>, values:Array<Float>):Bool {
		var count = rects == null ? 0 : rects.length;
		if (values.length != count * 7) return false;
		for (index in 0...count) {
			var rect = rects[index];
			var offset = index * 7;
			if (rect == null || values[offset] != rect.x || values[offset + 1] != rect.y || values[offset + 2]
				!= rect.width || values[offset + 3] != rect.height || values[offset + 4] != rect.start || values[offset
				+ 5] != rect.end || values[offset + 6] != (rect.visualLeftIsStart ? 1 : 0)) return false;
		}
		return true;
	}

	static function rememberRects(rects:Null<Array<TextRangeRect>>, values:Array<Float>):Void {
		var count = rects == null ? 0 : rects.length;
		values.resize(count * 7);
		for (index in 0...count) {
			var rect = rects[index];
			var offset = index * 7;
			values[offset] = rect.x;
			values[offset + 1] = rect.y;
			values[offset + 2] = rect.width;
			values[offset + 3] = rect.height;
			values[offset + 4] = rect.start;
			values[offset + 5] = rect.end;
			values[offset + 6] = rect.visualLeftIsStart ? 1 : 0;
		}
	}

	static function encodeRangeRects(rects:Null<Array<TextRangeRect>>):haxe.io.Bytes {
		if (rects == null || rects.length == 0)
			return haxe.io.Bytes.alloc(0);
		if (rects.length > (0x7fffffff / 32).toInt())
			throw "Text input geometry contains too many rectangles";
		var bytes = haxe.io.Bytes.alloc(rects.length * 32);
		for (index in 0...rects.length) {
			var rect = rects[index];
			if (rect == null || rect.start < 0 || rect.end < rect.start || !finite(rect.x) || !finite(rect.y)
				|| !finite(rect.width) || !finite(rect.height) || rect.width < 0.0 || rect.height < 0.0)
				throw "Text input range geometry contains an invalid rectangle";
			var offset = index * 32;
			bytes.setInt32(offset, 32);
			bytes.setFloat(offset + 4, rect.x);
			bytes.setFloat(offset + 8, rect.y);
			bytes.setFloat(offset + 12, rect.width);
			bytes.setFloat(offset + 16, rect.height);
			bytes.setInt32(offset + 20, rect.start);
			bytes.setInt32(offset + 24, rect.end);
			bytes.setInt32(offset + 28, rect.visualLeftIsStart ? 1 : 0);
		}
		return bytes;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/**
	A bounded UTF-8 window with absolute document code-point offsets, and the selection as reported with it: clamped
	into the window, since platform text input requires it there, when a selection reaches past it.
**/
internal class TextInputWindow {
	public final text:String;
	public final start:CodepointOffset;
	public final end:CodepointOffset;
	public final selectionStart:CodepointOffset;
	public final selectionEnd:CodepointOffset;

	public function new(text:String, start:CodepointOffset, end:CodepointOffset, ?selectionStart:CodepointOffset,
			?selectionEnd:CodepointOffset) {
		this.text = text == null ? "" : text;
		this.start = start;
		this.end = end;
		this.selectionStart = selectionStart == null ? start : selectionStart;
		this.selectionEnd = selectionEnd == null ? this.selectionStart : selectionEnd;
	}
}
