package build.generator;

import std.text.StringBuilder;
import compiler.core.Diagnostic.CompileError;
import compiler.core.HxonParser;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import haxe.Json;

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
				return "Array<" + mapBaseType(unwrapType(schemaType)) + ">";
			if (StringTools.startsWith(schemaType, "Null<") && StringTools.endsWith(schemaType, ">")) {
				var inner = mapBaseType(unwrapType(schemaType));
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
					else if (StringTools.startsWith(schemaType, "quantity:") && schemaType.byteLength() > 9) {
						var quantityKind = schemaType.removePrefix("quantity:");
						var resolvedUnitTypes = unitTypes;
						var mapped = resolvedUnitTypes == null ? null : resolvedUnitTypes.get(quantityKind);
						if (mapped != null) {
							var split = mapped.splitOnceLast(".");
							var shortName = split == null ? mapped : split.after;
							var prior = shortToFull.get(shortName);
							if (prior != null && prior != mapped)
								throw new UsageError('$sourceLabel: unitTypes "$prior" and "$mapped" collide on short name "$shortName"');
							shortToFull.set(shortName, mapped);
							if (split != null && !split.before.isEmpty() && split.before != packageName)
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
		var roots = try new HxonParser(new SourceFile(label, source),
			Schema).parseFile().roots catch (error:CompileError)
			throw new UsageError('$label: byte ${error.diagnostic.span.start}: ${error.diagnostic.message}');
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
				switch labelsField.value.expression {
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
				switch childrenField.value.expression {
					case Items(items):
						for (item in items)
							switch item.expression {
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
				var fieldType = switch (typeField == null ? null : typeField.value.expression) {
					case Text(text): text;
					default: throw new UsageError('$label: missing literal type for "$kind.$fieldName"');
				};
				if (!knownType(fieldType, 0))
					throw new UsageError('$label: unknown type "$fieldType" on field "$kind.$fieldName"');

				var defaultField = findField(attr, "default");
				var hasDefault = defaultField != null;
				var requiredField = findField(attr, "required");
				var required = switch (requiredField == null ? null : requiredField.value.expression) {
					case null: !hasDefault;
					case Boolean(flag): flag;
					default: throw new UsageError('$label: expected literal boolean for required on "$kind.$fieldName"');
				};
				if (required && hasDefault)
					throw new UsageError('$label: required field "$kind.$fieldName" cannot also declare a default');

				var values = choices(findField(attr, "values"), label, '$kind.$fieldName', fieldType);
				if (values != null && defaultField != null) {
					var stray = strayLiteral(defaultField.value, values);
					if (stray != null)
						throw new UsageError('$label: default of "$kind.$fieldName": ${Json.stringify(stray)} is not allowed, expected ${listed(values)}');
				}
				var descriptionField = findField(attr, "description");
				var description = switch (descriptionField == null ? null : descriptionField.value.expression) {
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
	static function choices(field:Null<HxonField>, label:String, name:String,
			type:String):Null<Array<String>> {
		if (field == null)
			return null;
		if (elementType(type) != "String")
			throw new UsageError('$label: only a String field can list its values, and "$name" is $type');
		var values:Array<String> = [];
		switch field.value.expression {
			case Items(items) if (items.length > 0):
				for (item in items)
					switch item.expression {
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
	static function strayLiteral(value:HxonTerm, values:Array<String>):Null<String>
		return switch value.expression {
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
			parts.push(values.length == 1
				? 'Always ${listed(values)}.' : 'One of ${listed(values).removePrefix("one of ")}.');
		return parts.length == 0 ? null : StringTools.replace(~/\s+/g.replace(parts.join(" "), " "), "*/", "* /");
	}

	static function findField(block:HxonBlock, name:String):Null<HxonField> {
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
			return knownType(unwrapType(type), depth + 1);
		return switch type {
			case "String", "Bool", "Float", "Int", "Any", "Record", "reference": true;
			default: (StringTools.startsWith(type, "quantity:") && type.byteLength() > 9)
				|| (StringTools.startsWith(type, "reference:") && type.byteLength() > 10);
		};
	}

	/** The type inside `type`, a `List<>` or a `Null<>`. */
	static function unwrapType(type:String):String
		return type.removePrefix(StringTools.startsWith(type, "List<") ? "List<" : "Null<").removeSuffix(">");

	/** A type without the `List<>` and `Null<>` around it. */
	static function elementType(type:String):String
		return StringTools.startsWith(type, "List<") || StringTools.startsWith(type, "Null<")
			? elementType(unwrapType(type)) : type;

	/** The block kind a reference type names, empty for a block of any kind, or null for a type of something else. */
	static function referenceKind(type:String):Null<String> {
		var element = elementType(type);
		if (element == "reference")
			return "";
		return StringTools.startsWith(element, "reference:") ? element.removePrefix("reference:") : null;
	}

	static function parseNonNegativeInt(text:String):Null<Int> {
		if (text.isEmpty())
			return null;
		for (c in text.codePoints()) {
			if (c < 48 || c > 57)
				return null;
		}
		var value = Std.parseInt(text);
		return value != null && value >= 0 ? value : null;
	}

	static function isValidIdentifier(name:String):Bool {
		if (name.isEmpty())
			return false;
		var bytes = name.utf8Bytes(), first = bytes.get(0);
		if (!(first == 95 || (first >= 65 && first <= 90) || (first >= 97 && first <= 122)))
			return false;
		for (i in 1...bytes.length) {
			var c = bytes.get(i);
			if (!(c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)))
				return false;
		}
		return true;
	}

	static function isValidHaxeFieldName(name:String):Bool
		return isValidIdentifier(name) && !RESERVED_IDENTIFIERS.exists(name);

	static function pascalCase(ident:String):String {
		var parts = ident.split("_");
		var out = new StringBuilder();
		for (part in parts) {
			if (part.isEmpty())
				continue;
			var second = part.indexAfter(part.startIndex());
			out.append(part.slice(part.startIndex(), second).toUpperCase());
			out.append(part.slice(second));
		}
		var result = out.toString();
		return result.isEmpty() ? "Block" : result;
	}

	static function escapeStringLiteral(text:String):String {
		var out = new StringBuilder();
		out.appendChar('"'.code);
		for (c in text.codePoints()) {
			switch c {
				case 34: out.append('\\"');
				case 92: out.append("\\\\");
				case 10: out.append("\\n");
				case 13: out.append("\\r");
				case 9: out.append("\\t");
				default:
					if (c < 0x20) {
						out.append("\\x");
						out.append(StringTools.hex(c, 2).toLowerCase());
					} else
						out.appendChar(c);
			}
		}
		out.appendChar('"'.code);
		return out.toString();
	}
}
