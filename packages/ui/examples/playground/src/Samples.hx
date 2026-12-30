/** One source file in a curated playground sample. */
struct SampleFile {
	public final path:String;
	public final code:String;
}

/** Curated runnable Haxeon examples for the web playground. */
struct PlaygroundSample {
	public final id:String;
	public final title:String;
	public final files:Array<SampleFile>;
}

class Samples {
	public static final ALL:Array<PlaygroundSample> = [
		PlaygroundSample("structs", "Value Structs", [
			SampleFile("Main.hx", [
				"struct Cell implements Hashable {",
				"\tpublic final row:Int;",
				"\tpublic final col:Int = 0;",
				"}",
				"",
				"function main():Void {",
				"\tfinal start = Cell(3, col: 1);",
				"\tfinal moved = start.with(col: 2);",
				"\tfinal labels:Map<Cell, String> = [",
				"\t\tstart => \"origin\",",
				"\t\tCell(3, col: 2) => \"target\"",
				"\t];",
				"\tfinal found = labels.get(moved)?.trim() ?? \"missing\";",
				"\tprintln('start == moved: ${start == moved}');",
				"\tprintln('lookup(3, 2): $found');",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("enums", "Enums & Matching", [
			SampleFile("Main.hx", [
				"enum Shape {",
				"\tpublic final sides:Int;",
				"\tCircle(radius:Float) { sides: 0 };",
				"\tRect(w:Float, h:Float) { sides: 4 };",
				"\tTriangle(base:Float, height:Float) { sides: 3 };",
				"}",
				"",
				"function area(shape:Shape):Float {",
				"\treturn switch shape {",
				"\t\tcase Circle(r): Math.PI * r * r;",
				"\t\tcase Rect(w, h): w * h;",
				"\t\tcase Triangle(b, h): 0.5 * b * h;",
				"\t};",
				"}",
				"",
				"function main():Void {",
				"\tfinal shapes = [Shape.Circle(3.0), Shape.Rect(4.0, 5.0), Shape.Triangle(6.0, 2.5)];",
				"\tfor (shape in shapes) {",
				"\t\tfinal rounded = (area(shape) * 100.0).round() / 100.0;",
				"\t\tprintln('sides=${shape.sides}, area=$rounded');",
				"\t}",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("result", "Null Safety & Result", [
			SampleFile("Main.hx", [
				"import std.text.ParseError;",
				"",
				"enum PortError {",
				"\tBadNumber(cause:ParseError);",
				"\tOutOfRange(value:Int);",
				"}",
				"",
				"function parsePort(text:String):Result<Int, PortError> {",
				"\tfinal n = try Int.parse(text.trim()).mapErr(PortError.BadNumber);",
				"\treturn n < 1 || n > 65535 ? Err(OutOfRange(n)) : Ok(n);",
				"}",
				"",
				"function main():Void {",
				"\tfor (raw in [\"8080\", \"0\", \"abc\", \"443\"]) {",
				"\t\tswitch parsePort(raw) {",
				"\t\t\tcase Ok(port): println('ok: $raw -> $port');",
				"\t\t\tcase Err(OutOfRange(v)): println('range error: $v');",
				"\t\t\tcase Err(BadNumber(_)): println('parse error: \"$raw\"');",
				"\t\t}",
				"\t}",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("collections", "Collections & Iterators", [
			SampleFile("Main.hx", [
				"function main():Void {",
				"\tfinal scores = [12, 45, 7, 30, 18, 52];",
				"\tfinal top = scores",
				"\t\t.iterator()",
				"\t\t.filter(n -> n >= 18)",
				"\t\t.map(n -> n * 2)",
				"\t\t.toArray();",
				"\tfinal total = top.fold(0, (acc, x) -> acc + x);",
				"\tprintln('filtered doubled: $top');",
				"\tprintln('sum: $total');",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("json", "JSON & Parsing", [
			SampleFile("Main.hx", [
				"import std.json.Json;",
				"import std.json.JsonField;",
				"import std.json.JsonObject;",
				"import std.json.JsonValue;",
				"",
				"function main():Void {",
				"\tfinal raw = '{\"service\":\"haxeon\",\"ports\":[8080,8443],\"strict\":true}';",
				"\tswitch Json.parse(raw) {",
				"\t\tcase Ok(doc):",
				"\t\t\tfinal name = doc.field(\"service\")?.asText() ?? \"unknown\";",
				"\t\t\tfinal strict = doc.field(\"strict\")?.asBool() ?? false;",
				"\t\t\tfinal ports = doc.field(\"ports\")?.asList() ?? [];",
				"\t\t\tprintln('service=$name strict=$strict count=${ports.length}');",
				"\t\t\tfinal summary = Object(JsonObject.of([",
				"\t\t\t\tJsonField(\"ok\", Bool(true)),",
				"\t\t\t\tJsonField(\"service\", Text(name)),",
				"\t\t\t\tJsonField(\"portCount\", Integer(ports.length))",
				"\t\t\t]));",
				"\t\t\tprintln(Json.print(summary));",
				"\t\tcase Err(e):",
				"\t\t\tprintln('invalid json: $e');",
				"\t}",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("cleanup", "Scoped Cleanup & Defer", [
			SampleFile("Main.hx", [
				"class TraceScope implements Disposable {",
				"\tfinal label:String;",
				"",
				"\tpublic function new(label:String) {",
				"\t\tthis.label = label;",
				"\t\tprintln('enter $label');",
				"\t}",
				"",
				"\tpublic function dispose():Void {",
				"\t\tprintln('dispose $label');",
				"\t}",
				"}",
				"",
				"function runStep(fail:Bool):Result<String, String> {",
				"\tscoped var outer = TraceScope(\"outer\");",
				"\tdefer println(\"defer: flush buffers\");",
				"\t{",
				"\t\tscoped var inner = TraceScope(\"inner\");",
				"\t\tif (fail)",
				"\t\t\treturn Err(\"aborted mid-step\");",
				"\t}",
				"\treturn Ok(\"completed\");",
				"}",
				"",
				"function main():Void {",
				"\tprintln('result: ${runStep(true)}');",
				"}"
			].join("\n") + "\n")
		]),
		PlaygroundSample("multifile", "Multi-File Modules", [
			SampleFile("Main.hx", [
				"import Geometry;",
				"import Geometry.Vec2;",
				"",
				"function main():Void {",
				"\tfinal a = Vec2(3.0, 4.0);",
				"\tfinal b = Vec2(1.0, -2.0);",
				"\tfinal sum = Geometry.add(a, b);",
				"\tprintln('a=$a len=${Geometry.length(a)}');",
				"\tprintln('a + b = $sum');",
				"\tprintln('dot(a, b) = ${Geometry.dot(a, b)}');",
				"}"
			].join("\n") + "\n"),
			SampleFile("Geometry.hx", [
				"struct Vec2 implements Equatable {",
				"\tpublic final x:Float;",
				"\tpublic final y:Float;",
				"",
				"\tpublic function toString():String",
				"\t\treturn '($x, $y)';",
				"}",
				"",
				"function add(a:Vec2, b:Vec2):Vec2",
				"\treturn Vec2(a.x + b.x, a.y + b.y);",
				"",
				"function dot(a:Vec2, b:Vec2):Float",
				"\treturn a.x * b.x + a.y * b.y;",
				"",
				"function length(v:Vec2):Float",
				"\treturn (v.x * v.x + v.y * v.y).sqrt();"
			].join("\n") + "\n")
		])
	];

	public static function byId(id:String):PlaygroundSample {
		for (sample in ALL)
			if (sample.id == id)
				return sample;
		return ALL[0];
	}
}
