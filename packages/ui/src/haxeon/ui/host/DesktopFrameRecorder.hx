package haxeon.ui.host;

import haxeon.platform.app.PlatformClock;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.window.FrameRecorder;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrameTiming;
import haxeon.ui.Rect;
import haxeon.ui.Renderer;
import haxeon.ui.core.UiInspector.UiNodeSnapshot;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHostOptions;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.NativeWindowKind;
import nativekit.ffi.NativeKitTypes.Result;
import nativekit.ffi.NativeKitTypes.WindowHandle;
import std.fs.Files;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.memory.Collector;
import std.process.Command;
import std.process.Environment;
import std.process.OperatingSystem;

/** Records desktop UI frame timing and writes capture artifacts. */
internal class DesktopFrameRecorder {

	final capture:Null<Capture>;
	final eventHistoryLimit:Int;
	public final enabled:Bool;
	final eventHistory:Array<String> = [];
	final frameHistory:Array<FrameRecord> = [];
	final timingRecorder = new FrameRecorder();
	var allocationCensusStarted = false;
	var startedAt = -1.0;

	/** The collector's counts when the last frame's record was finished, or -1 before the first: the start of the time between frames. */
	var bytesAfterFrame = -1.0;
	var allocationsAfterFrame = -1.0;

	/** What was allocated from the end of the last frame's record to the start of this frame: event dispatch, polling, presenting. */
	var betweenFramesBytes:Null<Float> = null;
	var betweenFramesAllocations:Null<Float> = null;
	var callbackSeconds = 0.0;
	var requestReason = "none";
	var requestSerial = 0;
	var requestedAt = -1.0;
	var inputRequestedAt = -1.0;
	var lastInputDeliveredAt = -1.0;
	var inputRequestCount = 0;
	var pointerRequestedAt = -1.0;
	var latestPointerAt = -1.0;
	var pointerMoveCount = 0;
	var inputDispatchSeconds = 0.0;
	var measuring = false;
	var phaseStarted = 0.0;
	var callbackBeforePhase = 0.0;
	var framesBeforePhase = 0;
	var backgroundStarted = 0.0;
	final loopTiming = {
		loops: 0,
		waits: 0,
		pollSeconds: 0.0,
		backgroundSeconds: 0.0,
		waitSeconds: 0.0,
		pollFrameSeconds: 0.0,
		waitFrameSeconds: 0.0,
		pollFrames: 0,
		waitFrames: 0
	};
	final eventCounts:Map<String, Int> = new Map();
	final frameRequestCounts:Map<String, Int> = new Map();

	var presentation:Null<SurfaceFrameTiming>;
	var frameStartedAt = 0.0;
	var gcCountBefore = 0.0;
	var gcSecondsBefore = 0.0;
	var collectionStartedAt = 0.0;
	var collectionSeconds = 0.0;
	var frame:{
		scriptedFrameCount:Int,
		scriptedFrameAt:Float,
		scriptedFrameDeliveredAt:Float,
		scriptedFrameDispatch:Float
	} = {
		scriptedFrameCount: 0,
		scriptedFrameAt: -1.0,
		scriptedFrameDeliveredAt: -1.0,
		scriptedFrameDispatch: 0.0
	};
	var pointerFirstAt = -1.0;
	var pointerLatestAt = -1.0;
	var pointerCount = 0;
	var textInputRequestedAt = -1.0;
	var textInputCount = 0;
	var textInputDispatchSeconds = 0.0;
	var frameRequestedAt = -1.0;
	var frameRequestReason = "none";
	var frameRequestSerial = 0;

	public function new(diagnostics:HostDiagnostics) {
		capture = diagnostics.capture;
		eventHistoryLimit = diagnostics.eventHistoryLimit;
		enabled = capture != null;
	}

