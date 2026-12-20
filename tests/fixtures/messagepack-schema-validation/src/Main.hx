import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.wire.MessagePackSchema;
import std.wire.WireError;
import std.wire.MessagePackSchema.MessagePackSchemaDefault;
import std.wire.MessagePackSchema.MessagePackSchemaSourceKind;
import std.fs.Files;
import std.process.Environment;

interface SchemaResource {}
interface SchemaRole {}
interface SchemaBase extends SchemaResource {}
interface GenericMarker<T> {}

@:annotation struct Range {
	public var min:Float;
	public var max:Float;
}

@:annotation struct maxLength {
	public var value:Int;
}

@:value @:repr("C") class SchemaNative {
	public var count:Int;
}

struct SchemaLeaf {
	public var zero:Int = 0;
	public var optional:Null<Int> = null;
	public var narrow:UInt8 = 250;
	public var ratio:Float32 = 0.1;
	public var absent:Int;
	@:Range(0.0, 4294967295.0) public var unsigned32:UInt32 = 0;
	public var signed32:Int32 = 123456789;
	public var highBit:UInt32 = 0xFFFFFFFF;
}
struct SchemaRoot implements SchemaBase implements GenericMarker<Int> implements SchemaRole {
	public var leaf:SchemaLeaf;
	public var title:String = "root";
}

enum SchemaRefusal {
	Busy;
}

// Two instantiations of one generic enum: a descriptor tells them apart by their arguments.
struct SchemaAnswers {
	public var count:Result<Int, SchemaRefusal>;
	public var saved:Result<Void, SchemaRefusal>;
}

struct SchemaUnicodeDefault {
	@:maxLength(1) public var title:String = "é";
}

function rejects<T>(result:Result<T, WireError>):Bool
	return result.isErr();

/** The list `value` is; the artifact always has one there. */
function listOf(value:Null<JsonValue>):Array<JsonValue> {
	var items = value == null ? null : value.asList();
	if (items == null)
		throw "the artifact lacks a list where it has one";
	return items;
}

/** The text `value` is, or null when it is none. */
function textOf(value:Null<JsonValue>):Null<String>
	return value == null ? null : value.asText();

/** `value`, an object, with its field `name` set to `replacement`. */
function withField(value:JsonValue, name:String, replacement:JsonValue):JsonValue {
	var object = value.asObject();
	if (object == null)
		throw "the artifact lacks an object where it has one";
	return Object(JsonObject.of([
		for (field in object) field.name == name ? new JsonField(name, replacement) : field
	]));
}

/** `owner` with the node named `name` in its `fields` list replaced by `edit` of it. */
function withNode(owner:JsonValue, name:String, edit:JsonValue->JsonValue):JsonValue
	return withField(owner, "fields", List([
		for (node in listOf(owner.field("fields"))) textOf(node.field("name")) == name ? edit(node) : node
	]));

/** The artifact `json` with the descriptor whose hash is `hash` replaced by `edit` of it. */
function tamper(json:String, hash:String, edit:JsonValue->JsonValue):String {
	var artifact = Json.parse(json).unwrap();
	return Json.print(withField(artifact, "descriptors", List([
		for (descriptor in listOf(artifact.field("descriptors")))
			textOf(descriptor.field("hash")) == hash ? edit(descriptor) : descriptor
	])));
}

/** A field default object as the compiler writes it. */
function defaultValue(type:String, value:JsonValue):JsonValue
	return Object(JsonObject.of([new JsonField("type", Text(type)), new JsonField("value", value)]));

