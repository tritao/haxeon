package build.generator;

import compiler.core.UsageError;
import haxe.Json;
import haxe.io.Bytes;

private typedef ParsedField = {
	final name:String;
	final type:String;
	final required:Bool;
	final hasDefault:Bool;
	/** The texts the field allows, null for any. */
	final values:Null<Array<String>>;
	final description:Null<String>;
}

private typedef ParsedBlock = {
	final kind:String;
	final labels:Null<Int>;
	final children:Array<String>;
	final fields:Array<ParsedField>;
}

private typedef ParsedSchema = {
	final root:String;
	final blocks:Array<ParsedBlock>;
	final byKind:Map<String, ParsedBlock>;
}

private enum HxonExpr {
	Decimal(spelling:String, suffix:String);
	Text(value:String);
	Boolean(value:Bool);
	Nil;
	Path(parts:Array<String>);
	Reference(id:String);
	Items(values:Array<HxonExpr>);
	Record(fields:Map<String, HxonExpr>);
	Call(name:String, arguments:Array<HxonExpr>);
	Negative(operand:HxonExpr);
	Not(operand:HxonExpr);
	Binary(op:String, left:HxonExpr, right:HxonExpr);
	Conditional(condition:HxonExpr, then:HxonExpr, otherwise:HxonExpr);
}

private typedef RawBlock = {
	final start:Int;
	final kind:String;
	final labels:Array<String>;
	final id:Null<String>;
	final fields:Array<{name:String, expression:HxonExpr}>;
	final children:Array<RawBlock>;
}

/**
 * Generates strict-null-safe Haxeon typed structs and schema/binding entrypoints from an `.schema.hxon` contract.
 */
class HxonSchemaGenerator {
	static final RESERVED_IDENTIFIERS:Map<String, Bool> = [
		"abstract" => true, "break" => true, "case" => true, "cast" => true, "catch" => true, "class" => true,
		"continue" => true, "default" => true, "do" => true, "dynamic" => true, "else" => true, "enum" => true,
		"extends" => true, "extern" => true, "false" => true, "final" => true, "for" => true, "function" => true,
		"if" => true, "implements" => true, "import" => true, "in" => true, "inline" => true, "interface" => true,
		"internal" => true, "macro" => true, "new" => true, "null" => true, "operator" => true, "overload" => true,
		"override" => true, "package" => true, "private" => true, "public" => true, "return" => true, "static" => true,
		"struct" => true, "super" => true, "switch" => true, "this" => true, "throw" => true, "true" => true,
		"try" => true, "typedef" => true, "untyped" => true, "using" => true, "var" => true, "while" => true
	];

	static final FIELD_ATTRIBUTES = ["type", "required", "default", "values", "description"];

