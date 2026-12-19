package haxeon.ui.host;

#if !wasm
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import std.StackTrace;
import std.bytes.Bytes;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.OpenMode;
import std.fs.Path;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.process.Environment;
import std.process.OperatingSystem;
import std.time.Clock;

/**
 * What `UiHostOptions.window` asks of the desktop window beyond its size and title: a minimum size, a custom title bar,
 * icons, a saved placement and activation, and the context's hooks for reading the window's state back.
 */
internal class DesktopWindowSetup {
	final options:DesktopWindowOptions;
	final openWidth:Int;
	final openHeight:Int;
	final customChrome:Bool;
	final deferShow:Bool;
	var window:WindowHandle = WindowHandle.invalid();
	/** The bounds a maximized window restores to: the last ones read while it was not maximized. */
	var restoredPlacement:Null<WindowPlacement> = null;

	public function new(host:UiHostOptions) {
		options = host.window;
		openWidth = host.width;
		openHeight = host.height;
		customChrome = options.customTitlebar
			&& NativeKit.nk_get_capabilities().contains(Capabilities.WindowCustomDecorations);
		// Windows creates the taskbar button when the window shows, so the icons are set before that.
		deferShow = options.icons != null && Environment.operatingSystem() == OperatingSystem.Windows;
	}

	/** The window's opening width: at least the minimum. */
	public function width():Int
		return openWidth.max(options.minimumWidth);

	/** The window's opening height: at least the minimum. */
	public function height():Int
		return openHeight.max(options.minimumHeight);

	/** The flags the window is created with. */
	public function flags():WindowFlags
		return WindowFlags.Resizable | (customChrome ? WindowFlags.Borderless : WindowFlags.empty())
			| (deferShow ? WindowFlags.Hidden : WindowFlags.empty());

	/** Applies the size limits, icons and placement to the new `window`, shows it and gives `context` its hooks. */
	public function apply(window:WindowHandle, context:DesktopUiHostContext):Void {
		this.window = window;
		applySizeLimits(context.zoom);
		var icons = options.icons;
		if (icons != null) {
			var pixels = Bytes.alloc(icons.byteCount);
			var images:Array<IconImage> = [];
			var offset = 0;
			for (icon in icons.imageList()) {
				pixels.blit(offset, icon.pixels, 0, icon.pixels.length);
				var image = new IconImage {
					offset = offset,
					width = icon.width,
					height = icon.height,
					stride = icon.stride
				};
				images.push(image);
				offset += icon.pixels.length;
			}
			if (NativeKit.nk_window_set_icons(window, pixels, images) != Result.Ok)
				throw new Exception("Window icons failed: " + NativeKit.nk_last_error());
		}
		// A saved placement is applied while the window is still hidden (Windows), so it opens there without a jump.
		// One that cannot be applied, or lies on no monitor, is ignored. It was saved at the scale of the monitor the
		// window was on; moving there can change the scale, so the bounds are set once more at the new one.
		var placement = options.placement;
		if (placement != null && placement.width > 0 && placement.height > 0 && onSomeMonitor(placement)) {
			var scale = NativeKit.nk_window_get_scale(window);
			NativeKit.nk_window_set_bounds(window, placement.x, placement.y, placement.width, placement.height);
			var moved = NativeKit.nk_window_get_scale(window);
			if (scale.status == Result.Ok && moved.status == Result.Ok && moved.out_scale != scale.out_scale)
				NativeKit.nk_window_set_bounds(window, placement.x, placement.y, placement.width, placement.height);
		}
		// A window maximized from the start still has the bounds it opened with to save.
		restoredPlacement = readPlacement();
		if (deferShow && NativeKit.nk_window_show(window, true) != Result.Ok)
			throw new Exception("Window show failed: " + NativeKit.nk_last_error());
		if (placement != null && placement.maximized)
			NativeKit.nk_window_maximize(window);
		// Windows does not bring a new window forward by itself; without this a reopened window lands behind.
		if (options.activate)
			NativeKit.nk_window_activate(window);
		if (customChrome)
			context.windowControls = new WindowControls(window, context);
		context.windowActive = () -> {
			var state = NativeKit.nk_window_get_state(window);
			return state.status == Result.Ok && state.out_state.flags.contains(WindowStateFlags.Active);
		};
		context.windowPlacement = currentPlacement;
	}

