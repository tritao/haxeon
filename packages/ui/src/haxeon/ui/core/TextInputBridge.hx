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
import std.reactive.Signal;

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
	/** The earliest time a caret painted asked to change, which `advanceCaretBlink` then reports. */
	var caretBlinkAt:Float = -1.0;

	/** Moves each time a focused caret's visibility changes: a caret painter reads it, so it paints again then. */
	public final caretBlink:Signal<Int> = new Signal(0);

	/** Whether the platform text editor (the on-screen keyboard, the input method) is active for a text control now. */
	public var platformActive(default, null):Bool;

	/** Whether the surface supports platform text input, once `platformChecked`. */
	public var platformSupported(default, null):Bool;

	/** Whether the bridge has asked the current surface, so `platformSupported` holds an answer. */
	public var platformChecked(default, null):Bool;
	var disposed:Bool;
	/** The state the platform last accepted, or null when none is published. */
	var published:Null<TextInputState> = null;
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
			throw new Exception("Text input requires a live NativeKit surface");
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
		nextCaretFrameAt = -1.0;
		caretBlinkAt = -1.0;
		deactivatePlatform();
	}

	/** Whether any text control currently has text input active. */
	public function isActive():Bool
		return requestedActive;

	/** Returns whether this control owns the current active text-editor session. */
	public function isOwner(owner:WidgetId):Bool
		return owner != null && activeOwner != null && activeOwner.equals(owner);

	/** Request one host frame when a focused caret next changes visibility. */
	public function requestCaretFrameAt(timeSeconds:Float):Void {
		if (!requestedActive || !timeSeconds.isFinite() || timeSeconds < 0.0) return;
		if (nextCaretFrameAt < 0.0 || timeSeconds < nextCaretFrameAt) nextCaretFrameAt = timeSeconds;
		if (caretBlinkAt < 0.0 || timeSeconds < caretBlinkAt) caretBlinkAt = timeSeconds;
	}

	/** At the start of a frame at `timeSeconds`: moves `caretBlink` once a caret's requested change is due. */
	public function advanceCaretBlink(timeSeconds:Float):Void {
		if (caretBlinkAt < 0.0 || timeSeconds < caretBlinkAt) return;
		caretBlinkAt = -1.0;
		caretBlink.value = caretBlink.value + 1;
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

	/** Clears the cached published state so the next publish sends a fresh update to the platform. */
	public function resetPublished():Void {
		published = null;
		publishedGeometry = false;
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
		var last = published;
		var stateChanged = last == null || last.text != window.text || last.textStart != window.start
			|| last.documentLength != documentLength || last.selectionStart != selectionStart
			|| last.selectionEnd != selectionEnd || last.compositionStart != compositionStart
			|| last.compositionEnd != compositionEnd || last.inputType != inputType
			|| last.flags.rawValue != flags.rawValue || (cast last.action:Int) != action || last.cursorX != cursorX
			|| last.cursorY != cursorY || last.cursorWidth != cursorWidth || last.cursorHeight != cursorHeight;
		var activeSurface = surface;
		if (activeSurface == null) return;
		if (stateChanged) {
			var state = new TextInputState(window.text, documentLength, selectionStart, selectionEnd) {
				textStart = window.start,
				compositionStart = compositionStart,
				compositionEnd = compositionEnd,
				inputType = inputType,
				flags = flags,
				action = cast action,
				cursorX = cursorX,
				cursorY = cursorY,
				cursorWidth = cursorWidth,
				cursorHeight = cursorHeight
			};
			var result = TextInput.updateResult(activeSurface, state);
			if (!checkPlatformResult(result, "text-input update")) return;
			published = state;
		}
		if (!stateChanged && publishedGeometry && matchesRects(selectionRects, publishedSelection)
			&& matchesRects(compositionRects, publishedComposition)) return;
		var result = TextInput.updateGeometryResult(activeSurface, selectionStart, selectionEnd,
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
		nextCaretFrameAt = -1.0;
		caretBlinkAt = -1.0;
		deactivatePlatform();
		surface = null;
		disposed = true;
	}

	function activatePlatform():Void {
		var activeSurface = surface;
		if (platformActive || (platformChecked && !platformSupported) || activeSurface == null
			|| activeSurface.isDisposed())
			return;
		if (checkPlatformResult(TextInput.setActiveResult(activeSurface, true),
			"text-input activation"))
			platformActive = true;
	}

	function deactivatePlatform():Void {
		published = null;
		publishedGeometry = false;
		publishedSelection.truncate(0);
		publishedComposition.truncate(0);
		var activeSurface = surface;
		if (platformActive && platformSupported && activeSurface != null && !activeSurface.isDisposed())
			checkPlatformResult(TextInput.setActiveResult(activeSurface, false),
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
			throw new Exception('NativeKit $operation failed: $result');
		platformSupported = true;
		platformChecked = true;
		return true;
	}

	function ensureLive():Void {
		if (disposed)
			throw new Exception("Text input bridge has been disposed");
	}

	// Keep values rather than caller-owned rectangles, which may change in place.
	static function matchesRects(rects:Null<Array<TextRangeRect>>, values:Array<Float>):Bool {
		if (rects == null) return values.length == 0;
		var count = rects.length;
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
		if (rects == null) {
			values.truncate(0);
			return;
		}
		var count = rects.length;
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

	static final EmptyRangeBytes:haxe.io.Bytes = haxe.io.Bytes.alloc(0);

	static function encodeRangeRects(rects:Null<Array<TextRangeRect>>):haxe.io.Bytes {
		if (rects == null || rects.length == 0)
			return EmptyRangeBytes;
		if (rects.length > (0x7fffffff / 32).toInt())
			throw new Exception("Text input geometry contains too many rectangles");
		var bytes = haxe.io.Bytes.alloc(rects.length * 32);
		for (index in 0...rects.length) {
			var rect = rects[index];
			if (rect == null || rect.start < 0 || rect.end < rect.start || !finite(rect.x) || !finite(rect.y)
				|| !finite(rect.width) || !finite(rect.height) || rect.width < 0.0 || rect.height < 0.0)
				throw new Exception("Text input range geometry contains an invalid rectangle");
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
