import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.AsyncOwner;
import haxeon.ui.core.AsyncResource;
import haxeon.ui.core.AsyncState;
import haxeon.ui.core.AsyncTask;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.reactive.Derived;
import std.reactive.Effect;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;
import std.test.Expect;
import std.thread.CancellationToken;

private class AsyncModel implements Observable {
	public var label:String = "initial";
	public var runs:Int = 0;

	public function new() {}
}

function cancellablePromise<T>():Promise<T> {
	final promise = new Promise<T>();
	promise.setControls(() -> promise.cancel());
	return promise;
}

async function loadStep(tag:String, pending:Future<String>, log:Array<String>):Future<String> {
	defer log.push('defer:$tag');
	final payload = await pending;
	log.push('done:$tag');
	return '$tag:$payload';
}

async function writeStep(tag:String, pending:Future<String>, out:Signal<String>,
		log:Array<String>):Future<Void> {
	defer log.push('defer:$tag');
	final payload = await pending;
	out.value = '$tag:$payload';
}

async function fastCompute(input:Int):Future<Int> {
	final doubled = await Future.resolved(input * 2);
	return doubled + 1;
}

private class LoaderState implements Disposable {
	public final owner:AsyncOwner = new AsyncOwner();
	public final query:Signal<String>;
	public final resource:AsyncResource<String>;

	public function new(initialQuery:String,
			@:escaping fetch:(String, CancellationToken) -> Future<String>) {
		query = new Signal(initialQuery);
		resource = owner.resource(token -> fetch(query.value, token));
	}

	public function dispose():Void
		owner.dispose();
}

private class LoaderLog {
	public static var lastState:Null<LoaderState> = null;
	public static var rendered:Array<String> = [];

	public static function reset():Void {
		lastState = null;
		rendered = [];
	}
}

private struct LoaderComponent implements Stateful<LoaderState> implements Equatable {
	public static final Kind = new StyleType("async-loader");

	public final initialQuery:String;
	final fetch:(String, CancellationToken) -> Future<String>;

	public function new(initialQuery:String,
			@:escaping fetch:(String, CancellationToken) -> Future<String>) {
		this.initialQuery = initialQuery;
		this.fetch = fetch;
	}

	public function kind():StyleType
		return Kind;

	public function equals(other:LoaderComponent):Bool
		return initialQuery == other.initialQuery && fetch == other.fetch;

	public function createState(context:BuildContext):LoaderState {
		final state = new LoaderState(initialQuery, fetch);
		LoaderLog.lastState = state;
		return state;
	}

	public function body(context:BuildContext, state:LoaderState):ViewRoot {
		final label = switch state.resource.state.value {
			case Idle: "idle";
			case Loading: "loading";
			case Ready(v): 'ready:$v';
			case Failed(error): 'failed:${error.message}';
			case Cancelled: "cancelled";
			case Stopped: "stopped";
		};
		LoaderLog.rendered.push(label);
		return context.createNode(context.rootId("loader"), LayoutVisualKind.Box);
	}
}

private class EmptyAsyncView implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("empty"), LayoutVisualKind.Box);
}

@:test function ownerSpawnUpdatesSignalAndObservable():Void {
	final owner = new AsyncOwner();
	defer owner.dispose();
	final signal = new Signal("pending");
	final model = new AsyncModel();
	final log:Array<String> = [];
	final gate = cancellablePromise<String>();

	final future = owner.spawn(_ -> loadStep("job", gate.future, log), outcome -> switch outcome {
		case Success(v):
			signal.value = v;
			model.label = v;
			model.runs++;
		case Failed(_) | Cancelled | Stopped:
			signal.value = "aborted";
	});

	Expect.equal(owner.activeCount(), 1);
	Expect.that(!future.isComplete(), "future should still be pending");
	Expect.equal(signal.value, "pending");

	gate.complete("ok");

	Expect.equal(owner.activeCount(), 0);
	Expect.that(future.isComplete(), "future should be settled");
	Expect.equal(signal.value, "job:ok");
	Expect.equal(model.label, "job:ok");
	Expect.equal(model.runs, 1);
	Expect.equal(log.join(","), "done:job,defer:job");
}

