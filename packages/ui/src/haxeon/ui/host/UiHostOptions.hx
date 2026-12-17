package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.ui.FontCollection;
import std.bytes.Bytes;
import std.json.JsonValue;
import std.memory.CollectorMode;
import std.process.ArgumentError;

/**
 * What `UiHost.run` opens an application with: the window's title and size, the application's identity, and hooks for
 * its frames, its content and its failures. `window` holds what only a desktop window has, and `diagnostics` what a
 * developer or a test turns on, which the host's command-line flags add to.
 */
class UiHostOptions {
	/** The window's title, and the application's name where the platform shows one. Not empty. */
	public var title:String = "NativeKit UI";

	/** Stable application identifier passed to the desktop platform. */
	public var applicationId:Null<String> = null;

	/** The window's opening width, in logical pixels. */
	public var width:Int = 1280;

	/** The window's opening height, in logical pixels. */
	public var height:Int = 800;

	/** How many platform events wait to be read before the platform drops input. */
	public var eventQueueCapacity:Int = 256;

	/** Additional browser fonts loaded before the application starts. */
	public var fonts:Null<Array<UiFontAsset>> = null;

	/** Called after a successful frame render. */
	public var onFrameRendered:Null<Void->Void> = null;

	/** Observes a host failure before `UiHost` throws it to the runner. */
	public var onError:Null<UiHostError->Void> = null;

	/**
	 * Whether the application's content has loaded, such as a document it opens in the background. A capture and an
	 * input script wait for it: frames rendered while it returns false do not count toward the capture, start its timer
	 * or play input, so a capture shows the content, not its loading state. Null means from the first frame.
	 */
	public var contentReady:Null<Void->Bool> = null;

	/** True while application state changes without input events, such as a running simulation: each frame asks for the next. */
	public var continuousFrames:Null<Void->Bool> = null;

	/** How often the host polls while the application has a poll callback, in times a second. */
	public var targetFps:Float = 60.0;

	/**
	 * The garbage collector tuning preset applied on desktop targets (`Interactive` by default, enabling concurrent
	 * marking for short frame pauses). Null leaves the collector as configured; ignored on Wasm.
	 */
	public var collectorMode:Null<CollectorMode> = CollectorMode.Interactive;

	/** The desktop window's settings; a browser host has no window of its own and ignores them. */
	public var window:DesktopWindowOptions = new DesktopWindowOptions();

	/** Captures, recordings and scripted input, for development and tests; desktop only. */
	public var diagnostics:HostDiagnostics = new HostDiagnostics();

	/** The defaults: a 1280 by 800 window, nothing captured. */
	public function new() {}

	/** Throws a `BindingError` for options no host can open: an empty title, a size, capacity or rate under one, a nameless font. */
	public function validate():Void {
		if (title == null || title.isEmpty() || width <= 0 || height <= 0 || eventQueueCapacity <= 0
			|| !(targetFps > 0.0) || window == null || diagnostics == null)
			throw BindingError.invalidArgument("UiHostOptions", "UI host options are invalid");
		if (fonts != null)
			for (font in fonts)
				if (font == null || font.name == null || font.name.isEmpty() || font.uri == null
					|| font.uri.isEmpty())
					throw BindingError.invalidArgument("UiHostOptions", "UI font asset is invalid");
		window.validate();
		diagnostics.validate();
	}
}

/** What a desktop window can have beyond its title and size. */
class DesktopWindowOptions {
	/** Draws the title bar in the application, where the platform lets it; otherwise the window keeps the system's. */
	public var customTitlebar:Bool = false;

	/** Where to put the window before it is first shown, such as where it was on the last run; null lets the system choose. */
	public var placement:Null<WindowPlacement> = null;

	/** Brings the window to the front once shown, as when it replaces a window the user was working in. */
	public var activate:Bool = false;

	/**
	 * Minimum application layout width, scaled by application zoom for native limits. Zero leaves the axis
	 * unconstrained.
	 */
	public var minimumWidth:Int = 0;

	/** Minimum application layout height, as `minimumWidth`. */
	public var minimumHeight:Int = 0;

	/** The window's and the taskbar's icons; null keeps the platform's. */
	public var icons:Null<ApplicationIconSet> = null;

	/** The system's title bar, no minimum, no icons. */
	public function new() {}

	/** Throws a `BindingError` for a negative minimum size. */
	public function validate():Void {
		if (minimumWidth < 0 || minimumHeight < 0)
			throw BindingError.invalidArgument("DesktopWindowOptions", "A minimum window size cannot be negative");
	}
}

/**
 * What a desktop host records and plays for development and tests: a capture of the window, a trace of its events, timed
 * input, and how it collects. An application may set them, as from its own flags; `withArguments` adds the host's.
 */
