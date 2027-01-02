package haxeon.ui.recording;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.FontCollection;
import haxeon.ui.recording.VisualRecorder.RecordingTarget;
import haxeon.ui.recording.VisualRecorder.VisualOptions;
import haxeon.ui.testing.UiLayoutAudit;
import haxeon.ui.testing.UiLayoutAudit.UiAuditReport;
import haxeon.ui.testing.UiLayoutAudit.UiFinding;
import haxeon.ui.testing.UiLayoutAudit.UiRule;
import std.json.JsonObject;
import std.json.JsonObject.JsonField;
import std.json.JsonValue;

/** Metadata carried by a UI journey for filtering, visual recording, and gallery grouping. */
typedef JourneyMeta = {
	/** Unique journey identifier used by `--only` and output directories. */
	final name:String;

	/** Optional top-level domain grouping. */
	final ?domain:String;

	/** Optional subcategory within `domain`. */
	final ?subcategory:String;

	/** Optional human-readable display title. */
	final ?title:String;

	/** Optional tier label (for example `"walkthrough"` or `"qa"`). */
	final ?tier:String;

	/** Whether the journey is highlighted as a flagship walkthrough. */
	final ?flagship:Bool;
}

/** Result returned after executing one journey through `UiJourneyHarness`. */
typedef JourneyResult = {
	/** Journey metadata. */
	final meta:JourneyMeta;

	/** Whether the journey completed without throwing. */
	final passed:Bool;

	/** Failure message when `passed` is false. */
	final error:Null<String>;

	/** Elapsed wall-clock duration in milliseconds. */
	final durationMs:Int;

	/** Number of actionable layout audit findings recorded during the journey. */
	final findingCount:Int;
}

/** Parsed CLI options supported by `UiJourneyHarness.parseArgs`. */
typedef JourneyArgs = {
	/** When true, list matching journey names and exit without executing journeys. */
	final listJourneys:Bool;

	/** When true, fail the suite when audit findings or observations are reported. */
	final strict:Bool;

	/** Output directory for PNG/JSON/video capture, or null when visual recording is disabled. */
	final outputDir:Null<String>;

	/** When true, encode MP4 journey videos via `ffmpeg`. */
	final recordVideo:Bool;

	/** When true, run with the dark UI theme. */
	final darkTheme:Bool;

	/** When true, suppress burned-in cursor, ripple, and HUD overlays. */
	final cleanOverlay:Bool;

	/** When true, burn `ScreencastHud` keycap pills onto video frames. */
	final burnHud:Bool;

	/** Framebuffer scale factor relative to logical UI pixels. */
	final pixelScale:Float;

	/** Encoded video frame rate. */
	final fps:Int;

	/** Pacing multiplier applied to video holds and pointer glides. */
	final pace:Float;

	/** Journey names requested via `--only` or positional arguments; empty means all journeys. */
	final wanted:Array<String>;
}

/** An audit finding and every journey step where it appeared. */
class SeenFinding {
	/** The first `UiFinding` observed for this key. */
	public final finding:UiFinding;

	/** Step identifiers formatted as `journey/step`. */
	public final steps:Array<String> = [];

	/** Creates a record for `finding`. */
	public function new(finding:UiFinding) {
		this.finding = finding;
	}
}

/**
 * Reusable, app-agnostic runner and session helper for headless UI journeys backed by `VisualRecorder` and
 * `UiLayoutAudit`.
 */
class UiJourneyHarness {
	/** Distinct audit findings indexed by `UiFinding.key()`. */
	public final findings:Map<String, SeenFinding> = Map();

	/** Insertion-ordered finding keys for stable reporting. */
	public final findingOrder:Array<String> = [];

	/** Non-fatal UX observations collected during journeys. */
	public final observations:Array<String> = [];

	/** Optional visual recorder used for screenshots, videos, captions, and manifests. */
	public final recorder:Null<VisualRecorder>;

	/** Name of the journey currently running. */
	public var journey:String = "";

	/** Total number of audited frames across all journeys in this session. */
	public var audits:Int = 0;

	/** Creates a journey harness optionally bound to `recorder`. */
	public function new(?recorder:VisualRecorder) {
		this.recorder = recorder;
	}

