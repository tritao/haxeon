package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.ui.FontCollection;
import std.bytes.Bytes;
import std.process.ArgumentError;
import std.text.Numbers;

/**
 * What `UiHost.run` opens an application with, on the desktop and in a browser: the window's title and size, the
 * application's identity, and hooks for its frames and failures. `DesktopUiHostOptions` adds what only a desktop window
 * has.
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

	/** Options copied from `source`, or the defaults. */
	public function new(?source:UiHostOptions) {
		if (source == null) return;
		title = source.title;
		applicationId = source.applicationId;
		width = source.width;
		height = source.height;
		eventQueueCapacity = source.eventQueueCapacity;
		fonts = source.fonts;
		onFrameRendered = source.onFrameRendered;
		onError = source.onError;
	}

	/** Throws a `BindingError` for options no host can open: an empty title, a size or capacity under one, a nameless font. */
	public function validate():Void {
		if (title == null || title.isEmpty() || width <= 0 || height <= 0 || eventQueueCapacity <= 0)
			throw BindingError.invalidArgument("UiHostOptions", "UI host options are invalid");
		if (fonts != null)
			for (font in fonts)
				if (font == null || font.name == null || font.name.isEmpty() || font.uri == null
					|| font.uri.isEmpty())
					throw BindingError.invalidArgument("UiHostOptions", "UI font asset is invalid");
	}
}

/** Window, pacing, and deterministic-capture policy for the desktop UI host. */
class DesktopUiHostOptions extends UiHostOptions {
	/** Draws the title bar in the application, where the platform lets it; otherwise the window keeps the system's. */
	public var customTitlebar:Bool = false;

	/** Where to put the window before it is first shown, such as where it was on the last run; null lets the system choose. */
	public var placement:Null<WindowPlacement> = null;
	/** Brings the window to the front once shown, as when it replaces a window the user was working in. */
	public var activate:Bool = false;
	/** Minimum application layout size, scaled by application zoom for native limits.
	 * Zero leaves an axis unconstrained. */
	public var minimumWidth:Int = 0;

	/** Minimum application layout height, as `minimumWidth`. */
	public var minimumHeight:Int = 0;

	/** A file of timed input to play into the window (`ScriptedInput`), for tests and captures. */
	public var inputScriptPath:Null<String> = null;

	/** How often the host polls while the application asks for frames continuously, in frames a second. */
	public var targetFps:Float = 60.0;

	/** Where a capture writes its diagnostics and, on X11, a window image; null takes no capture. */
	public var captureDirectory:Null<String> = null;

	/** Append-only JSONL trace of native events and host failures. */
	public var recordPath:Null<String> = null;
	/** Capture after this wall-clock interval while preserving normal frame scheduling. */
	public var captureSeconds:Float = 0.0;
	/**
	 * Holds capture until the application says its content is loaded. Frames rendered while this
	 * returns false do not count toward the capture frame limit or start the `captureSeconds` timer, so a capture of
	 * an application that opens its document in the background shows the document, not its loading state.
	 */
	public var captureReady:Null<Void->Bool> = null;
	/** True while application state changes without input events, such as live simulation. */
	public var continuousFrames:Null<Void->Bool> = null;
	/** How many of the latest events a capture's diagnostics list; zero lists none. */
	public var eventHistoryLimit:Int = 100;

	/** The window's and the taskbar's icons; null keeps the platform's. */
	public var icons:Null<ApplicationIconSet> = null;

	/**
	 * With a capture, counts allocations by type and samples their call stacks from four seconds into it, and writes
	 * them to `allocations.json` in the capture directory, for `scripts/alloc-sites.py`. Counting sends every allocation
	 * through the ordinary allocator, so the capture's frame times are not measurements.
	 */
	public var captureAllocations:Bool = false;
	/**
	 * Collects at frame boundaries, holding collection off while a frame renders (`FrameGcScheduler`). Off, the collector
	 * runs whenever its trigger is reached, for comparing the two.
	 */
	public var frameCollection:Bool = true;