	public function attach(pump:EventPump, window:WindowHandle):Null<EventSubscription> {
		if (!enabled) return null;
		return pump.listen(value -> {
			switch value {
				case PointerMove(source, _, _) if (source.rawValue == window.rawValue):
					latestPointerAt = PlatformClock.now();
					if (pointerRequestedAt < 0) pointerRequestedAt = latestPointerAt;
					pointerMoveCount++;
				case TextInput(source, _) if (source.rawValue == window.rawValue):
					lastInputDeliveredAt = PlatformClock.now();
					if (inputRequestedAt < 0.0) inputRequestedAt = lastInputDeliveredAt;
					inputRequestCount++;
				case _:
			}
		});
	}

	public function event(value:PlatformEvent, name:String):Void {
		if (!enabled) return;
		if (name == "TextInput" && lastInputDeliveredAt >= 0.0)
			inputDispatchSeconds += PlatformClock.now() - lastInputDeliveredAt;
		increment(eventCounts, name);
		if (eventHistoryLimit > 0) {
			eventHistory.push('$value');
			while (eventHistory.length > eventHistoryLimit) eventHistory.shift();
		}
	}

	public function request(reason:String):Void {
		if (!enabled) return;
		requestedAt = PlatformClock.now();
		requestReason = reason;
		requestSerial++;
		increment(frameRequestCounts, reason);
	}

	public function callbackTime():Float return enabled ? PlatformClock.now() : 0.0;

	public function begin(surface:Surface, callbackAt:Float, scriptedFrameCount:Int, scriptedFrameAt:Float,
			scriptedFrameDeliveredAt:Float, scriptedFrameDispatch:Float):Void {
		if (!enabled) return;
		if (bytesAfterFrame >= 0.0) {
			betweenFramesBytes = Collector.allocatedBytes().toFloat() - bytesAfterFrame;
			betweenFramesAllocations = Collector.allocations().toFloat() - allocationsAfterFrame;
		}
		presentation = timingRecorder.begin(surface, callbackAt);
		frameStartedAt = PlatformClock.now();
		gcCountBefore = Collector.collections().toFloat();
		gcSecondsBefore = Collector.markingSeconds();
		frame = {
			scriptedFrameCount: scriptedFrameCount,
			scriptedFrameAt: scriptedFrameAt,
			scriptedFrameDeliveredAt: scriptedFrameDeliveredAt,
			scriptedFrameDispatch: scriptedFrameDispatch
		};
		pointerFirstAt = pointerRequestedAt;
		pointerLatestAt = latestPointerAt;
		pointerCount = pointerMoveCount;
		pointerRequestedAt = -1.0;
		latestPointerAt = -1.0;
		pointerMoveCount = 0;
		textInputRequestedAt = inputRequestedAt;
		textInputCount = inputRequestCount;
		textInputDispatchSeconds = inputDispatchSeconds;
		inputRequestedAt = -1.0;
		inputRequestCount = 0;
		inputDispatchSeconds = 0.0;
		frameRequestedAt = requestedAt;
		frameRequestReason = requestReason;
		frameRequestSerial = requestSerial;
	}

	public function submitted(rendered:Bool):Void {
		if (!enabled) return;
		if (rendered && presentation != null) presentation.markSubmitted();
		collectionStartedAt = PlatformClock.now();
	}

	public function endRender():Void {
		if (!enabled) return;
		collectionSeconds = PlatformClock.now() - collectionStartedAt;
		callbackSeconds += PlatformClock.now() - frameStartedAt;
	}

	public function finishedAt():Float return enabled ? PlatformClock.now() : 0.0;

	/** Notes a frame with the content ready (`UiHostOptions.contentReady`). */
	public function contentReady():Void {
		// The first frame the capture is ready for starts its clock, whichever limit ends the run: the allocation census and the
		// loop timing measure from it.
		if (enabled && startedAt < 0.0) startedAt = frameStartedAt;
	}