	/** Parse `schemaSource` and emit a deterministic, strict-null-safe `.hx` module. */
	public static function generate(schemaSource:String, sourceLabel:String, packageName:String, className:String,
			?prefix:String, ?unitTypes:Map<String, String>):String {
		var parsed = parseSchema(schemaSource, sourceLabel);
		var structNames = new Map<String, String>();
		var usedStructNames = new Map<String, String>();
		var rootPascal = pascalCase(parsed.root);
		for (block in parsed.blocks) {
			var structName = if (prefix != null) {
				prefix + pascalCase(block.kind);
			} else if (block.kind == parsed.root) {
				"Hxon" + rootPascal;
			} else {
				"Hxon" + rootPascal + pascalCase(block.kind);
			};
			if (structName == className)
				throw new UsageError('$sourceLabel: generated struct "$structName" for block "${block.kind}" collides with generated class "$className"; choose a different "name" or "prefix"');
			var priorKind = usedStructNames.get(structName);
			if (priorKind != null)
				throw new UsageError('$sourceLabel: block kinds "$priorKind" and "${block.kind}" both map to struct "$structName"');
			usedStructNames.set(structName, block.kind);
			structNames.set(block.kind, structName);
		}

		// Order structs bottom-up (children before parents) deterministically, tolerating recursive block graphs.
		var orderedBlocks:Array<ParsedBlock> = [];
		var visited = new Map<String, Bool>();
		function visit(kind:String):Void {
			if (visited.exists(kind))
				return;
			visited.set(kind, true);
			var block = parsed.byKind.get(kind);
			if (block == null)
				return;
			for (childKind in block.children)
				visit(childKind);
			orderedBlocks.push(block);
		}
		visit(parsed.root);
		for (block in parsed.blocks)
			visit(block.kind);

		var needsQuantity = false;
		var needsJsonValue = false;
		var extraImports = new Map<String, Bool>();
		var shortToFull = new Map<String, String>();
		function mapBaseType(schemaType:String):String {
			if (StringTools.startsWith(schemaType, "List<") && StringTools.endsWith(schemaType, ">"))
				return "Array<" + mapBaseType(schemaType.substr(5, schemaType.length - 6)) + ">";
			if (StringTools.startsWith(schemaType, "Null<") && StringTools.endsWith(schemaType, ">")) {
				var inner = mapBaseType(schemaType.substr(5, schemaType.length - 6));
				return StringTools.startsWith(inner, "Null<") ? inner : 'Null<$inner>';
			}
			return switch schemaType {
				case "String", "reference": "String";
				case "Bool": "Bool";
				case "Int": "Int";
				case "Float": "Float";
				case "Any", "Record":
					needsJsonValue = true;
					"JsonValue";
				default:
					if (StringTools.startsWith(schemaType, "reference:")) "String";
					else if (StringTools.startsWith(schemaType, "quantity:") && schemaType.length > 9) {
						var quantityKind = schemaType.substr(9);
						var resolvedUnitTypes = unitTypes;
						var mapped = resolvedUnitTypes == null ? null : resolvedUnitTypes.get(quantityKind);
						if (mapped != null) {
							var lastDot = mapped.lastIndexOf(".");
							var shortName = lastDot >= 0 ? mapped.substr(lastDot + 1) : mapped;
							var prior = shortToFull.get(shortName);
							if (prior != null && prior != mapped)
								throw new UsageError('$sourceLabel: unitTypes "$prior" and "$mapped" collide on short name "$shortName"');
							shortToFull.set(shortName, mapped);
							if (lastDot > 0 && mapped.substr(0, lastDot) != packageName)
								extraImports.set(mapped, true);
							shortName;
						} else {
							needsQuantity = true;
							"Quantity";
						}
					} else
						throw new UsageError('$sourceLabel: unsupported HXON schema type "$schemaType"');
			};
		}

		var structLines:Array<String> = [];
		for (block in orderedBlocks) {
			var structName = structNames.get(block.kind);
			if (structName == null)
				continue;
			structLines.push('struct $structName {');
			structLines.push('\tpublic final header:BlockHeader;');
			for (field in block.fields) {
				var fieldType = mapBaseType(field.type);
				if (!field.required && !field.hasDefault && !StringTools.startsWith(fieldType, "Null<"))
					fieldType = 'Null<$fieldType>';
				var about = documentation(field);
				if (about != null)
					structLines.push('\t/** $about */');
				structLines.push('\tpublic final ${field.name}:$fieldType;');
			}
			for (childKind in block.children) {
				var childStruct = structNames.get(childKind);
				structLines.push('\tpublic final $childKind:Array<$childStruct>;');
			}
			structLines.push("}");
			structLines.push("");
		}

		var rootStruct = structNames.get(parsed.root);
		var imports = [
			"std.document.Block",
			"std.document.ImportResolver",
			"std.expression.Context",
			"std.schema.Binding",
			"std.schema.BlockHeader",
			"std.schema.Hxon",
			"std.schema.HxonDocument",
			"std.schema.HxonPath",
			"std.schema.HxonSession",
			"std.schema.Schema"
		];
		if (needsJsonValue)
			imports.push("std.json.JsonValue");
		if (needsQuantity)
			imports.push("std.schema.Quantity");
		for (imp in extraImports.keys())
			if (imports.indexOf(imp) < 0)
				imports.push(imp);
		imports.sort(Reflect.compare);

		var out:Array<String> = [];
		out.push('// Generated by haxeon (hxon-schema) from $sourceLabel. Do not edit.');
		out.push('package $packageName;');
		out.push("");
		for (imp in imports)
			out.push('import $imp;');
		out.push("");
		for (line in structLines)
			out.push(line);

		out.push('class $className {');
		out.push('\tpublic static inline var SCHEMA_SOURCE:String = ${escapeStringLiteral(schemaSource)};');
		out.push("");
		out.push("\tstatic var cachedSchema:Null<Schema> = null;");
		out.push("");
		out.push("\t/** Raw embedded HXON schema source. */");
		out.push("\tpublic static function source():String return SCHEMA_SOURCE;");
		out.push("");
		out.push("\t/** Parse and return the cached `std.schema.Schema`. */");
		out.push("\tpublic static function schema():Result<Schema, String> {");
		out.push("\t\tfinal existing = cachedSchema;");
		out.push("\t\tif (existing != null) return Ok(existing);");
		out.push("\t\treturn switch Schema.parse(SCHEMA_SOURCE) {");
		out.push("\t\t\tcase Ok(parsed):");
		out.push("\t\t\t\tcachedSchema = parsed;");
		out.push("\t\t\t\tOk(parsed);");
		out.push("\t\t\tcase Err(error):");
		out.push("\t\t\t\tErr(error);");
		out.push("\t\t};");
		out.push("\t}");
		out.push("");
		out.push('\t/** Bind an HXON document source to a typed `Binding<$rootStruct>` snapshot. */');
		out.push('\tpublic static function bind(source:String, context:Context,');
		out.push('\t\t\t?path:Block->String):Result<Binding<$rootStruct>, String> {');
		out.push("\t\tfinal contract = try schema();");
		out.push('\t\treturn Hxon.bind<$rootStruct>(source, contract, context, path ?? HxonPath.blockPath);');
		out.push("\t}");
		out.push("");
		out.push('\t/** Bind an HXON document with the files it imports, whose text `resolve` supplies. */');
		out.push('\tpublic static function bindWithImports(source:String, context:Context, @:escaping resolve:ImportResolver,');
		out.push('\t\t\t?path:Block->String, sourcePath:String = ""):Result<Binding<$rootStruct>, String> {');
		out.push("\t\tfinal contract = try schema();");
		out.push('\t\treturn Hxon.bindWithImports<$rootStruct>(source, contract, context, path ?? HxonPath.blockPath, resolve,');
		out.push("\t\t\tsourcePath);");
		out.push("\t}");
		out.push("");
		out.push('\t/** Open an HXON document source as a typed `HxonDocument<$rootStruct>`. */');
		out.push('\tpublic static function open(source:String, context:Context,');
		out.push('\t\t\t?path:Block->String):Result<HxonDocument<$rootStruct>, String> {');
		out.push("\t\tfinal bound = try bind(source, context, path);");
		out.push("\t\treturn Ok(new HxonDocument(bound));");
		out.push("\t}");
		out.push("");
		out.push('\t/** Open an HXON document source as a typed interactive `HxonSession<$rootStruct>`. */');
		out.push('\tpublic static function openSession(source:String, context:Context, ?path:Block->String,');
		out.push('\t\t\t?filePath:String, ?hooks:HxonSessionHooks<$rootStruct>,');
		out.push('\t\t\tmaxHistory:Int = 256):Result<HxonSession<$rootStruct>, String> {');
		out.push("\t\tfinal doc = try open(source, context, path);");
		out.push("\t\treturn Ok(new HxonSession(doc, filePath, hooks, maxHistory));");
		out.push("\t}");
		out.push("}");
		out.push("");
		return out.join("\n");
	}