class HostDiagnostics {
	/** A capture to take, or null. */
	public var capture:Null<Capture> = null;

	/** Where to append a JSONL trace of native events and host failures, or null for none. */
	public var recordPath:Null<String> = null;

	/** What the trace's start line says about the run, such as its arguments. */
	public var recordMetadata:Null<JsonValue> = null;

	/** A file of timed input to play into the window (`ScriptedInput`), or null. */
	public var inputScriptPath:Null<String> = null;

	/** How many of the latest events a capture's diagnostics list; zero lists none. */
	public var eventHistoryLimit:Int = 100;

	/**
	 * Collects at frame boundaries, holding collection off while a frame renders (`FrameGcScheduler`). Off, the collector
	 * runs whenever its trigger is reached, for comparing the two.
	 */
	public var frameCollection:Bool = true;

	/** Nothing captured, recorded or played; collection at frame boundaries. */
	public function new() {}

	/**
	 * These settings with the host's flags among `arguments` applied: `--capture=DIR` (a capture into DIR),
	 * `--capture-seconds=S` (taken S seconds after the content is ready), `--capture-allocations` (with an allocation
	 * count), `--frame-gc=on|off` (`frameCollection`) and `--input-script=PATH` (`inputScriptPath`). Flags refine a capture
	 * the application set. Other arguments are the application's and are left alone. A value a flag does not take is an
	 * `InvalidValue`, and a capture flag with no capture to refine `Requires` `--capture`.
	 */
	public function withArguments(arguments:Array<String>):Result<HostDiagnostics, ArgumentError> {
		var directory:Null<String> = null, seconds:Null<Float> = null, allocations = false;
		var result = copy();
		for (argument in arguments) {
			if (argument == "--capture-allocations") {
				allocations = true;
				continue;
			}
			var separator = argument.find("=");
			if (!argument.startsWith("--") || separator == null)
				continue;
			var value = argument.slice(argument.indexAfter(separator));
			switch argument.slice(argument.startIndex(), separator) {
				case "--capture":
					if (value.isEmpty()) return Err(InvalidValue("--capture", value, "a directory"));
					directory = value;
				case "--capture-seconds":
					seconds = switch Float.parse(value) {
						case Ok(parsed) if (parsed.isFinite() && parsed >= 0): parsed;
						case _: return Err(InvalidValue("--capture-seconds", value, "a number of seconds, 0 or more"));
					}
				case "--input-script":
					if (value.isEmpty()) return Err(InvalidValue("--input-script", value, "a file path"));
					result.inputScriptPath = value;
				case "--frame-gc":
					result.frameCollection = switch value {
						case "on": true;
						case "off": false;
						case _: return Err(InvalidValue("--frame-gc", value, "on or off"));
					}
				case _:
			}
		}
		if (directory == null && seconds == null && !allocations) return Ok(result);
		var base = capture;
		var into = directory ?? (base == null ? null : base.directory);
		if (into == null)
			return Err(Requires(seconds != null ? "--capture-seconds" : "--capture-allocations", "--capture"));
		result.capture = new Capture(into,
			seconds != null ? CaptureTrigger.After(seconds) : base == null ? null : base.trigger,
			allocations || (base != null && base.allocations));
		return Ok(result);
	}

	/** Whether `argument` is one of the flags `withArguments` reads, so a program that checks its own leaves it alone. */
	public static function ownsArgument(argument:String):Bool
		return argument == "--capture-allocations" || argument.startsWith("--capture=")
			|| argument.startsWith("--capture-seconds=") || argument.startsWith("--input-script=")
			|| argument.startsWith("--frame-gc=");

	/** Throws a `BindingError` for an empty recording path or input script path, or a negative event history. */
	public function validate():Void {
		if ((recordPath != null && recordPath.isEmpty()) || (inputScriptPath != null && inputScriptPath.isEmpty())
			|| eventHistoryLimit < 0)
			throw BindingError.invalidArgument("HostDiagnostics", "Host diagnostics are invalid");
	}

	function copy():HostDiagnostics {
		var result = new HostDiagnostics {
			capture = capture,
			recordPath = recordPath,
			recordMetadata = recordMetadata,
			inputScriptPath = inputScriptPath,
			eventHistoryLimit = eventHistoryLimit,
			frameCollection = frameCollection
		};
		return result;
	}
}

/**
 * A capture of a desktop window once the content is ready (`UiHostOptions.contentReady`): diagnostics written to
 * `directory` (the UI tree, the app's state, frame metrics, the latest events and, on X11, a window image), after which
 * the host stops.
 */