	public function finishFrame(liveRuntime:UiHostRuntime, repaintOnly:Bool, frameFinishedAt:Float):Void {
		if (!enabled) return;
		var current = capture;
		if (!allocationCensusStarted && startedAt >= 0.0 && frameStartedAt - startedAt >= 4.0
			&& current != null && current.allocations) {
			allocationCensusStarted = true;
			Collector.resetCensus();
			Collector.startCensus(65536);
		}
		var liveApp = liveRuntime.app();
		var metrics = liveApp == null ? null : liveApp.context().frameMetrics;
		var displayedAt:Null<Float> = null;
		var record:FrameRecord = {
			frame: liveRuntime.rendered,
			pointerMoveCount: pointerCount,
			pointerToPaintSeconds: pointerFirstAt < 0
				? null : frameFinishedAt - pointerFirstAt,
			latestPointerToPaintSeconds: pointerLatestAt < 0
				? null : frameFinishedAt - pointerLatestAt,
			hoverPaintUpdatedNodes: metrics == null
				? 0 : metrics.hoverPaintUpdatedNodes,
			reusedSubmission: metrics == null ? false : metrics.reusedSubmission,
			repaintOnly: repaintOnly,
			allocatedBytes: liveRuntime.lastFrameAllocatedBytes,
			allocations: liveRuntime.lastFrameAllocations,
			betweenFramesAllocatedBytes: betweenFramesBytes,
			betweenFramesAllocations: betweenFramesAllocations,
			prepareSeconds: liveRuntime.lastPrepareSeconds,
			applicationSubmitSeconds: liveRuntime.lastApplicationSubmitSeconds,
			contextRenderSeconds: liveRuntime.lastContextRenderSeconds,
			prepareAllocatedBytes: liveRuntime.lastPrepareAllocatedBytes,
			submitAllocatedBytes: liveRuntime.lastSubmitAllocatedBytes,
			startedAtSeconds: frameStartedAt,
			presentationFrameId: presentation == null || presentation.frameId == null
				? null : '${presentation.frameId}',
			callbackMonotonicSeconds: presentation == null ? null : presentation.callbackSeconds,
			submittedMonotonicSeconds: presentation == null ? null : presentation.submittedSeconds,
			presentedMonotonicSeconds: displayedAt,
			requestReason: frameRequestReason,
			requestSerial: frameRequestSerial,
			scriptedInputCount: frame.scriptedFrameCount,
			scriptedInputRequestAgeSeconds: frame.scriptedFrameAt < 0
				? null : frameStartedAt - frame.scriptedFrameAt,
			scriptedInputDeliveryAgeSeconds: frame.scriptedFrameDeliveredAt < 0
				? null : frameStartedAt - frame.scriptedFrameDeliveredAt,
			scriptedInputDispatchSeconds: frame.scriptedFrameDispatch,
			textInputCount: textInputCount,
			textInputRequestAgeSeconds: textInputRequestedAt < 0.0
				? null : frameStartedAt - textInputRequestedAt,
			textInputDispatchSeconds: textInputDispatchSeconds,
			requestAgeSeconds: frameRequestedAt < 0.0 ? null : frameStartedAt - frameRequestedAt,
			frameSeconds: frameFinishedAt - frameStartedAt,
			paintSeconds: liveRuntime.lastPaintSeconds,
			bookkeepingSeconds: 0.0,
			gcSeconds: 0.0,
			gcCollectionsTotal: 0.0,
			gcSecondsTotal: 0.0,
			frameGcSeconds: collectionSeconds,
			gcCollections: 0.0,
			gcLastPauseSeconds: Collector.lastPauseSeconds(),
			submitSeconds: metrics == null ? null : metrics.submitSeconds,
			styleResolutions: metrics == null ? null : metrics.styleResolutions,
			styleCacheHits: metrics == null ? null : metrics.styleCacheHits,
			styleCacheMisses: metrics == null ? null : metrics.styleCacheMisses,
			styleChangedNodes: metrics == null ? null : metrics.styleChangedNodes,
			viewSeconds: metrics == null ? null : metrics.viewSeconds,
			treeAndStyleSeconds: metrics == null ? null : metrics.treeAndStyleSeconds,
			nativeLayoutSeconds: metrics == null ? null : metrics.nativeLayoutSeconds,
			reconcileSeconds: metrics == null ? null : metrics.reconcileSeconds,
			renderSeconds: metrics == null ? null : metrics.renderSeconds,
			customPaintSeconds: metrics == null ? null : metrics.customPaintSeconds,
			nativeRenderSeconds: metrics == null ? null : metrics.nativeRenderSeconds,
			nodeCount: metrics == null ? null : metrics.nodeCount
		};
		timingRecorder.collect();
		if (presentation != null && presentation.frameId != null)
			timingRecorder.track(presentation, seconds -> record.presentedMonotonicSeconds = seconds);
		frameHistory.push(record);
		record.bookkeepingSeconds = PlatformClock.now() - frameFinishedAt;
		record.gcCollectionsTotal = Collector.collections().toFloat();
		record.gcSecondsTotal = Collector.markingSeconds();
		record.gcCollections = record.gcCollectionsTotal - gcCountBefore;
		record.gcSeconds = record.gcSecondsTotal - gcSecondsBefore;
		bytesAfterFrame = Collector.allocatedBytes().toFloat();
		allocationsAfterFrame = Collector.allocations().toFloat();
	}