	/** Options copied from `source`, with its desktop settings when it has them. */
	public function new(?source:UiHostOptions) {
		super(source);
		if (!(source is DesktopUiHostOptions)) return;
		var desktop:DesktopUiHostOptions = cast source;
		customTitlebar = desktop.customTitlebar;
		placement = desktop.placement;
		activate = desktop.activate;
		minimumWidth = desktop.minimumWidth;
		minimumHeight = desktop.minimumHeight;
		inputScriptPath = desktop.inputScriptPath;
		targetFps = desktop.targetFps;
		captureDirectory = desktop.captureDirectory;
		recordPath = desktop.recordPath;
		captureSeconds = desktop.captureSeconds;
		captureReady = desktop.captureReady;
		continuousFrames = desktop.continuousFrames;
		eventHistoryLimit = desktop.eventHistoryLimit;
		icons = desktop.icons;
		captureAllocations = desktop.captureAllocations;
		frameCollection = desktop.frameCollection;
	}

	/**
	 * Applies the host's capture and scripted input flags and returns the options.
	 * `--capture=DIR` (`captureDirectory`), `--capture-seconds=S` (capture after S seconds instead),
	 * `--capture-allocations` (`captureAllocations`), `--frame-gc=on|off` (`frameCollection`) and `--input-script=PATH`
	 * (`inputScriptPath`). Other arguments are the app's and are left alone. A value a flag does not take is an
	 * `InvalidValue`.
	 */
	public function withArguments(arguments:Array<String>):Result<DesktopUiHostOptions, ArgumentError> {
		for (argument in arguments) {
			if (argument == "--capture-allocations") {
				captureAllocations = true;
				continue;
			}
			var separator = argument.find("=");
			if (!argument.startsWith("--") || separator == null)
				continue;
			var value = argument.slice(argument.indexAfter(separator));
			switch argument.slice(argument.startIndex(), separator) {
				case "--capture":
					captureDirectory = value;
				case "--capture-seconds":
					captureSeconds = switch Numbers.parseFloat(value) {
						case Ok(seconds) if (seconds.isFinite() && seconds >= 0): seconds;
						case _: return Err(InvalidValue("--capture-seconds", value, "a number of seconds, 0 or more"));
					}
				case "--input-script":
					inputScriptPath = value;
				case "--frame-gc":
					frameCollection = switch value {
						case "on": true;
						case "off": false;
						case _: return Err(InvalidValue("--frame-gc", value, "on or off"));
					}
				case _:
			}
		}
		return Ok(this);
	}

	/**
	 * Throws a `BindingError` for options a desktop host cannot open, as `UiHostOptions.validate` does, or for settings that
	 * contradict each other: a timed capture or an allocation count without a capture directory.
	 */
	override public function validate():Void {
		super.validate();
		if (minimumWidth < 0 || minimumHeight < 0 || targetFps <= 0.0 || captureSeconds < 0.0
			|| !captureSeconds.isFinite() || eventHistoryLimit < 0)
			throw BindingError.invalidArgument("DesktopUiHostOptions", "Desktop UI host options are invalid");
		if (captureDirectory != null && captureDirectory.isEmpty())
			throw BindingError.invalidArgument("DesktopUiHostOptions", "Desktop UI capture directory cannot be empty");
		if (recordPath != null && recordPath.isEmpty())
			throw BindingError.invalidArgument("DesktopUiHostOptions", "Desktop UI recording path cannot be empty");
		if (captureSeconds > 0.0 && captureDirectory == null)
			throw BindingError.invalidArgument("DesktopUiHostOptions", "Timed desktop captures require a directory");
		if (captureAllocations && captureDirectory == null)
			throw BindingError.invalidArgument("DesktopUiHostOptions",
				"Capturing allocations requires a capture directory");
	}

	@:allow(haxeon.ui.host.DesktopUiHost)
	@:allow(haxeon.ui.host.HostedUiApp)
	function captureFrameLimit(frames:Int):Int {
		if (captureSeconds > 0.0 && frames > 0)
			throw "Timed desktop captures cannot also use --frames";
		return captureDirectory != null && captureSeconds == 0.0 && frames == 0 ? 3 : frames;
	}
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
			throw "Window icon dimensions, stride, and byte count must agree";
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
			throw "An application icon set requires 1 to 16 images";
		var total = 0;
		for (image in images) {
			if (image == null || image.pixels.length > 0x7fffffff - total)
				throw "Application icon set is too large";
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
