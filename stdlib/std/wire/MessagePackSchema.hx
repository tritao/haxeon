package std.wire;

import std.bytes.Bytes;
import std.crypto.Sha256;
import std.json.Json;
import std.json.JsonValue;
import std.regex.Regex;
import std.text.StringBuilder;
import std.text.TextCursor;

/** A field's source-declared default in a validated descriptor, as its constant's declared type says. */
enum MessagePackSchemaDefault {
	/** An integer constant, for `Int` and the narrow integer types. */
	IntDefault(value:Int);

	/** A floating-point constant, for `Float` and `Float32`. */
	FloatDefault(value:Float);

	/** A string constant. */
	TextDefault(value:String);

	/** A boolean constant. */
	BoolDefault(value:Bool);

	/** An explicit `null`, for a nullable field. */
	NullDefault;
}

/** What a described type is declared as: its code is the descriptor's `sourceKind`. */
enum MessagePackSchemaSourceKind:String {
	/** A `struct`. */
	Struct = "struct";

	/** A class. */
	Class = "class";

	/** A native value type, laid out as native code declares it. */
	NativeValue = "native-value";
}

/** Source declaration facts whose absence on legacy artifacts means unknown. */
typedef MessagePackSchemaSourceFacts = {
	final sourceKind:MessagePackSchemaSourceKind;
	final interfaces:Array<String>;
}

/**
	Validated view of a compiler-emitted `.descriptors.json` artifact.

	Descriptors are checked, including their content hashes, before consumers
	use their field names, semantic type identities, or source defaults.
 */
class MessagePackSchema {
	/** The version of the descriptor artifact this reads and the compiler writes; it also reads the version before. */
	public static inline final FORMAT_VERSION:Int = 4;
	static inline final LEGACY_FORMAT_VERSION:Int = 3;
	static inline final DESCRIPTOR_VERSION:Int = 5;
	static inline final LEGACY_DESCRIPTOR_VERSION:Int = 4;
	static inline final MAX_BYTES:Int = 16 * 1024 * 1024;
	static inline final MAX_ITEMS:Int = 0x100000;
	static inline final MAX_DEPTH:Int = 128;

	function new(final descriptors:Map<String, JsonValue>) {}

	/** Parse and validate a complete compiler-emitted descriptor JSON sidecar. */
	public static function fromJson(json:String):Result<MessagePackSchema, WireError> {
		if (json == null)
			throw Exception("Writer descriptor artifact cannot be null");
		if (json.byteLength() > MAX_BYTES)
			return Err(LimitExceeded("Writer descriptor artifact exceeds configured limit"));
		return WireFailure.settle(parse, json);
	}

	static function parse(json:String):MessagePackSchema {
		// Nodes nest within MAX_DEPTH, each a field list inside a node object, under the artifact's own two levels.
		var artifact = switch Json.parse(json, MAX_DEPTH * 2 + 8) {
			case Ok(value): value;
			case Err(error): throw WireFailure(IncompatibleSchema('Invalid writer descriptor artifact: $error'));
		}
		var formatVersion = intOf(artifact.field("formatVersion")),
			descriptorsValue = artifact.field("descriptors"),
			descriptors = descriptorsValue == null ? null : descriptorsValue.asList();
		if (formatVersion == null || (formatVersion != FORMAT_VERSION && formatVersion != LEGACY_FORMAT_VERSION)
			|| descriptors == null)
			throw WireFailure(IncompatibleSchema("Unsupported writer descriptor artifact format or missing descriptors"));
		if (descriptors.length > MAX_ITEMS)
			throw WireFailure(IncompatibleSchema("Writer descriptor artifact contains too many descriptors"));
		var version:Int = formatVersion;
		var identities:Map<String, Bool> = [],
			byHashType:Map<String, JsonValue> = [];
		for (descriptor in descriptors) {
			validateDescriptor(descriptor, version);
			var name = fieldString(descriptor, "name"),
				identity = name.byteLength() + ":" + name + fieldString(descriptor, "type");
			if (identities.exists(identity))
				throw WireFailure(IncompatibleSchema("Writer descriptor artifact contains a duplicate descriptor identity"));
			identities.set(identity, true);
			var key = descriptorKey(fieldString(descriptor, "hash"), fieldString(descriptor, "type"));
			if (byHashType.exists(key))
				throw WireFailure(IncompatibleSchema("Writer descriptor artifact contains a duplicate hash and type"));
			byHashType.set(key, descriptor);
		}
		return MessagePackSchema(byHashType);
	}