@:test function ownerDisposeCancelsInFlightAndRunsDefer():Void {
	final owner = new AsyncOwner();
	final signal = new Signal("initial");
	final log:Array<String> = [];
	final gate = cancellablePromise<String>();
	var observedOutcome:Null<Outcome<String>> = null;

	final future = owner.spawn(_ -> loadStep("disposed", gate.future, log), outcome -> {
		observedOutcome = outcome;
		signal.value = "should-not-write";
	});

	Expect.equal(owner.activeCount(), 1);
	Expect.that(!owner.token().isCancelled(), "token should not be cancelled before dispose");

	owner.dispose();

	Expect.that(owner.disposed, "owner should be disposed");
	Expect.that(owner.token().isCancelled(), "token should be cancelled after dispose");
	Expect.equal(owner.activeCount(), 0);
	Expect.that(future.outcome != null && future.outcome.match(Cancelled), "future should settle as Cancelled");
	Expect.equal(log.join(","), "defer:disposed");
	Expect.that(observedOutcome == null, "onComplete must not run after dispose");
	Expect.equal(signal.value, "initial");

	// Spawning on a disposed owner returns Cancelled immediately without running work.
	var ranAfterDispose = false;
	final late = owner.spawn(_ -> {
		ranAfterDispose = true;
		return Future.resolved("nope");
	});
	Expect.that(!ranAfterDispose, "work must not run on a disposed owner");
	Expect.that(late.outcome != null && late.outcome.match(Cancelled), "late spawn should be Cancelled");
}

@:test function resourceCancelsPreviousOnSignalChangeAndIgnoresStale():Void {
	final owner = new AsyncOwner();
	defer owner.dispose();
	final query = new Signal("first");
	final log:Array<String> = [];
	final promises:Array<Promise<String>> = [];
	final futures:Array<Future<String>> = [];

	final resource = owner.resource(token -> {
		final q = query.value;
		final promise = cancellablePromise<String>();
		promises.push(promise);
		final future = loadStep(q, promise.future, log);
		futures.push(future);
		return future;
	});
	final summary = new Derived(() -> switch resource.state.value {
		case Idle: "idle";
		case Loading: "loading";
		case Ready(v): 'ready:$v';
		case Failed(error): 'failed:${error.message}';
		case Cancelled: "cancelled";
		case Stopped: "stopped";
	});
	defer summary.dispose();

	Expect.that(resource.loading, "resource should start loading");
	Expect.equal(summary.value, "loading");
	Expect.equal(promises.length, 1);

	// Change the tracked Signal before the first async task finishes.
	query.value = "second";
	ReactiveRuntime.flushEffects();

	Expect.equal(promises.length, 2);
	Expect.that(futures[0].outcome != null && futures[0].outcome.match(Cancelled),
		"first future should settle as Cancelled");
	Expect.equal(log.join(","), "defer:first");
	Expect.that(resource.loading, "resource should be loading the second request");

	// Even if a stale promise tries to complete, it cannot overwrite state.
	promises[0].complete("stale");
	Expect.that(resource.loading, "stale completion must not clear loading");
	Expect.that(resource.value == null, "stale completion must not set value");

	// Completing the latest promise updates the resource and derived value.
	promises[1].complete("fresh");
	Expect.that(!resource.loading, "resource should finish loading");
	Expect.equal(resource.value ?? "", "second:fresh");
	Expect.equal(summary.value, "ready:second:fresh");
	Expect.equal(log.join(","), "defer:first,done:second,defer:second");
}

@:test function uncooperativeStaleFutureResultIsNotApplied():Void {
	final task = new AsyncTask<String>();
	defer task.dispose();

	// Uncooperative promises: no setControls(), so cancel() cannot settle them.
	final first = new Promise<String>();
	final second = new Promise<String>();
	var firstToken:Null<CancellationToken> = null;

	task.start(token -> {
		firstToken = token;
		return first.future;
	});
	Expect.that(task.loading, "task should be loading first run");

	// Start a second run while the first is still pending.
	task.start(_ -> second.future);
	Expect.that(firstToken != null && firstToken.isCancelled(), "first token should be cancelled");
	Expect.that(task.loading, "task should be loading second run");

	// Stale first promise settles later — must NOT overwrite task.state.
	first.complete("stale");
	Expect.that(task.loading, "stale uncooperative promise must be ignored");
	Expect.that(task.value == null, "stale value must not be applied");

	second.complete("latest");
	Expect.equal(task.value ?? "", "latest");

	// Reset and cancel transitions.
	final third = new Promise<String>();
	task.start(_ -> third.future);
	Expect.that(task.loading, "task should be loading third run");
	task.cancel();
	Expect.that(task.state.value.match(Cancelled), "cancel should transition state to Cancelled");
	third.complete("ignored-after-cancel");
	Expect.that(task.state.value.match(Cancelled), "completion after cancel must be ignored");
	task.reset();
	Expect.that(task.state.value.match(Idle), "reset should transition state to Idle");
}