	/** Whether a timed capture's time has passed. */
	public function elapsed():Bool {
		if (capture == null || startedAt < 0.0) return false;
		return switch capture.trigger {
			case After(seconds): PlatformClock.now() - startedAt >= seconds;
			case Frames(_): false;
		}
	}

	/** Seconds remaining until a timed capture triggers, or `Math.POSITIVE_INFINITY` when not a timed capture. */
	public function remainingCaptureSeconds():Float {
		if (capture == null || startedAt < 0.0) return Math.POSITIVE_INFINITY;
		return switch capture.trigger {
			case After(seconds): (seconds - (PlatformClock.now() - startedAt)).max(0.0);
			case Frames(_): Math.POSITIVE_INFINITY;
		}
	}

	public function beginPoll(frames:Int):Void {
		measuring = startedAt >= 0.0;
		beginPhase(frames);
	}

	public function endPoll(frames:Int):Void {
		if (!measuring) return;
		backgroundStarted = PlatformClock.now();
		loopTiming.loops++;
		loopTiming.pollSeconds += backgroundStarted - phaseStarted;
		loopTiming.pollFrameSeconds += callbackSeconds - callbackBeforePhase;
		loopTiming.pollFrames += frames - framesBeforePhase;
	}

	public function endBackground():Void {
		if (measuring) loopTiming.backgroundSeconds += PlatformClock.now() - backgroundStarted;
	}

	public function beginWait(frames:Int):Void beginPhase(frames);

	public function endWait(frames:Int):Void {
		if (!measuring) return;
		loopTiming.waits++;
		loopTiming.waitSeconds += PlatformClock.now() - phaseStarted;
		loopTiming.waitFrameSeconds += callbackSeconds - callbackBeforePhase;
		loopTiming.waitFrames += frames - framesBeforePhase;
	}

	function beginPhase(frames:Int):Void {
		if (!measuring) return;
		phaseStarted = PlatformClock.now();
		callbackBeforePhase = callbackSeconds;
		framesBeforePhase = frames;
	}

	public function stopCensus():Void {
		if (!allocationCensusStarted) return;
		Collector.stopCensus();
		allocationCensusStarted = false;
	}

	static function increment(counts:Map<String, Int>, key:String):Void {
		var previous = counts.get(key);
		counts.set(key, previous == null ? 1 : previous + 1);
	}

