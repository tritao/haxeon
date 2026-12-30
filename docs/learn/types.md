# Classes, interfaces and structures

Use a `class` for objects with fields, methods, and shared identity. Implement an interface to expose a focused contract:

```haxe
interface Named {
	function name():String;
}

class Book implements Named {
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

	public function new(public final title:String) {}

	public function name():String {
		return title;
	}

	public function checkout():Void {
		loans++;
	}
}
```

Adding `final` or `var` to a constructor parameter declares and initializes that field directly.
Properties support `private(set)` for read-only public access, computed accessors (`get return ...`), and validated
setters that keep a backing field (`get; set(v) { ... }`).

Construct classes, structs, and abstracts by calling the type name without `new` (`Book("Atlas")`, `Map<String, Int>()`).
Follow the constructor with `{ ... }` to assign writable fields or properties in order; `new Book("Atlas")` still works
for Haxe 4 compatibility.

Use an anonymous structure (named with `typedef`) when a shape of fields is enough:

```haxe
typedef Shelf = {label:String, count:Int};
```

Parameterize classes and functions with `<T>`. The compiler infers `T` from arguments when it can, and lets you pass
it explicitly before the argument list when needed:

```haxe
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

function first<T>(items:Array<T>):T {
	return items[0];
}
```

Put all three together:

```haxe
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
	println(first<String>(tags));
}
```

```text title="Output"
Maps (2): Atlas
Atlas (1), width 14.5, Chart, loans 1
reference
```

For numeric generic bounds (`Numeric`, `Signed`, `Integer`, `Floating`), field punning in initializers, and
`escaping` callbacks, see [Language support](../reference/LANGUAGE_SUPPORT.md).

[Example project](examples/types/) · [Language support](../reference/LANGUAGE_SUPPORT.md)
