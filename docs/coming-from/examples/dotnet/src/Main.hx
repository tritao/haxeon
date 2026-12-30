class Guard implements Disposable {
	public function new() {}

	public function dispose():Void
		println("closed");
}

function runScope():Void {
	scoped var guard = Guard();
	defer println("cleanup");
	println("work");
}

struct Cell implements Hashable {
	public final row:Int;
	public final col:Int = 0;
}

function formatLabel(labels:Map<Cell, String>, key:Cell):String {
	final found:Null<String> = labels.get(key);
	return found?.trim() ?? "missing";
}

function main():Void {
	runScope();
	final labels:Map<Cell, String> = [Cell(1, col: 2) => "  ok  "];
	println(formatLabel(labels, Cell(1, 2)));
}