	/** The state the application reports for a capture, or JSON `null` when it reports none. */
	public static function diagnosticState(application:Null<UiApplication>):JsonValue {
		if (!(application is UiDiagnosticsProvider)) return JsonValue.Null;
		var provider:UiDiagnosticsProvider = cast application;
		return provider.diagnosticState();
	}

	public function write(window:WindowHandle, state:UiHostRuntime):Void {
		var application = state.app();
		var renderer:Renderer = cast state.frameRenderer();
		var current = capture;
		if (current == null || application == null) return;
		var directory = current.directory;
		Files.createDirectory(directory).unwrap();
		if (current.allocations) {
			stopCensus();
			Collector.writeCensus(directory + "/allocations.json");
		}
		Files.writeText(directory + "/ui-tree.txt", application.context().dumpTree() + "\n").unwrap();
		Files.writeText(directory + "/layout.json",
			Json.print(List([for (node in application.context().inspect(true)) nodeJson(node)]), "  ") + "\n").unwrap();
		Files.writeText(directory + "/app-state.json", Json.print(diagnosticState(application), "  ") + "\n").unwrap();
		var metrics = application.context().frameMetrics;
		var stats = renderer.stats();
		var frameData = object([
			field("logicalWidth", number(state.logicalWidth)),
			field("logicalHeight", number(state.logicalHeight)),
			field("framebufferWidth", Integer(state.framebufferWidth)),
			field("framebufferHeight", Integer(state.framebufferHeight)),
			field("pixelScale", number(state.scale)),
			field("renderedFrames", Integer(state.rendered)),
			field("ui", metrics == null ? JsonValue.Null : object([
				field("frameNumber", Integer(metrics.frameNumber)),
				field("nodeCount", Integer(metrics.nodeCount)),
				field("submitSeconds", number(metrics.submitSeconds)),
				field("renderSeconds", number(metrics.renderSeconds)),
				field("totalSeconds", number(metrics.totalSeconds)),
				field("paintedNodes", Integer(metrics.paintedNodes)),
				field("paintSkippedNodes", Integer(metrics.paintSkippedNodes)),
				field("emptyPaintNodes", Integer(metrics.emptyPaintNodes)),
				field("nativeLayoutSubmitted", Bool(metrics.nativeLayoutSubmitted)),
				field("nativeLayoutReused", Bool(metrics.nativeLayoutReused))
			])),
			field("renderer", object([
				field("pathPreparations", Integer(stats.pathPreparations)),
				field("pathCacheHits", Integer(stats.pathCacheHits)),
				field("pathCacheMisses", Integer(stats.pathCacheMisses)),
				field("rasterCacheHits", Integer(stats.rasterCacheHits)),
				field("rasterCacheMisses", Integer(stats.rasterCacheMisses))
			])),
			field("scheduling", object([
				field("eventCounts", countsObject(eventCounts)),
				field("frameRequestCounts", countsObject(frameRequestCounts)),
				field("hostLoop", object([
					field("loops", Integer(loopTiming.loops)),
					field("waits", Integer(loopTiming.waits)),
					field("pollSeconds", number(loopTiming.pollSeconds)),
					field("backgroundSeconds", number(loopTiming.backgroundSeconds)),
					field("waitSeconds", number(loopTiming.waitSeconds)),
					field("pollFrameSeconds", number(loopTiming.pollFrameSeconds)),
					field("waitFrameSeconds", number(loopTiming.waitFrameSeconds)),
					field("pollFrames", Integer(loopTiming.pollFrames)),
					field("waitFrames", Integer(loopTiming.waitFrames))
				]))
			])),
			// The timeline's times are on the platform clock, which means nothing to another process: one reading of it
			// with the Unix time beside it places a time another process took on the same clock.
			field("clock", object([
				field("platformSeconds", number(PlatformClock.now())),
				field("unixSeconds", number(std.time.Clock.unixTime()))
			]))
		]);
		Files.writeText(directory + "/frame-metrics.json", Json.print(frameData, "  ") + "\n").unwrap();
		Files.writeText(directory + "/events.jsonl",
			[for (event in eventHistory) Json.print(object([field("event", Text(event))]))].join("\n") + "\n").unwrap();
		Files.writeText(directory + "/frame-timeline.jsonl",
			[for (frame in frameHistory) Json.print(frameJson(frame))].join("\n") + "\n").unwrap();
		if (Environment.operatingSystem() == OperatingSystem.Linux) {
			var nativeWindow = NativeKit.nk_window_get_native(window);
			if (nativeWindow.status != Result.Ok) {
				Files.writeText(directory + "/screenshot-error.txt", NativeKit.nk_last_error() + "\n").unwrap();
			} else if (nativeWindow.out_native.get_kind() == NativeWindowKind.X11) {
				var xid = nativeWindow.out_native.get_window();
				switch new Command("import").args(["-window", '$xid', directory + "/frame.png"]).status() {
					case Ok(status) if (status.succeeded()):
					case Ok(status):
						Files.writeText(directory + "/screenshot-error.txt",
							'ImageMagick import could not capture the application window (${status.describe()}).\n')
							.unwrap();
					case Err(error):
						Files.writeText(directory + "/screenshot-error.txt",
							'ImageMagick import could not run: $error\n').unwrap();
				}
			}
		}
		println("diagnostics captured in " + directory);
	}