	/** Verify the envelope's hash identifies the expected record in this artifact. */
	public function requireDescriptor(hash:String, type:String):Result<Void, WireError>
		return descriptors.exists(descriptorKey(hash, type)) ? Ok() : Err(unavailable(hash, type));

	/** The source declaration facts, or null for a validated legacy descriptor that predates them. */
	public function sourceFacts(hash:String, type:String):Result<Null<MessagePackSchemaSourceFacts>, WireError>
		return WireFailure.settle(described -> findSourceFacts(hash, described), type);

	function findSourceFacts(hash:String, type:String):Null<MessagePackSchemaSourceFacts> {
		var descriptor = requireDescriptorValue(hash, type);
		if (fieldInt(descriptor, "version") != DESCRIPTOR_VERSION)
			return null;
		// Validation admitted only known kinds, so the code names one.
		var sourceKind = MessagePackSchemaSourceKind.fromRaw(fieldString(descriptor, "sourceKind"));
		if (sourceKind == null)
			throw WireFailure(IncompatibleSchema("Writer descriptor has invalid source conformance facts"));
		return {
			sourceKind: sourceKind,
			interfaces: [for (value in fieldArray(descriptor, "interfaces")) text(value, "interface")]
		};
	}

	/** Requests the source declaration facts; fails closed when a legacy writer descriptor lacks them. */
	public function requireSourceFacts(hash:String, type:String):Result<MessagePackSchemaSourceFacts, WireError> {
		var facts = try sourceFacts(hash, type);
		return facts == null
			? Err(IncompatibleSchema('Writer descriptor "$type" has no source conformance facts')) : Ok(facts);
	}

	/**
		Return the declared default for a root or recursively nested descriptor field.
		Null means the field has no source initializer; an explicit nullable null is `NullDefault`.
	 */
	public function fieldDefaultValue(hash:String, type:String,
			fieldPath:Array<String>):Result<Null<MessagePackSchemaDefault>, WireError> {
		if (fieldPath == null || fieldPath.length == 0)
			throw Exception("Writer field default lookup requires a nonempty field path");
		return WireFailure.settle(path -> findFieldDefault(hash, type, path), fieldPath);
	}

	function findFieldDefault(hash:String, type:String, fieldPath:Array<String>):Null<MessagePackSchemaDefault> {
		// The path is not empty (`fieldDefaultValue`), so the node ends at a field.
		var node = requireDescriptorValue(hash, type),
			fields = fieldArray(node, "fields");
		for (index in 0...fieldPath.length) {
			var segment = fieldPath[index], found:Null<JsonValue> = null;
			for (field in fields)
				if (fieldString(field, "name") == segment) {
					found = field;
					break;
				}
			if (found == null)
				throw WireFailure(IncompatibleSchema('Field "${fieldPath.slice(0, index + 1).join(".")}" is absent from writer descriptor "$type"'));
			node = found;
			if (index + 1 < fieldPath.length)
				fields = fieldArray(found, "fields");
		}
		var value = node.field("defaultValue");
		if (value == null || value.match(Null))
			return null;
		// Validation admitted only constants that match their declared type.
		var constant = value.field("value"),
			integer = intOf(constant),
			number = constant == null ? null : constant.asNumber();
		return switch [fieldString(value, "type"), constant] {
			case ["Null", _]: NullDefault;
			case ["Int", _] if (integer != null): IntDefault(integer);
			case ["Float", _] if (number != null): FloatDefault(number);
			case ["String", Text(text)]: TextDefault(text);
			case ["Bool", Bool(flag)]: BoolDefault(flag);
			case _: throw WireFailure(IncompatibleSchema("Writer descriptor default does not match its value type"));
		}
	}

	static function descriptorKey(hash:String, type:String):String
		return hash.byteLength() + ":" + hash + type;

