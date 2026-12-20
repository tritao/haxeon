import haxeon.platform.app.AppLaunch;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;

var app:Null<App> = null;

function options():UiHostOptions {
	var options = new UiHostOptions();
	options.title = "Task List";
	options.width = 720;
	options.height = 480;
	return options;
}

function create(host:UiHostContext):App {
	var created = new App(host);
	app = created;
	return created;
}

/** `haxeon run`: open the window and run until it closes. */
function main():Void
	UiHost.run(create, options());

// `haxeon run --watch` sees these, keeps one process and calls them instead of `main`, so edits apply to the running app.

var launch:Null<AppLaunch>;

function start(arguments:String):Void
	launch = UiHost.open(create, options());

function tick():Int
	return launch != null && launch.tick() ? 1 : 0;

function close():Int {
	if (launch != null) launch.dispose();
	launch = null;
	return 0;
}

function saveState():String
	return "";

function restoreState(state:String):Void {}

function liveRelease():Void
	if (app != null)
		app.release();

function liveRebuild():Void
	if (app != null)
		app.rebuild();
