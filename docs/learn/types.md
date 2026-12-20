# Classes, interfaces and structures

Use a class when you want an object with fields and methods. Declare `implements Named` to let callers use a
`Book` through the `Named` interface.

Construct classes, structs and abstracts by calling the type name directly — `new` is optional: `Book("Atlas")`,
`Map<String, Int>()`, or with an object initializer, `Book("Atlas") {width = 14.5}` (or `LayoutStyle { ... }` for a
zero-argument initializer). Haxe's `new` form (`new Book("Atlas")`) still works where you need Haxe 4 compatibility.

Properties use modern accessor blocks or visibility modifiers rather than separate `get_`/`set_` methods:
- `public private(set) var loans:Int = 0;` lets callers read `loans` while restricting writes to the class.
- `public var label:String { get return '$title ($loans)'; }` defines a computed read-only property.
- `public var value:T { get return stored; set(v) { stored = v; } }` defines a computed read-write property.
- `public var width:Float = 0 { get; set(v) { width = v < 0 ? 0 : v; } }` keeps a backing field with default reads and a
  validated setter.

Use an anonymous structure when the field names and types describe the data. `Shelf` gives that shape a name
with `typedef`. The generic function `first<T>` works with an array of any element type and returns that type.
Here the compiler infers `T` as `String` from the array. Where nothing gives a type parameter, the call names it before
its arguments: `first<String>(tags)`, or `MessagePack.decode<User>(bytes)`, whose `T` appears only in its result.

```haxe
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
```

```text title="Output"
Maps (2): Atlas
Atlas (1), width 14.5, Chart, loans 1
reference
```

[Example project](examples/types/)

[Language support](../reference/LANGUAGE_SUPPORT.md)
