package compiler.types;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationArgument;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorDefault;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import runtime.ValueText;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;
import std.text.StringBuilder;

/** Versioned container for the descriptors emitted by a compiled program. */
class NativeTypeDescriptorCodec {
	public static inline final FORMAT_VERSION:Int = 4;
	static inline final MAGIC = "HTD";
	static inline final MAX_ITEMS = 0x100000;
	static inline final MAX_DEPTH = 128;

	public static function encode(descriptors:Array<NativeTypeDescriptorData>):Bytes {
		var ordered = orderedDescriptors(descriptors),
			output = new BytesWriter();
		output.writeString(MAGIC);
		output.writeUInt8(FORMAT_VERSION);
		writeCount(output, ordered.length);
		for (descriptor in ordered) {
			validateDescriptor(descriptor);
			writeCount(output, descriptor.version);
			writeString(output, descriptor.name);
			writeString(output, descriptor.type);
			writeString(output, descriptor.sourceKind);
			writeStrings(output, descriptor.interfaces);
			writeBool(output, descriptor.flat);
			writeBool(output, descriptor.portable);
			writeNullableInt(output, descriptor.size);
			writeNullableInt(output, descriptor.alignment);
			writeStrings(output, descriptor.annotations);
			writeAnnotationValues(output, descriptor.annotationValues);
			writeNodes(output, descriptor.fields, 0);
			writeNodes(output, descriptor.arguments, 0);
			writeString(output, descriptor.hash);
		}
		return output.toBytes();
	}

	public static function decode(bytes:Bytes):Array<NativeTypeDescriptorData> {
		var input = new BytesReader(bytes);
		try {
			if (input.readString(3) != MAGIC)
				throw new InternalError("Invalid native type descriptor artifact");
			var version = input.readUInt8();
			if (version != FORMAT_VERSION)
				throw new InternalError('Unsupported native type descriptor artifact version $version');
			var result:Array<NativeTypeDescriptorData> = [];
			for (_ in 0...readCount(input)) {
				var descriptor:NativeTypeDescriptorData = {
					version: readCount(input),
					name: readString(input, bytes.length),
					type: readString(input, bytes.length),
					sourceKind: readString(input, bytes.length),
					interfaces: readStrings(input, bytes.length),
					flat: readBool(input),
					portable: readBool(input),
					size: readNullableInt(input),
					alignment: readNullableInt(input),
					annotations: readStrings(input, bytes.length),
					annotationValues: readAnnotationValues(input, bytes.length),
					fields: readNodes(input, bytes.length, 0),
					arguments: readNodes(input, bytes.length, 0),
					hash: readString(input, bytes.length)
				};
				validateDescriptor(descriptor);
				result.push(descriptor);
			}
			if (input.position != bytes.length)
				throw new InternalError("Trailing native type descriptor artifact data");
			return orderedDescriptors(result);
		} catch (_:EndOfBytes) {
			throw new InternalError("Truncated native type descriptor artifact");
		}
	}

	/** Stable JSON companion for tests and tooling that inspect the binary artifact. */
	public static function toJson(descriptors:Array<NativeTypeDescriptorData>):String {
		var replacements:Array<{marker:String, number:String}> = [],
			json = DynamicJson.stringify({
				formatVersion: FORMAT_VERSION,
				descriptors: [
					for (descriptor in orderedDescriptors(descriptors))
						descriptorJson(descriptor, replacements)
				]
			}, "  ");
		if (replacements.length == 0)
			return json + "\n";
		var numbers:Map<String, String> = [for (replacement in replacements) replacement.marker => replacement.number];
		var out = new StringBuilder(), copied = json.startIndex(), at = json.find("\"__HAXEON_");
		while (at != null) {
			var start = json.indexAfter(at), end = json.find("\"", start);
			if (end == null)
				break;
			var number = numbers.get(json.slice(start, end));
			if (number != null) {
				out.append(json.slice(copied, at));
				out.append(number);
				copied = json.indexAfter(end);
			}
			at = json.find("\"__HAXEON_", json.indexAfter(end));
		}
		out.append(json.slice(copied));
		return out.toString() + "\n";
	}

