// Interface methods that return and take a struct, called through an optional interface parameter: a contract with one
// implementor, which a dispatcher can call directly, and one with several, which it looks up by class. A null receiver throws.
// WasmDispatcherRestartMain also builds this from a store, after an edit.
struct Summary {
	public final items:Array<Int>;
	public final count:Int;
	public final minX:Float;
	public final maxX:Float;
}

interface Provider {
	function extract(x:Int):Summary;
	function accept(summary:Summary):Void;
}

class DefaultProvider implements Provider {
	public var seen = 0;

	public function new() {}

	public function extract(x:Int):Summary {
		final items = [x, x + 1, x + 2];
		final found = items.find(item -> item > x);
		return Summary(items, found ?? 0, -0.5, 1.5);
	}

	public function accept(summary:Summary):Void
		seen += summary.count;
}

interface Source {
	function read(x:Int):Summary;
}

class FirstSource implements Source {
	public function new() {}

	public function read(x:Int):Summary
		return Summary([x], 1, 0.25, 1.0);
}

class SecondSource implements Source {
	final scale:Int;

	public function new(scale:Int)
		this.scale = scale;

	public function read(x:Int):Summary {
		final items = [for (index in 0...3) index * scale + x];
		return Summary(items, items.length, 0.5, 2.0);
	}
}

function extract(x:Int, ?provider:Provider):Summary {
	final backend:Provider = provider ?? DefaultProvider();
	return backend.extract(x);
}

function read(x:Int, ?source:Source):Summary {
	final backend:Source = source ?? FirstSource();
	return backend.read(x);
}

function throwsWithout(source:Null<Source>, provider:Null<Provider>, summary:Summary):Bool {
	var thrown = 0;
	try {
		(cast source:Source).read(1);
	} catch (_:Exception)
		thrown++;
	try {
		(cast provider:Provider).accept(summary);
	} catch (_:Exception)
		thrown++;
	return thrown == 2;
}

function main():Int {
	final byDefault = extract(4);
	if (byDefault.items.length != 3 || byDefault.items[2] != 6 || byDefault.count != 5)
		return 1;
	if (byDefault.minX != -0.5 || byDefault.maxX != 1.5)
		return 2;
	final given = DefaultProvider(), provider:Provider = given;
	provider.accept(extract(7, provider));
	if (given.seen != 8)
		return 3;
	final first = read(9), second = read(1, SecondSource(10));
	if (first.items[0] != 9 || first.count != 1 || first.minX != 0.25 || first.maxX != 1.0)
		return 4;
	if (second.items[2] != 21 || second.count != 3 || second.minX != 0.5 || second.maxX != 2.0)
		return 5;
	if (!throwsWithout(null, null, first) || throwsWithout(FirstSource(), provider, first))
		return 6;
	return 42;
}
