import ShowcaseConfig;
import haxeon.platform.BindingError;
import haxeon.ui.FontCollection;
import haxeon.ui.core.RenderNode;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostOptions;
import runtime.wasm.HaxeonHost;
import nativekit.ffi.NativeKitTypes;
import std.StackTrace;
import testing.ExplorerVisualCase;

/** The showcase in the browser: the page configures it, then `main` runs `ShowcaseApp` in the page's canvas. */
var configuration:Null<ShowcaseConfig>;
var canvasWidth = 1200;
var canvasHeight = 800;
var active:Null<ShowcaseApp>;

/** Called by the page before `main`: the canvas size, the lab (`mode` 1) or the explorer, a visual case, a benchmark. */
function configure(width:Int, height:Int, mode:Int, visualCase:Int, benchmark:Int):Void {
	var chosen = ShowcaseBenchmark.fromRaw(benchmark);
	if (width <= 0 || height <= 0 || mode < 0 || mode > 1
		|| (visualCase != -1 && ExplorerVisualCase.fromRaw(visualCase) == null)
		|| chosen == null || active != null) {
		throw BindingError.invalidArgument("ShowcaseWeb.configure", "Invalid showcase configuration");
	}
	canvasWidth = width;
	canvasHeight = height;
	configuration = ShowcaseConfig(mode == 1 || chosen != ShowcaseBenchmark.None, Interactive, visualCase,
		startOptions(), chosen, "WEBGL2 · WASM", false);
}

/** The start options web_shell.html takes from its URL and the browser, passed as the module's arguments. */
function startOptions():Array<String>
	return [for (index in 0...HaxeonHost.argument_count()) HaxeonHost.argument(index)];

function main():Void {
	var config = configuration ?? ShowcaseConfig(false, Interactive, -1, startOptions(), None,
		"WEBGL2 · WASM", false);
	var options = UiHostOptions {
		title = "Haxeon UI Explorer",
		width = canvasWidth,
		height = canvasHeight,
		eventQueueCapacity = 64,
		// Latin text and the line metrics come from the first face, as from the default font a native build embeds.
		fonts = [
			UiFontAsset("IBMPlexSans-Regular", "host/fonts/IBMPlexSans-Regular.ttf", FontFamily.Default),
			// Bold and italic text takes these faces of the same family, by the weight and slant each declares.
			UiFontAsset("IBMPlexSans-Bold", "host/fonts/IBMPlexSans-Bold.ttf", FontFamily.Default),
			UiFontAsset("IBMPlexSans-Italic", "host/fonts/IBMPlexSans-Italic.ttf", FontFamily.Default),
			UiFontAsset("IBMPlexSansArabic-Regular", "host/fonts/IBMPlexSansArabic-Regular.ttf",
				FontFamily.Default),
			UiFontAsset("IBMPlexSansHebrew-Regular", "host/fonts/IBMPlexSansHebrew-Regular.ttf",
				FontFamily.Default),
			UiFontAsset("IBMPlexSansJP-Regular", "host/fonts/IBMPlexSansJP-Regular.ttf", FontFamily.Default),
			UiFontAsset("NotoEmoji-Regular", "host/fonts/NotoEmoji-Regular.ttf", FontFamily.Emoji)
		],
		onError = reportException
	};
	try {
		UiHost.run(context -> {
			var app = ShowcaseApp(context, config);
			active = app;
			return app;
		}, options);
	} catch (error:Exception) {
		reportException(error);
		throw error;
	}
}

function reportException(error:Exception):Void {
	NativeKitUIShowcase.nkui_showcase_diagnostic_report(0, error.message,
		StackTrace.format(error.stackTrace), error.toString());
}

/** The lab's caret offset, for the page's text tests; -1 without the lab. */
function caretOffset():Int
	return active == null ? -1 : active.caretOffset();

/** The lab caret's affinity; -1 without the lab. */
function caretAffinity():Int
	return active == null ? -1 : active.caretAffinity();

/** The lab caret's direction; -1 without the lab. */
function caretDirection():Int
	return active == null ? -1 : active.caretDirection();