	static function orderedDescriptors(descriptors:Array<NativeTypeDescriptorData>):Array<NativeTypeDescriptorData> {
		var result = descriptors.copy();
		result.sort((left, right) -> {
			var byName = std.Comparison.compare(left.name, right.name);
			return byName == 0 ? std.Comparison.compare(left.type, right.type) : byName;
		});
		for (index in 1...result.length)
			if (result[index - 1].name == result[index].name && result[index - 1].type == result[index].type)
				throw new InternalError('Duplicate native type descriptor "${result[index].name}" (${result[index].type})');
		return result;
	}

	static function validateDescriptor(descriptor:NativeTypeDescriptorData):Void {
		if (descriptor.version != NativeTypeDescriptor.VERSION)
			throw new InternalError('Unsupported native type descriptor schema version ${descriptor.version}');
		if (descriptor.name.isEmpty() || descriptor.type.isEmpty())
			throw new InternalError("Native type descriptor name and type must be nonempty");
		if (!NativeTypeDescriptor.validSourceKind(descriptor.sourceKind)
			|| !NativeTypeDescriptor.canonicalInterfaces(descriptor.interfaces))
			throw new InternalError('Native type descriptor has invalid source conformance facts for "${descriptor.name}"');
		var expected = NativeTypeDescriptor.contentHash(descriptor.type, descriptor.name, descriptor.type,
			descriptor.sourceKind, descriptor.interfaces,
			descriptor.flat, descriptor.portable, descriptor.size, descriptor.alignment, descriptor.annotations,
			descriptor.annotationValues,
			descriptor.fields, descriptor.arguments);
		if (descriptor.hash != expected)
			throw new InternalError('Native type descriptor hash mismatch for "${descriptor.name}"');
		validateAnnotationValues(descriptor.annotationValues);
		validateNodes(descriptor.fields);
		validateNodes(descriptor.arguments);
	}

	static function validateNodes(nodes:Array<NativeTypeDescriptorField>):Void {
		for (node in nodes) {
			validateAnnotationValues(node.annotationValues);
			validateDefaultValue(node);
			validateNodes(node.fields);
			validateNodes(node.arguments);
		}
	}

	static function validateDefaultValue(node:NativeTypeDescriptorField):Void {
		var descriptorDefault = node.defaultValue;
		if (descriptorDefault == null)
			return;
		var valid = switch descriptorDefault.value {
			case IntValue(value): descriptorDefault.type == "Int" && defaultIntValueAccepted(node, value);
			case FloatValue(value): descriptorDefault.type == "Float" && defaultTypeAccepted(node, "Float")
				&& validFloatDefault(node, value);
			case StringValue(_): descriptorDefault.type == "String" && defaultTypeAccepted(node, "String");
			case BoolValue(_): descriptorDefault.type == "Bool" && defaultTypeAccepted(node, "Bool");
			case NullValue: descriptorDefault.type == "Null" && nullableDefaultType(node);
		};
		if (!valid)
			throw new InternalError('Native type descriptor field "${node.name}" default does not match its semantic type');
	}

	static function validFloatDefault(node:NativeTypeDescriptorField, value:Float):Bool {
		if (!Math.isFinite(value))
			return false;
		if (!containsFloat32(node))
			return true;
		var rounded = NativeTypeDescriptor.float32DefaultValue(value);
		return rounded != null && rounded == value;
	}

	static function containsFloat32(node:NativeTypeDescriptorField):Bool {
		if (node.type == "native-scalar:f32")
			return true;
		for (argument in node.arguments)
			if ((argument.name == "representation"
				|| (node.type.startsWith("Null<") && argument.name == "element"))
				&& containsFloat32(argument))
				return true;
		return false;
	}

