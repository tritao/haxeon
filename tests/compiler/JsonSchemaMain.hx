import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

/** What `JsonSchema.of`, `ServiceDispatch.of` and `ofAsync` refuse, and that a warm build's schemas follow edits, comments included. */
class JsonSchemaMain {
	static function main():Void {
		checkSchemaErrors();
		checkStringEnumErrors();
		checkConstraintErrors();
		checkDispatchErrors();
		checkAbstractDefaults();
		checkStructDefaults();
		checkWarmEdits();
		checkWarmAnnotations();
		checkCommentsAlone();
		checkPhysicalQuantities();
		println("PASS: JSON schemas and service dispatch reject what they cannot describe, and follow warm edits");
	}

	static function checkSchemaErrors():Void {
		expectSchemaError("", "Dynamic", "JsonSchema does not support type");
		expectSchemaError("", "Int -> Int", "JsonSchema does not support type");
		expectSchemaError("", "Map<Bool, Int>", "JsonSchema does not support type");
		expectSchemaError("", "std.collections.ReadonlyArray<Int -> Int>", "has unsupported underlying type");
		expectSchemaError("", "std.collections.ReadonlyMap<String, Int -> Int>", "has unsupported underlying type");
		expectSchemaError("class Holder { public var call:Int -> Int; public function new() call = x -> x; }", "Holder",
			'record field "Holder.call" has unsupported type');
		expectSchemaError("class Node { public var next:Null<Node>; public function new() next = null; }", "Node",
			"JsonSchema record schema cannot be recursive (class_Node -> nullable_10:class_Node -> class_Node)");
		expectSchemaError("enum Tree { Leaf; Fork(left:Tree, right:Tree); }", "Array<Tree>",
			"JsonSchema enum schema cannot be recursive");
		expectSchemaError('class Twice { @:name("a") public var x:Int = 0; @:name("a") public var y:Int = 0; public function new() {} }',
			"Twice", 'duplicate serialized name "a"');
		expectSchemaError('class Both { @:name("a") @:rename("b") public var x:Int = 0; public function new() {} }',
			"Both", "cannot declare @:rename more than once");
		expectError("import std.wire.JsonSchema; function main():Int { JsonSchema.toJson(); return 42; }",
			"JsonSchema.toJson needs the type it describes: write it, JsonSchema.toJson<T>()");
		expectError("import std.wire.JsonSchema; function main():Int { JsonSchema.of<Int>(1); return 42; }",
			"expects 0 arguments, got 1");
	}

	static function checkStringEnumErrors():Void {
		expectSchemaError("@:wire(string) enum Mode { Idle; Run(speed:Int); }", "Mode",
			'@:wire(string) on enum "Mode" requires all constructors to have no parameters');
		expectSchemaError("@:wire(string) enum Mode { @:id(1) Idle; @:id(2) Run; }", "Mode",
			"its constructors cannot have @:id");
		expectSchemaError('@:wire(string, tag = "kind") enum Mode { Idle; }', "Mode",
			'@:wire on an enum accepts only one of tag = "field" and string');
		expectSchemaError('@:wire(string) @:wire(tag = "kind") enum Mode { Idle; }', "Mode",
			"@:wire(string) cannot be combined with @:wire(tag = ...)");
		expectSchemaError('@:wire(tag = "kind") @:wire(string) enum Mode { Idle; }', "Mode",
			"@:wire(string) cannot be combined with @:wire(tag = ...)");
		expectSchemaError("@:wire(string) @:wire(string) enum Mode { Idle; }", "Mode",
			"@:wire(string) cannot be declared more than once");
		expectSchemaError('@:wire(tag = "a") @:wire(tag = "b") enum Mode { Idle; }', "Mode",
			"@:wire(tag = ...) cannot be declared more than once");
		expectSchemaError("@:wire(text) enum Mode { Idle; }", "Mode", "@:wire on an enum accepts only");
		expectSchemaError('@:wire(string) enum Mode { @:name("a") Idle; @:name("a") Run; }', "Mode",
			'duplicate serialized name "a"');
		expectSchemaError("@:wire(string) enum Mode { Idle; Run(speed:Int); }", "Array<Mode>",
			"requires all constructors to have no parameters");
		expectSchemaError("@:wire(string) enum Mode { @:id(1) Idle; }", "Map<Mode, Int>",
			"its constructors cannot have @:id");
		expectSchemaError("@:wire(string) typedef Config = { var size:Int; }", "Config",
			"@:wire does not accept arguments");
	}