	static function countsObject(counts:Map<String, Int>):JsonValue {
		var keys = [for (key in counts.keys()) key];
		keys.sort((first, second) -> first < second ? -1 : first > second ? 1 : 0);
		return object([for (key in keys) field(key, Integer(counts.get(key) ?? 0))]);
	}

	static function frameJson(record:FrameRecord):JsonValue
		return object([
			field("frame", Integer(record.frame)),
			field("pointerMoveCount", Integer(record.pointerMoveCount)),
			field("pointerToPaintSeconds", optionalNumber(record.pointerToPaintSeconds)),
			field("latestPointerToPaintSeconds", optionalNumber(record.latestPointerToPaintSeconds)),
			field("hoverPaintUpdatedNodes", Integer(record.hoverPaintUpdatedNodes)),
			field("reusedSubmission", Bool(record.reusedSubmission)),
			field("repaintOnly", Bool(record.repaintOnly)),
			field("allocatedBytes", number(record.allocatedBytes)),
			field("allocations", number(record.allocations)),
			field("betweenFramesAllocatedBytes", optionalNumber(record.betweenFramesAllocatedBytes)),
			field("betweenFramesAllocations", optionalNumber(record.betweenFramesAllocations)),
			field("prepareSeconds", number(record.prepareSeconds)),
			field("applicationSubmitSeconds", number(record.applicationSubmitSeconds)),
			field("contextRenderSeconds", number(record.contextRenderSeconds)),
			field("prepareAllocatedBytes", number(record.prepareAllocatedBytes)),
			field("submitAllocatedBytes", number(record.submitAllocatedBytes)),
			field("startedAtSeconds", number(record.startedAtSeconds)),
			field("presentationFrameId", optionalText(record.presentationFrameId)),
			field("callbackMonotonicSeconds", optionalNumber(record.callbackMonotonicSeconds)),
			field("submittedMonotonicSeconds", optionalNumber(record.submittedMonotonicSeconds)),
			field("presentedMonotonicSeconds", optionalNumber(record.presentedMonotonicSeconds)),
			field("requestReason", Text(record.requestReason)),
			field("requestSerial", Integer(record.requestSerial)),
			field("scriptedInputCount", Integer(record.scriptedInputCount)),
			field("scriptedInputRequestAgeSeconds", optionalNumber(record.scriptedInputRequestAgeSeconds)),
			field("scriptedInputDeliveryAgeSeconds", optionalNumber(record.scriptedInputDeliveryAgeSeconds)),
			field("scriptedInputDispatchSeconds", number(record.scriptedInputDispatchSeconds)),
			field("textInputCount", Integer(record.textInputCount)),
			field("textInputRequestAgeSeconds", optionalNumber(record.textInputRequestAgeSeconds)),
			field("textInputDispatchSeconds", number(record.textInputDispatchSeconds)),
			field("requestAgeSeconds", optionalNumber(record.requestAgeSeconds)),
			field("frameSeconds", number(record.frameSeconds)),
			field("paintSeconds", number(record.paintSeconds)),
			field("bookkeepingSeconds", number(record.bookkeepingSeconds)),
			field("gcSeconds", number(record.gcSeconds)),
			field("gcCollectionsTotal", number(record.gcCollectionsTotal)),
			field("gcSecondsTotal", number(record.gcSecondsTotal)),
			field("frameGcSeconds", number(record.frameGcSeconds)),
			field("gcCollections", number(record.gcCollections)),
			field("gcLastPauseSeconds", number(record.gcLastPauseSeconds)),
			field("submitSeconds", optionalNumber(record.submitSeconds)),
			field("styleResolutions", optionalInteger(record.styleResolutions)),
			field("styleCacheHits", optionalInteger(record.styleCacheHits)),
			field("styleCacheMisses", optionalInteger(record.styleCacheMisses)),
			field("styleChangedNodes", optionalInteger(record.styleChangedNodes)),
			field("viewSeconds", optionalNumber(record.viewSeconds)),
			field("treeAndStyleSeconds", optionalNumber(record.treeAndStyleSeconds)),
			field("nativeLayoutSeconds", optionalNumber(record.nativeLayoutSeconds)),
			field("reconcileSeconds", optionalNumber(record.reconcileSeconds)),
			field("renderSeconds", optionalNumber(record.renderSeconds)),
			field("customPaintSeconds", optionalNumber(record.customPaintSeconds)),
			field("nativeRenderSeconds", optionalNumber(record.nativeRenderSeconds)),
			field("nodeCount", optionalInteger(record.nodeCount))
		]);

