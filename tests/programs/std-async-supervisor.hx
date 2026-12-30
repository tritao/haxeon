import std.Exception;
import std.async.Future;
import std.async.Promise;
import std.async.Supervisor;

final log:Array<String> = [];

async function helper(gate:Future<Void>, name:String):Future<Void> {
	defer log.push('left $name');
	await gate;
	throw new Exception(name);
}

async function outer(gate:Future<Void>, name:String):Future<Int> {
	await helper(gate, name);
	return 1;
}

function atOnce():Future<Int>
	throw new Exception("at once");

function watch<T>(name:String, work:() -> Future<T>):Future<T> {
	final future = Supervisor.run(work, error -> log.push('$name failed: ${error.message}'));
	future.onComplete(outcome -> log.push(switch outcome {
		case Success(_): '$name succeeded';
		case Failed(error): '$name rejected: ${error.message}';
		case Cancelled: '$name cancelled';
		case Stopped: '$name stopped';
	}));
	return future;
}

/** Whether `log` held `expected`; empties it. */
function logged(expected:Array<String>):Bool {
	final same = log.join("|") == expected.join("|");
	#if !wasmgc
	// On Wasm GC printing takes linear memory, which nothing else here does.
	if (!same)
		println('expected ${expected.join("|")}, got ${log.join("|")}');
	#end
	log.truncate(0);
	return same;
}

function main():Int {
	// Work that does not fail is as it is without a supervisor.
	watch("value", () -> Future.resolved(1));
	watch("stopped", () -> Future.stopped<Int>());
	if (!logged(["value succeeded", "stopped stopped"]))
		return 1;

	// Thrown at once, and by a function awaited by the work, after both waited.
	final first = new Promise<Void>(), second = new Promise<Void>();
	watch("now", atOnce);
	watch("a", () -> outer(first.future, "x"));
	watch("b", () -> outer(second.future, "y"));
	if (!logged(["now failed: at once", "now cancelled"]))
		return 2;
	// Each failure goes to its own supervisor, and none to who settles what was awaited.
	second.complete();
	if (!logged(["left y", "b failed: y", "b cancelled"]))
		return 3;
	first.complete();
	if (!logged(["left x", "a failed: x", "a cancelled"]))
		return 4;

	// Work that settles what another waits for does not take that one's failure.
	final shared = new Promise<Void>(), start = new Promise<Void>();
	watch("waits", () -> outer(shared.future, "z"));
	watch("settles", async () -> {
		await start.future;
		shared.complete();
		return 2;
	});
	start.complete();
	if (!logged(["left z", "waits failed: z", "waits cancelled", "settles succeeded"]))
		return 5;

	// Cancelling reaches the work, whose cleanup runs.
	final never = new Promise<Void>();
	never.setControls(() -> never.cancel());
	if (!watch("c", () -> outer(never.future, "w")).cancel() || !logged(["left w", "c cancelled"]))
		return 6;

	// Without a supervisor, the exception goes to who settles.
	final bare = new Promise<Void>();
	outer(bare.future, "bare");
	var thrown = "";
	try bare.complete() catch (error:Exception) thrown = error.message;
	return thrown == "bare" && logged(["left bare"]) ? 42 : 7;
}