	static function checkConstraintErrors():Void {
		function expectField(field:String, message:String):Void {
			expectSchemaError('struct Config { $field; }', "Config", message);
			expectSchemaError('typedef Config = { $field; }', "Config", message);
			expectSchemaError('class Config { $field; public function new(value) this.value = value; }', "Config",
				message);
		}
		expectField("@:min(1) var value:String", '@:min on "Config.value" requires a numeric type');
		expectField("@:max(1) var value:Null<Array<Int>>", '@:max on "Config.value" requires a numeric type');
		expectField("@:min var value:Int", "@:min requires exactly one numeric literal argument");
		expectField("@:min(1, 2) var value:Int", "@:min requires exactly one numeric literal argument");
		expectField('@:max("1") var value:Int', "@:max requires exactly one numeric literal argument");
		expectField("@:max(1 + 1) var value:Int", "@:max requires exactly one numeric literal argument");
		expectField("@:min(1) @:min(2) var value:Int", '"Config.value" cannot declare @:min more than once');
		expectField("@:min(2) @:max(-1.5) var value:Null<Float>",
			'@:min(2) on "Config.value" is greater than @:max(-1.5)');
		expectField("@:max(1) @:min(9007199254740993) var value:Int64", "is greater than @:max(1)");
		expectField("@:minLength(1) var value:Int", '@:minLength on "Config.value" requires a String type');
		expectField("@:maxLength(1) var value:Array<Int>", '@:maxLength on "Config.value" requires a String type');
		expectField("@:minLength(-1) var value:String",
			"@:minLength requires exactly one non-negative integer literal");
		expectField("@:maxLength(1.5) var value:String",
			"@:maxLength requires exactly one non-negative integer literal");
		expectField("@:minLength(3) @:maxLength(2) var value:String", "@:minLength(3) on");
		expectField('@:pattern("a") var value:Int', '@:pattern on "Config.value" requires a String type');
		expectField("@:pattern(1) var value:String", "@:pattern requires exactly one string literal argument");
		expectField("@:minItems(1) var value:String", '@:minItems on "Config.value" requires an Array type');
		expectField("@:maxItems(-1) var value:Array<Int>",
			"@:maxItems requires exactly one non-negative integer literal");
		expectField("@:minItems(3) @:maxItems(2) var value:Null<Array<Int>>", "@:minItems(3) on");
		expectField("@:minItems(3) @:maxItems(2) var value:Null<std.collections.ReadonlyArray<Int>>",
			"@:minItems(3) on");
		expectField("@:minLength(1) var value:std.collections.ReadonlyArray<Int>",
			'@:minLength on "Config.value" requires a String type');
		expectSchemaError("typedef Low = {@:min(1) var size:Int;}\ntypedef High = {@:min(5) var size:Int;}", "High",
			'Wire typedefs "Low" and "High" have the same structural type');
		expectSchemaError("typedef Plain = {var size:Int;}\ntypedef Low = {@:min(\"x\") var size:Int;}", "Plain",
			"@:min requires exactly one numeric literal argument");
		expectServiceError("function run(@:min(1) value:String):Int;",
			'@:min on "Service.run(value)" requires a numeric type');
		expectServiceError("function run(@:min(5) @:max(4) value:Int = 1):Int;",
			'@:min(5) on "Service.run(value)" is greater than @:max(4)');
		expectServiceError("function run(@:maxLength(4) value:{ var size:Int; }):Int;",
			'@:maxLength on "Service.run(value)" requires a String type');
	}