	static function validateDescriptor(value:JsonValue, formatVersion:Int):Void {
		requireObject(value, "descriptor");
		var descriptorVersion = fieldInt(value, "version");
		if ((formatVersion == LEGACY_FORMAT_VERSION && descriptorVersion != LEGACY_DESCRIPTOR_VERSION)
			|| (formatVersion == FORMAT_VERSION && descriptorVersion != DESCRIPTOR_VERSION)
			|| fieldString(value, "name").isEmpty()
			|| fieldString(value, "type").isEmpty())
			throw WireFailure(IncompatibleSchema("Unsupported or incomplete writer descriptor"));
		if (descriptorVersion == DESCRIPTOR_VERSION) {
			var sourceKind = fieldString(value, "sourceKind"),
				interfaces = fieldArray(value, "interfaces");
			if (MessagePackSchemaSourceKind.fromRaw(sourceKind) == null || !canonicalInterfaces(interfaces))
				throw WireFailure(IncompatibleSchema("Writer descriptor has invalid source conformance facts"));
		}
		var flat = fieldBool(value, "flat");
		fieldBool(value, "portable");
		validateLayout(flat, fieldNullableInt(value, "size"), fieldNullableInt(value, "alignment"), null);
		var annotations = fieldArray(value, "annotations");
		checkItems(annotations.length);
		for (annotation in annotations)
			text(annotation, "annotation");
		validateAnnotationValues(fieldArray(value, "annotationValues"));
		validateNodes(fieldArray(value, "fields"), 0, true);
		validateNodes(fieldArray(value, "arguments"), 0, true);
		var hash = fieldString(value, "hash");
		if (!Regex.compile("^[0-9a-f]{64}$").unwrap().isMatch(hash) || hash != descriptorHash(value))
			throw WireFailure(IncompatibleSchema('Writer descriptor content hash mismatch for "${fieldString(value, "name")}"'));
	}

	function requireDescriptorValue(hash:String, type:String):JsonValue {
		var descriptor = descriptors.get(descriptorKey(hash, type));
		if (descriptor == null)
			throw WireFailure(unavailable(hash, type));
		return descriptor;
	}

	static function unavailable(hash:String, type:String):WireError
		return IncompatibleSchema('Writer descriptor "$type" with hash "$hash" is unavailable');

	static function canonicalInterfaces(values:Array<JsonValue>):Bool {
		checkItems(values.length);
		var previous:Null<String> = null;
		for (value in values) {
			var identity = value.asText();
			if (identity == null)
				return false;
			if (!validInterfaceIdentity(identity) || (previous != null && previous >= identity))
				return false;
			previous = identity;
		}
		return true;
	}

	static function validInterfaceIdentity(value:String):Bool {
		if (!value.startsWith("interface:") || !value.endsWith(">"))
			return false;
		var body = value.removePrefix("interface:"), open = body.find("<");
		if (open == null || open.equals(body.startIndex()) || body.indexAfter(open).equals(body.endIndex()))
			return false;
		var name = body.slice(body.startIndex(), open);
		if (name.startsWith(".") || name.endsWith(".") || name.find("..") != null)
			return false;
		// The type arguments, from `<` to the final `>`, nest and close only at the end.
		var cursor = TextCursor(body, open), depth = 0;
		while (!cursor.atEnd()) {
			var code = cursor.advance();
			if (code <= 32 || code == 127)
				return false;
			switch code {
				case "<".code:
					depth++;
				case ">".code:
					depth--;
					if (depth < 0 || (depth == 0 && !cursor.atEnd()))
						return false;
				case _:
			}
		}
		return depth == 0;
	}

	static function validateNodes(nodes:Array<JsonValue>, depth:Int, uniqueNames:Bool):Void {
		checkDepth(depth);
		checkItems(nodes.length);
		var names:Map<String, Bool> = [];
		for (node in nodes) {
			requireObject(node, "descriptor node");
			var name = fieldString(node, "name");
			if (name.isEmpty() || fieldString(node, "type").isEmpty())
				throw WireFailure(IncompatibleSchema("Writer descriptor node name and type must be nonempty"));
			if (uniqueNames && names.exists(name))
				throw WireFailure(IncompatibleSchema('Writer descriptor contains duplicate field "$name"'));
			names.set(name, true);
			var flat = fieldBool(node, "flat");
			fieldBool(node, "portable");
			validateLayout(flat, fieldNullableInt(node, "size"), fieldNullableInt(node, "alignment"),
				fieldNullableInt(node, "offset"));
			var annotations = fieldArray(node, "annotations");
			checkItems(annotations.length);
			for (annotation in annotations)
				text(annotation, "annotation");
			validateAnnotationValues(fieldArray(node, "annotationValues"));
			validateDefaultValue(node);
			validateNodes(fieldArray(node, "fields"), depth + 1, true);
			validateNodes(fieldArray(node, "arguments"), depth + 1, true);
			fieldBool(node, "recursive");
		}
		validateRenameAliases(nodes);
	}

