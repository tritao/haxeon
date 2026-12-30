// An array of a struct with an inline enum field stores the enum's packet in its lanes; the array has no Dynamic form.
enum Shape {
	Circle(radius:Int);
	Label(text:String);
}

struct Entry {
	public final name:String;
	public final shape:Shape;

	public function new(name:String, shape:Shape) {
		this.name = name;
		this.shape = shape;
	}
}

function size(entry:Entry):Int {
	return switch entry.shape {
		case Circle(radius): radius;
		case Label(text): text.byteLength();
	}
}

function main():Int {
	var entries = [new Entry("b", Label("four")), new Entry("a", Circle(3))];
	entries.push(new Entry("c", Circle(30)));
	entries.sort((first, second) -> first.name < second.name ? -1 : first.name > second.name ? 1 : 0);
	if (entries[0].name != "a" || size(entries[0]) != 3)
		return 1;
	var copy = entries.copy();
	copy[0] = new Entry("z", Label("x"));
	if (size(entries[0]) != 3 || size(copy[0]) != 1)
		return 2;
	var total = 0;
	for (entry in entries)
		total += size(entry);
	return total == 37 ? 42 : 3;
}
