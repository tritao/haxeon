import ShowcaseApp.ShowcaseBenchmark;
import ShowcaseApp.ShowcaseConfig;
import ShowcaseApp.ShowcaseRun;
import haxeon.platform.Runtime;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostOptions;
import nativekit.ffi.NativeKitGpu;
import nativekit.ffi.NativeKitTypes.GraphicsApi;
import std.process.Environment;
import std.text.Numbers;
import testing.ExplorerSoak;

/**
 * The showcase on the desktop: the UI Explorer, or the Graphics Lab with `--smoke-test` or `--static-frame`, run by the
 * UI host as any application is. Its own flags choose a test run (`ShowcaseRun`); the runtime's (`--frames`,
 * `--render-thread`) and the host's (`--capture`, `--input-script`, ...) are theirs. The exit status is the run's.
 */
class ShowcaseDesktop {
	static function platformName():String {
		return switch Environment.operatingSystem() {
			case Windows: "WINDOWS";
			case MacOs: "MACOS";
			case Linux: "LINUX";
			case other: '$other'.toUpperCase();
		};
	}

	static function graphicsApiName(api:GraphicsApi):String {
		return switch api {
			case GraphicsApi.D3d11: "D3D11";
			case GraphicsApi.Metal: "METAL";
			case GraphicsApi.OpenglEs: "GLES";
			case GraphicsApi.Vulkan: "VULKAN";
			default: "OPENGL";
		};
	}

	static function main():Int {
		var config = switch configure(Environment.arguments()) {
			case Ok(config): config;
			case Err(message):
				println('nativekit_ui_showcase: $message');
				return 2;
		};
		var options = new UiHostOptions();
		options.title = "Haxeon UI Explorer";
		options.width = config.graphics ? 900 : UiExplorer.INITIAL_WIDTH;
		options.height = config.graphics ? 650 : UiExplorer.INITIAL_HEIGHT;
		options.eventQueueCapacity = 64;
		var app:Null<ShowcaseApp> = null;
		options.onFrameRendered = () -> if (app != null) app.frameRendered();
		options.continuousFrames = () -> app != null && app.needsFrames();
		try {
			UiHost.run(context -> {
				var created = new ShowcaseApp(cast context, config);
				app = created;
				return created;
			}, options);
		} catch (error:Exception) {
			println('nativekit_ui_showcase: ${error.message}');
			if (app != null) app.afterHost();
			return 20;
		}
		var ran = app;
		if (ran == null) return 17;
		ran.afterHost();
		return ran.result;
	}

	/** `argument`'s number after `prefix`, when it is at least `minimum`. */
	static function number(argument:String, prefix:String, minimum:Int):Null<Int>
		return switch Numbers.parseInt(argument.removePrefix(prefix)) {
			case Ok(parsed) if (parsed >= minimum): parsed;
			case _: null;
		};

	/** The run the arguments ask for, or why they do not fit. */
	static function configure(arguments:Array<String>):Result<ShowcaseConfig, String> {
		var run = ShowcaseRun.Interactive;
		var graphics = false, printStats = false, visualCase = -1, visualFrames = 1;
		var soakFrames = 0, soakSeed = 1;
		var soakCensus:Null<String> = null;
		var startOptions:Array<String> = [];
		for (argument in arguments) {
			switch argument {
				case "--smoke-test":
					graphics = true;
					run = Smoke;
				case "--static-frame":
					graphics = true;
					run = StaticFrame;
				case "--ui-smoke-test":
					run = Smoke;
				case "--ui-static-frame":
					run = StaticFrame;
				case "--ui-scroll-measure":
					run = ScrollMeasure(0);
				case "--ui-scroll-measure-large":
					run = ScrollMeasure(260);
				case "--ui-window-chrome-test":
					run = WindowChromeTest;
				case "--stats":
					printStats = true;
				case _ if (argument.startsWith("--ui-visual-case=")):
					var value = number(argument, "--ui-visual-case=", 0);
					if (value == null) return Err('$argument: a case number');
					visualCase = value;
				case _ if (argument.startsWith("--ui-visual-frames=")):
					var value = number(argument, "--ui-visual-frames=", 1);
					if (value == null) return Err('$argument: a frame count');
					visualFrames = value;
				case _ if (argument.startsWith("--ui-soak=")):
					var least = ExplorerSoak.tourFrames() + 10;
					var value = number(argument, "--ui-soak=", least);
					if (value == null) return Err('$argument: at least $least frames');
					soakFrames = value;
				case _ if (argument.startsWith("--ui-soak-seed=")):
					var value = number(argument, "--ui-soak-seed=", 0);
					if (value == null) return Err('$argument: a seed');
					soakSeed = value;
				case _ if (argument.startsWith("--ui-soak-alloc-census=")):
					var path = argument.removePrefix("--ui-soak-alloc-census=");
					if (path.isEmpty()) return Err('$argument: a file');
					soakCensus = path;
				case _ if (argument.startsWith("--page=") || argument.startsWith("--theme=")):
					startOptions.push(argument);
				case _ if (Runtime.ownsArgument(argument) || HostDiagnostics.ownsArgument(argument)):
				case _:
					return Err('unknown argument $argument');
			}
		}
		if (soakFrames > 0)
			run = Soak(soakFrames, soakSeed, soakCensus);
		else if (visualCase >= 0 && run.match(Interactive))
			run = Frames(visualFrames);
		// Smoke and static runs print their counters, as `--stats` asks for.
		var stats = printStats || run.match(Smoke | StaticFrame);
		var label = '${platformName()} · ${graphicsApiName(NativeKitGpu.nkgpu_default_graphics_api())}';
		return Ok(new ShowcaseConfig(graphics, run, visualCase, startOptions, ShowcaseBenchmark.None, label, stats));
	}
}