function main():Int {
	var artifactPath = Environment.variable("HAXEON_SCHEMA_VALIDATION_ARTIFACT");
	if (artifactPath == null) throw "HAXEON_SCHEMA_VALIDATION_ARTIFACT must name the generated descriptor artifact";
	var json = Files.readText(artifactPath).unwrap(),
		info:Dynamic = typeInfo<SchemaRoot>(),
		schema = MessagePackSchema.fromJson(json).unwrap();
	schema.requireDescriptor(info.hash, info.type).unwrap();
	var sourceFacts = schema.requireSourceFacts(info.hash, info.type).unwrap();
	if (sourceFacts.sourceKind != MessagePackSchemaSourceKind.Struct || sourceFacts.interfaces.join(",")
		!= "interface:GenericMarker<Int>,interface:SchemaBase<>,interface:SchemaResource<>,interface:SchemaRole<>")
		return 8;
	sourceFacts.interfaces.pop();
	if (schema.requireSourceFacts(info.hash, info.type).unwrap().interfaces.length != 4) return 9;
	var nativeInfo:Dynamic = typeInfo<SchemaNative>();
	schema.requireDescriptor(nativeInfo.hash, nativeInfo.type).unwrap();
	var nativeFacts = schema.requireSourceFacts(nativeInfo.hash, nativeInfo.type).unwrap();
	if (nativeInfo.type != "native-value:SchemaNative<>" || nativeFacts.sourceKind
		!= MessagePackSchemaSourceKind.NativeValue || nativeFacts.interfaces.length != 0) return 15;
	var answersInfo:Dynamic = typeInfo<SchemaAnswers>();
	schema.requireDescriptor(answersInfo.hash, answersInfo.type).unwrap();
	var unicodeInfo:Dynamic = typeInfo<SchemaUnicodeDefault>();
	schema.requireDescriptor(unicodeInfo.hash, unicodeInfo.type).unwrap();
	var unicodeDefault = schema.fieldDefaultValue(unicodeInfo.hash, unicodeInfo.type, ["title"]).unwrap();
	if (unicodeDefault == null || !unicodeDefault.match(TextDefault("é"))) return 17;
	function leafDefault(name:String):Null<MessagePackSchemaDefault>
		return schema.fieldDefaultValue(info.hash, info.type, ["leaf", name]).unwrap();
	var zero = leafDefault("zero"),
		optional = leafDefault("optional"),
		narrow = leafDefault("narrow"),
		ratio = leafDefault("ratio"),
		absent = leafDefault("absent"),
		title = schema.fieldDefaultValue(info.hash, info.type, ["title"]).unwrap();
	if (zero == null || !zero.match(IntDefault(0)) || optional == null || !optional.match(NullDefault)
		|| narrow == null || !narrow.match(IntDefault(250)) || ratio == null
		|| !ratio.match(FloatDefault(0.10000000149011612)) || absent != null || title == null
		|| !title.match(TextDefault("root"))) return 1;
	var unsigned32 = leafDefault("unsigned32"), signed32 = leafDefault("signed32"), highBit = leafDefault("highBit");
	if (unsigned32 == null || !unsigned32.match(IntDefault(0)) || signed32 == null
		|| !signed32.match(IntDefault(123456789)) || highBit == null || !highBit.match(IntDefault(-1))) return 16;
	if (!rejects(MessagePackSchema.fromJson('{"formatVersion":2,"descriptors":[]}'))) return 2;
	if (!rejects(schema.fieldDefaultValue(info.hash, info.type, ["leaf", "missing"]))) return 3;
	if (!rejects(MessagePackSchema.fromJson(json.replace(info.hash, "0".repeat(64))))) return 4;
	if (!rejects(MessagePackSchema.fromJson(tamper(json, info.hash,
		descriptor -> withField(descriptor, "sourceKind", Text("class")))))) return 10;
	if (!rejects(MessagePackSchema.fromJson(tamper(json, info.hash,
		descriptor -> withField(descriptor, "interfaces",
		List([Text("interface:SchemaRole<>"), Text("interface:SchemaResource<>")])))))) return 11;
	var legacyPath = Environment.variable("HAXEON_SCHEMA_LEGACY_ARTIFACT");
	if (legacyPath == null) throw "HAXEON_SCHEMA_LEGACY_ARTIFACT must name the pre-conformance fixture";
	var legacy = MessagePackSchema.fromJson(Files.readText(legacyPath).unwrap()).unwrap(),
		legacyHash = "c53ad0bec33902b10b2cb636be67e3b3c5e32eb198e08ea7fe8e76f88272e9ee",
		legacyType = "class:LegacySchemaProbe<>";
	legacy.requireDescriptor(legacyHash, legacyType).unwrap();
	if (legacy.sourceFacts(legacyHash, legacyType).unwrap() != null) return 12;
	if (!rejects(legacy.requireSourceFacts(legacyHash, legacyType))) return 13;
	var legacyDefault = legacy.fieldDefaultValue(legacyHash, legacyType, ["value"]).unwrap();
	if (legacyDefault == null || !legacyDefault.match(IntDefault(7))) return 14;
	function withLeafDefault(name:String, replacement:JsonValue):String
		return tamper(json, info.hash, descriptor -> withNode(descriptor, "leaf",
			leaf -> withNode(leaf, name, node -> withField(node, "defaultValue", replacement))));
	if (!rejects(MessagePackSchema.fromJson(withLeafDefault("zero", defaultValue("String", Text("wrong")))))) return 5;
	if (!rejects(MessagePackSchema.fromJson(withLeafDefault("narrow", defaultValue("Int", Integer(256)))))) return 6;
	if (!rejects(MessagePackSchema.fromJson(withLeafDefault("ratio",
		defaultValue("Float", Number(3.5 * Math.pow(10, 38))))))) return 7;
	// An unedited round trip through std.json keeps every hash, so the rejections above are the edits' own.
	if (!MessagePackSchema.fromJson(tamper(json, info.hash, descriptor -> descriptor)).isOk()) return 18;
	return 42;
}