	static function checkDispatchErrors():Void {
		expectServiceError("", "must be a nonempty, non-generic interface with only its own methods");
		expectServiceError("function run<T>(value:Int):Int;", "must be a non-generic instance method");
		expectServiceError("function run(...values:Int):Int;", "cannot take rest parameters");
		expectServiceError("function run():std.async.Future<Int>;", "returns a Future");
		expectServiceError("function run():Later;",
			"returns a Future, but ServiceDispatch.of answers each call at once; use ServiceDispatch.ofAsync",
			"typedef Later = std.async.Future<Int>;");
		expectError(service("function run():std.async.Future<Dynamic>;", "ServiceDispatch.ofAsync<Service>(service);"),
			"JsonSchema does not support type");
		expectError(service("function run<T>():std.async.Future<Int>;", "ServiceDispatch.ofAsync<Service>(service);"),
			"must be a non-generic instance method");
		expectError(service("function run():Int;", "ServiceDispatch.ofAsync(service);"),
			"ServiceDispatch.ofAsync takes the service interface as a type argument: ofAsync<Service>(implementation)");
		expectError(service("function run():Int;", "ServiceDispatch.ofAsync<Service>();"),
			"ServiceDispatch.ofAsync expects the service's implementation");
		expectServiceError("function run(value:Dynamic):Int;", "JsonSchema does not support type");
		expectServiceError("function run():Dynamic;", "JsonSchema does not support type");
		expectServiceError("function run(value:Int = 1 + 1):Int;", "must be a literal");
		expectServiceError("function run(first:ProgressReporter, second:Null<ProgressReporter>):Int;",
			"takes more than one ProgressReporter");
		expectServiceError('@:name("stop") function run():Int; function stop():Int;', 'have the same name "stop"');
		expectServiceError("@:readOnly @:mutating function run():Int;", "cannot be both @:readOnly and @:mutating");
		expectServiceError("@:readOnly(true) function run():Int;", "@:readOnly does not accept arguments");
		expectError(service("function run():Int;", "ServiceDispatch.of(service);"),
			"ServiceDispatch.of takes the service interface as a type argument");
		expectError(service("function run():Int;", "ServiceDispatch.of<Service>();"),
			"ServiceDispatch.of expects the service's implementation");
		expectError(service("function run():Int;", "ServiceDispatch.of<Array<Int>>([1]);"),
			"ServiceDispatch.of expects a service interface, got Array<Int>");
	}

