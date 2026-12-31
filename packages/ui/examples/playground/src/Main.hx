import PlaygroundState;
import PlaygroundView;
import Samples;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.host.UiHostOptions.UiFontAsset;
import haxeon.ui.theme.Theme;
import std.bytes.Bytes;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
#if wasm
import runtime.wasm.HaxeonHost;
#end

class PlaygroundApp implements UiApplication {
	final host:UiHostContext;
	final ui:UiContext;
	public final state:PlaygroundState;
	var appliedLight:Bool;

	public function new(host:UiHostContext, light:Bool, sample:Samples.PlaygroundSample,
			embedMode:Bool, autoRun:Bool, embedTitle:String = "") {
		this.host = host;
		appliedLight = light;
		state = PlaygroundState(light, sample, embedMode, autoRun, embedTitle);
		state.requestFrame = () -> host.requestFrame();
		state.watchRun = watching -> {
			host.onPoll = watching ? () -> state.checkPendingRun() : null;
			host.pollIntervalSeconds = watching ? 0.02 : 0.0;
		};
		ui = UiContext(null, host.fonts, light ? Theme.light() : Theme.dark());
	}

	public function context():UiContext
		return ui;

	public function submit(frame:LayoutFrame):RenderNode {
		if (appliedLight != state.lightTheme) {
			appliedLight = state.lightTheme;
			ui.setTheme(appliedLight ? Theme.light() : Theme.dark());
		}
		return ui.submit(PlaygroundView(state), frame);
	}

	public function dispose():Void {}
}

class Main {
	static var activeApp:Null<PlaygroundApp> = null;
	static var inputBytes:Bytes = Bytes.alloc(0);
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
			else if (arg == "--autorun=1" || arg == "--autorun=true" || arg == "--autorun")
				autoRun = true;
			else if (arg.startsWith("--title="))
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
			final app = PlaygroundApp(host, light, sample, embedMode, autoRun, embedTitle);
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

	/** Allocates the inbound UTF-8 bridge buffer (called by the page before delivering an LSP/Run reply). */
	@:keep @:expose public static function bridgeInputBegin(length:Int):Void {
		inputBytes = Bytes.alloc(length < 0 ? 0 : length);
	}

	@:keep @:expose public static function bridgeInputWriteInt32(offset:Int, value:Int):Void {
		inputBytes.setInt32(offset, value);
	}

	@:keep @:expose public static function bridgeInputWriteByte(offset:Int, value:Int):Void {
		inputBytes.set(offset, value & 0xff);
	}

	/** Delivers the UTF-8 JSON payload currently in `inputBytes` to the playground state. */
	@:keep @:expose public static function bridgeDeliver():Int {
		final msg = inputBytes.toString();
		final app = activeApp;
		if (app == null) {
			queuedMessages.push(msg);
			return 0;
		}
		app.state.handleBridgeMessage(msg);
		return 1;
	}

	/** Switches light (1) or dark (0) theme live from the embedding Astro page. */
	@:keep @:expose public static function setTheme(light:Int):Void {
		final app = activeApp;
		if (app != null)
			app.state.setTheme(light != 0);
	}

	/** Prints a JSON diagnostic snapshot for automated browser verification. */
	@:keep @:expose public static function snapshot():Int {
		final app = activeApp;
		if (app == null)
			return 1;
		final s = app.state;
		final active = s.activeFile();
		final lc = s.cursorLineColumn();
		final snap = Object(JsonObject.of([
			JsonField("lspReady", Bool(s.lspReady)),
			JsonField("lspStatus", Text(s.lspStatus)),
			JsonField("sampleId", Text(s.sampleId)),
			JsonField("activeFile", Text(active.path)),
			JsonField("readOnly", Bool(active.readOnly)),
			JsonField("fileCount", Integer(s.files.length)),
			JsonField("cursorLine", Integer(lc.line)),
			JsonField("cursorCol", Integer(lc.col)),
			JsonField("diagnostics", Integer(s.totalDiagnosticCount())),
			JsonField("semanticTokens", Integer(active.semanticTokens.length)),
			JsonField("completionOpen", Bool(s.completionOpen)),
			JsonField("completionLoading", Bool(s.completionLoading)),
			JsonField("completionSelected", Integer(s.completionSelected)),
			JsonField("completions", Integer(s.completionItems.length)),
			JsonField("hasHover", Bool(s.hover != null)),
			JsonField("ctrlHoverUnderline", Bool(s.ctrlHoverStart >= 0 && s.ctrlHoverEnd > s.ctrlHoverStart)),
			JsonField("hasSignature", Bool(s.signatureHelp != null)),
			JsonField("signatureLabel", Text(s.signatureHelp?.label ?? "")),
			JsonField("signatureActiveParam", Integer(s.signatureHelp?.activeParameter ?? -1)),
			JsonField("hasDocs", Bool(!s.cursorDocs.isEmpty())),
			JsonField("hasIr", Bool(!s.irText.isEmpty())),
			JsonField("nullSafety", Text(s.nullSafety)),
			JsonField("lightTheme", Bool(s.lightTheme)),
			JsonField("embedMode", Bool(s.embedMode)),
			JsonField("outlineOpen", Bool(s.nav.outlineOpen)),
			JsonField("outlineCount", Integer(s.nav.outlineItems.length)),
			JsonField("referencesCount", Integer(s.nav.references.length)),
			JsonField("codeLensCount", Integer(active.codeLenses.length)),
			JsonField("collapsedFoldCount", Integer(s.collapsedFoldCount())),
			JsonField("activeTab", Text(s.activeTabName())),
			JsonField("previewInCanvas", Bool(s.preview.inCanvas)),
			JsonField("previewFrames", Integer(s.preview.frameCount)),
			JsonField("problemsExpanded", Bool(s.problemsExpanded())),
			JsonField("runStatus", Text(s.runStatus)),
			JsonField("outputCount", Integer(s.outputLines.length)),
			JsonField("toast", Text(s.toastText ?? ""))
		]));
		println("__HAXEON_SNAPSHOT__:" + Json.print(snap));
		return 0;
	}
}