	static function parseSchema(source:String, label:String):ParsedSchema {
		var roots = new HxonParser(source, label).parseDocument();
		if (roots.length != 1 || roots[0].kind != "schema" || roots[0].labels.length != 1)
			throw new UsageError('$label: expected a single labeled schema "<root>" block');
		var top = roots[0];
		if (top.fields.length > 0)
			throw new UsageError('$label: unexpected field "${top.fields[0].name}" on schema block');
		var rootKind = top.labels[0];
		var blocks:Array<ParsedBlock> = [];
		var byKind = new Map<String, ParsedBlock>();

		for (node in top.children) {
			if (node.kind != "block" || node.labels.length != 1)
				throw new UsageError('$label: expected block "<kind>" inside schema');
			var kind = node.labels[0];
			if (!isValidIdentifier(kind))
				throw new UsageError('$label: block kind "$kind" is not a valid HXON identifier');
			if (byKind.exists(kind))
				throw new UsageError('$label: duplicate block rule "$kind"');
			for (field in node.fields)
				if (field.name != "labels" && field.name != "children")
					throw new UsageError('$label: unknown field "${field.name}" on block "$kind"');

			var labels:Null<Int> = null;
			var labelsField = findField(node, "labels");
			if (labelsField != null) {
				switch labelsField.expression {
					case Decimal(text, ""):
						var parsedInt = parseNonNegativeInt(text);
						if (parsedInt == null)
							throw new UsageError('$label: invalid label count "$text" on block "$kind"');
						labels = parsedInt;
					default:
						throw new UsageError('$label: expected nonnegative integer label count on block "$kind"');
				}
			}

			var children:Array<String> = [];
			var seenChildren = new Map<String, Bool>();
			var childrenField = findField(node, "children");
			if (childrenField != null) {
				switch childrenField.expression {
					case Items(items):
						for (item in items)
							switch item {
								case Text(child):
									if (!isValidHaxeFieldName(child))
										throw new UsageError('$label: child block kind "$child" in "$kind" cannot be bound as a struct field');
									if (child == "header")
										throw new UsageError('$label: child block kind "header" in "$kind" conflicts with reserved BlockHeader field');
									if (seenChildren.exists(child))
										throw new UsageError('$label: duplicate child kind "$child" on block "$kind"');
									seenChildren.set(child, true);
									children.push(child);
								default:
									throw new UsageError('$label: child kind must be a string literal in block "$kind"');
							}
					default:
						throw new UsageError('$label: expected literal child list on block "$kind"');
				}
			}

			var fields:Array<ParsedField> = [];
			var seenFields = new Map<String, Bool>();
			for (attr in node.children) {
				if (attr.kind != "field" || attr.labels.length != 1)
					throw new UsageError('$label: expected field "<name>" inside block "$kind"');
				if (attr.children.length > 0)
					throw new UsageError('$label: field "${attr.labels[0]}" in block "$kind" cannot contain child blocks');
				var fieldName = attr.labels[0];
				if (!isValidHaxeFieldName(fieldName))
					throw new UsageError('$label: field "$kind.$fieldName" cannot be bound as a Haxe struct field');
				if (fieldName == "header")
					throw new UsageError('$label: field "$kind.header" conflicts with reserved BlockHeader field');
				if (seenFields.exists(fieldName))
					throw new UsageError('$label: duplicate field rule "$kind.$fieldName"');
				if (seenChildren.exists(fieldName))
					throw new UsageError('$label: field "$kind.$fieldName" collides with child block kind "$fieldName"');
				for (metaField in attr.fields)
					if (FIELD_ATTRIBUTES.indexOf(metaField.name) < 0)
						throw new UsageError('$label: unknown attribute "${metaField.name}" on field "$kind.$fieldName"');

				var typeField = findField(attr, "type");
				var fieldType = switch (typeField == null ? null : typeField.expression) {
					case Text(text): text;
					default: throw new UsageError('$label: missing literal type for "$kind.$fieldName"');
				};
				if (!knownType(fieldType, 0))
					throw new UsageError('$label: unknown type "$fieldType" on field "$kind.$fieldName"');

				var defaultField = findField(attr, "default");
				var hasDefault = defaultField != null;
				var requiredField = findField(attr, "required");
				var required = switch (requiredField == null ? null : requiredField.expression) {
					case null: !hasDefault;
					case Boolean(flag): flag;
					default: throw new UsageError('$label: expected literal boolean for required on "$kind.$fieldName"');
				};
				if (required && hasDefault)
					throw new UsageError('$label: required field "$kind.$fieldName" cannot also declare a default');

				var values = choices(findField(attr, "values"), label, '$kind.$fieldName', fieldType);
				if (values != null && defaultField != null) {
					var stray = strayLiteral(defaultField.expression, values);
					if (stray != null)
						throw new UsageError('$label: default of "$kind.$fieldName": ${Json.stringify(stray)} is not allowed, expected ${listed(values)}');
				}
				var descriptionField = findField(attr, "description");
				var description = switch (descriptionField == null ? null : descriptionField.expression) {
					case null: null;
					case Text(text): text;
					default: throw new UsageError('$label: expected literal description of "$kind.$fieldName"');
				};

				seenFields.set(fieldName, true);
				fields.push({
					name: fieldName,
					type: fieldType,
					required: required,
					hasDefault: hasDefault,
					values: values,
					description: description
				});
			}

			var parsedBlock:ParsedBlock = {
				kind: kind,
				labels: labels,
				children: children,
				fields: fields
			};
			blocks.push(parsedBlock);
			byKind.set(kind, parsedBlock);
		}

		for (block in blocks)
			for (field in block.fields) {
				var target = referenceKind(field.type);
				if (target != null && target != "" && !byKind.exists(target))
					throw new UsageError('$label: unknown block kind "$target" in the type of "${block.kind}.${field.name}"');
			}

		if (!byKind.exists(rootKind))
			throw new UsageError('$label: missing root block rule "$rootKind"');
		for (block in blocks)
			for (child in block.children)
				if (!byKind.exists(child))
					throw new UsageError('$label: unknown child block rule "$child" referenced by "${block.kind}"');

		return {root: rootKind, blocks: blocks, byKind: byKind};
	}