	static function defaultIntValueAccepted(node:NativeTypeDescriptorField, value:Int):Bool {
		if (node.type == "Int" || NativeTypeDescriptor.integerDefaultFits(node.type, value))
			return true;
		for (argument in node.arguments)
			if (argument.name == "representation"
				|| (node.type.startsWith("Null<") && argument.name == "element"))
				if (defaultIntValueAccepted(argument, value))
					return true;
		return false;
	}

	static function defaultTypeAccepted(node:NativeTypeDescriptorField, valueType:String):Bool {
		if (node.type == valueType || (valueType == "Float" && node.type == "native-scalar:f32"))
			return true;
		for (argument in node.arguments)
			if (argument.name == "representation"
				|| (node.type.startsWith("Null<") && argument.name == "element"))
				if (defaultTypeAccepted(argument, valueType))
					return true;
		return false;
	}

	static function nullableDefaultType(node:NativeTypeDescriptorField):Bool {
		if (node.type.startsWith("Null<"))
			return true;
		for (argument in node.arguments)
			if (argument.name == "representation" && nullableDefaultType(argument))
				return true;
		return false;
	}

	static function writeNodes(output:BytesWriter, nodes:Array<NativeTypeDescriptorField>, depth:Int):Void {
		checkDepth(depth);
		writeCount(output, nodes.length);
		for (node in nodes) {
			writeString(output, node.name);
			writeString(output, node.type);
			writeBool(output, node.flat);
			writeBool(output, node.portable);
			writeNullableInt(output, node.size);
			writeNullableInt(output, node.alignment);
			writeNullableInt(output, node.offset);
			writeDefault(output, node.defaultValue);
			writeStrings(output, node.annotations);
			writeAnnotationValues(output, node.annotationValues);
			writeNodes(output, node.fields, depth + 1);
			writeNodes(output, node.arguments, depth + 1);
			writeBool(output, node.recursive);
			var quantity = node.quantity;
			writeBool(output, quantity != null);
			if (quantity != null) {
				writeString(output, quantity.dimension);
				writeString(output, quantity.canonicalUnit);
			}
			var enumValues = node.enumValues;
			writeBool(output, enumValues != null && enumValues.length > 0);
			if (enumValues != null && enumValues.length > 0)
				writeStrings(output, enumValues);
			var doc = node.doc;
			writeBool(output, doc != null && !doc.isEmpty());
			if (doc != null && !doc.isEmpty())
				writeString(output, doc);
		}
	}

	static function readNodes(input:BytesReader, limit:Int, depth:Int):Array<NativeTypeDescriptorField> {
		checkDepth(depth);
		var result:Array<NativeTypeDescriptorField> = [];
		for (_ in 0...readCount(input))
			result.push({
				name: readString(input, limit),
				type: readString(input, limit),
				flat: readBool(input),
				portable: readBool(input),
				size: readNullableInt(input),
				alignment: readNullableInt(input),
				offset: readNullableInt(input),
				defaultValue: readDefault(input, limit),
				annotations: readStrings(input, limit),
				annotationValues: readAnnotationValues(input, limit),
				fields: readNodes(input, limit, depth + 1),
				arguments: readNodes(input, limit, depth + 1),
				recursive: readBool(input),
				quantity: readBool(input) ? {
					dimension: readString(input, limit),
					canonicalUnit: readString(input, limit)
				} : null,
				enumValues: readBool(input) ? readStrings(input, limit) : null,
				doc: readBool(input) ? readString(input, limit) : null
			});
		return result;
	}

	static function writeAnnotationValues(output:BytesWriter, values:Array<NativeTypeAnnotationData>):Void {
		writeCount(output, values.length);
		for (annotation in values) {
			writeString(output, annotation.name);
			writeCount(output, annotation.arguments.length);
			for (argument in annotation.arguments) {
				writeString(output, argument.name);
				writeString(output, argument.type);
				switch argument.value {
					case IntValue(value):
						output.writeUInt8(0);
						output.writeInt32(value);
					case FloatValue(value):
						output.writeUInt8(1);
						output.writeFloat64(value);
					case StringValue(value):
						output.writeUInt8(2);
						writeString(output, value);
					case BoolValue(value):
						output.writeUInt8(3);
						writeBool(output, value);
					case NullValue:
						output.writeUInt8(4);
				}
			}
		}
	}