	/**
	 * Parses standard journey runner flags: `--list-journeys`, `--list`, `--only`, `--strict`, `--visual[=DIR]`,
	 * `--video[=DIR]`, `--out=DIR`, `--dark`, `--light`, `--theme=dark|light`, `--clean`, `--burn-hud`, `--scale=N`,
	 * `--fps=N`, `--pace=N`, and optional positional journey names.
	 */
	public static function parseArgs(args:Array<String>, knownJourneys:Array<String>,
			defaultOutputDir:String = "build/usability-visual"):Result<JourneyArgs, String> {
		final wanted:Array<String> = [];
		var listJourneys = false;
		var strict = false;
		var outputDir:Null<String> = null;
		var recordVideo = false;
		var darkTheme = false;
		var cleanOverlay = false;
		var burnHud = false;
		var pixelScale = 1.0;
		var fps = 30;
		var pace = 1.0;

		var i = 0;
		while (i < args.length) {
			final argument = args[i];
			i++;
			if (argument == "--list" || argument == "--list-journeys") {
				listJourneys = true;
			} else if (argument == "--strict") {
				strict = true;
			} else if (argument == "--clean") {
				cleanOverlay = true;
			} else if (argument == "--burn-hud") {
				burnHud = true;
			} else if (argument == "--dark" || argument == "--theme=dark") {
				darkTheme = true;
			} else if (argument == "--light" || argument == "--theme=light") {
				darkTheme = false;
			} else if (argument.startsWith("--visual=")) {
				outputDir = argument.removePrefix("--visual=");
			} else if (argument == "--visual") {
				if (outputDir == null) outputDir = defaultOutputDir;
			} else if (argument.startsWith("--video=")) {
				outputDir = argument.removePrefix("--video=");
				recordVideo = true;
			} else if (argument == "--video") {
				if (outputDir == null) outputDir = defaultOutputDir;
				recordVideo = true;
			} else if (argument.startsWith("--out=")) {
				final dir = argument.removePrefix("--out=");
				if (dir == "") return Err('Invalid --out value: "$argument"');
				outputDir = dir;
			} else if (argument == "--out") {
				if (i >= args.length || args[i] == "") return Err("Missing value for --out");
				outputDir = args[i];
				i++;
			} else if (argument.startsWith("--only=")) {
				final err = appendWanted(wanted, argument.removePrefix("--only="), knownJourneys);
				if (err != null) return Err(err);
			} else if (argument == "--only") {
				if (i >= args.length) return Err("Missing value for --only");
				final err = appendWanted(wanted, args[i], knownJourneys);
				if (err != null) return Err(err);
				i++;
			} else if (argument.startsWith("--scale=")) {
				final parsed = parseScale(argument.removePrefix("--scale="), argument);
				switch parsed {
					case Ok(v): pixelScale = v;
					case Err(msg): return Err(msg);
				}
			} else if (argument == "--scale") {
				if (i >= args.length) return Err("Missing value for --scale");
				final parsed = parseScale(args[i], '--scale ${args[i]}');
				switch parsed {
					case Ok(v): pixelScale = v;
					case Err(msg): return Err(msg);
				}
				i++;
			} else if (argument.startsWith("--fps=")) {
				final parsed = parseFps(argument.removePrefix("--fps="), argument);
				switch parsed {
					case Ok(v): fps = v;
					case Err(msg): return Err(msg);
				}
			} else if (argument == "--fps") {
				if (i >= args.length) return Err("Missing value for --fps");
				final parsed = parseFps(args[i], '--fps ${args[i]}');
				switch parsed {
					case Ok(v): fps = v;
					case Err(msg): return Err(msg);
				}
				i++;
			} else if (argument.startsWith("--pace=")) {
				final parsed = parsePace(argument.removePrefix("--pace="), argument);
				switch parsed {
					case Ok(v): pace = v;
					case Err(msg): return Err(msg);
				}
			} else if (argument == "--pace") {
				if (i >= args.length) return Err("Missing value for --pace");
				final parsed = parsePace(args[i], '--pace ${args[i]}');
				switch parsed {
					case Ok(v): pace = v;
					case Err(msg): return Err(msg);
				}
				i++;
			} else if (knownJourneys.contains(argument)) {
				if (!wanted.contains(argument)) wanted.push(argument);
			} else {
				return Err('Unknown argument "$argument"; options: --list-journeys --only=NAMES --strict '
					+ '--visual[=DIR] --video[=DIR] --out=DIR --dark --light --burn-hud --clean --scale=N '
					+ '--fps=N --pace=N; journeys: ' + knownJourneys.join(", "));
			}
		}

		return Ok({
			listJourneys: listJourneys,
			strict: strict,
			outputDir: outputDir,
			recordVideo: recordVideo,
			darkTheme: darkTheme,
			cleanOverlay: cleanOverlay,
			burnHud: burnHud,
			pixelScale: pixelScale,
			fps: fps,
			pace: pace,
			wanted: wanted
		});
	}