	/** The `values` of the field rule `name`, checked as `std.schema.Schema` checks them. */
	static function choices(field:Null<{name:String, expression:HxonExpr}>, label:String, name:String,
			type:String):Null<Array<String>> {
		if (field == null)
			return null;
		if (elementType(type) != "String")
			throw new UsageError('$label: only a String field can list its values, and "$name" is $type');
		var values:Array<String> = [];
		switch field.expression {
			case Items(items) if (items.length > 0):
				for (item in items)
					switch item {
						case Text(text):
							if (values.indexOf(text) >= 0)
								throw new UsageError('$label: duplicate value ${Json.stringify(text)} of "$name"');
							values.push(text);
						default:
							throw new UsageError('$label: expected literal strings in the values of "$name"');
					}
			default:
				throw new UsageError('$label: expected a list of at least one value for "$name"');
		}
		return values;
	}

	/** The first text a literal default can give that is not one of `values`. */
	static function strayLiteral(value:HxonExpr, values:Array<String>):Null<String>
		return switch value {
			case Text(text): values.indexOf(text) >= 0 ? null : text;
			case Items(items):
				var found:Null<String> = null;
				for (item in items)
					if (found == null)
						found = strayLiteral(item, values);
				found;
			case Conditional(_, then, otherwise):
				var found = strayLiteral(then, values);
				found != null ? found : strayLiteral(otherwise, values);
			default: null;
		};