	/** The default of a service parameter converts to its abstract, and is in the schema unless a `@:from` function makes it. */
	static function checkAbstractDefaults():Void {
		var metres = "abstract Metres(Float) from Float to Float {}";
		function check(declarations:String, parameter:String, schema:String, omitted:String, given:String):Void {
			var compiler = new Compiler("stdlib");
			compiler.update("Main.hx",
				'import std.json.Json; import std.rpc.ServiceDispatch; $declarations
interface Service { function run($parameter):Float; }
class Implementation implements Service { public function new() {} public function run($parameter):Float { final held:Null<Float> = value; return held ?? -1.0; } }
function main():Int {
	final method = ServiceDispatch.of<Service>(new Implementation())[0];
	function call(input:String):String return method.invokeJson(Json.parse(input).unwrap()).unwrap().toString();
	if ((method.inputSchema.field("properties")?.field("value")?.field("default")?.toString() ?? "none") != "$schema") return 1;
	if (call("{}") != "$omitted") return 2;
	return call(\'{"value":4.5}\') == "$given" ? 42 : 3;
}');
			var status = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
			if (status != 42)
				throw 'default "$parameter": expected 42, got $status';
		}
		check(metres, "value:Metres = 2.5", "2.5", "2.5", "4.5");
		check(metres, "value:Null<Metres> = -1.5", "-1.5", "-1.5", "4.5");
		check(metres, "?value:Metres = 1.5", "1.5", "1.5", "4.5");
		check(metres + " typedef Maybe<T> = Null<T>;", "value:Maybe<Metres> = 0.5", "0.5", "0.5", "4.5");
		check("abstract Doubled(Float) to Float { inline function new(value:Float) this = value;
			@:from public static inline function of(value:Float):Doubled return new Doubled(value * 2); }",
			"value:Doubled = 1.25", "none", "2.5", "4.5");
		expectServiceError('function run(value:Metres = "a"):Int;', "expected", metres);
	}

	/**
	 * A struct's field defaults are a class's: the same `default` in the schema, the same value when the field is missing, before
	 * and after an edit of the default alone, and the same error for one the codecs cannot evaluate.
	 */
	static function checkStructDefaults():Void {
		var warm:Map<String, Compiler> = ["struct" => new Compiler("stdlib"), "class" => new Compiler("stdlib")];
		function check(type:String, value:String, schema:String, decoded:String):Void
			for (kind => reused in warm)
				for (compiler in [reused, new Compiler("stdlib")]) {
					compiler.update("Config.hx",
						'enum State { Idle; Ready(count:Int); } $kind Config { public final value:$type = $value; ${kind == "class" ? "public function new() {}" : ""} }');
					compiler.update("Main.hx",
						'import Config; import std.json.Json; import std.wire.JsonSchema;
function main():Int {
	if ((JsonSchema.of<Config>().field("properties")?.field("value")?.field("default")?.toString() ?? "none") != \'$schema\') return 1;
	return Json.encode(Json.decode<Config>("{}").unwrap()) == \'{"value":$decoded}\' ? 42 : 2;
}');
					var status = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
					if (status != 42)
						throw '$kind default "$type = $value": ${compiler == reused ? "warm" : "fresh"} build exited with $status';
				}
		check("Int", "1", "1", "1");
		check("Int", "-2", "-2", "-2");
		check("Float", "2.5", "2.5", "2.5");
		check("Bool", "true", "true", "true");
		check("String", '"a"', '"a"', '"a"');
		check("Null<Int>", "null", "null", "null");
		check("Array<Int>", "[1, 2]", "none", "[1,2]");
		check("Array<Int>", "[3, 4]", "none", "[3,4]");
		check("std.collections.ReadonlyArray<Int>", "[3, 4]", "none", "[3,4]");
		check("Map<String, Int>", '["a" => 1]', "none", '{"a":1}');
		check("std.collections.ReadonlyMap<String, Int>", '["a" => 1]', "none", '{"a":1}');
		check("std.collections.ReadonlyMap<String, Int>", '["a" => 2]', "none", '{"a":2}');
		check("State", "State.Ready(1)", "none", '{"Ready":[1]}');
		check("State", "State.Ready(2)", "none", '{"Ready":[2]}');
		for (value in ["[for (index in 0...3) index]", "[1 + 2]"])
			expectSchemaError('struct Config { public final value:Array<Int> = $value; }', "Config",
				'record field "Config.value" has an unsupported wire default');
	}

	/** Each edit is of a module `Main` does not change with, and a fresh build must agree with the warm one. */
	static function checkWarmEdits():Void {
		var warm = new Compiler("stdlib");
		function check(label:String, config:String, service:String, described:String, documented:String):Void
			for (compiler in [warm, new Compiler("stdlib")]) {
				compiler.update("Config.hx", config);
				compiler.update("Service.hx", service);
				compiler.update("Main.hx",
					'import std.wire.JsonSchema; import std.rpc.ServiceDispatch;
class Implementation implements Service { public function new() {} public function run(name:String):Int return 1; }
function main():Int {
	if (JsonSchema.toJson<Config>() != \'$described\') return 1;
	final method = ServiceDispatch.of<Service>(new Implementation())[0];
	return method.name + "/" + method.doc + "/" + method.readOnly == "$documented" ? 42 : 2;
}');
				var status = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
				if (status != 42)
					throw '$label: ${compiler == warm ? "warm" : "fresh"} build exited with $status';
			}
		function object(properties:String, required:String, description:String):String
			return '{"type":"object","properties":{$properties},"required":[$required],"additionalProperties":false$description}';
		var service = "/** Runs it. */ interface Service { /** One. */ function run(name:String):Int; }";
		check("first build", "/** Old. */ typedef Config = { /** Size. */ var size:Int; }", service,
			object('"size":{"type":"integer","description":"Size."}', '"size"',
			',"title":"Config","description":"Old."'),
			"run/One./false");
		// The declaration keeps its place and its text: only the comment before it changes.
		check("a comment of the same length", "/** New. */ typedef Config = { /** Size. */ var size:Int; }", service,
			object('"size":{"type":"integer","description":"Size."}', '"size"',
			',"title":"Config","description":"New."'),
			"run/One./false");
		// Every declaration moves, and none changes.
		check("a longer comment", "/** New, and longer. */ typedef Config = { /** Size, in units. */ var size:Int; }",
			"/** Runs it for longer. */ interface Service { /** Once more. */ function run(name:String):Int; }",
			object('"size":{"type":"integer","description":"Size, in units."}', '"size"',
			',"title":"Config","description":"New, and longer."'),
			"run/Once more./false");
		check("a field's comment", "/** New. */ typedef Config = { /** Area. */ var size:Int; }", service,
			object('"size":{"type":"integer","description":"Area."}', '"size"',
			',"title":"Config","description":"New."'),
			"run/One./false");
		check("a field", "/** New. */ typedef Config = { var size:Null<Float>; var name:String; }", service,
			object('"size":{"anyOf":[{"type":"number"},{"type":"null"}]},"name":{"type":"string"}', '"name"',
			',"title":"Config","description":"New."'),
			"run/One./false");
		// Two typedefs of one structure: nothing says whose comments are meant.
		check("a second typedef",
			"/** New. */ typedef Config = { var name:String; } /** Other. */ typedef Other = { var name:String; }",
			service, object('"name":{"type":"string"}', '"name"', ""), "run/One./false");
		check("an annotated typedef",
			"/** New. */ @:wire typedef Config = { var name:String; } /** Other. */ typedef Other = { var name:String; }",
			service, object('"name":{"type":"string"}', '"name"', ',"title":"Config","description":"New."'),
			"run/One./false");
		check("a method's comment", "typedef Config = { var name:String; }",
			"/** Runs it. */ interface Service { /** Two. */ function run(name:String):Int; }",
			object('"name":{"type":"string"}', '"name"', ',"title":"Config"'), "run/Two./false");
		check("a method's annotations", "typedef Config = { var name:String; }",
			'interface Service { /** Two. */ @:readOnly @:name("a.b") function run(name:String):Int; }',
			object('"name":{"type":"string"}', '"name"', ',"title":"Config"'), "a.b/Two./true");
	}

	/** Edits of annotations alone, and of what decides whether an error has a schema, with the code that asks left as it is. */
	static function checkWarmAnnotations():Void {
		var warm = new Compiler("stdlib"), previous = "";
		function check(label:String, types:String):Void {
			var texts = [for (compiler in [warm, new Compiler("stdlib")]) {
				compiler.update("Types.hx", types);
				// Exit codes hold little, so each half of a digest is one of two programs' answer.
				[for (part in 0...2) {
					compiler.update("Main.hx",
						'import std.rpc.ServiceDispatch; import std.json.Json; import Types;
function main():Int {
	final method = ServiceDispatch.of<Service>(new Implementation())[0];
	final text = method.inputSchema.toString() + method.outputSchema.toString() + (method.errorSchema?.toString() ?? "none");
	var hash = 7;
	for (code in text.codePoints())
		hash = (hash * 31 + code) % 62003;
	return ${part == 0 ? "hash % 251" : "Math.trunc(hash / 251)"};
}');
					GeneratedProgramRunner.exitCode(compiler.compile("Main"));
				}].join(":");
			}];
			if (texts[0] != texts[1])
				throw '$label: the warm build has ${texts[0]}, a fresh one ${texts[1]}';
			if (texts[0] == previous)
				throw '$label changed nothing';
			previous = texts[0];
		}
		function types(field:String, parameter:String, mode:String, failure:String):String
			return 'struct Config { $field public final size:Int; } $mode enum Mode { Idle; Run; }
class Failure { $failure public function new() {} }
interface Service { function run(config:Null<Config>, $parameter limit:Int):Result<Mode, Failure>; }
class Implementation implements Service { public function new() {} public function run(config:Null<Config>, limit:Int):Result<Mode, Failure> return Ok(Idle); }';
		function defaulted(value:String):String
			return (types("@:min(2)", "", "", "")).replace("limit:Int)", 'limit:Int = $value)');
		check("first build", types("", "", "", ""));
		check("a field's constraint", types("@:min(1)", "", "", ""));
		check("another bound", types("@:min(2)", "", "", ""));
		check("a field's default", types("public final step:Int = 1; @:min(2)", "", "", ""));
		check("another default", types("public final step:Int = 2; @:min(2)", "", "", ""));
		check("a parameter's default", defaulted("5"));
		check("another parameter default", defaulted("6"));
		check("a parameter's constraint", types("@:min(2)", "@:max(9)", "", ""));
		check("another parameter bound", types("@:min(2)", "@:max(8)", "", ""));
		check("an enum as strings", types("@:min(2)", "@:max(8)", "@:wire(string)", ""));
		check("an error with a field", types("@:min(2)", "@:max(8)", "@:wire(string)", "public var code:Int = 1;"));
		check("an error without a codec",
			types("@:min(2)", "@:max(8)", "@:wire(string)", "public var code:Null<Int -> Int> = null;"));
		check("an error with a codec again",
			types("@:min(2)", "@:max(8)", "@:wire(string)", "public var code:Int = 2;"));
	}

	/** Edits of comments alone, of every kind of declaration, with the code that asks for them left as it is. */
	static function checkCommentsAlone():Void {
		var warm = new Compiler("stdlib"), previous = -1;
		for (words in ["a", "bcd", "ef", "", "ghijkl", "mn"]) {
			var statuses = [for (compiler in [warm, new Compiler("stdlib")]) {
				compiler.update("Types.hx",
					'/** Alias $words */ typedef Alias = { /** Field $words */ var size:Int; }
/** Base $words */ class Record { /** First $words */ public var first:Int = 1; /** Second $words */ @:name("b") public var second:Level = High; public function new() {} }
/** Choice $words */ enum Choice { /** Left $words */ Left(value:Int); /** Right $words */ Right; }
/** Level $words */ enum abstract Level(String) { var Low = "low"; var High = "high"; }
/** Service $words */ interface Service { /** Run $words */ function run(alias:Alias, record:Record, choice:Choice):Void; }');
				compiler.update("Main.hx",
					'import std.rpc.ServiceDispatch; import std.json.Json; import Types;
class Implementation implements Service { public function new() {} public function run(alias:Alias, record:Record, choice:Choice):Void {} }
function main():Int {
	final method = ServiceDispatch.of<Service>(new Implementation())[0];
	return (method.doc + Json.encode(method.inputSchema)).byteLength() % 251;
}');
				GeneratedProgramRunner.exitCode(compiler.compile("Main"));
			}];
			if (statuses[0] != statuses[1])
				throw 'comments "$words": the warm build has ${statuses[0]}, a fresh one ${statuses[1]}';
			if (statuses[0] == previous)
				throw 'comments "$words" changed nothing';
			previous = statuses[0];
		}
	}

	/** Physical quantity structs emit `x-dimension`, `x-unit`, `minimum`/`maximum` from `@:Range`, and defaults, including warm edits and `ServiceDispatch`. */
	static function checkPhysicalQuantities():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", 'import std.json.Json;
import std.rpc.ServiceDispatch;
import std.units.*;
import std.wire.JsonSchema;

@:annotation struct Range<T> {
	public final min:T;
	public final max:T;
}

/** Servo motor specification. */
struct ServoMotor {
	/** Shaft diameter. */
	@:Range(min: 6mm, max: 60mm)
	public final shaftDiameter:Length = 14mm;

	@:Range(min: 50W, max: 2kW)
	public final ratedPower:Power = 400W;

	@:Range(min: -180deg, max: 180deg)
	public final travelLimit:Null<Angle> = null;

	public final ratedTorque:Torque;
}

interface MotorService {
	function configure(motor:ServoMotor):Length;
	function jog(distance:Length = 14mm):Length;
}

class MotorImpl implements MotorService {
	public function new() {}
	public function configure(motor:ServoMotor):Length return motor.shaftDiameter;
	public function jog(distance:Length = 14mm):Length return distance;
}

function main():Int {
	final directLength = JsonSchema.of<Length>();
	if (directLength.field("type")?.asText() != "number") return 1;
	if (directLength.field("x-dimension")?.asText() != "length") return 2;
	if (directLength.field("x-unit")?.asText() != "m") return 3;

	final schema = JsonSchema.of<ServoMotor>();
	final props = schema.field("properties");
	final shaft = props?.field("shaftDiameter");
	if (shaft == null) return 4;
	if (shaft.field("type")?.asText() != "number") return 5;
	if (shaft.field("x-dimension")?.asText() != "length") return 6;
	if (shaft.field("x-unit")?.asText() != "m") return 7;
	if (shaft.field("minimum")?.asNumber() != 0.006) return 8;
	if (shaft.field("maximum")?.asNumber() != 0.06) return 9;
	if (shaft.field("default")?.asNumber() != 0.014) return 10;
	if (shaft.field("description")?.asText() != "Shaft diameter.") return 11;

	final power = props?.field("ratedPower");
	if (power?.field("type")?.asText() != "number") return 12;
	if (power?.field("x-dimension")?.asText() != "power") return 13;
	if (power?.field("x-unit")?.asText() != "W") return 14;
	if (power?.field("minimum")?.asNumber() != 50.0) return 15;
	if (power?.field("maximum")?.asNumber() != 2000.0) return 16;
	if (power?.field("default")?.asNumber() != 400.0) return 17;

	final travel = props?.field("travelLimit");
	final travelValue = travel?.field("anyOf")?.at(0);
	if (travelValue?.field("type")?.asText() != "number") return 18;
	if (travelValue?.field("x-dimension")?.asText() != "angle") return 19;
	if (travelValue?.field("x-unit")?.asText() != "rad") return 20;
	final minAngle = travelValue?.field("minimum")?.asNumber() ?? 0.0;
	final maxAngle = travelValue?.field("maximum")?.asNumber() ?? 0.0;
	if (Math.abs(minAngle + Math.PI) > 1e-12 || Math.abs(maxAngle - Math.PI) > 1e-12) return 21;

	final torque = props?.field("ratedTorque");
	if (torque?.field("type")?.asText() != "number") return 22;
	if (torque?.field("x-dimension")?.asText() != "torque") return 23;
	if (torque?.field("x-unit")?.asText() != "Nm") return 24;
	if (schema.field("required")?.toString() != \'["ratedTorque"]\') return 25;

	final methods = ServiceDispatch.of<MotorService>(new MotorImpl());
	final configure = methods[0];
	final jog = methods[1];
	if (configure.outputSchema.field("x-dimension")?.asText() != "length") return 26;
	if (configure.outputSchema.field("x-unit")?.asText() != "m") return 27;
	final okCall = configure.invokeJson(Json.parse(\'{"shaftDiameter":0.014,"ratedPower":400,"ratedTorque":1.27}\').unwrap());
	switch okCall {
		case Ok(v): if (v.asNumber() != 0.014) return 28;
		case Err(_): return 29;
	}
	// @:Range(min: 6mm, max: 60mm) is enforced by ServiceDispatch via JSON Schema minimum/maximum!
	final tooSmall = configure.invokeJson(Json.parse(\'{"shaftDiameter":0.001,"ratedPower":400,"ratedTorque":1.27}\').unwrap());
	switch tooSmall {
		case Ok(_): return 30;
		case Err(_):
	}
	final jogDist = jog.inputSchema.field("properties")?.field("distance");
	if (jogDist?.field("anyOf")?.at(0)?.field("x-dimension")?.asText() != "length") return 31;
	if (jogDist?.field("anyOf")?.at(0)?.field("x-unit")?.asText() != "m") return 35;
	if (jogDist?.field("default")?.asNumber() != 0.014) return 32;
	switch jog.invokeJson(Json.parse("{}").unwrap()) {
		case Ok(v): if (v.asNumber() != 0.014) return 33;
		case Err(_): return 34;
	}
	return 42;
}');
		var status = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (status != 42)
			throw 'checkPhysicalQuantities: expected 42, got $status';

		// Warm edit of @:Range bounds must update the emitted JSON Schema.
		var warm = new Compiler("stdlib");
		for (pair in [
			{min: "6mm", max: "60mm", lo: "0.006", hi: "0.06"},
			{min: "10mm", max: "50mm", lo: "0.01", hi: "0.05"}
		]) {
			warm.update("Types.hx",
				'import std.units.*;
@:annotation struct Range<T> { public final min:T; public final max:T; }
struct Shaft { @:Range(min: ${pair.min}, max: ${pair.max}) public final bore:Length = 14mm; }');
			warm.update("Main.hx",
				'import std.wire.JsonSchema; import Types;
function main():Int {
	final bore = JsonSchema.of<Shaft>().field("properties")?.field("bore");
	if (bore?.field("minimum")?.asNumber() != ${pair.lo}) return 1;
	if (bore?.field("maximum")?.asNumber() != ${pair.hi}) return 2;
	if (bore?.field("x-dimension")?.asText() != "length") return 3;
	if (bore?.field("x-unit")?.asText() != "m") return 4;
	return 42;
}');
			var warmStatus = GeneratedProgramRunner.exitCode(warm.compile("Main"));
			if (warmStatus != 42)
				throw 'checkPhysicalQuantities warm edit (${pair.min}..${pair.max}): expected 42, got $warmStatus';
		}
	}

	static function service(methods:String, statement:String):String
		return 'import std.rpc.ServiceDispatch; interface Service { $methods }
			function build(service:Service):Void { $statement }
			function main():Int { build(null); return 42; }';

	static function expectServiceError(methods:String, message:String, declarations:String = ""):Void
		expectError(service(methods, "ServiceDispatch.of<Service>(service);") + declarations, message);

	static function expectSchemaError(declarations:String, type:String, message:String):Void
		expectError('import std.wire.JsonSchema; $declarations function main():Int { JsonSchema.of<$type>(); return 42; }',
			message);

	static function expectError(source:String, message:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(message))
				throw 'Expected "$message", got "${error.diagnostic.message}" for $source';
			return;
		}
		throw 'Expected diagnostic "$message" for $source';
	}
}
