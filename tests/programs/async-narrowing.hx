import std.Exception;
import std.async.Future;
import std.async.Promise;
import std.async.Scheduler.TrampolineScheduler;

class Base {
	public function new() {}
}

class Named extends Base {
	public final tag:Null<String>;
	public var name:String;

	public function new(name:String) {
		super();
		this.name = name;
		tag = name;
	}
}

final scheduler = new TrampolineScheduler();
var checks:Int = 0;
var failed:Int = 0;

/** Counts the check, and keeps the number of the first that fails, which is the program's exit code. */
function expect(actual:String, expected:String):Void {
	checks++;
	if (actual != expected && failed == 0)
		failed = checks;
}

/** `value` once the scheduler runs, so every await below suspends. */
function later(value:Int):Future<Int> {
	final promise = new Promise<Int>();
	scheduler.schedule(() -> promise.complete(value));
	return promise.future;
}

function yes():Future<Bool> {
	final promise = new Promise<Bool>();
	scheduler.schedule(() -> promise.complete(true));
	return promise.future;
}

function make(named:Bool):Base
	return named ? new Named("n") : new Base();

async function guardThenWrites(named:Bool):Future<String> {
	final x = make(named);
	if (!(x is Named))
		return "none";
	var b = 1;
	b = await later(2);
	b++;
	return x.name + b;
}

async function parameter(value:Base):Future<String> {
	if (value is Named) {
		await later(1);
		return value.name;
	}
	return "none";
}

async function loops():Future<String> {
	var x = make(true), n = 0;
	if (x is Named) {
		while (n < 3)
			n += await later(1);
		for (i in 0...2)
			n += i;
		while (n < 8)
			n++;
		if (await yes())
			n = 100;
		return x.name + n;
	}
	return "none";
}

async function condition(named:Bool):Future<String> {
	final x = make(named);
	if (x is Named && await yes() && x.name == "n")
		return x.name;
	return "none";
}

async function conditionValue(named:Bool):Future<String> {
	final x = make(named);
	var ok = x is Named && await yes() && x.name == "n";
	switch (await later(2)) {
		case 2:
			ok = !ok;
		default:
	}
	return "" + ok;
}

async function notNull(value:Null<String>):Future<Int> {
	final text = value;
	if (text == null)
		return -1;
	var sum = await later(3);
	try {
		sum += await later(200);
		if (sum > 100)
			throw new Exception("large");
	} catch (e:Exception)
		sum = text.byteLength();
	return text.byteLength() + sum;
}

async function assigned():Future<String> {
	var x:Null<Named> = null;
	x = new Named("late");
	await later(1);
	if (x.tag != null) {
		await later(1);
		return x.name + x.tag.byteLength();
	}
	return "none";
}

/** Writes of the narrowed local, tested again after each. */
async function rewritten():Future<String> {
	var x = make(true), text = "";
	for (i in 0...3) {
		text += x is Named ? x.name : "-";
		await later(1);
		x = make(i == 1);
	}
	return text;
}

async function run():Future<Bool> {
	expect(await guardThenWrites(true) + await guardThenWrites(false), "n3none");
	expect(await parameter(new Named("p")) + await parameter(new Base()), "pnone");
	expect(await loops(), "n100");
	expect(await condition(true) + await condition(false), "nnone");
	expect(await conditionValue(true) + await conditionValue(false), "falsetrue");
	expect('${await notNull("abc")} ${await notNull(null)}', "6 -1");
	expect(await assigned(), "late4");
	expect(await rewritten(), "n-n");
	final closure = async () -> {
		final y = make(true);
		if (!(y is Named))
			return "none";
		await later(1);
		var k = 0;
		while (k < 2)
			k++;
		return y.name + k;
	};
	expect(await closure(), "n2");
	return true;
}

function main():Int {
	var done = false;
	run().onComplete(_ -> done = true);
	scheduler.drain();
	return !done ? 1 : failed == 0 ? 42 : failed;
}
