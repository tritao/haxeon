package haxeon.ui.recording;

import haxeon.image.ImageTypes.PixelFormat;
import haxeon.image.Images;
import haxeon.platform.event.EventPump;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.host.HeadlessUiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.testing.UiLayoutAudit;
import haxeon.ui.testing.UiLayoutAudit.UiAuditReport;
import haxeon.ui.testing.UiLayoutAudit.UiFinding;
import haxeon.ui.testing.UiTestDriver;
import haxeon.ui.theme.Theme;
import std.bytes.Bytes;
import std.fs.Files;
import std.json.Json;
import std.json.JsonObject;
import std.json.JsonObject.JsonField;
import std.json.JsonValue;
import std.process.Child;
import std.process.Command;
import std.process.Redirect;

/** Visual capture configuration for `VisualRecorder` (`--visual` and `--video` modes). */
typedef VisualOptions = {
	/** Directory where PNG screenshots, JSON metadata, MP4 videos, captions, and `manifest.json` are written. */
	final outputDir:String;

	/** Whether to encode MP4 journey videos via piped `ffmpeg`. */
	final recordVideo:Bool;

	/** Whether to select the dark theme for recorded runs. */
	final darkTheme:Bool;

	/** Framebuffer scale factor relative to logical UI pixels. */
	final pixelScale:Float;

	/** Frames per second for encoded videos. */
	final fps:Int;

	/** Pacing multiplier applied to synthetic glide, ripple, and hold durations. */
	final pace:Float;

	/** When true, suppresses burned-in cursor, ripple, and HUD overlays on video frames. */
	final cleanOverlay:Bool;

	/** When true, burns `ScreencastHud` keycap pills directly onto video frames. */
	final burnHud:Bool;
}

/** Abstraction over a driven UI view that `VisualRecorder` renders, queries, and synchronizes with. */
interface RecordingTarget {
	/** The driven `UiContext` (not owned or disposed by the recorder). */
	function context():UiContext;

	/** The current viewport layout frame. */
	function layoutFrame():LayoutFrame;

	/** Advances the driven application by one frame and returns the submitted render tree. */
	function submit():RenderNode;

	/** The tree last submitted. */
	function tree():RenderNode;

	/** Whether `node` is currently visible within its clip rects and viewport. */
	function onScreen(node:RenderNode):Bool;

	/** Whether an embedded viewport camera is mid-transition. */
	function cameraAnimating():Bool;

	/** Advances a deterministic embedded camera transition clock by `deltaSeconds`. */
	function advanceCameraClock(deltaSeconds:Float):Void;

	/** Immediately settles any active embedded camera transition. */
	function settleCamera():Void;
}

/** Default `RecordingTarget` adapter over a plain `UiTestDriver` without an embedded 3D camera clock. */
class UiTestDriverTarget implements RecordingTarget {
	/** Wraps `driver` so it can be recorded directly by `VisualRecorder` or `UiJourneyHarness`. */
	public function new(final driver:UiTestDriver) {}

	/** Returns the driver's `UiContext`. */
	public function context():UiContext return driver.ui;

	/** Returns the driver's `LayoutFrame`. */
	public function layoutFrame():LayoutFrame return driver.frame;

	/** Submits one frame through the wrapped driver. */
	public function submit():RenderNode return driver.submit();

	/** Returns the last submitted render tree from the wrapped driver. */
	public function tree():RenderNode return driver.tree();

	/** Delegates visibility checking to `driver.onScreen`. */
	public function onScreen(node:RenderNode):Bool return driver.onScreen(node);

	/** Always returns false because plain `UiTestDriver` instances have no embedded camera clock. */
	public function cameraAnimating():Bool return false;

	/** No-op for plain `UiTestDriver` instances without an embedded camera clock. */
	public function advanceCameraClock(_deltaSeconds:Float):Void {}

	/** No-op for plain `UiTestDriver` instances without an embedded camera clock. */
	public function settleCamera():Void {}
}

private typedef RgbaImage = {
	final bytes:Bytes;
	final width:Int;
	final height:Int;
}

private typedef RgbColor = {
	final r:Int;
	final g:Int;
	final b:Int;
}

private typedef RingSpec = {
	final cx:Int;
	final cy:Int;
	final radius:Float;
	final thickness:Float;
	final alpha:Float;
	final color:RgbColor;
}

private typedef StepMetaInput = {
	final journey:String;
	final stepName:String;
	final index:Int;
	final driver:RecordingTarget;
	final fbWidth:Int;
	final fbHeight:Int;
	final videoTime:Float;
	final report:UiAuditReport;
	final activeFindings:Array<UiFinding>;
}

private typedef RecordedCue = {
	final startSeconds:Float;
	final endSeconds:Float;
	final kind:String;
	final phase:String;
	final holdSeconds:Float;
	final text:String;
}

private typedef RecordedInputEvent = {
	final startSeconds:Float;
	final endSeconds:Float;
	final kind:String;
	final keys:Array<String>;
	final text:String;
	final label:String;
}

private typedef RecordedStep = {
	final index:Int;
	final name:String;
	final slug:String;
	final image:String;
	final meta:String;
	final width:Int;
	final height:Int;
	final findings:Int;
	final videoTimeSeconds:Float;
	final inVideo:Bool;
}

private typedef RecordedJourney = {
	final name:String;
	final domain:Null<String>;
	final subcategory:Null<String>;
	final title:Null<String>;
	final tier:Null<String>;
	final flagship:Bool;
	final passed:Bool;
	final error:Null<String>;
	final durationMs:Int;
	final video:Null<String>;
	final captions:Null<String>;
	final inputs:Null<String>;
	final steps:Array<RecordedStep>;
}

/**
 * Captures real offscreen GPU screenshots (PNG + structured metadata) and deterministic paced journey videos (MP4 via
 * piped `ffmpeg`) using `HeadlessUiHost` — zero window, zero Xvfb, zero ImageMagick.
 */
class VisualRecorder implements Disposable {
	static inline final MAX_GPU_SETTLE_PASSES = 3;
	// Human-readable pacing durations (in seconds at pace = 1.0), scaled by `options.fps * options.pace`.
	static inline final PRE_CLICK_HOLD_SECONDS = 0.16;
	static inline final RIPPLE_SECONDS = 0.30;
	static inline final POST_CLICK_HOLD_SECONDS = 0.50;
	static inline final ACTION_HOLD_SECONDS = 0.65;
	static inline final STEP_HOLD_SECONDS = 1.80;
	static inline final LAUNCH_HOLD_SECONDS = 0.40;
	static inline final END_HOLD_SECONDS = 1.50;