	static function readAnnotationValues(input:BytesReader, limit:Int):Array<NativeTypeAnnotationData> {
		var result:Array<NativeTypeAnnotationData> = [];
		for (_ in 0...readCount(input)) {
			var name = readString(input, limit),
				arguments:Array<NativeTypeAnnotationArgument> = [];
			for (_ in 0...readCount(input)) {
				var argumentName = readString(input, limit),
					type = readString(input, limit),
					value:NativeTypeAnnotationValue = switch input.readUInt8() {
						case 0: IntValue(input.readInt32());
						case 1: FloatValue(input.readFloat64());
						case 2: StringValue(readString(input, limit));
						case 3: BoolValue(readBool(input));
						case 4: NullValue;
						case _: throw new InternalError("Invalid annotation constant tag in native type descriptor artifact");
					};
				arguments.push({name: argumentName, type: type, value: value});
			}
			result.push({name: name, arguments: arguments});
		}
		validateAnnotationValues(result);
		return result;
	}

	static function validateAnnotationValues(values:Array<NativeTypeAnnotationData>):Void {
		for (annotation in values) {
			if (annotation.name.isEmpty())
				throw new InternalError("Native type annotation name must be nonempty");
			var names:Map<String, Bool> = [];
			for (argument in annotation.arguments) {
				if (argument.name.isEmpty() || argument.type.isEmpty())
					throw new InternalError("Native type annotation argument name and type must be nonempty");
				if (names.exists(argument.name))
					throw new InternalError('Duplicate native type annotation argument "${argument.name}"');
				names.set(argument.name, true);
				switch argument.value {
					case FloatValue(value) if (!Math.isFinite(value)):
						throw new InternalError('Native type annotation "${annotation.name}" has a non-finite floating-point constant');
					case _:
				}
			}
		}
	}

	static function descriptorJson(descriptor:NativeTypeDescriptorData, replacements:Array<{
		marker:String,
		number:String
	}>):Dynamic
		return {
			version: descriptor.version,
			name: descriptor.name,
			type: descriptor.type,
			sourceKind: descriptor.sourceKind,
			interfaces: descriptor.interfaces,
			flat: descriptor.flat,
			portable: descriptor.portable,
			size: descriptor.size,
			alignment: descriptor.alignment,
			annotations: descriptor.annotations,
			annotationValues: annotationValuesJson(descriptor.annotationValues, replacements),
			fields: [for (field in descriptor.fields) nodeJson(field, replacements)],
			arguments: [for (argument in descriptor.arguments) nodeJson(argument, replacements)],
			hash: descriptor.hash
		};

	static function nodeJson(node:NativeTypeDescriptorField,
			replacements:Array<{marker:String, number:String}>):Dynamic {
		var result:Dynamic = {
			name: node.name,
			type: node.type,
			flat: node.flat,
			portable: node.portable,
			size: node.size,
			alignment: node.alignment,
			offset: node.offset,
			defaultValue: defaultJson(node, node.defaultValue, replacements),
			annotations: node.annotations,
			annotationValues: annotationValuesJson(node.annotationValues, replacements),
			fields: [for (field in node.fields) nodeJson(field, replacements)],
			arguments: [for (argument in node.arguments) nodeJson(argument, replacements)],
			recursive: node.recursive
		};
		if (node.quantity != null)
			result.quantity = {
				dimension: node.quantity.dimension,
				canonicalUnit: node.quantity.canonicalUnit
			};
		if (node.enumValues != null && node.enumValues.length > 0)
			result.enumValues = node.enumValues;
		if (node.doc != null && !node.doc.isEmpty())
			result.doc = node.doc;
		return result;
	}