	/** Converts parsed `JourneyArgs` into `VisualOptions` when `args.outputDir` is set. */
	public static function toVisualOptions(args:JourneyArgs):Null<VisualOptions> {
		final dir = args.outputDir;
		if (dir == null) return null;
		return {
			outputDir: dir,
			recordVideo: args.recordVideo,
			darkTheme: args.darkTheme,
			pixelScale: args.pixelScale,
			fps: args.fps,
			pace: args.pace,
			cleanOverlay: args.cleanOverlay,
			burnHud: args.burnHud
		};
	}

	/** Filters `entries` to those listed in `wanted`, preserving declaration order (or all when `wanted` is empty). */
	public static function filterJourneys(entries:Array<JourneyMeta>, wanted:Array<String>):Array<JourneyMeta> {
		if (wanted.length == 0) return entries.copy();
		return [for (entry in entries) if (wanted.contains(entry.name)) entry];
	}

	/** Builds the top-level `manifest.json` JSON object for a recording run. */
	public static function manifestJson(options:VisualOptions, journeys:Array<JsonValue>):JsonValue {
		return JsonValue.Object(JsonObject.of([
			JsonField("version", JsonValue.Integer(1)),
			JsonField("theme", JsonValue.Text(options.darkTheme ? "dark" : "light")),
			JsonField("pixelScale", JsonValue.Number(options.pixelScale)),
			JsonField("recordVideo", JsonValue.Bool(options.recordVideo)),
			JsonField("fps", JsonValue.Integer(options.fps)),
			JsonField("pace", JsonValue.Number(options.pace)),
			JsonField("journeys", JsonValue.List(journeys))
		]));
	}

	/** Runs one journey with exception isolation, optional recording boundaries, and timing. */
	public function runJourney(meta:JourneyMeta, body:() -> Void, ?onClose:() -> Void,
			record:Bool = true):JourneyResult {
		journey = meta.name;
		final findingsBefore = findingOrder.length;
		if (record) {
			recorder?.beginJourney(meta.name, meta.domain, meta.subcategory, meta.title, meta.tier,
				meta.flagship == true);
		}
		final started = PlatformClock.now();
		var passed = true;
		var failureText:Null<String> = null;
		try body() catch (error:Exception) {
			passed = false;
			failureText = '$error';
			println('FAIL ${meta.name}: $error');
		}
		final durationMs = Math.round((PlatformClock.now() - started) * 1000);
		if (record) recorder?.endJourney(passed, failureText, durationMs);
		if (onClose != null) onClose();
		if (passed) println('ok   ${meta.name} ($durationMs ms)');
		return {
			meta: meta,
			passed: passed,
			error: failureText,
			durationMs: durationMs,
			findingCount: findingOrder.length - findingsBefore
		};
	}

	/** Whether this harness is actively recording MP4 journey videos. */
	public function isRecordingVideo():Bool {
		final rec = recorder;
		return rec != null && rec.options.recordVideo;
	}

	/** Runs `fn` while pausing MP4 video encoding, cues, and input badge capture. */
	public function withVideoPaused<T>(fn:() -> T):T {
		final rec = recorder;
		return rec == null ? fn() : rec.withVideoPaused(fn);
	}

	/** Runs off-camera QA verification with MP4 encoding, input badges, and narration paused. */
	public function qaCheck(fn:() -> Void):Void withVideoPaused(fn);

	/** Emits a pre-action narration cue when a video recorder is attached. */
	public function narrate(text:String):Void recorder?.narrate(text);