	// 12x18 classic arrow cursor mask: '1' = dark outline, '2' = white fill, '.' = transparent.
	static final CURSOR_BITMAP:Array<String> = [
		"1...........",
		"11..........",
		"121.........",
		"1221........",
		"12221.......",
		"122221......",
		"1222221.....",
		"12222221....",
		"122222221...",
		"1222222221..",
		"12222211111.",
		"1221221.....",
		"121.1221....",
		"11..1221....",
		"1....1221...",
		".....1221...",
		"......11....",
		"............"
	];
	static final CURSOR_ROWS:Array<Bytes> = [for (row in CURSOR_BITMAP) Bytes.ofString(row)];

	/** Capture configuration passed when constructing this recorder. */
	public final options:VisualOptions;

	final host:HeadlessUiHost;
	final journeys:Array<RecordedJourney> = [];

	var currentJourney:String = "";
	var currentDomain:Null<String> = null;
	var currentSubcategory:Null<String> = null;
	var currentTitle:Null<String> = null;
	var currentTier:Null<String> = null;
	var currentFlagship:Bool = false;
	var currentSteps:Array<RecordedStep> = [];
	var currentCues:Array<RecordedCue> = [];
	var currentInputs:Array<RecordedInputEvent> = [];
	var currentVideoRel:Null<String> = null;
	var currentCaptionsRel:Null<String> = null;
	var currentInputsRel:Null<String> = null;
	var ffmpeg:Null<Child> = null;
	var videoWidth:Int = 0;
	var videoHeight:Int = 0;
	var videoFramesWritten:Int = 0;
	var videoFailed:Bool = false;

	var lastRgba:Null<Bytes> = null;
	var scratchRgba:Null<Bytes> = null;
	var hasLastFrame:Bool = false;
	var lastWidth:Int = 0;
	var lastHeight:Int = 0;
	var videoCanvas:Null<Bytes> = null;
	var letterboxBg:Null<Bytes> = null;
	var pausePacing:Bool = false;
	var videoPaused:Bool = false;
	var pendingPreActionCue:Bool = false;
	var activeHudKind:Null<String> = null;
	var activeHudText:Null<String> = null;
	var pointerX:Float = 800.0;
	var pointerY:Float = 500.0;
	var hasPointer:Bool = false;

	/** Creates a recorder backed by a new `HeadlessUiHost` and ensures `options.outputDir` exists. */
	public function new(fonts:FontCollection, events:EventPump, options:VisualOptions) {
		this.options = options;
		host = HeadlessUiHost(fonts, events);
		Files.createDirectory(options.outputDir).unwrap();
	}

	/** Returns the headless GPU `UiHostContext` owned by this recorder. */
	public function hostContext():UiHostContext return host.context;

	/** Returns the dark theme when `options.darkTheme` is true, or null for the application default. */
	public function theme():Null<Theme> return options.darkTheme ? Theme.dark() : null;

	/** Resets per-journey capture state and creates the journey output folder. */
	public function beginJourney(name:String, ?domain:String, ?subcategory:String, ?title:String,
			?tier:String, flagship:Bool = false):Void {
		currentJourney = name;
		currentDomain = domain;
		currentSubcategory = subcategory;
		currentTitle = title;
		currentTier = tier;
		currentFlagship = flagship;
		currentSteps = [];
		currentCues = [];
		currentInputs = [];
		currentVideoRel = null;
		currentCaptionsRel = null;
		currentInputsRel = null;
		videoFramesWritten = 0;
		videoFailed = false;
		videoPaused = false;
		pendingPreActionCue = false;
		activeHudKind = null;
		activeHudText = null;
		hasLastFrame = false;
		lastWidth = 0;
		lastHeight = 0;
		hasPointer = false;
		Files.createDirectory(journeyDir(name)).unwrap();
	}

	/** Finalizes video encoding, writes captions/inputs/journey metadata, and records the journey summary. */
	public function endJourney(passed:Bool, error:Null<String>, durationMs:Int):Void {
		activeHudKind = null;
		activeHudText = null;
		// Hold at the end of a journey video so the final state is easy to read.
		if (options.recordVideo && ffmpeg != null && hasLastFrame && lastRgba != null && !videoFailed) {
			writeRepeated(lastRgba, lastWidth, lastHeight, framesFor(END_HOLD_SECONDS), -1.0, 0);
		}
		// Extend the last milestone cue cleanly to the end of the video.
		final endT = currentVideoTime();
		if (currentCues.length > 0) {
			final last = currentCues[currentCues.length - 1];
			if (endT > last.endSeconds) {
				currentCues[currentCues.length - 1] = {
					startSeconds: last.startSeconds,
					endSeconds: endT,
					kind: last.kind,
					phase: last.phase,
					holdSeconds: last.holdSeconds,
					text: last.text
				};
			}
		}
		if (currentInputs.length > 0 && endT > 0.0) {
			final lastInput = currentInputs[currentInputs.length - 1];
			if (lastInput.endSeconds > endT) {
				currentInputs[currentInputs.length - 1] = {
					startSeconds: lastInput.startSeconds,
					endSeconds: Math.max(lastInput.startSeconds + 0.1, endT),
					kind: lastInput.kind,
					keys: lastInput.keys,
					text: lastInput.text,
					label: lastInput.label
				};
			}
		}
		stopVideo();
		if (options.recordVideo && currentCues.length > 0) writeCaptions(currentJourney);
		if (options.recordVideo && currentInputs.length > 0) writeInputs(currentJourney);
		// Drain any stray frame steps left behind by the closing view.
		host.runFrameSteps();
		journeys.push({
			name: currentJourney,
			domain: currentDomain,
			subcategory: currentSubcategory,
			title: currentTitle,
			tier: currentTier,
			flagship: currentFlagship,
			passed: passed,
			error: error,
			durationMs: durationMs,
			video: currentVideoRel,
			captions: currentCaptionsRel,
			inputs: currentInputsRel,
			steps: currentSteps
		});
		writeJourneyManifest(journeys[journeys.length - 1]);
	}

