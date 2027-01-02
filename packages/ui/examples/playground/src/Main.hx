import PlaygroundState;
import PlaygroundView;
import Samples;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.UiDirtyFlag;
import haxeon.ui.core.UiContext;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.host.UiHostOptions.UiFontAsset;
import haxeon.ui.theme.Theme;
#if wasm
import std.bytes.Bytes;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import runtime.wasm.HaxeonHost;
#end

class PlaygroundApp implements UiApplication implements std.Disposable {
	final ui:UiContext;
	public final state:PlaygroundState;
	var appliedLight:Bool;
	public var presentedFrame:Int = 0;
	var frameRequested:Bool = true;

	public function new(host:UiHostContext, light:Bool, sample:Samples.PlaygroundSample,
			embedMode:Bool, autoRun:Bool, embedTitle:String = "", autoRunEnabled:Bool = true) {
		appliedLight = light;
		state = PlaygroundState(light, sample, embedMode, autoRun, embedTitle, autoRunEnabled);
		state.requestFrame = () -> {
			frameRequested = true;
			host.requestFrame();
		};
		state.watchRun = watching -> {
			host.onPoll = watching ? () -> state.pollTimers() : null;
			host.pollIntervalSeconds = watching ? 0.02 : 0.0;
		};
		ui = UiContext(null, host.fonts, light ? Theme.light() : Theme.dark());
	}

	public function context():UiContext
		return ui;

	#if wasm
	public function hasPendingFrame():Bool {
		if (frameRequested)
			return true;
		final flags = ui.dirtyFlags;
		return flags.contains(UiDirtyFlag.NeedsBuild)
			|| flags.contains(UiDirtyFlag.NeedsLayout)
			|| flags.contains(UiDirtyFlag.NeedsHitGeometry);
	}
	#end

	public function submit(frame:LayoutFrame):RenderNode {
		frameRequested = false;
		if (appliedLight != state.lightTheme) {
			appliedLight = state.lightTheme;
			ui.setTheme(appliedLight ? Theme.light() : Theme.dark());
		}
		final node = ui.submit(PlaygroundView(state), frame);
		presentedFrame++;
		return node;
	}

	public function dispose():Void {}
}

class Main {
	static var activeApp:Null<PlaygroundApp> = null;
	static final queuedMessages:Array<String> = [];

	static function launchArguments():Array<String> {
		#if wasm
		return [for (i in 0...HaxeonHost.argument_count()) HaxeonHost.argument(i)];
		#else
		return std.process.Environment.arguments();
		#end
	}

	static function main():Void {
		var light = false;
		var sampleId = "structs";
		var embedMode = false;
		var autoRun = false;
		var autoRunEnabled = true;
		var embedTitle = "";
		for (arg in launchArguments()) {
			if (arg == "--theme=light")
				light = true;
			else if (arg == "--theme=dark")
				light = false;
			else if (arg.startsWith("--sample="))
				sampleId = arg.removePrefix("--sample=");
			else if (arg == "--embed=1" || arg == "--embed=true" || arg == "--embed")
				embedMode = true;
			else if (arg == "--autorun=1" || arg == "--autorun=true" || arg == "--autorun") {
				autoRun = true;
				autoRunEnabled = true;
			} else if (arg == "--autorun=0" || arg == "--autorun=false") {
				autoRun = false;
				autoRunEnabled = false;
			} else if (arg.startsWith("--title="))
				embedTitle = arg.removePrefix("--title=");
		}
		final sample = Samples.byId(sampleId);
		final options = UiHostOptions {
			title = "Haxeon Playground",
			width = 1280,
			height = 760,
			fonts = [
				UiFontAsset("IBMPlexSans-Regular", "host/fonts/IBMPlexSans-Regular.ttf", FontFamily.Default),
				UiFontAsset("IBMPlexSans-Bold", "host/fonts/IBMPlexSans-Bold.ttf", FontFamily.Default),
				UiFontAsset("IBMPlexMono-Regular", "host/fonts/IBMPlexMono-Regular.ttf", FontFamily.Monospace),
				UiFontAsset("IBMPlexMono-Bold", "host/fonts/IBMPlexMono-Bold.ttf", FontFamily.Monospace)
			]
		};
		UiHost.run(host -> {
			final app = PlaygroundApp(host, light, sample, embedMode, autoRun, embedTitle, autoRunEnabled);
			activeApp = app;
			// Drain any worker/URL messages that arrived before UiHost initialized.
			while (queuedMessages.length > 0) {
				final next = queuedMessages.shift();
				if (next != null)
					app.state.handleBridgeMessage(next);
			}
			return app;
		}, options);
	}

	#if wasm
	/** Read the page's pending UTF-8 message in one host call. */
	@:keep @:expose public static function bridgeDeliver(length:Int):Void {
		final bytes = Bytes.alloc(length);
		PlaygroundHost.playground_receive(bytes);
		final msg = bytes.toString();
		final app = activeApp;
		if (app == null)
			queuedMessages.push(msg);
		else
			app.state.handleBridgeMessage(msg);
	}