	/** A node of the inspected tree: its place, geometry, state, accessibility and style, with values as text. */
	static function nodeJson(node:UiNodeSnapshot):JsonValue
		return object([
			field("id", Integer(node.id)),
			field("parentId", Integer(node.parentId)),
			field("depth", Integer(node.depth)),
			field("visualKind", Text('${node.visualKind}')),
			field("bounds", rectJson(node.bounds)),
			field("clipBounds", rectJson(node.clipBounds)),
			field("contentBounds", rectJson(node.contentBounds)),
			field("paintBounds", rectJson(node.paintBounds)),
			field("visible", Bool(node.visible)),
			field("enabled", Bool(node.enabled)),
			field("focusable", Bool(node.focusable)),
			field("focused", Bool(node.focused)),
			field("hovered", Bool(node.hovered)),
			field("pressed", Bool(node.pressed)),
			field("interactionStates", Text('${node.interactionStates}')),
			field("zIndex", Integer(node.zIndex)),
			field("role", node.role == null ? JsonValue.Null : Text('${node.role}')),
			field("semanticStates", Text('${node.semanticStates}')),
			field("label", optionalText(node.label)),
			field("value", optionalText(node.value)),
			field("actions", Text('${node.actions}')),
			field("styleType", optionalText(node.styleType)),
			field("styleEntries", object([
				for (entry in node.styleEntries) field(entry.name, object([
					field("value", Text(entry.describe())),
					field("source", entry.source == null ? JsonValue.Null : Text('${entry.source}'))
				]))
			])),
			field("matchingStyleRules", List([for (rule in node.matchingStyleRules) Text('$rule')])),
			field("causesIsolation", Bool(node.causesIsolation)),
			field("isolationReasons", texts(node.isolationReasons)),
			field("inkOverflow", Text('${node.inkOverflow}')),
			field("effectPasses", Integer(node.effectPasses)),
			field("effectDescriptions", texts(node.effectDescriptions)),
			field("backdropEffectPasses", Integer(node.backdropEffectPasses)),
			field("backdropEffectDescriptions", texts(node.backdropEffectDescriptions)),
			field("maskPasses", Integer(node.maskPasses)),
			field("estimatedIntermediateTargets", Integer(node.estimatedIntermediateTargets)),
			field("estimatedRenderTargetBytes", number(node.estimatedRenderTargetBytes))
		]);