	/**
	 * Emits a pre-action narration cue at the current video timestamp so voiceover introduces what the cursor is about
	 * to do while the gesture unfolds, rather than speaking retroactively after the step completes.
	 */
	public function narrate(text:String):Void {
		if (!options.recordVideo || videoPaused) return;
		final trimmed = text.trim();
		if (trimmed == "") return;
		final start = currentVideoTime();
		addMilestoneCue(start, start + STEP_HOLD_SECONDS, trimmed, "before", 0.0);
		pendingPreActionCue = true;
	}

	/**
	 * Finishes any active embedded viewport camera transition before a milestone audit or hold. In video mode, steps the
	 * deterministic camera clock at `1 / fps` so camera glides are smooth, frame-exact, and immune to host load.
	 */
	public function finishCameraTransition(driver:RecordingTarget):Void {
		if (!driver.cameraAnimating()) return;
		if (options.recordVideo && !videoPaused && !pausePacing) {
			final stepSec = options.fps > 0 ? 1.0 / options.fps : (1.0 / 30.0);
			final maxFrames = Math.ceil(3.0 / stepSec);
			var frames = 0;
			while (driver.cameraAnimating() && frames < maxFrames) {
				driver.advanceCameraClock(stepSec);
				final frame = renderSettled(driver);
				ensureVideoStarted(frame.width, frame.height);
				emitVideoFrame(frame.rgba, frame.width, frame.height, -1.0, 0);
				frames++;
			}
			driver.settleCamera();
			final settled = renderSettled(driver);
			ensureVideoStarted(settled.width, settled.height);
			emitVideoFrame(settled.rgba, settled.width, settled.height, -1.0, 0);
		} else {
			driver.settleCamera();
		}
	}

	/** Renders the live GPU UI + viewports, saves PNG + metadata, and appends video hold frames. */
	public function captureStep(journey:String, stepName:String, driver:RecordingTarget, report:UiAuditReport,
			?actionableFindings:Array<UiFinding>, ?narration:String):Void {
		if (journey != currentJourney) return;
		final activeFindings = actionableFindings ?? report.findings;
		final inVideo = !videoPaused;
		finishCameraTransition(driver);
		final rendered = renderSettled(driver, inVideo);
		final index = currentSteps.length;
		final prefix = (index < 10 ? "0" : "") + index;
		final slug = sanitize(stepName);
		final fileBase = prefix + "-" + slug;
		final dir = journeyDir(journey);
		final pngPath = dir + "/" + fileBase + ".png";
		final metaPath = dir + "/" + fileBase + ".json";

		final encoded = switch Images.encodePng(rendered.rgba, rendered.width, rendered.height, PixelFormat.Rgba8) {
			case Ok(bytes): bytes;
			case Err(error): throw Exception('Failed to encode step PNG $pngPath: ${error.describe()}');
		};
		Files.write(pngPath, encoded).unwrap();

		final videoTime = currentVideoTime();
		final metaJson = buildStepMeta({
			journey: journey,
			stepName: stepName,
			index: index,
			driver: driver,
			fbWidth: rendered.width,
			fbHeight: rendered.height,
			videoTime: videoTime,
			report: report,
			activeFindings: activeFindings
		});
		Files.writeText(metaPath, Json.print(metaJson, "  ") + "\n").unwrap();

		currentSteps.push({
			index: index,
			name: stepName,
			slug: slug,
			image: journey + "/" + fileBase + ".png",
			meta: journey + "/" + fileBase + ".json",
			width: rendered.width,
			height: rendered.height,
			findings: activeFindings.length,
			videoTimeSeconds: videoTime,
			inVideo: inVideo
		});

		if (options.recordVideo && !videoPaused) {
			ensureVideoStarted(rendered.width, rendered.height);
			final holdStart = currentVideoTime();
			final isBoilerplateLaunch = (narration == null || narration.trim() == "")
				&& stepName.trim().toLowerCase() == "launch";
			final holdSec = isBoilerplateLaunch ? LAUNCH_HOLD_SECONDS : STEP_HOLD_SECONDS;
			final effectiveHold = holdSec * (options.pace > 0.0 ? options.pace : 1.0);
			if (narration != null && narration.trim() != "") {
				addMilestoneCue(holdStart, holdStart + effectiveHold, narration.trim(), "after", effectiveHold);
				pendingPreActionCue = false;
			} else if (pendingPreActionCue) {
				pendingPreActionCue = false;
			} else if (!isBoilerplateLaunch) {
				addMilestoneCue(holdStart, holdStart + effectiveHold, deriveStepTitle(stepName), "after",
					effectiveHold);
			}
			writeRepeated(rendered.rgba, rendered.width, rendered.height, framesFor(holdSec), -1.0, 0);
			activeHudKind = null;
			activeHudText = null;
		}
	}

	/**
	 * Runs `fn` without writing synthetic glide/hold filler frames between actions so short app debounce timers
	 * do not fire while `ffmpeg` encodes pacing frames on the test thread.
	 */
	public function withoutPacing(fn:() -> Void):Void {
		final previous = pausePacing;
		pausePacing = true;
		defer pausePacing = previous;
		fn();
	}

	/**
	 * Runs `fn` with MP4 video frame encoding, narration cues, and input badge recording paused while saving and
	 * restoring cursor and HUD state on exit. Step PNGs and strict `UiLayoutAudit` checks still run.
	 */
	public function withVideoPaused<T>(fn:() -> T):T {
		final prevPaused = videoPaused;
		final prevPointerX = pointerX;
		final prevPointerY = pointerY;
		final prevHasPointer = hasPointer;
		final prevHudKind = activeHudKind;
		final prevHudText = activeHudText;
		final prevPendingCue = pendingPreActionCue;
		videoPaused = true;
		defer {
			videoPaused = prevPaused;
			pointerX = prevPointerX;
			pointerY = prevPointerY;
			hasPointer = prevHasPointer;
			activeHudKind = prevHudKind;
			activeHudText = prevHudText;
			pendingPreActionCue = prevPendingCue;
		}
		return fn();
	}

	/** Returns whether video encoding, cues, and input badge recording are currently paused. */
	public function isVideoPaused():Bool return videoPaused;

