import std.document.Document;
import std.expression.Units;
import std.schema.Binding;
import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.HxonDocument;
import std.schema.HxonPath;
import std.schema.HxonSession;
import std.schema.Quantity;
import std.schema.Schema;
import std.test.Expect;

struct Pipe {
	public final header:BlockHeader;
	public final system:String;
	public final uses:Null<Array<String>>;
	public final width:Quantity;
	public final note:Null<String>;
}

struct Network {
	public final header:BlockHeader;
	public final pipe:Array<Pipe>;
}

final NETWORK_SCHEMA =
	'schema "net" {
  block "net" { children = ["pipe"] }
  block "pipe" {
    field "system" {
      type = "String"
      values = ["power", "water", "drainage"]
      default = "power"
      description = "What the pipe carries."
    }
    field "uses" { type = "List<String>" values = ["hot", "cold"] required = false }
    field "width" { type = "quantity:length" default = if (pipe.main.width > 1m) 20mm else 10mm }
    field "note" { type = "String" required = false }
  }
}';

function network(source:String):Result<Binding<Network>, String>
	return Hxon.bindWithImports<Network>(source, Schema.parse(NETWORK_SCHEMA).unwrap(), Units.metricMm(),
		HxonPath.blockPath, path -> Ok('pipe "Shared" { system = "water" }\n'), "plans/net.hxon");

function networkError(source:String):String return switch network(source) {
	case Err(message): message;
	case Ok(_): throw Exception('Expected an error in $source');
}

function schemaError(field:String):String
	return switch Schema.parse('schema "a" { block "a" { field "x" { $field } } }') {
		case Err(message):
			var parts = message.splitOnce("): ");
			parts == null ? message : parts.after;
		case Ok(_): throw Exception('Expected an error in $field');
	}

@:test function allowedValues():Void {
	final rule = Schema.parse(NETWORK_SCHEMA).unwrap().fieldRule("pipe", "system");
	Expect.equal(rule?.values?.join(",") ?? "", "power,water,drainage");
	Expect.equal(rule?.description ?? "", "What the pipe carries.");
	Expect.that(Schema.parse(NETWORK_SCHEMA).unwrap().fieldRule("pipe", "note")?.values == null);
	final bound =
		network('net { pipe "main" { width = 2m } pipe { system = "water" uses = ["hot", "cold"] } }').unwrap();
	Expect.equal(bound.value.pipe.map(pipe -> pipe.system).join(","), "power,water");
	Expect.equal(networkError('net { pipe "main" { width = 1m system = "watr" } }'),
		'plans/net.hxon: Line 1, column 41 (byte 40): Wrong value of pipe.main.system: "watr" is not allowed, expected one of "power", "water", "drainage"');
	Expect.that(networkError('net { pipe "main" { width = 1m uses = ["hot", "warm"] } }')
		.contains('"warm" is not allowed, expected one of "hot", "cold"'));
	// A formula is judged by what it gives, wherever it is written.
	Expect.that(network('net { pipe "main" { width = 1m system = if (true) "water" else "none" } }').isOk());
	Expect.that(networkError('net { defaults pipe { system = "gas" } pipe "main" { width = 1m } }')
		.contains("Line 1, column 32"));
	Expect.that(bound.edit([{field: bound.document.roots[0].children[1].fields[0], value: Text("gas")}]).isErr());
}

@:test function valueContracts():Void {
	Expect.equal(schemaError('type = "Int" values = ["1"]'),
		"Only a String field can list its values, and a.x is Int");
	Expect.equal(schemaError('type = "String" values = []'), "Expected a list of at least one value for a.x");
	Expect.equal(schemaError('type = "String" values = ["a", "a"]'), 'Duplicate value "a" of a.x');
	Expect.equal(schemaError('type = "String" values = ["a"] default = "b"'),
		'Default of a.x: "b" is not allowed, expected "a"');
	Expect.equal(schemaError('type = "String" values = ["a"] default = if (true) "a" else "b"'),
		'Default of a.x: "b" is not allowed, expected "a"');
	Expect.that(schemaError('type = "String" values = "a"').contains("Expected List<String>"));
	Expect.that(Schema.parse('schema "a" { block "a" { field "x" { type = "Null<String>" values = ["a",] default = null } } }')
		.isOk());
}