	static function rectJson(rect:Rect):JsonValue
		return object([
			field("x", number(rect.x)),
			field("y", number(rect.y)),
			field("width", number(rect.width)),
			field("height", number(rect.height))
		]);

	static function object(fields:Array<JsonField>):JsonValue
		return Object(JsonObject.of(fields));

	static function field(name:String, value:JsonValue):JsonField
		return new JsonField(name, value);

	static function texts(values:Array<String>):JsonValue
		return List([for (value in values) Text(value)]);

	static function optionalText(value:Null<String>):JsonValue
		return value == null ? JsonValue.Null : Text(value);

	/** A measured number; JSON has no NaN or infinity, so those are null. */
	static function number(value:Float):JsonValue
		return value.isFinite() ? Number(value) : JsonValue.Null;

	static function optionalNumber(value:Null<Float>):JsonValue
		return value == null ? JsonValue.Null : number(value);

	static function optionalInteger(value:Null<Int>):JsonValue
		return value == null ? JsonValue.Null : Integer(value);
}

/** One frame's timing and allocation record, kept typed until the capture is written. */
private typedef FrameRecord = {
	frame:Int,
	pointerMoveCount:Int,
	pointerToPaintSeconds:Null<Float>,
	latestPointerToPaintSeconds:Null<Float>,
	hoverPaintUpdatedNodes:Int,
	reusedSubmission:Bool,
	repaintOnly:Bool,
	allocatedBytes:Float,
	allocations:Float,
	betweenFramesAllocatedBytes:Null<Float>,
	betweenFramesAllocations:Null<Float>,
	prepareSeconds:Float,
	applicationSubmitSeconds:Float,
	contextRenderSeconds:Float,
	prepareAllocatedBytes:Float,
	submitAllocatedBytes:Float,
	startedAtSeconds:Float,
	presentationFrameId:Null<String>,
	callbackMonotonicSeconds:Null<Float>,
	submittedMonotonicSeconds:Null<Float>,
	presentedMonotonicSeconds:Null<Float>,
	requestReason:String,
	requestSerial:Int,
	scriptedInputCount:Int,
	scriptedInputRequestAgeSeconds:Null<Float>,
	scriptedInputDeliveryAgeSeconds:Null<Float>,
	scriptedInputDispatchSeconds:Float,
	textInputCount:Int,
	textInputRequestAgeSeconds:Null<Float>,
	textInputDispatchSeconds:Float,
	requestAgeSeconds:Null<Float>,
	frameSeconds:Float,
	paintSeconds:Float,
	bookkeepingSeconds:Float,
	gcSeconds:Float,
	gcCollectionsTotal:Float,
	gcSecondsTotal:Float,
	frameGcSeconds:Float,
	gcCollections:Float,
	gcLastPauseSeconds:Float,
	submitSeconds:Null<Float>,
	styleResolutions:Null<Int>,
	styleCacheHits:Null<Int>,
	styleCacheMisses:Null<Int>,
	styleChangedNodes:Null<Int>,
	viewSeconds:Null<Float>,
	treeAndStyleSeconds:Null<Float>,
	nativeLayoutSeconds:Null<Float>,
	reconcileSeconds:Null<Float>,
	renderSeconds:Null<Float>,
	customPaintSeconds:Null<Float>,
	nativeRenderSeconds:Null<Float>,
	nodeCount:Null<Int>
}