	static function listed(values:Array<String>):String
		return (values.length == 1 ? "" : "one of ") + [for (value in values) Json.stringify(value)].join(", ");

	/** The doc comment of a field's struct member: its description, then the values it allows. */
	static function documentation(field:ParsedField):Null<String> {
		var parts:Array<String> = [], description = field.description, values = field.values;
		if (description != null && StringTools.trim(description) != "")
			parts.push(StringTools.trim(description));
		if (values != null)
			parts.push(values.length == 1 ? 'Always ${listed(values)}.' : 'One of ${listed(values).substr(7)}.');
		return parts.length == 0 ? null : StringTools.replace(~/\s+/g.replace(parts.join(" "), " "), "*/", "* /");
	}

	static function findField(block:RawBlock, name:String):Null<{name:String, expression:HxonExpr}> {
		for (field in block.fields)
			if (field.name == name)
				return field;
		return null;
	}

	static function knownType(type:String, depth:Int):Bool {
		if (depth >= 64)
			return false;
		if ((StringTools.startsWith(type, "List<") || StringTools.startsWith(type, "Null<"))
			&& StringTools.endsWith(type, ">"))
			return knownType(type.substr(5, type.length - 6), depth + 1);
		return switch type {
			case "String", "Bool", "Float", "Int", "Any", "Record", "reference": true;
			default: (StringTools.startsWith(type, "quantity:") && type.length > 9)
				|| (StringTools.startsWith(type, "reference:") && type.length > 10);
		};
	}

	/** A type without the `List<>` and `Null<>` around it. */
	static function elementType(type:String):String
		return StringTools.startsWith(type, "List<") || StringTools.startsWith(type, "Null<")
			? elementType(type.substr(5, type.length - 6)) : type;

