package haxeon.ui.host;

import haxeon.platform.event.EventPump;
import haxeon.platform.event.PlatformEvent;

import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import std.fs.Files;
import std.json.Json;
import std.json.JsonValue;
import std.time.Instant;

/** Timed, window-local logical input through the normal managed event pump.
    Times are seconds after the first content-ready frame; coordinates are window logical pixels.
    A key event presses and releases NativeKit key code `key` with `modifiers` held (NativeKit bits, default none); a
    text event types `text` as one text input per code point, as a keyboard layout would.
    Touch (phone UI): `{"type":"touch","action":"begin"|"move"|"end"|"cancel","x","y","id":0}` is one touch event;
    `{"type":"tap","x","y"}` is begin and end 60 ms apart; `{"type":"drag","x","y","dx","dy","ms":200}` is begin at
    (x,y), moves every 16 ms, end at (x+dx,y+dy) after `ms` (a short `ms` makes a fling); `{"type":"back"}` is the system
    Back request (`backHandler`); `{"type":"resize","width","height"}` sets the window's logical size (fold, unfold).
    `{"type":"scroll","dx","dy","source":"wheel"|"continuous"}` scrolls; without `source` the device is unknown.
    `type` is an alias of `kind` for every event.
    Delayed events retain their original deadlines, so overload remains measurable. */
internal class ScriptedInput {
	/** Where a `back` event goes: the application sets it to `UiHostContext.handleBack`. */
	public static var backHandler:Null<Void->Bool> = null;

	static inline var TAP_SECONDS = 0.06;
	static inline var DRAG_STEP_SECONDS = 0.016;

	final events:Array<TimedEvent>;
	var index = 0;
	var origin = -1.0;
	public private(set) var scheduledAt = -1.0;
	public private(set) var delivered = 0;
	public var complete:Bool {
		get return index == events.length;
	}

	public function new(path:String) {
		var script = switch Json.parse(Files.readText(path).unwrap()) {
			case Ok(value): value;
			case Err(error): throw Exception('Input script is not JSON: $error');
		}
		var version = script.field("version"),
			eventsValue = script.field("events"),
			source = eventsValue == null ? null : eventsValue.asList();
		if (version == null || version.asNumber() != 1 || source == null)
			throw Exception("Invalid input script version/events");
		if (source.length == 0) throw Exception("Input script cannot be empty");
		var previous = -1.0;
		var expanded:Array<TimedEvent> = [];
		for (item in source) {
			var atValue = item.field("at"), at = atValue == null ? null : atValue.asNumber();
			if (at == null || at < 0 || at < previous)
				throw Exception("Input script times must be finite, nonnegative and ordered");
			previous = at;
			expand(item, at, expanded);
		}
		// A drag's moves can pass the next event's time: deliver in time order, keeping the script's order for ties.
		expanded.sort((a, b) -> a.at < b.at ? -1 : a.at > b.at ? 1 : a.order - b.order);
		events = expanded;
	}

