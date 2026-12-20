struct Cell implements Hashable {
	public var row:Int;
	public var column:Int;

	public function new(row:Int, column:Int) {
		this.row = row;
		this.column = column;
	}
}

function main():Void {
	final original = Cell(2, 5);
	var copy = original;
	copy.column = 6;
	println(original.column);
	println(copy == original);
	final names:Map<Cell, String> = [original => "start"];
	println(names.get(Cell(2, 5)) ?? "missing");
}