	/** The block kind a reference type names, empty for a block of any kind, or null for a type of something else. */
	static function referenceKind(type:String):Null<String> {
		var element = elementType(type);
		if (element == "reference")
			return "";
		return StringTools.startsWith(element, "reference:") ? element.substr(10) : null;
	}

	static function parseNonNegativeInt(text:String):Null<Int> {
		if (text.length == 0)
			return null;
		for (i in 0...text.length) {
			var c = text.charCodeAt(i);
			if (c == null || c < 48 || c > 57)
				return null;
		}
		var value = Std.parseInt(text);
		return value != null && value >= 0 ? value : null;
	}

	static function isValidIdentifier(name:String):Bool {
		if (name.length == 0)
			return false;
		var first = name.charCodeAt(0);
		if (first == null || !(first == 95 || (first >= 65 && first <= 90) || (first >= 97 && first <= 122)))
			return false;
		for (i in 1...name.length) {
			var c = name.charCodeAt(i);
			if (c == null
				|| !(c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)))
				return false;
		}
		return true;
	}

	static function isValidHaxeFieldName(name:String):Bool
		return isValidIdentifier(name) && !RESERVED_IDENTIFIERS.exists(name);

	static function pascalCase(ident:String):String {
		var parts = ident.split("_");
		var out = new StringBuf();
		for (part in parts) {
			if (part.length == 0)
				continue;
			out.add(part.charAt(0).toUpperCase());
			if (part.length > 1)
				out.add(part.substr(1));
		}
		var result = out.toString();
		return result.length == 0 ? "Block" : result;
	}

	static function escapeStringLiteral(text:String):String {
		var out = new StringBuf();
		out.addChar('"'.code);
		for (i in 0...text.length) {
			var c = text.charCodeAt(i);
			if (c == null)
				continue;
			switch c {
				case 34: out.add('\\"');
				case 92: out.add("\\\\");
				case 10: out.add("\\n");
				case 13: out.add("\\r");
				case 9: out.add("\\t");
				default:
					if (c < 0x20) {
						out.add("\\x");
						out.add(StringTools.hex(c, 2).toLowerCase());
					} else
						out.addChar(c);
			}
		}
		out.addChar('"'.code);
		return out.toString();
	}
}

/**
 * The HXON grammar of `packages/document/src/Parser.hx`, which the build tool cannot use, less what a schema cannot hold: imports
 * and `defaults` blocks. The two accept the same schemas.
 */
private class HxonParser {
	final bytes:Bytes;
	final label:String;
	final ids:Map<String, Bool> = [];
	var pos = 0;
	var last = 0;

	public function new(source:String, label:String) {
		this.bytes = Bytes.ofString(source);
		this.label = label;
	}

	function fail(message:String):Dynamic
		throw new UsageError('$label: byte $pos: $message');

	inline function at(i:Int):Int
		return i < bytes.length ? bytes.get(i) : -1;

	inline function peek():Int
		return at(pos);

	inline function slice(start:Int):String
		return bytes.getString(start, pos - start);

	static inline function digit(c:Int):Bool
		return c >= 48 && c <= 57;

	static inline function letter(c:Int):Bool
		return c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

	/** What is at the cursor, for messages. */
	function found():String {
		if (peek() < 0)
			return "the end of the source";
		if (peek() == 34)
			return "a string";
		var end = pos;
		while (letter(at(end)) || digit(at(end)))
			end++;
		if (end == pos)
			end++;
		while (end < bytes.length && (at(end) & 192) == 128)
			end++;
		return '"' + bytes.getString(pos, end - pos) + '"';
	}

	function skip():Void {
		last = pos;
		while (true) {
			var c = peek();
			if (c == 32 || c == 9 || c == 10 || c == 13)
				pos++;
			else if (c == "/".code && at(pos + 1) == "/".code) {
				while (peek() >= 0 && peek() != 10 && peek() != 13)
					pos++;
			} else if (c == "/".code && at(pos + 1) == "*".code) {
				pos += 2;
				while (peek() != "*".code || at(pos + 1) != "/".code) {
					if (peek() < 0)
						fail("Unclosed comment");
					pos++;
				}
				pos += 2;
			} else
				break;
		}
	}

	function take(c:Int):Bool {
		if (peek() != c)
			return false;
		pos++;
		skip();
		return true;
	}

