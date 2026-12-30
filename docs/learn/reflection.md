# Runtime inspection with Mirror

Use `std.reflect.Mirror` for read-only inspection of any value at runtime — without dynamic mutation, method calls, or
global type lookup:

```haxe
import std.reflect.Mirror;

class Book {
	public final title:String;
	public final pages:Int;

	public function new(title:String, pages:Int) {
		this.title = title;
		this.pages = pages;
	}
}

enum Status {
	Open;
	Assigned(owner:String);
}
```

Call `Mirror.of(value)` to read `typeName`, `kind` (`Class`, `Enum(caseName)`, `Object`, `Array`, `Primitive`,
`Function`, or `Null`), `fields()` (`{name, value}`), `field(name)`, and `hasField(name)`. Field values come back as
`Null<Any>`, so narrow explicitly with `is`. Because `Any` boxes primitives, narrowing `Int` requires `cast value`:

```haxe
function formatAny(value:Null<Any>):String {
	if (value == null)
		return "null";
	if (value is String) {
		final text:String = value;
		return '"$text"';
	}
	if (value is Int)
		return '$value';
	return Mirror.of(value).typeName;
}

function summarize(value:Null<Any>):String {
	final mirror = Mirror.of(value);
	final header = switch mirror.kind {
		case Class: 'class ${mirror.typeName}';
		case Enum(caseName): 'enum ${mirror.typeName}.$caseName';
		case Object: "object";
		case Array: "array";
		case Primitive: mirror.typeName;
		case Function: "function";
		case Null: "null";
	};
	final entries = [for (entry in mirror.fields()) '${entry.name}=${formatAny(entry.value)}'];
	return entries.length == 0 ? header : '$header { ${entries.join(", ")} }';
}

function main():Void {
	println(summarize(Book("Atlas", 240)));
	println(summarize(Status.Assigned("Ada")));
	println(summarize([10, 20]));
}
```

```text title="Output"
class Book { title="Atlas", pages=240 }
enum Status.Assigned { arg0="Ada" }
array { 0=10, 1=20 }
```

Use `Mirror` for generic debuggers or formatters; prefer compile-time generated codecs ([serialization](serialization.md))
for JSON/TOML I/O and `typeInfo<T>()` for static type metadata.

[Example project](examples/reflection/) · [Language support](../reference/LANGUAGE_SUPPORT.md)