	static function annotationValuesJson(values:Array<NativeTypeAnnotationData>, replacements:Array<{
		marker:String,
		number:String
	}>):Array<Dynamic>
		return [for (annotation in values)
			{
				name: annotation.name,
				arguments: [for (argument in annotation.arguments)
					{
						name: argument.name,
						type: argument.type,
						value: annotationConstantJson(argument.value, replacements)
					}]
			}];

	static function annotationConstantJson(value:NativeTypeAnnotationValue, replacements:Array<{
		marker:String,
		number:String
	}>):Dynamic
		return switch value {
			case IntValue(value): value;
			case FloatValue(value):
				var marker = '__HAXEON_FLOAT_VALUE_${replacements.length}__';
				replacements.push({marker: marker, number: exactAnnotationFloatJson(value)});
				marker;
			case StringValue(value): value;
			case BoolValue(value): value;
			case NullValue: null;
		};

	static function exactAnnotationFloatJson(value:Float):String {
		var number = ValueText.of(value);
		// JSON integers outside Haxeon's signed Int range are parsed as wrapping Ints.
		// Keep Float metadata in the floating-point parse path so its exact value hashes identically.
		if ((value > 2147483647.0 || value < -2147483648.0)
			&& !number.contains(".")
			&& !number.contains("e")
			&& !number.contains("E"))
			number += ".0";
		return number;
	}

	static function defaultJson(node:NativeTypeDescriptorField, value:Null<NativeTypeDescriptorDefault>,
			replacements:Array<{
				marker:String,
				number:String
			}>):Dynamic {
		if (value == null)
			return null;
		return switch value.value {
			case FloatValue(number) if (containsFloat32(node)):
				var marker = '__HAXEON_F32_DEFAULT_${replacements.length}__';
				replacements.push({marker: marker, number: exactFloat32Decimal(number)});
				{
					type: value.type, value: marker
				};
			case _:
				{type: value.type, value: annotationConstantJson(value.value, replacements)};
		};
	}

	static function exactFloat32Decimal(value:Float):String {
		var bitsValue = NativeTypeDescriptor.float32DefaultBits(value);
		if (bitsValue == null)
			throw new InternalError("Non-finite Float32 descriptor defaults cannot be serialized");
		var bits:Int = cast bitsValue,
			exponent = (bits >>> 23) & 0xff,
			fraction = bits & 0x7fffff;
		if (exponent == 0xff)
			throw new InternalError("Non-finite Float32 descriptor defaults cannot be serialized");
		var significand = exponent == 0 ? fraction : 0x800000 | fraction;
		if (significand == 0)
			return "0";
		var power = exponent == 0 ? -149 : exponent - 150,
			digits = ValueText.of(significand);
		if (power >= 0) {
			for (_ in 0...power)
				digits = multiplyDecimalDigits(digits, 2);
			return ((bits >>> 31) == 0 ? "" : "-") + digits;
		}
		var decimalPlaces = -power;
		for (_ in 0...decimalPlaces)
			digits = multiplyDecimalDigits(digits, 5);
		// `digits` is ASCII, so its bytes are its digits.
		var count = digits.byteLength(), decimal:String;
		if (count <= decimalPlaces)
			decimal = "0." + "".padStart(decimalPlaces - count, "0") + digits;
		else {
			var point = digits.utf8Bytes().textIndex(count - decimalPlaces);
			decimal = digits.slice(digits.startIndex(), point) + "." + digits.slice(point);
		}
		while (decimal.endsWith("0"))
			decimal = decimal.removeSuffix("0");
		decimal = decimal.removeSuffix(".");
		return ((bits >>> 31) == 0 ? "" : "-") + decimal;
	}