	/** Switches light (1) or dark (0) theme live from the embedding Astro page. */
	@:keep @:expose public static function setTheme(light:Int):Void {
		final app = activeApp;
		if (app != null)
			app.state.setTheme(light != 0);
	}

	/** Sends a JSON diagnostic snapshot for automated browser verification. */
	@:keep @:expose public static function snapshot():Int {
		final app = activeApp;
		if (app == null)
			return 1;
		final s = app.state;
		final active = s.workspace.activeFile();
		final lc = s.workspace.cursorLineColumn();
		final snap = Object(JsonObject.of([
			JsonField("presentedFrame", Integer(app.presentedFrame)),
			JsonField("framePending", Bool(app.hasPendingFrame())),
			JsonField("lspReady", Bool(s.lspReady)),
			JsonField("lspStatus", Text(s.lspStatus)),
			JsonField("sampleId", Text(s.workspace.sampleId)),
			JsonField("activeFile", Text(active.path)),
			JsonField("readOnly", Bool(active.readOnly)),
			JsonField("fileCount", Integer(s.workspace.files.length)),
			JsonField("cursorLine", Integer(lc.line)),
			JsonField("cursorCol", Integer(lc.col)),
			JsonField("diagnostics", Integer(s.workspace.totalDiagnosticCount())),
			JsonField("semanticTokens", Integer(active.semanticTokens.length)),
			JsonField("completionOpen", Bool(s.popups.completionOpen)),
			JsonField("completionLoading", Bool(s.popups.completionLoading)),
			JsonField("completionSelected", Integer(s.popups.completionSelected)),
			JsonField("completions", Integer(s.popups.completionItems.length)),
			JsonField("hasHover", Bool(s.popups.hover != null)),
			JsonField("ctrlHoverUnderline",
				Bool(s.popups.ctrlHoverStart >= 0 && s.popups.ctrlHoverEnd > s.popups.ctrlHoverStart)),
			JsonField("hasSignature", Bool(s.popups.signatureHelp != null)),
			JsonField("signatureLabel", Text(s.popups.signatureHelp?.label ?? "")),
			JsonField("signatureActiveParam", Integer(s.popups.signatureHelp?.activeParameter ?? -1)),
			JsonField("hasDocs", Bool(!s.cursorDocs.isEmpty())),
			JsonField("hasIr", Bool(!s.irText.isEmpty())),
			JsonField("nullSafety", Text(s.nullSafety)),
			JsonField("lightTheme", Bool(s.lightTheme)),
			JsonField("embedMode", Bool(s.embedMode)),
			JsonField("outlineOpen", Bool(s.nav.outlineOpen)),
			JsonField("outlineCount", Integer(s.nav.outlineItems.length)),
			JsonField("referencesCount", Integer(s.nav.references.length)),
			JsonField("codeLensCount", Integer(active.codeLenses.length)),
			JsonField("foldingRangeCount", Integer(s.foldingRangeCount())),
			JsonField("collapsedFoldCount", Integer(s.collapsedFoldCount())),
			JsonField("collapsedFoldLineCount", Integer(s.collapsedFoldLineCount())),
			JsonField("activeTab", Text(s.activeTabName())),
			JsonField("previewInCanvas", Bool(s.preview.inCanvas)),
			JsonField("previewFrames", Integer(s.preview.frameCount)),
			JsonField("previewSurfaceBuilt", Bool(s.preview.surfaceBuilt)),
			JsonField("problemsExpanded", Bool(s.problemsExpanded())),
			JsonField("runStatus", Text(s.runStatus)),
			JsonField("outputCount", Integer(s.outputLines.length)),
			JsonField("autoRunEnabled", Bool(s.autoRunEnabled)),
			JsonField("autoRunCount", Integer(s.autoRunCount)),
			JsonField("wasmBytes", Integer(s.wasmBytes)),
			JsonField("wasmGzipBytes", Integer(s.wasmGzipBytes)),
			JsonField("wasmSizeLabel", Text(s.wasmSizeLabel())),
			JsonField("toast", Text(s.popups.toastText ?? ""))
		]));
		PlaygroundHost.playground_snapshot(Bytes.ofString(Json.print(snap)));
		return 0;
	}

	/** Sends a JSON map of resolved viewport bounds for `styleId`-tagged controls. */
	@:keep @:expose public static function controlBounds():Int {
		final app = activeApp;
		if (app == null)
			return 1;
		final fields:Array<JsonField> = [];
		final seen:Map<String, Bool> = [];
		final root = app.context().root;
		if (root != null) {
			root.walk(node -> {
				final sid = node.styleId;
				if (sid != null && !sid.isEmpty() && !seen.exists(sid) && node.hasResolvedGeometry()) {
					seen.set(sid, true);
					final rect = node.viewportBounds();
					fields.push(JsonField(sid, Object(JsonObject.of([
						JsonField("x", Number(rect.x)),
						JsonField("y", Number(rect.y)),
						JsonField("width", Number(rect.width)),
						JsonField("height", Number(rect.height)),
						JsonField("enabled", Bool(node.enabled))
					]))));
				}
			});
		}
		PlaygroundHost.playground_snapshot(Bytes.ofString(Json.print(Object(JsonObject.of(fields)))));
		return 0;
	}
	#end
}
