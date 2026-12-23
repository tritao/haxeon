import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

/** What `JsonSchema.of` and `ServiceDispatch.of` refuse, and that a warm build's schemas follow edits, comments included. */
class JsonSchemaMain {
	static function main():Void {
		checkSchemaErrors();
		checkDispatchErrors();
		checkWarmEdits();
		checkCommentsAlone();
		Sys.println("PASS: JSON schemas and service dispatch reject what they cannot describe, and follow warm edits");
	}

	static function checkSchemaErrors():Void {
		expectSchemaError("", "Dynamic", "JsonSchema does not support type");
		expectSchemaError("", "Int -> Int", "JsonSchema does not support type");
		expectSchemaError("", "Map<Bool, Int>", "JsonSchema does not support type");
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

	static function checkDispatchErrors():Void {
		expectServiceError("", "must be a nonempty, non-generic interface with only its own methods");
		expectServiceError("function run<T>(value:Int):Int;", "must be a non-generic instance method");
		expectServiceError("function run(...values:Int):Int;", "cannot take rest parameters");
		expectServiceError("function run():std.async.Future<Int>;", "returns a Future");
		expectServiceError("function run(value:Dynamic):Int;", "JsonSchema does not support type");
		expectServiceError("function run():Dynamic;", "JsonSchema does not support type");
		expectServiceError("function run(value:Int = 1 + 1):Int;", "must be a literal");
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
			object('"size":{"type":"integer","description":"Size."}', '"size"', ',"description":"Old."'),
			"run/One./false");
		// The declaration keeps its place and its text: only the comment before it changes.
		check("a comment of the same length", "/** New. */ typedef Config = { /** Size. */ var size:Int; }", service,
			object('"size":{"type":"integer","description":"Size."}', '"size"', ',"description":"New."'),
			"run/One./false");
		// Every declaration moves, and none changes.
		check("a longer comment", "/** New, and longer. */ typedef Config = { /** Size, in units. */ var size:Int; }",
			"/** Runs it for longer. */ interface Service { /** Once more. */ function run(name:String):Int; }",
			object('"size":{"type":"integer","description":"Size, in units."}', '"size"',
			',"description":"New, and longer."'),
			"run/Once more./false");
		check("a field's comment", "/** New. */ typedef Config = { /** Area. */ var size:Int; }", service,
			object('"size":{"type":"integer","description":"Area."}', '"size"', ',"description":"New."'),
			"run/One./false");
		check("a field", "/** New. */ typedef Config = { var size:Null<Float>; var name:String; }", service,
			object('"size":{"anyOf":[{"type":"number"},{"type":"null"}]},"name":{"type":"string"}', '"name"',
			',"description":"New."'),
			"run/One./false");
		// Two typedefs of one structure: nothing says whose comments are meant.
		check("a second typedef",
			"/** New. */ typedef Config = { var name:String; } /** Other. */ typedef Other = { var name:String; }",
			service, object('"name":{"type":"string"}', '"name"', ""), "run/One./false");
		check("an annotated typedef",
			"/** New. */ @:wire typedef Config = { var name:String; } /** Other. */ typedef Other = { var name:String; }",
			service, object('"name":{"type":"string"}', '"name"', ',"description":"New."'), "run/One./false");
		check("a method's comment", "typedef Config = { var name:String; }",
			"/** Runs it. */ interface Service { /** Two. */ function run(name:String):Int; }",
			object('"name":{"type":"string"}', '"name"', ""), "run/Two./false");
		check("a method's annotations", "typedef Config = { var name:String; }",
			'interface Service { /** Two. */ @:readOnly @:name("a.b") function run(name:String):Int; }',
			object('"name":{"type":"string"}', '"name"', ""), "a.b/Two./true");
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
	return (method.doc + Json.encode(method.inputSchema)).length % 251;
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

	static function service(methods:String, statement:String):String
		return 'import std.rpc.ServiceDispatch; interface Service { $methods }
			function build(service:Service):Void { $statement }
			function main():Int { build(null); return 42; }';

	static function expectServiceError(methods:String, message:String):Void
		expectError(service(methods, "ServiceDispatch.of<Service>(service);"), message);

	static function expectSchemaError(declarations:String, type:String, message:String):Void
		expectError('import std.wire.JsonSchema; $declarations function main():Int { JsonSchema.of<$type>(); return 42; }',
			message);

	static function expectError(source:String, message:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			if (error.diagnostic.message.indexOf(message) < 0)
				throw 'Expected "$message", got "${error.diagnostic.message}" for $source';
			return;
		}
		throw 'Expected diagnostic "$message" for $source';
	}
}
