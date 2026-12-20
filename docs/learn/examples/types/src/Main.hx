interface Named {
	function name():String;
}

class Book implements Named {
	final title:String;
	public private(set) var loans:Int = 0;
	public var width:Float = 0 {
		get;
		set(v) {
			width = v < 0 ? 0 : v;
		}
	}
	public var label:String {
		get return '$title ($loans)';
	}

	public function new(title:String) {
		this.title = title;
	}

	public function name():String {
		return title;
	}

	public function checkout():Void {
		loans++;
	}
}

class Box<T> {
	var stored:T;

	public var value:T {
		get return stored;
		set(v) {
			stored = v;
		}
	}

	public function new(initial:T) {
		stored = initial;
	}
}

typedef Shelf = {label:String, count:Int};

function first<T>(items:Array<T>):T {
	return items[0];
}

function main():Void {
	final book = Book("Atlas") {width = 14.5};
	book.checkout();
	final named:Named = book;
	final shelf:Shelf = {label: "Maps", count: 2};
	final tags = ["reference", "travel"];
	final counts = Map<String, Int>();
	counts.set(book.label, book.loans);
	final box = Box("Map");
	box.value = "Chart";
	println('${shelf.label} (${shelf.count}): ${named.name()}');
	println('${book.label}, width ${book.width}, ${box.value}, loans ${counts.get(book.label) ?? 0}');
	println(first(tags));
}