	static function multiplyDecimalDigits(value:String, factor:Int):String {
		var digits:Array<Int> = [], carry = 0;
		var bytes = value.utf8Bytes();
		for (index in 0...bytes.length) {
			var digit = bytes.get(bytes.length - index - 1) - "0".code,
				product = digit * factor + carry;
			digits.push(product % 10);
			carry = Math.trunc(product / 10);
		}
		while (carry > 0) {
			digits.push(carry % 10);
			carry = Math.trunc(carry / 10);
		}
		var result = new StringBuilder();
		for (index in 0...digits.length)
			result.append(ValueText.of(digits[digits.length - index - 1]));
		return result.toString();
	}

	static function writeDefault(output:BytesWriter, value:Null<NativeTypeDescriptorDefault>):Void {
		writeBool(output, value != null);
		if (value == null)
			return;
		writeString(output, value.type);
		switch value.value {
			case IntValue(number):
				output.writeUInt8(0);
				output.writeInt32(number);
			case FloatValue(number):
				output.writeUInt8(1);
				output.writeFloat64(number);
			case StringValue(text):
				output.writeUInt8(2);
				writeString(output, text);
			case BoolValue(flag):
				output.writeUInt8(3);
				writeBool(output, flag);
			case NullValue:
				output.writeUInt8(4);
		}
	}

	static function readDefault(input:BytesReader, limit:Int):Null<NativeTypeDescriptorDefault> {
		if (!readBool(input))
			return null;
		var type = readString(input, limit),
			value:NativeTypeAnnotationValue = switch input.readUInt8() {
				case 0: IntValue(input.readInt32());
				case 1: FloatValue(input.readFloat64());
				case 2: StringValue(readString(input, limit));
				case 3: BoolValue(readBool(input));
				case 4: NullValue;
				case _: throw new InternalError("Invalid default constant tag in native type descriptor artifact");
			};
		return {type: type, value: value};
	}

	static function writeStrings(output:BytesWriter, values:Array<String>):Void {
		writeCount(output, values.length);
		for (value in values)
			writeString(output, value);
	}

	static function readStrings(input:BytesReader, limit:Int):Array<String> {
		var result:Array<String> = [];
		for (_ in 0...readCount(input))
			result.push(readString(input, limit));
		return result;
	}

	static function writeString(output:BytesWriter, value:String):Void {
		var bytes = Bytes.ofString(value);
		writeCount(output, bytes.length);
		output.writeBytes(bytes);
	}

	static function readString(input:BytesReader, limit:Int):String {
		var length = readCount(input);
		if (length > limit - input.position)
			throw new InternalError("Truncated native type descriptor artifact");
		return input.readString(length);
	}

	static function writeNullableInt(output:BytesWriter, value:Null<Int>):Void {
		if (value == null)
			output.writeUInt8(0);
		else {
			output.writeUInt8(1);
			output.writeInt32(cast value);
		}
	}

	static function readNullableInt(input:BytesReader):Null<Int>
		return switch input.readUInt8() {
			case 0: null;
			case 1: input.readInt32();
			case _: throw new InternalError("Invalid nullable integer in native type descriptor artifact");
		};

	static function writeBool(output:BytesWriter, value:Bool):Void
		output.writeUInt8(value ? 1 : 0);

	static function readBool(input:BytesReader):Bool
		return switch input.readUInt8() {
			case 0: false;
			case 1: true;
			case _: throw new InternalError("Invalid boolean in native type descriptor artifact");
		};

	static function writeCount(output:BytesWriter, value:Int):Void {
		if (value < 0 || value > MAX_ITEMS)
			throw new InternalError('Native type descriptor item count $value is out of range');
		output.writeInt32(value);
	}

	static function readCount(input:BytesReader):Int {
		var count = input.readInt32();
		if (count < 0 || count > MAX_ITEMS)
			throw new InternalError('Native type descriptor item count $count is out of range');
		return count;
	}

	static function checkDepth(depth:Int):Void
		if (depth > MAX_DEPTH)
			throw new InternalError('Native type descriptor nesting exceeds $MAX_DEPTH');
}