	/** Smoothly glides the synthetic pointer from its last position to `(targetX, targetY)` in video mode. */
	public function onPointerGlide(driver:RecordingTarget, targetX:Float, targetY:Float):Void {
		if (!options.recordVideo || videoPaused) return;
		if (pausePacing) {
			pointerX = targetX;
			pointerY = targetY;
			hasPointer = true;
			return;
		}
		final scale = options.pixelScale;
		final layout = driver.layoutFrame();
		final expectedW = Math.max(1.0, Math.round(layout.width * scale)).toInt();
		final expectedH = Math.max(1.0, Math.round(layout.height * scale)).toInt();
		if (!hasLastFrame || lastRgba == null || lastWidth != expectedW || lastHeight != expectedH)
			renderSettled(driver);
		final rgba = hasLastFrame ? lastRgba : null;
		if (rgba == null) return;
		ensureVideoStarted(lastWidth, lastHeight);
		final startX = hasPointer ? pointerX : targetX;
		final startY = hasPointer ? pointerY : targetY;
		hasPointer = true;
		final dx = targetX - startX;
		final dy = targetY - startY;
		final dist = Math.sqrt(dx * dx + dy * dy);
		if (dist > 4.0) {
			// Fitts's-law distance-scaled duration: crisp on neighboring buttons, smooth on cross-screen sweeps.
			final durationSec = Math.max(0.22, Math.min(0.72, 0.18 + 0.14 * Math.log(1.0 + dist / 40.0)));
			final glideFrames = framesFor(durationSec);
			// Subtle deterministic quadratic Bézier wrist arc perpendicular to travel, clamped inside the viewport.
			final nx = -dy / dist;
			final ny = dx / dist;
			final sign = (dx + dy) >= 0.0 ? 1.0 : -1.0;
			final arc = Math.min(44.0, dist * 0.08) * sign;
			final maxW = Math.max(16.0, layout.width - 8.0);
			final maxH = Math.max(16.0, layout.height - 8.0);
			final ctrlX = Math.max(8.0, Math.min(maxW, (startX + targetX) * 0.5 + nx * arc));
			final ctrlY = Math.max(8.0, Math.min(maxH, (startY + targetY) * 0.5 + ny * arc));
			for (i in 1...(glideFrames + 1)) {
				final t = i / glideFrames;
				// Front-loaded minimum-jerk ease: brisk acceleration, smooth homing deceleration onto target.
				final minJerk = t * t * t * (10.0 - 15.0 * t + 6.0 * t * t);
				final decel = 1.0 - (1.0 - t) * (1.0 - t) * (1.0 - t);
				final u = minJerk * 0.65 + decel * 0.35;
				final inv = 1.0 - u;
				pointerX = inv * inv * startX + 2.0 * inv * u * ctrlX + u * u * targetX;
				pointerY = inv * inv * startY + 2.0 * inv * u * ctrlY + u * u * targetY;
				emitVideoFrame(rgba, lastWidth, lastHeight, -1.0, 0);
			}
		} else {
			pointerX = targetX;
			pointerY = targetY;
		}
		// Brief hover beat on the target control so viewers see what is about to be clicked.
		writeRepeated(rgba, lastWidth, lastHeight, framesFor(PRE_CLICK_HOLD_SECONDS), -1.0, 0);
	}

	/** Captures the post-click frame and renders an expanding click ripple ring in video mode. */
	public function onClickComplete(driver:RecordingTarget, x:Float, y:Float, _actionLabel:String = "",
			clickStyle:Int = 0):Void {
		if (!options.recordVideo || videoPaused) return;
		pointerX = x;
		pointerY = y;
		hasPointer = true;
		activeHudKind = null;
		activeHudText = null;
		final rendered = renderSettled(driver);
		ensureVideoStarted(rendered.width, rendered.height);
		if (pausePacing) {
			emitVideoFrame(rendered.rgba, rendered.width, rendered.height, -1.0, clickStyle);
		} else {
			final rippleFrames = framesFor(RIPPLE_SECONDS);
			for (i in 0...rippleFrames) {
				final progress = (i + 1) / rippleFrames;
				emitVideoFrame(rendered.rgba, rendered.width, rendered.height, progress, clickStyle);
			}
			if (driver.cameraAnimating()) finishCameraTransition(driver);
			final settledRgba = (hasLastFrame ? lastRgba : null) ?? rendered.rgba;
			final settledW = hasLastFrame && lastRgba != null ? lastWidth : rendered.width;
			final settledH = hasLastFrame && lastRgba != null ? lastHeight : rendered.height;
			// Hold the settled post-click UI so viewers can read menus, popups, and selection changes.
			writeRepeated(settledRgba, settledW, settledH, framesFor(POST_CLICK_HOLD_SECONDS), -1.0, 0);
		}
	}

	/**
	 * Captures the resulting frame after a keyboard, typing, scroll, or resize action in video mode.
	 * Records structured input events into `inputs.json` for overlays and optional burned exports.
	 * Burned-in bottom-edge keycaps via `ScreencastHud` only draw when `options.burnHud` is true.
	 */
	public function onActionComplete(driver:RecordingTarget, actionLabel:String = "",
			kind:String = "action"):Void {
		if (!options.recordVideo || videoPaused) return;
		final isHudAction = (kind == "key" || kind == "type") && actionLabel != "";
		final prevKind = activeHudKind;
		final prevText = activeHudText;
		final formattedHud = isHudAction ? formatHudLabel(kind, actionLabel) : null;
		if (isHudAction) {
			activeHudKind = kind;
			activeHudText = formattedHud;
		} else {
			activeHudKind = null;
			activeHudText = null;
		}
		final rendered = renderSettled(driver);
		ensureVideoStarted(rendered.width, rendered.height);
		final inputStart = currentVideoTime();
		if (!pausePacing && driver.cameraAnimating()) finishCameraTransition(driver);
		final settledRgba = (hasLastFrame ? lastRgba : null) ?? rendered.rgba;
		final settledW = hasLastFrame && lastRgba != null ? lastWidth : rendered.width;
		final settledH = hasLastFrame && lastRgba != null ? lastHeight : rendered.height;
		final hold = pausePacing ? 1 : framesFor(ACTION_HOLD_SECONDS);
		writeRepeated(settledRgba, settledW, settledH, hold, -1.0, 0);
		if (isHudAction && formattedHud != null) {
			final endAfterHold = currentVideoTime();
			recordInputEvent(inputStart, Math.max(endAfterHold, inputStart + 1.15), kind, formattedHud);
		}
		if (!isHudAction) {
			activeHudKind = prevKind;
			activeHudText = prevText;
		}
	}