	static function validateDefaultValue(node:JsonValue):Void {
		var value = node.field("defaultValue");
		if (value == null)
			throw WireFailure(IncompatibleSchema("Writer descriptor node is missing its default value contract"));
		if (value.match(Null))
			return;
		requireObject(value, "field default");
		var constant = value.field("value");
		if (constant == null)
			throw WireFailure(IncompatibleSchema("Writer descriptor default must include a value"));
		var type = fieldString(value, "type"),
			number = constant.asNumber(),
			integer = intOf(constant);
		if (type == "Float" && containsFloat32(node) && number != null && float32DefaultBits(number) == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor Float32 default is not finite at "${fieldString(node, "name")}"'));
		var valid = switch type {
			case "Int": integer != null && integerDefaultTypeAccepted(node, integer);
			case "Float": number != null && defaultTypeAccepted(node, "Float");
			case "String": constant.asText() != null && defaultTypeAccepted(node, "String");
			case "Bool": constant.asBool() != null && defaultTypeAccepted(node, "Bool");
			case "Null": constant.match(Null) && nullableDefaultType(node);
			case _:
				false;
		};
		if (!valid)
			throw WireFailure(IncompatibleSchema('Writer descriptor default does not match field type "${fieldString(node, "type")}"'));
	}

	static function integerDefaultTypeAccepted(node:JsonValue, value:Int):Bool {
		var fieldType = fieldString(node, "type");
		if (fieldType == "Int" || integerDefaultFits(fieldType, value))
			return true;
		for (argument in fieldArray(node, "arguments"))
			if (fieldString(argument, "name") == "representation"
				|| (fieldType.startsWith("Null<") && fieldString(argument, "name") == "element"))
				if (integerDefaultTypeAccepted(argument, value))
					return true;
		return false;
	}

	static function integerDefaultFits(fieldType:String, value:Int):Bool {
		return switch fieldType {
			case "native-scalar:i8": value >= -128 && value <= 127;
			case "native-scalar:u8": value >= 0 && value <= 255;
			case "native-scalar:i16": value >= -32768 && value <= 32767;
			case "native-scalar:u16": value >= 0 && value <= 65535;
			case "native-scalar:u32": true;
			case _: false;
		};
	}

	static function containsFloat32(node:JsonValue):Bool {
		var fieldType = fieldString(node, "type");
		if (fieldType == "native-scalar:f32")
			return true;
		for (argument in fieldArray(node, "arguments"))
			if ((fieldString(argument, "name") == "representation"
				|| (fieldType.startsWith("Null<") && fieldString(argument, "name") == "element"))
				&& containsFloat32(argument))
				return true;
		return false;
	}

	static function float32DefaultBits(value:Float):Null<Int> {
		if (!value.isFinite())
			return null;
		if (value == 0)
			return 0;
		var negative = value < 0,
			sign = negative ? 0x80000000 : 0,
			absolute = negative ? -value : value;
		if (absolute >= 3.4028235677973366e38)
			return null;
		if (absolute > 3.4028234663852886e38)
			return sign | 0x7f7fffff;
		var exponent = (absolute.log() / 0.6931471805599453).floor().toInt();
		if (exponent < -126) {
			var subnormal = roundBinary32(absolute * 2.0.pow(149.0));
			return sign | subnormal;
		}
		var power = 2.0.pow(exponent);
		while (absolute < power) {
			exponent--;
			power *= 0.5;
		}
		while (absolute >= power * 2.0) {
			exponent++;
			power *= 2.0;
		}
		var fraction = roundBinary32((absolute / power - 1.0) * 8388608.0);
		if (fraction == 8388608) {
			exponent++;
			fraction = 0;
		}
		if (exponent > 127)
			return null;
		return sign | ((exponent + 127) << 23) | fraction;
	}

	static function roundBinary32(value:Float):Int {
		var floorValue = value.floor().toInt(),
			integer = floorValue,
			remainder = value - floorValue;
		if (remainder > 0.5 || (remainder == 0.5 && integer % 2 != 0))
			return integer + 1;
		return integer;
	}

	static function defaultTypeAccepted(node:JsonValue, valueType:String):Bool {
		var fieldType = fieldString(node, "type");
		if (fieldType == valueType || (valueType == "Float" && fieldType == "native-scalar:f32"))
			return true;
		for (argument in fieldArray(node, "arguments"))
			if (fieldString(argument, "name") == "representation"
				|| (fieldType.startsWith("Null<") && fieldString(argument, "name") == "element"))
				if (defaultTypeAccepted(argument, valueType))
					return true;
		return false;
	}

	static function nullableDefaultType(node:JsonValue):Bool {
		var fieldType = fieldString(node, "type");
		if (fieldType.startsWith("Null<"))
			return true;
		for (argument in fieldArray(node, "arguments"))
			if (fieldString(argument, "name") == "representation" && nullableDefaultType(argument))
				return true;
		return false;
	}

	static function validateLayout(flat:Bool, size:Null<Int>, alignment:Null<Int>, offset:Null<Int>):Void {
		if ((size != null && size < 0) || (alignment != null && alignment <= 0) || (offset != null && offset < 0))
			throw WireFailure(IncompatibleSchema("Writer descriptor contains invalid layout values"));
		if (flat && size != null && alignment == null || flat && size == null && alignment != null)
			throw WireFailure(IncompatibleSchema("Flat writer descriptor must report both size and alignment or neither"));
	}

	static function validateRenameAliases(nodes:Array<JsonValue>):Void {
		var names:Map<String, String> = [];
		for (node in nodes) {
			var name = fieldString(node, "name");
			names.set(name, name);
		}
		for (node in nodes) {
			var name = fieldString(node, "name");
			for (annotation in fieldArray(node, "annotationValues"))
				if (fieldString(annotation, "name") == "renamedFrom") {
					var arguments = fieldArray(annotation, "arguments");
					if (arguments.length != 1 || fieldString(arguments[0], "type") != "String")
						throw WireFailure(IncompatibleSchema('Invalid @:renamedFrom metadata on writer field "$name"'));
					var aliasValue = arguments[0].field("value"),
						alias = aliasValue == null ? null : aliasValue.asText();
					if (alias == null)
						throw WireFailure(IncompatibleSchema('Invalid @:renamedFrom name on writer field "$name"'));
					if (alias.isEmpty() || alias == name || names.exists(alias))
						throw WireFailure(IncompatibleSchema('Rename collision for writer field alias "$alias" on "$name"'));
					names.set(alias, name);
				}
		}
	}

	static function validateAnnotationValues(values:Array<JsonValue>):Void {
		checkItems(values.length);
		for (annotation in values) {
			requireObject(annotation, "annotation value");
			if (fieldString(annotation, "name").isEmpty())
				throw WireFailure(IncompatibleSchema("Writer annotation name must be nonempty"));
			var arguments = fieldArray(annotation, "arguments"),
				names:Map<String, Bool> = [];
			checkItems(arguments.length);
			for (argument in arguments) {
				requireObject(argument, "annotation argument");
				var name = fieldString(argument, "name"),
					type = fieldString(argument, "type"),
					value = argument.field("value");
				if (name.isEmpty() || type.isEmpty() || names.exists(name))
					throw WireFailure(IncompatibleSchema("Writer annotation argument is incomplete or duplicated"));
				names.set(name, true);
				if (value != null && (value.asList() != null || value.asObject() != null))
					throw WireFailure(IncompatibleSchema("Writer annotation value is not a supported scalar constant"));
				if (!annotationValueMatches(type, value))
					throw WireFailure(IncompatibleSchema('Writer annotation value does not match declared type "$type"'));
			}
		}
	}

	/** Whether `value`, a scalar constant or null (absent or `null`), is one of the declared `type`. */
	static function annotationValueMatches(type:String, value:Null<JsonValue>):Bool {
		if (value == null || value.match(Null))
			return type.startsWith("Null<");
		return switch type {
			case "Int": intOf(value) != null;
			case "Float": value.asNumber() != null;
			case "String": value.asText() != null;
			case "Bool": value.asBool() != null;
			default: false;
		};
	}

	static function descriptorHash(descriptor:JsonValue):String {
		var canonical = StringBuilder();
		var version = fieldInt(descriptor, "version");
		append(canonical, fieldString(descriptor, "type"));
		append(canonical, '$version');
		append(canonical, fieldString(descriptor, "name"));
		append(canonical, fieldString(descriptor, "type"));
		if (version == DESCRIPTOR_VERSION) {
			append(canonical, fieldString(descriptor, "sourceKind"));
			appendStrings(canonical, fieldArray(descriptor, "interfaces"));
		}
		append(canonical, fieldBool(descriptor, "flat") ? "1" : "0");
		append(canonical, fieldBool(descriptor, "portable") ? "1" : "0");
		appendNullableInt(canonical, fieldNullableInt(descriptor, "size"));
		appendNullableInt(canonical, fieldNullableInt(descriptor, "alignment"));
		appendStrings(canonical, fieldArray(descriptor, "annotations"));
		appendAnnotationValues(canonical, fieldArray(descriptor, "annotationValues"));
		appendNodes(canonical, fieldArray(descriptor, "fields"));
		appendNodes(canonical, fieldArray(descriptor, "arguments"));
		return Sha256.digest(Bytes.ofString(canonical.toString())).toHex();
	}

	static function appendNodes(buffer:StringBuilder, nodes:Array<JsonValue>):Void {
		append(buffer, '${nodes.length}');
		for (node in nodes) {
			append(buffer, fieldString(node, "name"));
			append(buffer, fieldString(node, "type"));
			append(buffer, fieldBool(node, "flat") ? "1" : "0");
			append(buffer, fieldBool(node, "portable") ? "1" : "0");
			appendNullableInt(buffer, fieldNullableInt(node, "size"));
			appendNullableInt(buffer, fieldNullableInt(node, "alignment"));
			appendNullableInt(buffer, fieldNullableInt(node, "offset"));
			appendDefault(buffer, node, node.field("defaultValue"));
			appendStrings(buffer, fieldArray(node, "annotations"));
			appendAnnotationValues(buffer, fieldArray(node, "annotationValues"));
			appendNodes(buffer, fieldArray(node, "fields"));
			appendNodes(buffer, fieldArray(node, "arguments"));
			append(buffer, fieldBool(node, "recursive") ? "1" : "0");
			var quantity = node.field("quantity");
			if (quantity != null && !quantity.match(Null)) {
				append(buffer, "q");
				append(buffer, fieldString(quantity, "dimension"));
				append(buffer, fieldString(quantity, "canonicalUnit"));
			}
			var enumValues = node.field("enumValues");
			if (enumValues != null && !enumValues.match(Null)) {
				var list = enumValues.asList();
				if (list != null && list.length > 0) {
					append(buffer, "e");
					appendStrings(buffer, list);
				}
			}
			var docValue = node.field("doc");
			if (docValue != null && !docValue.match(Null)) {
				var doc = docValue.asText();
				if (doc != null && doc != "") {
					append(buffer, "d");
					append(buffer, doc);
				}
			}
		}
	}

	static function appendDefault(buffer:StringBuilder, node:JsonValue, value:Null<JsonValue>):Void {
		if (value == null || value.match(Null)) {
			append(buffer, "0");
			return;
		}
		append(buffer, "1");
		var type = fieldString(value, "type");
		append(buffer, type);
		var constant = value.field("value");
		if (constant == null || constant.match(Null)) {
			append(buffer, "n");
			return;
		}
		var integer = intOf(constant), number = constant.asNumber();
		if (type == "Int" && integer != null)
			append(buffer, 'i$integer');
		else if (type == "Float" && number != null) {
			var bits = containsFloat32(node) ? float32DefaultBits(number) : null;
			append(buffer, bits == null ? 'f${numberText(constant)}' : 'f32i$bits');
		} else
			switch [type, constant] {
				case ["String", Text(text)]: append(buffer, 's$text');
				case ["Bool", Bool(flag)]: append(buffer, flag ? "b1" : "b0");
				case _: throw WireFailure(IncompatibleSchema("Writer descriptor default does not match its value type"));
			}
	}

	static function appendStrings(buffer:StringBuilder, values:Array<JsonValue>):Void {
		append(buffer, '${values.length}');
		for (value in values)
			append(buffer, text(value, "string list item"));
	}

	static function appendAnnotationValues(buffer:StringBuilder, values:Array<JsonValue>):Void {
		append(buffer, '${values.length}');
		for (annotation in values) {
			append(buffer, fieldString(annotation, "name"));
			var arguments = fieldArray(annotation, "arguments");
			append(buffer, '${arguments.length}');
			for (argument in arguments) {
				append(buffer, fieldString(argument, "name"));
				var type = fieldString(argument, "type"),
					value = argument.field("value");
				append(buffer, type);
				if (value == null || value.match(Null))
					append(buffer, "n");
				else if (type == "Int" && intOf(value) != null)
					append(buffer, 'i${intOf(value)}');
				else if (type == "Float" && value.asNumber() != null)
					append(buffer, 'f${numberText(value)}');
				else
					switch value {
						case Text(text): append(buffer, 's$text');
						case Bool(flag): append(buffer, flag ? "b1" : "b0");
						case _: throw WireFailure(IncompatibleSchema("Writer annotation value does not match its declared type"));
					}
			}
		}
	}

	static function appendNullableInt(buffer:StringBuilder, value:Null<Int>):Void
		append(buffer, value == null ? "-" : '$value');

	static function append(buffer:StringBuilder, value:String):Void {
		// Each part is prefixed with its size in UTF-8 bytes, as a wire format counts.
		buffer.append('${value.byteLength()}:');
		buffer.append(value);
	}

	static function requireObject(value:JsonValue, label:String):Void
		if (value.asObject() == null)
			throw WireFailure(IncompatibleSchema('Invalid writer $label object'));

	/**
		The `Int` a JSON integer is, or null when `value` is not an integer within 32 bits: the writer's `Int` constants
		are 32-bit, and a wider integer is only a `Float` constant.
	 **/
	static function intOf(value:Null<JsonValue>):Null<Int> {
		var integer = value == null ? null : value.asInteger();
		return integer == null || integer < -2147483648 || integer > 2147483647 ? null : integer.toInt();
	}

	/** A numeric constant as the hash writes it: an integer within 32 bits in decimal, any other as its `Float` prints. */
	static function numberText(value:JsonValue):String {
		var integer = intOf(value);
		return integer != null ? '$integer' : '${value.asNumber()}';
	}

	static function text(value:JsonValue, label:String):String {
		var result = value.asText();
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor $label must be a string'));
		return result;
	}

	static function fieldString(value:JsonValue, name:String):String {
		var field = value.field(name), result = field == null ? null : field.asText();
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor field "$name" must be a string'));
		return result;
	}

	static function fieldBool(value:JsonValue, name:String):Bool {
		var field = value.field(name), result = field == null ? null : field.asBool();
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor field "$name" must be a boolean'));
		return result;
	}

	static function fieldInt(value:JsonValue, name:String):Int {
		var result = intOf(value.field(name));
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor field "$name" must be an integer'));
		return result;
	}

	static function fieldNullableInt(value:JsonValue, name:String):Null<Int> {
		var field = value.field(name);
		if (field == null || field.match(Null))
			return null;
		var result = intOf(field);
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor field "$name" must be an integer or null'));
		return result;
	}

	static function fieldArray(value:JsonValue, name:String):Array<JsonValue> {
		var field = value.field(name), result = field == null ? null : field.asList();
		if (result == null)
			throw WireFailure(IncompatibleSchema('Writer descriptor field "$name" must be an array'));
		return result;
	}

	static function checkItems(count:Int):Void
		if (count > MAX_ITEMS)
			throw WireFailure(IncompatibleSchema("Writer descriptor item count exceeds configured limit"));

	static function checkDepth(depth:Int):Void
		if (depth > MAX_DEPTH)
			throw WireFailure(IncompatibleSchema("Writer descriptor nesting exceeds configured limit"));
}