	/** Keeps the custom title bar current: call it with each event the host receives. */
	public function observe(event:haxeon.platform.event.PlatformEvent, context:DesktopUiHostContext):Void {
		switch event {
			case WindowStateChanged(source, flags) if (source.rawValue == window.rawValue):
				var controls = context.windowControls;
				if (controls != null) controls.observe(flags);
			case _:
		}
	}

	/** Where the window is now, for the application to save; null while minimized or fullscreen. */
	function currentPlacement():Null<WindowPlacement> {
		var state = NativeKit.nk_window_get_state(window);
		if (state.status != Result.Ok) return null;
		var flags = state.out_state.flags;
		if (flags.contains(WindowStateFlags.Minimized) || flags.contains(WindowStateFlags.Fullscreen)) return null;
		var last = restoredPlacement;
		if (flags.contains(WindowStateFlags.Maximized))
			return last == null ? null : new WindowPlacement(last.x, last.y, last.width, last.height, true);
		var current = readPlacement();
		if (current != null) restoredPlacement = current;
		return current;
	}

	/** The minimum size in logical pixels, scaled by `zoom`, growing the window if it is smaller. */
	public function applySizeLimits(zoom:Float):Void {
		if (window.rawValue == 0 || (options.minimumWidth == 0 && options.minimumHeight == 0)) return;
		var minimumWidth = (options.minimumWidth * zoom).ceil().toInt(),
			minimumHeight = (options.minimumHeight * zoom).ceil().toInt();
		var limits = new WindowSizeLimits {min_width = minimumWidth, min_height = minimumHeight};
		if (NativeKit.nk_window_set_size_limits(window, limits) != Result.Ok)
			throw new Exception("Window size limits failed: " + NativeKit.nk_last_error());
		// New limits alone need not resize a window that is already smaller.
		var size = NativeKit.nk_window_get_size(window);
		if (size.status != Result.Ok) throw new Exception("Window size query failed: " + NativeKit.nk_last_error());
		var width = size.out_width.max(minimumWidth), height = size.out_height.max(minimumHeight);
		if (width != size.out_width || height != size.out_height) {
			var position = NativeKit.nk_window_get_position(window);
			if (position.status != Result.Ok)
				throw new Exception("Window position query failed: " + NativeKit.nk_last_error());
			if (NativeKit.nk_window_set_bounds(window, position.out_x, position.out_y, width, height) != Result.Ok)
				throw new Exception("Window minimum resize failed: " + NativeKit.nk_last_error());
		}
	}

	/** The outer bounds in logical pixels, which a later run can pass back as the placement. */
	function readPlacement():Null<WindowPlacement> {
		var position = NativeKit.nk_window_get_position(window);
		var size = NativeKit.nk_window_get_size(window);
		if (position.status != Result.Ok || size.status != Result.Ok) return null;
		// The size is the client area's; the bounds set on the next run are the outer frame's.
		var width = size.out_width, height = size.out_height;
		var frame = NativeKit.nk_window_get_frame_extents(window);
		if (frame.status == Result.Ok) {
			width += frame.out_extents.left + frame.out_extents.right;
			height += frame.out_extents.top + frame.out_extents.bottom;
		}
		return new WindowPlacement(position.out_x, position.out_y, width, height, false);
	}