	function require(token:Int):Void {
		if (!take(token))
			fail('Expected "${String.fromCharCode(token)}", found ${found()}');
	}

	function name():String {
		if (!letter(peek()))
			fail('Expected a name, found ${found()}');
		var start = pos;
		while (letter(peek()) || digit(peek()))
			pos++;
		var value = slice(start);
		skip();
		return value;
	}

	function quoted():String {
		var start = pos++;
		while (peek() != 34) {
			if (peek() == 92)
				pos++;
			if (peek() < 0)
				fail("Unclosed string");
			pos++;
		}
		pos++;
		var raw = slice(start);
		var decoded:Dynamic;
		try {
			decoded = Json.parse(raw);
		} catch (_:haxe.Exception) {
			fail("Invalid string");
			return "";
		}
		if (!(decoded is String))
			fail("Invalid string");
		skip();
		return cast decoded;
	}

	/** Whether an ID may end here: at a space, a comment, a bracket, a comma or a string. */
	function idBoundary():Bool {
		var c = peek();
		if (c == "/".code)
			return at(pos + 1) == "/".code || at(pos + 1) == "*".code;
		return c <= 32 || c == 34 || c == "{".code || c == "}".code || c == "[".code || c == "]".code || c == "(".code
			|| c == ")".code || c == ",".code;
	}

	/** An ID after `#`, in a block's header or as a value. */
	function identity():String {
		var hash = pos++;
		var start = pos;
		if (digit(peek()) || (letter(peek()) && peek() != "_".code))
			while (digit(peek()) || letter(peek()) || peek() == "-".code)
				pos++;
		if (pos == start || !idBoundary()) {
			while (!idBoundary())
				pos++;
			var text = slice(hash);
			pos = hash;
			fail(text == "#" ? 'Empty block ID: write its name after "#"'
				: 'Invalid block ID "$text": use letters, digits, "-" and "_", starting with a letter or digit');
		}
		var id = slice(start);
		skip();
		return id;
	}

	public function parseDocument():Array<RawBlock> {
		var roots:Array<RawBlock> = [];
		skip();
		if (peek() < 0)
			fail("Empty HXON document");
		do {
			var start = pos;
			roots.push(block(start, name(), 0));
		} while (peek() >= 0);
		return roots;
	}

	function block(offset:Int, kind:String, depth:Int):RawBlock {
		if (depth >= 64)
			fail("Block nesting limit");
		var labels:Array<String> = [];
		while (peek() == 34)
			labels.push(quoted());
		if (kind == "import" && labels.length == 1 && peek() != "{".code && peek() != "#".code)
			fail("A schema is one file and cannot import");
		var id:Null<String> = null;
		if (peek() == "#".code) {
			var start = pos;
			id = identity();
			if (ids.exists(id)) {
				pos = start;
				fail('Duplicate block ID "#$id"');
			}
			ids.set(id, true);
		}
		var open = pos;
		if (peek() != "{".code)
			fail('Expected "{" to open $kind, found ${found()}');
		require("{".code);
		var seen:Map<String, Bool> = [];
		var fields:Array<{name:String, expression:HxonExpr}> = [];
		var children:Array<RawBlock> = [];
		while (!take("}".code)) {
			if (peek() < 0) {
				pos = open;
				fail('Unclosed $kind: missing the "}" for this "{"');
			}
			var keyStart = pos;
			var key = name();
			if (key == "defaults" && letter(peek()))
				fail("A schema cannot hold a defaults block: give the field a default");
			if (take("=".code)) {
				if (seen.exists(key))
					fail('Duplicate field "$key" in $kind');
				seen.set(key, true);
				var value = expression(0, 0);
				if (pos == last && letter(peek()))
					fail("Expected separator after expression");
				fields.push({name: key, expression: value});
			} else
				children.push(block(keyStart, key, depth + 1));
		}
		return {
			start: offset,
			kind: kind,
			labels: labels,
			id: id,
			fields: fields,
			children: children
		};
	}

	static inline final COMPARISON = 3;

	/** Tighter than any binary operator: what a prefix operator applies to. */
	static inline final UNARY = 6;

