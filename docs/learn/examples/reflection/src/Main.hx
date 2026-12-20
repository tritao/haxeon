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