@:test function provenance():Void {
	final bound =
		network('import "shared.hxon"\nnet {\n  defaults pipe { note = "std" }\n  pipe "main" {\n    width = 2m\n  }\n}')
		.unwrap();
	final main = bound.document.roots[0].children[1], shared = bound.document.roots[0].children[0];
	function origin(block:std.document.Block, name:String):String
		return bound.fieldProvenance(block, name)?.describe() ?? "unset";
	Expect.equal(origin(main, "width"), "set at plans/net.hxon:5:5");
	Expect.equal(origin(main, "note"), "defaults pipe at plans/net.hxon:3:19");
	Expect.equal(origin(main, "system"), "schema default");
	Expect.equal(origin(main, "uses"), "unset");
	Expect.equal(origin(shared, "system"), "set at plans/shared.hxon:1:17");
	Expect.that(bound.fieldProvenance(main, "system")?.range() == null);
	final range = bound.fieldProvenance(main, "width")?.range();
	Expect.that(range != null && range.file == bound.document.files[0] && range.to().column == 15);
	Expect.that(bound.fieldProvenance(main, "note")?.match(Inherited(_, _)) == true);
	final session = new HxonSession<Network>(new HxonDocument(bound));
	final row = session.inspectorRow("pipe.main", "system");
	Expect.equal(row?.values?.join(",") ?? "", "power,water,drainage");
	Expect.that(row?.provenance?.match(SchemaDefault(Text("power"))) == true && row?.isSet == false);
	final contextual = Schema.parse(NETWORK_SCHEMA).unwrap()
		.withDefaults((block, name) -> name == "note" ? Text("host") : null);
	final plain = Document.parse('net { pipe { } }').unwrap().roots[0].children[0];
	Expect.equal(contextual.fieldProvenance(plain, "note")?.describe() ?? "", "host default");
	// A default's untaken branch counts as a reference too.
	Expect.that(bound.restructure([Rename(main, 0, "Trunk")]).isErr());
}

@:test function editorDiagnosis():Void {
	final schema = Schema.parse(NETWORK_SCHEMA).unwrap();
	function problems(source:String):String {
		final doc = Document.parse(source).unwrap();
		return schema.diagnose(doc, Units.metricMm(), HxonPath.blockPath)
			.map(problem -> '${problem.offset}+${problem.length} ${problem.message}').join("|");
	}
	Expect.equal(problems('net { pipe "main" { width = 1m } }'), "");
	Expect.equal(problems('net { pipe "a" { colour = 1 system = "gas" note = 3 } tap { } }'),
		"54+3 Unexpected tap in net.net|17+6 Unknown pipe.a.colour|37+5 Wrong value of pipe.a.system: \"gas\" is not allowed, expected one of \"power\", \"water\", \"drainage\"|50+1 Expected String for pipe.a.note");
	// What only the host knows is not judged, nor what depends on it.
	Expect.equal(problems('net { pipe "main" { width = 3cubits } pipe "b" { width = pipe.main.width * 2 note = tag(1) } pipe "c" { width = other.x } }'),
		"");
	Expect.equal(problems('net { defaults pipe { note = 1 } pipe "main" { width = 1m } pipe "b" { } }'),
		"29+1 Expected String for pipe.main.note");
	final broken = Document.parse('schema "a" { block "a" { size = 1 field "x" { typ = "Int" } } }').unwrap();
	Expect.equal(Schema.diagnoseSchema(broken).map(problem -> problem.message).join("|"),
		"Unknown block_13.size|Unknown field_34.typ|Missing field_34.type");
}
