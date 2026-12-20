# Runtime inspection with Mirror

`std.reflect.Mirror` provides read-only runtime inspection of any value without exposing dynamic mutation, method
invocation, or global type lookup.

Call `Mirror.of(value)` to inspect a value. The returned `Mirror` exposes:
- `typeName:String` — the runtime type name (such as `"Int"`, `"String"`, `"Array"`, `"Object"`, or a class or enum path)
- `kind:MirrorKind` — `Class`, `Enum(caseName)`, `Array`, `Object` (structs and anonymous records), `Function`,
  `Primitive`, or `Null`
- `fields():Array<MirrorField>` — each `MirrorField` carries `name:String` and `value:Null<Any>` (stored fields for
  classes, structs, and records; `"arg0"`, `"arg1"`, ... for enum payloads; `"0"`, `"1"`, ... for arrays)
- `field(name:String):Null<Any>` and `hasField(name:String):Bool` — look up a single field by name

Field values come back as `Null<Any>`, so callers narrow explicitly with `is` or `cast` rather than untyped `Dynamic`.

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

function formatAny(value:Null<Any>):String {
	if (value == null)
		return "null";
	if (value is String) {
		final text:String = value;
		return '"$text"';
	}
	if (value is Int) {
		final number:Int = cast value;
		return '$number';
	}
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

[Example project](examples/reflection/)

[Language support](../reference/LANGUAGE_SUPPORT.md)