	/** Adds the events `item`, timed `at`, stands for: a tap or drag is the touch events it is made of. */
	static function expand(item:JsonValue, at:Float, into:Array<TimedEvent>):Void {
		function add(time:Float, event:ScriptedEvent):Void
			into.push(TimedEvent(time, into.length, event));
		var kindValue = item.field("kind");
		if (kindValue == null || kindValue.match(Null)) kindValue = item.field("type");
		var kind = kindValue == null ? null : kindValue.asText();
		if (kind == null) throw Exception('Unsupported scripted input kind: $kindValue');
		switch kind {
			case "move":
				add(at, PointerTo(number(item, "x", kind), number(item, "y", kind)));
			case "down", "up":
				add(at, Button(kind == "down", number(item, "x", kind), number(item, "y", kind)));
			case "scroll":
				var sourceValue = item.field("source");
				var source = switch sourceValue == null || sourceValue.match(Null) ? null : sourceValue.asText() {
					case null: NativeKitTypes.ScrollSource.Unknown;
					case "wheel": NativeKitTypes.ScrollSource.Wheel;
					case "continuous": NativeKitTypes.ScrollSource.Continuous;
					case _: throw Exception("Scroll source must be wheel or continuous");
				}
				add(at, ScrollBy(number(item, "dx", kind), number(item, "dy", kind), source));
			case "key":
				add(at, Keystroke(integer(item, "key", kind, null), integer(item, "modifiers", kind, 0)));
			case "text":
				var text = item.field("text");
				var textValue = text == null ? null : text.asText();
				if (textValue == null || textValue.isEmpty())
					throw Exception("Text events require non-empty text");
				add(at, TypeText(textValue));
			case "checkpoint":
				var label = item.field("label");
				var labelValue = label == null ? null : label.asText();
				if (labelValue == null) throw Exception("Checkpoint requires a text label");
				add(at, Checkpoint(labelValue));
			case "touch":
				var actionValue = item.field("action");
				var action = switch actionValue == null ? null : actionValue.asText() {
					case "begin": NativeKitTypes.TouchAction.Begin;
					case "move": NativeKitTypes.TouchAction.Move;
					case "end": NativeKitTypes.TouchAction.End;
					case "cancel": NativeKitTypes.TouchAction.Cancel;
					case _: throw Exception("Touch action must be begin, move, end or cancel");
				}
				add(at,
					TouchAt(action, number(item, "x", kind), number(item, "y", kind), integer(item, "id", kind, 0)));
			case "tap":
				var x = number(item, "x", kind), y = number(item, "y", kind), id = integer(item, "id", kind, 0);
				add(at, TouchAt(NativeKitTypes.TouchAction.Begin, x, y, id));
				add(at + TAP_SECONDS, TouchAt(NativeKitTypes.TouchAction.End, x, y, id));
			case "drag":
				var x = number(item, "x", kind),
					y = number(item, "y", kind),
					dx = number(item, "dx", kind),
					dy = number(item, "dy", kind),
					id = integer(item, "id", kind, 0);
				var msValue = item.field("ms"),
					ms = msValue == null || msValue.match(Null) ? 200.0 : number(item, "ms", kind);
				if (ms <= 0) throw Exception("Drag ms must be positive");
				add(at, TouchAt(NativeKitTypes.TouchAction.Begin, x, y, id));
				var step = 1;
				while (step * DRAG_STEP_SECONDS * 1000.0 < ms) {
					var fraction = step * DRAG_STEP_SECONDS * 1000.0 / ms;
					add(at + step * DRAG_STEP_SECONDS,
						TouchAt(NativeKitTypes.TouchAction.Move, x + dx * fraction, y + dy * fraction, id));
					step++;
				}
				add(at + ms / 1000.0, TouchAt(NativeKitTypes.TouchAction.End, x + dx, y + dy, id));
			case "back":
				add(at, BackRequest);
			case "resize":
				var width = number(item, "width", kind), height = number(item, "height", kind);
				if (width <= 0 || height <= 0) throw Exception("Resize events require positive width/height");
				add(at, ResizeTo(width.toInt(), height.toInt()));
			case _:
				throw Exception('Unsupported scripted input kind: $kindValue');
		}
	}

	/** The number `item.name` holds, which a `kind` event requires. JSON numbers are finite. */
	static function number(item:JsonValue, name:String, kind:String):Float {
		var value = item.field(name), result = value == null ? null : value.asNumber();
		if (result == null) throw Exception('Scripted $kind events require a numeric $name');
		return result;
	}

	/** The integer `item.name` holds; `fallback` when it is absent or null, or an error when that is null too. */
	static function integer(item:JsonValue, name:String, kind:String, fallback:Null<Int>):Int {
		var value = item.field(name);
		if (value == null || value.match(Null)) {
			if (fallback == null) throw Exception('Scripted $kind events require an integer $name');
			return fallback;
		}
		var result = value.asInteger();
		if (result == null || result < -2147483648 || result > 2147483647)
			throw Exception('Scripted $kind event $name must be an integer');
		return result.toInt();
	}

	public function start(now:Float):Void {
		if (origin < 0) origin = now;
	}

	/** Null means no deadline is armed. Overdue input must not put the host to sleep. */
	public function secondsUntilNext(now:Float):Null<Float> {
		return origin < 0 || complete ? null : (deadline(index) - now).max(0.0);
	}

	function deadline(position:Int):Float {
		return origin + events[position].at;
	}