	/** Whether `bounds`, set on this window, would overlap a connected monitor; yes when they cannot be listed. */
	function onSomeMonitor(bounds:WindowPlacement):Bool {
		var scale = NativeKit.nk_window_get_scale(window);
		var monitors = Bytes.alloc(16 * 4);
		var count = Bytes.alloc(4);
		count.setInt32(0, 16);
		if (scale.status != Result.Ok || NativeKit.nk_monitor_list(monitors, count) != Result.Ok) return true;
		for (index in 0...count.getInt32(0)) {
			var geometry = NativeKit.nk_monitor_get_geometry(new MonitorHandle(monitors.getInt32(index * 4)));
			if (geometry.status != Result.Ok) continue;
			var monitor = geometry.out_geometry;
			// Windows reports monitors at the system scale and a window's bounds at the window's own scale.
			var toWindow = Environment.operatingSystem() == OperatingSystem.Windows
				? monitor.scale_x / scale.out_scale : 1.0;
			if (bounds.x < (monitor.x + monitor.width) * toWindow && monitor.x * toWindow < bounds.x + bounds.width
				&& bounds.y < (monitor.y + monitor.height) * toWindow
				&& monitor.y * toWindow < bounds.y + bounds.height)
				return true;
		}
		return false;
	}
}

/**
 * `HostDiagnostics.recordPath`'s trace: one JSON object a line, a start with the window size and the app's
 * metadata, every native event, a failure with the app's diagnostic state, and a stop with the exit code.
 */
internal class EventRecording {
	final handle:FileHandle;
	final subscription:EventSubscription;
	var failed = false;
	var stopped = false;

	function new(handle:FileHandle, subscription:EventSubscription) {
		this.handle = handle;
		this.subscription = subscription;
	}

	/** Starts the trace `diagnostics` asks for, of a window opened at `width` by `height`, or null. */
	public static function start(diagnostics:HostDiagnostics, width:Int, height:Int,
			events:EventPump):Null<EventRecording> {
		var path = diagnostics.recordPath;
		if (path == null) return null;
		var directory = Path.of(path).parent();
		if (directory != null) switch Files.createDirectory(directory) {
			case Ok(_):
			case Err(error): throw new Exception('Event recording directory failed: $error');
		}
		println("recording events in " + path);
		var handle = switch FileHandle.open(path, OpenMode.Write) {
			case Ok(opened): opened;
			case Err(error): throw new Exception('Event recording failed: $error');
		};
		switch handle.write(Bytes.ofString(Json.print(record("start", [
			new JsonField("width", Integer(width)),
			new JsonField("height", Integer(height)),
			new JsonField("metadata", diagnostics.recordMetadata ?? JsonValue.Null)
		])) + "\n")) {
			case Ok(_):
			case Err(error):
				handle.dispose();
				throw new Exception('Event recording failed: $error');
		}
		var recording:Null<EventRecording> = null;
		var subscription = events.listen(value -> {
			var current = recording;
			if (current != null) current.line(record("event", [new JsonField("event", Text('$value'))]));
		});
		recording = new EventRecording(handle, subscription);
		return recording;
	}

	/** Notes the first failure, with where it happened and the application's diagnostic state. */
	public function failure(error:UiHostError, application:Null<UiApplication>):Void {
		if (failed || stopped) return;
		failed = true;
		var appState = JsonValue.Null;
		try appState = DesktopFrameRecorder.diagnosticState(application) catch (_:Exception) {}
		line(record("failure", [
			new JsonField("stage", Text('${error.stage}')),
			new JsonField("message", Text(error.message)),
			new JsonField("stack", Text(StackTrace.format((error.previous ?? error).stackTrace))),
			new JsonField("appState", appState)
		]));
	}

	/** Ends the trace with `exitCode`. */
	public function stop(exitCode:Int):Void {
		if (stopped) return;
		stopped = true;
		subscription.dispose();
		line(record("stop", [new JsonField("exitCode", Integer(exitCode))]));
		handle.dispose();
	}

	function line(value:JsonValue):Void
		_ = handle.write(Bytes.ofString(Json.print(value) + "\n"));

	/** A line of `kind`, stamped with the time, then `fields`. */
	static function record(kind:String, fields:Array<JsonField>):JsonValue {
		var all:Array<JsonField> = [new JsonField("kind", Text(kind)), new JsonField("at", Number(now()))];
		for (field in fields) all.push(field);
		return Object(JsonObject.of(all));
	}

	static function now():Float
		return Clock.unixTime();
}
#end