@:test function synchronousFastPathCompletesInlineWithoutLoadingPulse():Void {
	final owner = new AsyncOwner();
	defer owner.dispose();
	final input = new Signal(10);
	final seenStates:Array<String> = [];

	final resource = owner.resource(_ -> fastCompute(input.value));
	final observer = new Effect(() -> {
		seenStates.push(switch resource.state.value {
			case Idle: "idle";
			case Loading: "loading";
			case Ready(v): 'ready:$v';
			case Failed(error): 'failed:${error.message}';
			case Cancelled: "cancelled";
			case Stopped: "stopped";
		});
	});
	defer observer.dispose();

	// Already-resolved Future settled synchronously without ever pulsing Loading.
	Expect.that(!resource.loading, "sync fast path should not be loading");
	Expect.equal(resource.value ?? -1, 21);
	Expect.equal(seenStates.join(","), "ready:21");

	input.value = 20;
	ReactiveRuntime.flushEffects();
	Expect.equal(resource.value ?? -1, 41);
	Expect.equal(seenStates.join(","), "ready:21,ready:41");

	// AsyncOwner.spawn also handles already-resolved futures inline with activeCount == 0.
	var spawnResult = -1;
	owner.spawn(_ -> Future.resolved(99), outcome -> switch outcome {
		case Success(v): spawnResult = v;
		case Failed(_) | Cancelled | Stopped: spawnResult = -2;
	});
	Expect.equal(owner.activeCount(), 0);
	Expect.equal(spawnResult, 99);
}

@:test function effectAllowsDirectSignalWritesOnSyncFastPathAndCancels():Void {
	final owner = new AsyncOwner();
	defer owner.dispose();
	final query = new Signal("sync");
	final output = new Signal("none");
	final log:Array<String> = [];
	var pendingGate:Null<Promise<String>> = null;

	owner.effect(() -> query.value, (q, _) -> {
		if (q == "sync")
			return writeStep(q, Future.resolved("fast"), output, log);
		final gate = cancellablePromise<String>();
		pendingGate = gate;
		return writeStep(q, gate.future, output, log);
	});

	// Sync fast path wrote directly to `output` Signal without tripping tracking.
	Expect.equal(output.value, "sync:fast");
	Expect.equal(log.join(","), "defer:sync");

	// Switching to an async run suspends until resolved or cancelled on dispose.
	query.value = "async";
	ReactiveRuntime.flushEffects();
	Expect.equal(output.value, "sync:fast");

	owner.dispose();
	Expect.equal(log.join(","), "defer:sync,defer:async");
	pendingGate?.complete("late");
	Expect.equal(output.value, "sync:fast");
}

#if !wasm
@:test function statefulComponentUnmountCancelsInFlightAsyncWork():Void {
	LoaderLog.reset();
	final ui = new UiContext(LayoutSession.create());
	defer ui.dispose();
	final frame = new LayoutFrame(100, 100);
	final log:Array<String> = [];
	final promises:Array<Promise<String>> = [];
	final futures:Array<Future<String>> = [];

	function fetch(q:String, _token:CancellationToken):Future<String> {
		final promise = cancellablePromise<String>();
		promises.push(promise);
		final future = loadStep(q, promise.future, log);
		futures.push(future);
		return future;
	}

	var mounted = true;
	function build():View
		return mounted ? new LoaderComponent("v1", fetch) : new EmptyAsyncView();

	ui.submit(new KeyedRoot("1", build), frame);
	Expect.equal(LoaderLog.rendered.join(","), "loading");
	Expect.equal(promises.length, 1);

	// Settling the async workflow updates the reactive Signal and re-renders the component.
	promises[0].complete("payload1");
	ui.submit(new KeyedRoot("1", build), frame);
	Expect.equal(LoaderLog.rendered.join(","), "loading,ready:v1:payload1");

	// Changing the component's Signal launches a second async task.
	final state = LoaderLog.lastState;
	Expect.that(state != null, "state should be mounted");
	if (state != null) state.query.value = "v2";
	ui.submit(new KeyedRoot("1", build), frame);
	Expect.equal(promises.length, 2);
	Expect.equal(LoaderLog.rendered.join(","), "loading,ready:v1:payload1,loading");

	// Unmounting the Stateful component disposes LoaderState -> AsyncOwner.dispose() -> cancels v2!
	mounted = false;
	ui.submit(new KeyedRoot("2", build), frame);
	Expect.that(state != null && state.owner.disposed, "unmount should dispose AsyncOwner");
	Expect.that(futures[1].outcome != null && futures[1].outcome.match(Cancelled),
		"unmount should cancel in-flight async workflow");
	Expect.equal(log.join(","), "done:v1,defer:v1,defer:v2");
}
#end