	/** Dispatch one due event; the host drains overdue input before requesting the next frame. */
	public function tick(now:Float, pump:EventPump, window:WindowHandle,
			?checkpoint:Null<String->Void>, ?before:Null<Float->Void>, ?after:Null<Float->Void>,
			?onBack:Null<Void->Void>):Bool {
		if (origin < 0 || complete || now < deadline(index)) return false;
		scheduledAt = deadline(index);
		var source = Handle(window.rawValue);
		switch events[index++].event {
			case Checkpoint(label):
				if (checkpoint != null) checkpoint(label);
				return true;
			case BackRequest:
				if (before != null) before(scheduledAt);
				var backStarted = Instant.now();
				var handler:Null<Void->Void> = onBack != null ? onBack : backHandler;
				if (handler != null) handler();
				if (after != null) after(backStarted.elapsed());
				delivered++;
				return true;
			case ResizeTo(width, height):
				if (before != null) before(scheduledAt);
				var resizeStarted = Instant.now();
				resize(window, width, height);
				if (after != null) after(resizeStarted.elapsed());
				delivered++;
				return true;
			case PointerTo(x, y):
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				pump.dispatch(PointerMove(source, x, y));
				if (after != null) after(started.elapsed());
			case Button(down, x, y):
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				pump.dispatch(PointerButton(source, NativeKitTypes.PointerButton.Left,
					down ? InputAction.Press : InputAction.Release, NativeKitTypes.Modifiers.empty(), x, y));
				if (after != null) after(started.elapsed());
			case ScrollBy(dx, dy, device):
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				pump.dispatch(PointerScroll(source, dx, dy, device));
				if (after != null) after(started.elapsed());
			case TouchAt(action, x, y, id):
				var pressure = action == NativeKitTypes.TouchAction.End || action == NativeKitTypes.TouchAction.Cancel
					? 0.0 : 1.0;
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				pump.dispatch(PlatformEvent.Touch(source, id, action, NativeKitTypes.TouchTool.Finger,
					NativeKitTypes.Modifiers.empty(), x, y, pressure, 0.0, 0.0));
				if (after != null) after(started.elapsed());
			case Keystroke(key, modifiers):
				var nativeKey = NativeKitTypes.NativeKitTypesEnumDecoders.decodeKey(key);
				var mods = NativeKitTypes.Modifiers.fromRaw(modifiers);
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				pump.dispatch(Key(source, nativeKey, 0, InputAction.Press, mods));
				pump.dispatch(Key(source, nativeKey, 0, InputAction.Release, mods));
				if (after != null) after(started.elapsed());
			case TypeText(text):
				if (before != null) before(scheduledAt);
				var started = Instant.now();
				for (codepoint in text.codePoints()) pump.dispatch(TextInput(source, codepoint));
				if (after != null) after(started.elapsed());
		}
		delivered++;
		return true;
	}

	/** Sets the window's logical size, keeping its position; the surface-resize event follows through the pump. */
	static function resize(window:WindowHandle, width:Int, height:Int):Void {
		var position = NativeKit.nk_window_get_position(window);
		if (position.status != NativeKitTypes.Result.Ok)
			throw Exception("Window position query failed: " + NativeKit.nk_last_error());
		if (NativeKit.nk_window_set_bounds(window, position.out_x, position.out_y, width, height)
			!= NativeKitTypes.Result.Ok)
			throw Exception("Scripted resize failed: " + NativeKit.nk_last_error());
	}
}

/** One scripted input, checked and typed when the script loads; a tap or drag is already its touch events. */
private enum ScriptedEvent {
	PointerTo(x:Float, y:Float);
	Button(down:Bool, x:Float, y:Float);
	ScrollBy(dx:Float, dy:Float, source:NativeKitTypes.ScrollSource);
	Keystroke(key:Int, modifiers:Int);
	TypeText(text:String);
	Checkpoint(label:String);
	TouchAt(action:NativeKitTypes.TouchAction, x:Float, y:Float, id:Int);
	BackRequest;
	ResizeTo(width:Int, height:Int);
}

/** An event with the seconds after the script starts it is due at, and its place in the script for equal times. */
private class TimedEvent {

	public function new(public final at:Float, public final order:Int, public final event:ScriptedEvent) {}
}