	/** Writes the top-level `manifest.json` summarizing all recorded journeys, steps, and videos. */
	public function writeManifest():Void {
		final manifest = UiJourneyHarness.manifestJson(options, [for (entry in journeys) journeyJson(entry)]);
		Files.writeText(options.outputDir + "/manifest.json", Json.print(manifest, "  ") + "\n").unwrap();
	}

	/** Stops any active `ffmpeg` encoder, releases cached buffers, and disposes the headless GPU host. */
	public function dispose():Void {
		stopVideo();
		lastRgba = null;
		scratchRgba = null;
		videoCanvas = null;
		letterboxBg = null;
		hasLastFrame = false;
		host.dispose();
	}

	function framesFor(seconds:Float):Int {
		final pace = options.pace > 0.0 ? options.pace : 1.0;
		return Math.max(1.0, Math.round(seconds * options.fps * pace)).toInt();
	}

	// GPU rendering + settle loop

	function renderSettled(driver:RecordingTarget,
			updateLastFrame:Bool = true):{rgba:Bytes, width:Int, height:Int} {
		final scale = options.pixelScale;
		final layout = driver.layoutFrame();
		final logicalW = layout.width;
		final logicalH = layout.height;
		final fbW = Math.max(1.0, Math.round(logicalW * scale)).toInt();
		final fbH = Math.max(1.0, Math.round(logicalH * scale)).toInt();
		layout.pixelScale = scale;

		final ui = driver.context();
		for (_ in 0...MAX_GPU_SETTLE_PASSES) {
			driver.submit();
			final queued = host.render(ui, logicalW, logicalH, scale);
			if (queued == 0) break;
			host.runFrameSteps();
		}

		final needed = fbW * fbH * 4;
		var target = updateLastFrame ? lastRgba : scratchRgba;
		if (target == null || target.length != needed) target = Bytes.alloc(needed);
		host.readRgba(target);
		if (updateLastFrame) {
			lastRgba = target;
			hasLastFrame = true;
			lastWidth = fbW;
			lastHeight = fbH;
		} else {
			scratchRgba = target;
		}
		return {rgba: target, width: fbW, height: fbH};
	}

	// Video piping via ffmpeg

	function ensureVideoStarted(width:Int, height:Int):Void {
		if (ffmpeg != null || videoFailed) return;
		// H.264 yuv420p requires even width and height.
		videoWidth = width % 2 == 0 ? width : width + 1;
		videoHeight = height % 2 == 0 ? height : height + 1;
		final byteCount = videoWidth * videoHeight * 4;
		if (videoCanvas == null || videoCanvas.length != byteCount) videoCanvas = Bytes.alloc(byteCount);
		if (letterboxBg == null || letterboxBg.length != byteCount) {
			final bg = Bytes.alloc(byteCount);
			var i = 0;
			while (i < byteCount) {
				bg.set(i, 24);
				bg.set(i + 1, 26);
				bg.set(i + 2, 31);
				bg.set(i + 3, 255);
				i += 4;
			}
			letterboxBg = bg;
		}
		final mp4Rel = currentJourney + "/journey.mp4";
		final mp4Path = options.outputDir + "/" + mp4Rel;
		final spawned = Command("ffmpeg")
			.args([
				"-y",
				"-hide_banner",
				"-loglevel", "error",
				"-f", "rawvideo",
				"-pix_fmt", "rgba",
				"-s", '${videoWidth}x${videoHeight}',
				"-r", '${options.fps}',
				"-i", "pipe:0",
				"-c:v", "libx264",
				"-preset", "fast",
				"-crf", "22",
				"-pix_fmt", "yuv420p",
				"-movflags", "+faststart",
				mp4Path
			])
			.stdin(Redirect.Pipe)
			.stdout(Redirect.Discard)
			.stderr(Redirect.Discard)
			.spawn();
		switch spawned {
			case Ok(child):
				ffmpeg = child;
				currentVideoRel = mp4Rel;
			case Err(error):
				videoFailed = true;
				println('VisualRecorder: ffmpeg unavailable ($error); skipping video for $currentJourney');
		}
	}

	function stopVideo():Void {
		final child = ffmpeg;
		ffmpeg = null;
		if (child == null) return;
		final waited = child.wait(60.0);
		child.dispose();
		switch waited {
			case Ok(status) if (!status.succeeded()):
				println('VisualRecorder: ffmpeg failed for $currentJourney (${status.describe()})');
				currentVideoRel = null;
			case Err(error):
				println('VisualRecorder: ffmpeg wait failed for $currentJourney ($error)');
				currentVideoRel = null;
			case _:
		}
	}

	function writeRepeated(rgba:Bytes, width:Int, height:Int, count:Int, ripple:Float, clickStyle:Int):Void {
		for (_ in 0...count) emitVideoFrame(rgba, width, height, ripple, clickStyle);
	}

	function emitVideoFrame(rgba:Bytes, width:Int, height:Int, rippleProgress:Float, clickStyle:Int):Void {
		final child = ffmpeg;
		final canvas = videoCanvas;
		if (child == null || canvas == null || videoFailed) return;
		final stdin = child.stdin;
		if (stdin == null) return;

		final offsetX = width < videoWidth ? ((videoWidth - width) >> 1) : 0;
		final offsetY = height < videoHeight ? ((videoHeight - height) >> 1) : 0;
		composeCanvas({bytes: canvas, width: videoWidth, height: videoHeight},
			{bytes: rgba, width: width, height: height}, offsetX, offsetY, letterboxBg);

		if (!options.cleanOverlay) {
			if (options.burnHud) {
				final hudKind = activeHudKind;
				final hudText = activeHudText;
				if (hudKind != null && hudText != null) {
					ScreencastHud.draw(canvas, videoWidth, videoHeight, options.pixelScale, hudKind, hudText);
				}
			}
			if (hasPointer) {
				final px = offsetX + Math.round(pointerX * options.pixelScale);
				final py = offsetY + Math.round(pointerY * options.pixelScale);
				if (rippleProgress > 0.0)
					drawRipple(canvas, videoWidth, videoHeight, px, py, rippleProgress, clickStyle);
				drawCursor(canvas, videoWidth, videoHeight, px, py);
			}
		}

		switch stdin.write(canvas) {
			case Ok(_):
				videoFramesWritten++;
			case Err(error):
				videoFailed = true;
				println('VisualRecorder: video pipe write failed for $currentJourney ($error)');
		}
	}