	/** The binary operator at the cursor, or an empty string. */
	function binaryOperator():String {
		var c = peek(), next = at(pos + 1);
		return switch c {
			case "+".code, "-".code, "*".code, "/".code: String.fromCharCode(c);
			case "<".code, ">".code: String.fromCharCode(c) + (next == "=".code ? "=" : "");
			case "=".code, "!".code if (next == "=".code): String.fromCharCode(c) + "=";
			case "&".code, "|".code if (next == c): c == "&".code ? "&&" : "||";
			default: "";
		};
	}

	static function precedence(op:String):Int
		return switch op {
			case "||": 1;
			case "&&": 2;
			case "==", "!=", "<", "<=", ">", ">=": COMPARISON;
			case "+", "-": 4;
			case "*", "/": 5;
			default: 0;
		};

	function expression(minimum:Int, depth:Int):HxonExpr {
		if (depth >= 64)
			fail("Expression nesting limit");
		var left = primary(depth), compared = false;
		while (true) {
			var op = binaryOperator(), p = precedence(op);
			if (p <= minimum)
				return left;
			if (p == COMPARISON) {
				if (compared)
					fail('Comparisons do not chain: join two with "&&"');
				compared = true;
			}
			pos += op.length;
			skip();
			left = Binary(op, left, expression(p, depth + 1));
		}
	}

	/** Whether another element follows before `close`. The comma after the last one is optional. */
	function another(close:Int):Bool
		return take(",".code) && peek() != close;

	/** The rest of `if (condition) value else value`, from the "(". */
	function conditional(depth:Int):HxonExpr {
		require("(".code);
		var condition = expression(0, depth + 1);
		require(")".code);
		var then = expression(0, depth + 1), start = pos;
		if (!letter(peek()) || name() != "else") {
			pos = start;
			fail('Expected "else" after the first value of an "if"');
		}
		return Conditional(condition, then, expression(0, depth + 1));
	}

	/** The arguments of a call, after its "(". */
	function callArguments(depth:Int):Array<HxonExpr> {
		var values:Array<HxonExpr> = [];
		if (!take(")".code)) {
			do {
				values.push(expression(0, depth + 1));
			} while (take(",".code));
			require(")".code);
		}
		return values;
	}

	function primary(depth:Int):HxonExpr {
		if (peek() == 34)
			return Text(quoted());
		if (peek() == "#".code)
			return Reference(identity());
		if (take("-".code))
			return Negative(expression(UNARY, depth + 1));
		if (take("!".code))
			return Not(expression(UNARY, depth + 1));
		if (take("(".code)) {
			var value = expression(0, depth + 1);
			require(")".code);
			return value;
		}
		if (take("[".code)) {
			var values:Array<HxonExpr> = [];
			if (!take("]".code)) {
				do {
					values.push(expression(0, depth + 1));
				} while (another("]".code));
				require("]".code);
			}
			return Items(values);
		}
		if (take("{".code)) {
			var entries:Map<String, HxonExpr> = [];
			if (!take("}".code)) {
				do {
					var key = name();
					if (entries.exists(key))
						fail('Duplicate record key $key');
					require("=".code);
					entries.set(key, expression(0, depth + 1));
				} while (another("}".code));
				require("}".code);
			}
			return Record(entries);
		}
		if (digit(peek())) {
			var start = pos;
			while (digit(peek()))
				pos++;
			if (peek() == ".".code) {
				pos++;
				if (!digit(peek()))
					fail("Expected decimal digits");
				while (digit(peek()))
					pos++;
			}
			if (peek() == "e".code || peek() == "E".code) {
				var following = at(pos + 1);
				if (digit(following) || following == "+".code || following == "-".code) {
					pos++;
					if (!digit(peek()))
						pos++;
					if (!digit(peek()))
						fail("Expected exponent digits");
					while (digit(peek()))
						pos++;
				}
			}
			var spelling = slice(start);
			if (letter(peek()))
				return Decimal(spelling, name());
			skip();
			return Decimal(spelling, "");
		}
		if (!letter(peek()))
			fail('Expected a value, found ${found()}');
		var key = name();
		return switch key {
			case "true": Boolean(true);
			case "false": Boolean(false);
			case "null": Nil;
			case "if" if (peek() == "(".code): conditional(depth);
			default:
				if (take("(".code))
					return Call(key, callArguments(depth));
				var path = [key];
				while (take(".".code))
					path.push(name());
				Path(path);
		};
	}
}
