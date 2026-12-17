import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import std.test.Expect;

/** A counter's state: kept per mount, disposed when the mount ends. */
class CounterState implements Observable implements Disposable {
	public var count:Int;
	public var start:Int;
	@:unobservable public var disposed:Bool = false;

	public function new(start:Int) {
		this.start = start;
		count = start;
	}

	public function dispose():Void
		disposed = true;
}

/** What the counters did, for the checks. */
class CounterLog {
	public static var created = 0;
	public static var updated = 0;
	public static var bodies = 0;
	public static var last:Null<CounterState> = null;
	public static var foreign:CounterState = new CounterState(0);

	public static function reset():Void {
		created = 0;
		updated = 0;
		bodies = 0;
		last = null;
		foreign = new CounterState(0);
	}
}

/** A stateful struct component: its state starts at `start`, and a new `start` resets it. */
struct Counter implements Stateful<CounterState> implements Equatable {
	public final start:Int;

	public function new(start:Int)
		this.start = start;

	public function scopeKey():String
		return "counter";

	public function createState(context:BuildContext):CounterState {
		CounterLog.created++;
		var state = new CounterState(start);
		CounterLog.last = state;
		return state;
	}

	public function updateState(state:CounterState):Void {
		CounterLog.updated++;
		if (state.start != start) {
			state.start = start;
			state.count = start;
		}
	}

	public function body(context:BuildContext, state:CounterState):ViewRoot {
		CounterLog.bodies++;
		var _ = state.count;
		return context.createNode(context.rootId("counter"), LayoutVisualKind.Box);
	}
}

/** Writes an object other than its state from `updateState`, which the write check rejects. */
struct Meddler implements Stateful<CounterState> implements Equatable {
	public final value:Int;

	public function new(value:Int)
		this.value = value;

	public function scopeKey():String
		return "meddler";

	public function createState(context:BuildContext):CounterState
		return new CounterState(value);

	public function updateState(state:CounterState):Void
		CounterLog.foreign.count = value;

	public function body(context:BuildContext, state:CounterState):ViewRoot {
		var _ = CounterLog.foreign.count;
		return context.createNode(context.rootId("meddler"), LayoutVisualKind.Box);
	}
}

private class Empty implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("empty"), LayoutVisualKind.Box);
}

class StatefulMain {
	public static function stateLivesWithTheMount():Void {
		CounterLog.reset();
		// Exact counts: verify mode builds every frame again in fresh scopes, each of which updates the state.
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 100);
		var view:View = new Counter(1);
		function build():View return view;
		ui.submit(new KeyedRoot("a", build), frame);
		if (CounterLog.created != 1 || CounterLog.updated != 0)
			return Expect.fail('the first run creates the state only: created ${CounterLog.created}, updated ${CounterLog.updated}');
		var state = CounterLog.last;
		if (state == null || state.count != 1) return Expect.fail("the state starts from the description");

		// A run caused by the state's own change keeps the scope: no update.
		var bodies = CounterLog.bodies;
		state.count = 2;
		ui.submit(new KeyedRoot("a", build), frame);
		if (CounterLog.bodies == bodies) return Expect.fail("a change to the state reruns the body");
		if (CounterLog.updated != 0) return Expect.fail("a rerun of the same scope does not update the state");

		// An equal description keeps the body; a new one is a new scope of the same mount: same state, updated.
		ui.submit(new KeyedRoot("b", build), frame);
		if (CounterLog.created != 1) return Expect.fail("an equal description keeps the state");
		view = new Counter(5);
		ui.submit(new KeyedRoot("c", build), frame);
		if (CounterLog.created != 1 || CounterLog.updated < 1) return Expect.fail("new inputs update the same state");
		if (CounterLog.last != state
			|| state.count != 5) return Expect.fail('the update reset the count: ${state.count}');

		// Unmounted, the state is disposed; mounted again, it is new.
		view = new Empty();
		ui.submit(new KeyedRoot("d", build), frame);
		if (!state.disposed) return Expect.fail("the state is disposed when the mount ends");
		view = new Counter(1);
		ui.submit(new KeyedRoot("e", build), frame);
		if (CounterLog.created != 2 || CounterLog.last == state) return Expect.fail("a new mount makes a new state");
		ui.dispose();
	}

	public static function updateWritesOnlyItsState():Void {
		CounterLog.reset();
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(100, 100);
		var view:View = new Meddler(1);
		function build():View return view;
		ui.submit(new KeyedRoot("a", build), frame);
		view = new Meddler(2);
		var message = "";
		try {
			ui.submit(new KeyedRoot("b", build), frame);
		} catch (error:Exception) {
			message = error.message;
		}
		if (message.indexOf("Cannot write Observable field") < 0)
			Expect.fail('updateState wrote an object other than its state: "${message}"');
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function stateLivesWithTheMount():Void
	StatefulMain.stateLivesWithTheMount();

@:test function updateWritesOnlyItsState():Void
	StatefulMain.updateWritesOnlyItsState();
#end