	static function composeCanvas(dstImage:RgbaImage, srcImage:RgbaImage, offsetX:Int, offsetY:Int,
			?bg:Bytes):Void {
		final dst = dstImage.bytes;
		final dstW = dstImage.width;
		final dstH = dstImage.height;
		final src = srcImage.bytes;
		final srcW = srcImage.width;
		final srcH = srcImage.height;
		if (srcW == dstW && srcH == dstH && offsetX == 0 && offsetY == 0) {
			dst.blit(0, src, 0, src.length);
			return;
		}
		// Fill letterbox background (#181A1F).
		final total = dstW * dstH * 4;
		if (bg != null && bg.length == total) {
			dst.blit(0, bg, 0, total);
		} else {
			var i = 0;
			while (i < total) {
				dst.set(i, 24);
				dst.set(i + 1, 26);
				dst.set(i + 2, 31);
				dst.set(i + 3, 255);
				i += 4;
			}
		}
		final copyW = srcW < dstW ? srcW : dstW;
		final copyH = srcH < dstH ? srcH : dstH;
		final rowBytes = copyW * 4;
		for (y in 0...copyH) {
			dst.blit(((offsetY + y) * dstW + offsetX) * 4, src, y * srcW * 4, rowBytes);
		}
		// Subtle 1px border around resized window frame.
		if (offsetX > 0 && offsetY > 0) {
			final left = offsetX - 1;
			final right = offsetX + copyW;
			final top = offsetY - 1;
			final bottom = offsetY + copyH;
			for (x in left...(right + 1)) {
				if (x >= 0 && x < dstW) {
					if (top >= 0 && top < dstH) setPixel(dst, dstW, x, top, 68, 76, 92);
					if (bottom >= 0 && bottom < dstH) setPixel(dst, dstW, x, bottom, 68, 76, 92);
				}
			}
			for (y in top...(bottom + 1)) {
				if (y >= 0 && y < dstH) {
					if (left >= 0 && left < dstW) setPixel(dst, dstW, left, y, 68, 76, 92);
					if (right >= 0 && right < dstW) setPixel(dst, dstW, right, y, 68, 76, 92);
				}
			}
		}
	}

	function drawCursor(canvas:Bytes, width:Int, height:Int, px:Int, py:Int):Void {
		final s = Math.max(1.0, Math.round(options.pixelScale)).toInt();
		for (row in 0...CURSOR_ROWS.length) {
			final line = CURSOR_ROWS[row];
			for (col in 0...line.length) {
				final ch = line.get(col);
				if (ch == 46) continue; // '.'
				final isFill = ch == 50; // '2'
				final r = isFill ? 255 : 18;
				final g = isFill ? 255 : 20;
				final b = isFill ? 255 : 26;
				for (dy in 0...s) {
					final y = py + row * s + dy;
					if (y < 0 || y >= height) continue;
					for (dx in 0...s) {
						final x = px + col * s + dx;
						if (x < 0 || x >= width) continue;
						setPixel(canvas, width, x, y, r, g, b);
					}
				}
			}
		}
	}

	// clickStyle: 0 = left click (blue), 1 = right click (amber), 2 = double click (green double ring)
	function drawRipple(canvas:Bytes, width:Int, height:Int, cx:Int, cy:Int, progress:Float,
			clickStyle:Int):Void {
		final color:RgbColor = switch clickStyle {
			case 1: {r: 245, g: 158, b: 11};
			case 2: {r: 34, g: 197, b: 94};
			default: {r: 59, g: 130, b: 246};
		};
		final image:RgbaImage = {bytes: canvas, width: width, height: height};
		drawRing(image, {
			cx: cx,
			cy: cy,
			radius: (5.0 + progress * 18.0) * options.pixelScale,
			thickness: 2.2 * options.pixelScale,
			alpha: (1.0 - progress * 0.85) * 0.78,
			color: color
		});
		if (clickStyle == 2) {
			drawRing(image, {
				cx: cx,
				cy: cy,
				radius: (2.0 + progress * 11.0) * options.pixelScale,
				thickness: 1.8 * options.pixelScale,
				alpha: (1.0 - progress * 0.8) * 0.65,
				color: color
			});
		}
	}

	static function drawRing(image:RgbaImage, ring:RingSpec):Void {
		final minX = Math.max(0.0, Math.floor(ring.cx - ring.radius - ring.thickness - 1)).toInt();
		final maxX = Math.min(image.width - 1.0, Math.ceil(ring.cx + ring.radius + ring.thickness + 1)).toInt();
		final minY = Math.max(0.0, Math.floor(ring.cy - ring.radius - ring.thickness - 1)).toInt();
		final maxY = Math.min(image.height - 1.0, Math.ceil(ring.cy + ring.radius + ring.thickness + 1)).toInt();
		for (y in minY...(maxY + 1)) {
			final dy = y - ring.cy;
			for (x in minX...(maxX + 1)) {
				final dx = x - ring.cx;
				final dist = Math.sqrt(dx * dx + dy * dy);
				final delta = Math.abs(dist - ring.radius);
				if (delta > ring.thickness) continue;
				final coverage = (1.0 - delta / ring.thickness) * ring.alpha;
				blendPixel(image.bytes, image.width, x, y, ring.color, coverage);
			}
		}
	}

	static inline function setPixel(canvas:Bytes, width:Int, x:Int, y:Int, r:Int, g:Int, b:Int):Void {
		final o = (y * width + x) * 4;
		canvas.set(o, r);
		canvas.set(o + 1, g);
		canvas.set(o + 2, b);
		canvas.set(o + 3, 255);
	}

	static inline function blendPixel(canvas:Bytes, width:Int, x:Int, y:Int, color:RgbColor,
			alpha:Float):Void {
		final o = (y * width + x) * 4;
		final inv = 1.0 - alpha;
		canvas.set(o, Math.round(canvas.get(o) * inv + color.r * alpha));
		canvas.set(o + 1, Math.round(canvas.get(o + 1) * inv + color.g * alpha));
		canvas.set(o + 2, Math.round(canvas.get(o + 2) * inv + color.b * alpha));
		canvas.set(o + 3, 255);
	}

	// Metadata JSON serialization