	/** Notes a non-fatal UX observation for the current journey when `good` is false. */
	public function observe(good:Bool, problem:String):Void {
		if (!good) observations.push(journey + ": " + problem);
	}

	/** Runs `UiLayoutAudit.inspect` against `target`'s current tree and layout frame. */
	public function audit(target:RecordingTarget, fonts:FontCollection):UiAuditReport
		return UiLayoutAudit.inspect(target.tree(), target.layoutFrame(), fonts);

	/**
	 * Settles any active camera transition, runs `UiLayoutAudit.inspect`, records actionable findings (excluding
	 * duplicate-label subjects listed in `repeats`), and captures a step PNG/JSON/video hold when recording.
	 */
	public function step(name:String, target:RecordingTarget, fonts:FontCollection, ?repeats:Array<String>,
			?narration:String):UiAuditReport {
		final rec = recorder;
		if (rec != null) rec.finishCameraTransition(target) else target.settleCamera();
		audits++;
		final report = audit(target, fonts);
		final actionable:Array<UiFinding> = [];
		for (finding in report.findings) {
			if (repeats != null && finding.rule == UiRule.DuplicateLabel && repeats.contains(finding.subject))
				continue;
			actionable.push(finding);
			final key = finding.key();
			var seen = findings.get(key);
			if (seen == null) {
				seen = SeenFinding(finding);
				findings.set(key, seen);
				findingOrder.push(key);
			}
			seen.steps.push(journey + "/" + name);
		}
		rec?.captureStep(journey, name, target, report, actionable, narration);
		return report;
	}

	/** Runs `UiLayoutAudit.inspect` and throws with formatted details if any actionable findings remain. */
	public function assertCleanLayout(target:RecordingTarget, fonts:FontCollection,
			?repeats:Array<String>):UiAuditReport {
		final report = audit(target, fonts);
		final actionable:Array<UiFinding> = [];
		for (finding in report.findings) {
			if (repeats != null && finding.rule == UiRule.DuplicateLabel && repeats.contains(finding.subject))
				continue;
			actionable.push(finding);
		}
		if (actionable.length > 0) {
			final lines = [for (finding in actionable) "  - " + finding.toString()];
			throw Exception('Layout audit failed (${actionable.length} findings):\n' + lines.join("\n"));
		}
		return report;
	}

	/** Writes the top-level `manifest.json` when a recorder is attached. */
	public function writeManifest():Void recorder?.writeManifest();

	/** Prints a summary of distinct audit findings and non-fatal observations. */
	public function printReport():Void {
		println('UX audit: $audits frames, ${findingOrder.length} distinct findings');
		for (key in findingOrder) {
			final seen = findings.get(key);
			if (seen == null) continue;
			final steps = seen.steps;
			println("  - " + seen.finding.toString());
			println("      seen in " + steps[0] + (steps.length == 1 ? "" : " and " + (steps.length - 1) + " more"));
		}
		println('Observations: ${observations.length}');
		for (observation in observations) println("  - " + observation);
	}

	static function appendWanted(wanted:Array<String>, raw:String, knownJourneys:Array<String>):Null<String> {
		final parts = raw.split(",");
		var added = 0;
		for (part in parts) {
			final name = part.trim();
			if (name == "") continue;
			if (!knownJourneys.contains(name)) {
				return 'Unknown journey "$name"; known journeys: ' + knownJourneys.join(", ");
			}
			if (!wanted.contains(name)) wanted.push(name);
			added++;
		}
		return added == 0 ? 'Invalid --only value: "$raw"' : null;
	}

	static function parseScale(raw:String, flag:String):Result<Float, String> {
		return switch Float.parse(raw) {
			case Ok(v) if (v > 0.0 && v <= 4.0): Ok(v);
			case _: Err('Invalid --scale value: "$flag"');
		};
	}

	static function parseFps(raw:String, flag:String):Result<Int, String> {
		return switch Int.parse(raw) {
			case Ok(v) if (v >= 5 && v <= 60): Ok(v);
			case _: Err('Invalid --fps value: "$flag"');
		};
	}

	static function parsePace(raw:String, flag:String):Result<Float, String> {
		return switch Float.parse(raw) {
			case Ok(v) if (v >= 0.1 && v <= 5.0): Ok(v);
			case _: Err('Invalid --pace value: "$flag"');
		};
	}
}