class Capture {
	/** The frames a capture takes when it names no trigger and no `--frames` limit is given. */
	public static inline final DefaultFrames = 3;

	/** Where the diagnostics are written. */
	public final directory:String;

	/** When it is taken. */
	public final trigger:CaptureTrigger;

	/**
	 * Counts allocations by type and samples their call stacks from four seconds into the capture, and writes them to
	 * `allocations.json`, for `haxeon heap allocations`. Counting sends every allocation through the ordinary allocator,
	 * so the capture's frame times are not measurements.
	 */
	public final allocations:Bool;

	/** A capture into `directory`, after `DefaultFrames` frames unless `trigger` says otherwise; throws for an empty directory or a negative trigger. */
	public function new(directory:String, ?trigger:CaptureTrigger, allocations:Bool = false) {
		if (directory == null || directory.isEmpty())
			throw BindingError.invalidArgument("Capture", "A capture needs a directory");
		var chosen = trigger ?? CaptureTrigger.Frames(DefaultFrames);
		switch chosen {
			case Frames(count) if (count < 1):
				throw BindingError.invalidArgument("Capture", "A capture takes at least one frame");
			case After(seconds) if (!seconds.isFinite() || seconds < 0.0):
				throw BindingError.invalidArgument("Capture", "A capture's delay must be finite and not negative");
			case _:
		}
		this.directory = directory;
		this.trigger = chosen;
		this.allocations = allocations;
	}
}

/** When a capture is taken, counted from the first frame the content is ready. */
enum CaptureTrigger {
	/** After that many frames; the runner's `--frames` sets another count. */
	Frames(count:Int);

	/** After that many seconds, the frames rendering as they would without a capture. */
	After(seconds:Float);
}

/** An additional browser font fetched by URL. */
class UiFontAsset {
	/** The name the font is registered under, which styles name it by. */
	public final name:String;

	/** Where it is fetched from. */
	public final uri:String;

	/** The family it is added to, as `FontCollection.addData` takes it. */
	public final family:FontFamily;

	/** A font named `name`, fetched from `uri`, in `family`. */
	public function new(name:String, uri:String, family:FontFamily) {
		this.name = name;
		this.uri = uri;
		this.family = family;
	}
}

/** RGBA8 rows for a desktop window icon. Stride is measured in bytes. */
class WindowIcon {
	/** Width in pixels. */
	public final width:Int;

	/** Height in pixels. */
	public final height:Int;

	/** Bytes from the start of one row to the next: at least `width * 4`. */
	public final stride:Int;

	/** `height` rows of `stride` bytes. */
	public final pixels:Bytes;

	/** An icon of `pixels`; throws when the sizes, the stride and the byte count disagree. */
	public function new(width:Int, height:Int, stride:Int, pixels:Bytes) {
		if (width <= 0 || height <= 0 || pixels == null || width > 0x1fffffff || stride < width * 4
			|| height > (0x7fffffff / stride).toInt() || pixels.length != stride * height)
			throw new Exception("Window icon dimensions, stride, and byte count must agree");
		this.width = width;
		this.height = height;
		this.stride = stride;
		this.pixels = pixels;
	}
}

/** RGBA8 images at the sizes supplied by an application. */
class ApplicationIconSet {
	final images:Array<WindowIcon>;

	/** The pixel bytes of every image together. */
	public final byteCount:Int;

	/** A set of 1 to 16 `images`, copied; throws for none, too many, or more bytes than an `Int` counts. */
	public function new(images:Array<WindowIcon>) {
		if (images == null || images.length == 0 || images.length > 16)
			throw new Exception("An application icon set requires 1 to 16 images");
		var total = 0;
		for (image in images) {
			if (image == null || image.pixels.length > 0x7fffffff - total)
				throw new Exception("Application icon set is too large");
			total += image.pixels.length;
		}
		this.images = images.copy();
		this.byteCount = total;
	}

	/** A copy of the images, in the order given. */
	public function imageList():Array<WindowIcon> {
		return images.copy();
	}
}

/**
	Where a desktop window sits, so an application can put it back there on its next run: the outer bounds in logical
	screen pixels, and whether it is maximized. For a maximized window the bounds are the ones it restores to.
**/
class WindowPlacement {
	/** The left edge. */
	public final x:Int;

	/** The top edge. */
	public final y:Int;

	/** The outer width. */
	public final width:Int;

	/** The outer height. */
	public final height:Int;

	/** Whether the window is maximized; the bounds are then the ones it restores to. */
	public final maximized:Bool;

	/** A placement at `x`, `y` of `width` by `height`, maximized or not. */
	public function new(x:Int, y:Int, width:Int, height:Int, maximized:Bool) {
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
		this.maximized = maximized;
	}
}