	function buildStepMeta(input:StepMetaInput):JsonValue {
		final findingList:Array<JsonValue> = [for (finding in input.activeFindings) findingJson(finding)];
		final widgets:Array<JsonValue> = [];
		final driver = input.driver;
		final layout = driver.layoutFrame();
		driver.tree().walk(node -> {
			final semantics = node.semantics;
			if (semantics == null || !driver.onScreen(node)) return;
			final label = semantics.label;
			if (label == null || label.trim() == "") return;
			final shown = UiLayoutAudit.shownBounds(node, layout);
			if (shown.width <= 0.0 || shown.height <= 0.0) return;
			widgets.push(JsonValue.Object(JsonObject.of([
				JsonField("label", JsonValue.Text(label)),
				JsonField("role", JsonValue.Text(UiLayoutAudit.roleName(semantics.role))),
				JsonField("interactive", JsonValue.Bool(UiLayoutAudit.isInteractive(node))),
				JsonField("bounds", rectJson(shown.x, shown.y, shown.width, shown.height))
			])));
		});
		return JsonValue.Object(JsonObject.of([
			JsonField("journey", JsonValue.Text(input.journey)),
			JsonField("step", JsonValue.Text(input.stepName)),
			JsonField("index", JsonValue.Integer(input.index)),
			JsonField("logicalWidth", JsonValue.Number(layout.width)),
			JsonField("logicalHeight", JsonValue.Number(layout.height)),
			JsonField("framebufferWidth", JsonValue.Integer(input.fbWidth)),
			JsonField("framebufferHeight", JsonValue.Integer(input.fbHeight)),
			JsonField("pixelScale", JsonValue.Number(options.pixelScale)),
			JsonField("theme", JsonValue.Text(options.darkTheme ? "dark" : "light")),
			JsonField("videoTimeSeconds", JsonValue.Number(input.videoTime)),
			JsonField("controlsAudited", JsonValue.Integer(input.report.controls)),
			JsonField("textsAudited", JsonValue.Integer(input.report.texts)),
			JsonField("findings", JsonValue.List(findingList)),
			JsonField("widgets", JsonValue.List(widgets))
		]));
	}

	static function findingJson(finding:UiFinding):JsonValue {
		return JsonValue.Object(JsonObject.of([
			JsonField("rule", JsonValue.Text(UiLayoutAudit.ruleName(finding.rule))),
			JsonField("subject", JsonValue.Text(finding.subject)),
			JsonField("place", JsonValue.Text(finding.place)),
			JsonField("detail", JsonValue.Text(finding.detail)),
			JsonField("bounds", rectJson(finding.bounds.x, finding.bounds.y, finding.bounds.width,
				finding.bounds.height))
		]));
	}

	static function rectJson(x:Float, y:Float, width:Float, height:Float):JsonValue {
		return JsonValue.Object(JsonObject.of([
			JsonField("x", JsonValue.Number(x)),
			JsonField("y", JsonValue.Number(y)),
			JsonField("width", JsonValue.Number(width)),
			JsonField("height", JsonValue.Number(height))
		]));
	}

	function writeJourneyManifest(entry:RecordedJourney):Void {
		Files.writeText(journeyDir(entry.name) + "/journey.json", Json.print(journeyJson(entry), "  ") + "\n")
			.unwrap();
	}

	static function journeyJson(entry:RecordedJourney):JsonValue {
		final fields:Array<JsonField> = [JsonField("name", JsonValue.Text(entry.name))];
		if (entry.domain != null) fields.push(JsonField("domain", JsonValue.Text(entry.domain)));
		if (entry.subcategory != null) fields.push(JsonField("subcategory", JsonValue.Text(entry.subcategory)));
		if (entry.title != null) fields.push(JsonField("title", JsonValue.Text(entry.title)));
		if (entry.tier != null) fields.push(JsonField("tier", JsonValue.Text(entry.tier)));
		fields.push(JsonField("flagship", JsonValue.Bool(entry.flagship)));
		fields.push(JsonField("passed", JsonValue.Bool(entry.passed)));
		fields.push(JsonField("error", entry.error == null ? JsonValue.Null : JsonValue.Text(entry.error)));
		fields.push(JsonField("durationMs", JsonValue.Integer(entry.durationMs)));
		fields.push(JsonField("video", entry.video == null ? JsonValue.Null : JsonValue.Text(entry.video)));
		fields.push(JsonField("captions", entry.captions == null ? JsonValue.Null : JsonValue.Text(entry.captions)));
		fields.push(JsonField("inputs", entry.inputs == null ? JsonValue.Null : JsonValue.Text(entry.inputs)));
		fields.push(JsonField("steps", JsonValue.List([for (step in entry.steps) JsonValue.Object(JsonObject.of([
			JsonField("index", JsonValue.Integer(step.index)),
			JsonField("name", JsonValue.Text(step.name)),
			JsonField("slug", JsonValue.Text(step.slug)),
			JsonField("image", JsonValue.Text(step.image)),
			JsonField("meta", JsonValue.Text(step.meta)),
			JsonField("width", JsonValue.Integer(step.width)),
			JsonField("height", JsonValue.Integer(step.height)),
			JsonField("findings", JsonValue.Integer(step.findings)),
			JsonField("videoTimeSeconds", JsonValue.Number(step.videoTimeSeconds)),
			JsonField("inVideo", JsonValue.Bool(step.inVideo))
		]))])));
		return JsonValue.Object(JsonObject.of(fields));
	}

	function currentVideoTime():Float return options.fps > 0 ? videoFramesWritten / options.fps : 0.0;

	function addMilestoneCue(startSec:Float, minEndSec:Float, text:String, phase:String = "after",
			holdSec:Float = 0.0):Void {
		final s = Math.max(0.0, startSec);
		final e = Math.max(s + 0.5, minEndSec);
		// Extend the previous milestone cue continuously until this milestone begins so narration never blinks off.
		if (currentCues.length > 0) {
			final prev = currentCues[currentCues.length - 1];
			currentCues[currentCues.length - 1] = {
				startSeconds: prev.startSeconds,
				endSeconds: Math.max(prev.startSeconds + 0.2, s),
				kind: prev.kind,
				phase: prev.phase,
				holdSeconds: prev.holdSeconds,
				text: prev.text
			};
		}
		currentCues.push({
			startSeconds: s,
			endSeconds: e,
			kind: "step",
			phase: phase,
			holdSeconds: holdSec,
			text: text
		});
	}

