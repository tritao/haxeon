import haxeon.ui.host.UiHostRuntime.UiHostLifecycle;

// The host's lifecycle is a value: its cases compare with ==, switch and sit in collections, with no number behind them.
function main():Int {
	var states = [
		UiHostLifecycle.Starting, UiHostLifecycle.LoadingResources, UiHostLifecycle.Running, UiHostLifecycle.Stopping,
		UiHostLifecycle.Stopped, UiHostLifecycle.Failed
	];
	for (i in 0...states.length) {
		for (j in 0...states.length) {
			if ((states[i] == states[j]) != (i == j))
				return 1;
		}
	}
	var active = [for (state in states) switch state {
		case Starting | LoadingResources | Running: true;
		case Stopping | Stopped | Failed: false;
	}];
	if (active.join(",") != "true,true,true,false,false,false")
		return 2;
	if (states.indexOf(UiHostLifecycle.Stopping) != 3)
		return 3;
	return 42;
}