	static function formatHudLabel(kind:String, actionLabel:String):String {
		if (kind == "key" && actionLabel.startsWith("Key: ")) return actionLabel.removePrefix("Key: ");
		if (kind == "type" && actionLabel.startsWith("Type ")) return actionLabel.removePrefix("Type ");
		return actionLabel;
	}

	static function stripSurroundingQuotes(text:String):String {
		final s = text.trim();
		if (s.startsWith("\"") && s.endsWith("\"") && s.byteLength() >= 2) {
			return s.removePrefix("\"").removeSuffix("\"");
		}
		if (s.startsWith("'") && s.endsWith("'") && s.byteLength() >= 2) {
			return s.removePrefix("'").removeSuffix("'");
		}
		return s;
	}

	static function parseKeyTokens(formatted:String):Array<String> {
		final s = formatted.trim();
		if (s == "") return [];
		if (s == "+") return ["+"];
		final out:Array<String> = [];
		for (part in s.split("+")) {
			final token = part.trim();
			if (token != "") out.push(token);
		}
		return out.length > 0 ? out : [s];
	}

	function recordInputEvent(startSec:Float, endSec:Float, kind:String, formatted:String):Void {
		final trimmed = formatted.trim();
		if (trimmed == "") return;
		final s = Math.max(0.0, startSec);
		final e = Math.max(s + 0.1, endSec);
		// Clamp the preceding input event cleanly if a new shortcut or typing event starts early.
		if (currentInputs.length > 0) {
			final prev = currentInputs[currentInputs.length - 1];
			if (prev.endSeconds > s) {
				currentInputs[currentInputs.length - 1] = {
					startSeconds: prev.startSeconds,
					endSeconds: Math.max(prev.startSeconds + 0.1, s),
					kind: prev.kind,
					keys: prev.keys,
					text: prev.text,
					label: prev.label
				};
			}
		}
		if (kind == "key") {
			currentInputs.push({
				startSeconds: s,
				endSeconds: e,
				kind: "key",
				keys: parseKeyTokens(trimmed),
				text: "",
				label: trimmed
			});
		} else {
			final stripped = stripSurroundingQuotes(trimmed);
			if (stripped == "") return;
			currentInputs.push({
				startSeconds: s,
				endSeconds: e,
				kind: "type",
				keys: [],
				text: stripped,
				label: stripped
			});
		}
	}

	function writeInputs(name:String):Void {
		final rel = name + "/inputs.json";
		final items = JsonValue.List([for (ev in currentInputs) JsonValue.Object(JsonObject.of([
			JsonField("startSeconds", JsonValue.Number(ev.startSeconds)),
			JsonField("endSeconds", JsonValue.Number(ev.endSeconds)),
			JsonField("kind", JsonValue.Text(ev.kind)),
			JsonField("keys", JsonValue.List([for (k in ev.keys) JsonValue.Text(k)])),
			JsonField("text", JsonValue.Text(ev.text)),
			JsonField("label", JsonValue.Text(ev.label))
		]))]);
		Files.writeText(options.outputDir + "/" + rel, Json.print(items, "  ") + "\n").unwrap();
		currentInputsRel = rel;
	}

	static function deriveStepTitle(stepName:String):String {
		var s = stepName.trim();
		final atIdx = s.findLast(" at ");
		if (atIdx != null) {
			final tail = s.slice(atIdx, s.endIndex());
			if (tail.contains("x")) s = s.slice(s.startIndex(), atIdx).trim();
		}
		if (s == "") return "Step";
		final firstEnd = s.indexAfter(s.startIndex());
		return s.slice(s.startIndex(), firstEnd).toUpperCase() + s.slice(firstEnd, s.endIndex());
	}

	function writeCaptions(name:String):Void {
		final lines:Array<String> = ["WEBVTT", ""];
		for (cue in currentCues) {
			lines.push(formatVttTime(cue.startSeconds) + " --> " + formatVttTime(cue.endSeconds));
			lines.push(cue.text);
			lines.push("");
		}
		final rel = name + "/journey.vtt";
		Files.writeText(options.outputDir + "/" + rel, lines.join("\n")).unwrap();
		currentCaptionsRel = rel;
		final events = JsonValue.List([for (cue in currentCues) JsonValue.Object(JsonObject.of([
			JsonField("startSeconds", JsonValue.Number(cue.startSeconds)),
			JsonField("endSeconds", JsonValue.Number(cue.endSeconds)),
			JsonField("kind", JsonValue.Text(cue.kind)),
			JsonField("phase", JsonValue.Text(cue.phase)),
			JsonField("holdSeconds", JsonValue.Number(cue.holdSeconds)),
			JsonField("text", JsonValue.Text(cue.text))
		]))]);
		Files.writeText(journeyDir(name) + "/events.json", Json.print(events, "  ") + "\n").unwrap();
	}

	static function formatVttTime(seconds:Float):String {
		final totalMs:Int = Math.max(0.0, Math.round(seconds * 1000.0)).toInt();
		final ms:Int = totalMs % 1000;
		final totalSec:Int = Math.floor(totalMs / 1000.0);
		final sec:Int = totalSec % 60;
		final totalMin:Int = Math.floor(totalSec / 60.0);
		final min:Int = totalMin % 60;
		final hr:Int = Math.floor(totalMin / 60.0);
		return pad2(hr) + ":" + pad2(min) + ":" + pad2(sec) + "." + pad3(ms);
	}

	static function pad2(v:Int):String return (v < 10 ? "0" : "") + v;

	static function pad3(v:Int):String {
		if (v < 10) return "00" + v;
		if (v < 100) return "0" + v;
		return "" + v;
	}

	function journeyDir(name:String):String return options.outputDir + "/" + name;

	static function sanitize(name:String):String {
		final bytes = Bytes.ofString(name);
		final chars:Array<String> = [];
		var prevDash = false;
		for (i in 0...bytes.length) {
			final code = bytes.get(i);
			final isLower = code >= 97 && code <= 122;
			final isUpper = code >= 65 && code <= 90;
			final isDigit = code >= 48 && code <= 57;
			if (isLower || isDigit) {
				chars.push(String.fromCharCode(code));
				prevDash = false;
			} else if (isUpper) {
				chars.push(String.fromCharCode(code + 32));
				prevDash = false;
			} else if (!prevDash && chars.length > 0) {
				chars.push("-");
				prevDash = true;
			}
		}
		var out = chars.join("");
		while (out.endsWith("-")) out = out.removeSuffix("-");
		return out == "" ? "step" : out;
	}
}
