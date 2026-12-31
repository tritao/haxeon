package std.schema;

import runtime.TypeInfo;
import runtime.TypeInfo.TypeInfoAnnotation;
import runtime.TypeInfo.TypeInfoAnnotationArgument;
import runtime.TypeInfo.TypeInfoDefault;
import runtime.TypeInfo.TypeInfoNode;
import runtime.TypeInfo.TypeInfoQuantity;
import std.collections.ReadonlyArray;
import std.document.Document;
import std.expression.Expression;
import std.json.Json;
import std.json.JsonValue;
import std.schema.Hxon;
import std.schema.Schema.BlockRule;
import std.schema.Schema.FieldRule;
import std.text.StringBuilder;

/**
 * Derives first-class HXON `Schema` contracts from Haxeon `TypeInfo` (and optional compile-time
 * `JsonSchema`) and exports deterministic canonical `.schema.hxon` text.
 */
class StructSchema {
	/**
	 * Build a `Schema` from a struct's `TypeInfo` descriptor.
	 *
	 * Supports `Int` vs `Float`, `Bool`, `String`, `Null<T>`, `Array<T>`, scalar abstracts,
	 * `Quantity`, `BlockHeader` hierarchies (child block arrays), literal field defaults,
	 * `@:Quantity`, `@:Range`, `@:Choice`, `@:Doc`, `@:Reference`, `@:Default`, `@:Labels`,
	 * `@:Block`, and `@:rename` annotations. When `jsonSchema` (from `std.wire.JsonSchema.of<T>()`) is
	 * supplied, raw-value `enum:String` choices and doc comments are also inferred automatically.
	 */
	public static function fromTypeInfo(info:TypeInfo, ?rootKind:String,
			?jsonSchema:JsonValue):Result<Schema, String> {
		final root = rootKind ?? blockKindAnnotation(info.annotationValues) ?? shortName(info.name);
		if (!Hxon.identifier(root)) return Err('Invalid root block kind "$root"');
		final rules:Map<String, BlockRule> = [];
		final kindSources:Map<String, String> = [];
		_ = try deriveBlock(root, info.type, info.fields, info.annotationValues, jsonSchema, rules, kindSources,
			TypeInfo.recordFields(info));
		for (kind => rule in rules) {
			for (name => field in rule.fields) {
				final target = Schema.referenceKind(field.type);
				if (target != null && target != "" && !rules.exists(target))
					return Err('Unknown block kind $target in the type of $kind.$name');
			}
		}
		return Ok(Schema.ofRules(root, rules));
	}

	/** Export `schema` as deterministic canonical `.schema.hxon` source text. */
	public static function exportHxon(schema:Schema):String {
		final out = new StringBuilder();
		out.append('schema ${Json.print(Text(schema.root))} {\n');
		for (kind in schema.kinds()) {
			final rule = schema.rule(kind);
			if (rule == null) continue;
			out.append('  block ${Json.print(Text(kind))} {\n');
			if (rule.labels != null) out.append('    labels = ${rule.labels}\n');
			if (rule.children.length > 0) {
				final children = [for (child in rule.children) Json.print(Text(child))].join(", ");
				out.append('    children = [$children]\n');
			}
			for (name => field in rule.fields) {
				out.append('    field ${Json.print(Text(name))} {\n');
				out.append('      type = ${Json.print(Text(field.type))}\n');
				if (!field.required && field.fallback == null) out.append('      required = false\n');
				if (field.fallback != null) out.append('      default = ${formatExpression(field.fallback)}\n');
				if (field.values != null) {
					final listed = [for (v in field.values) Json.print(Text(v))].join(", ");
					out.append('      values = [$listed]\n');
				}
				final outMin:Null<Float> = field.min ?? field.range?.min;
				final outMax:Null<Float> = field.max ?? field.range?.max;
				final outMinUnit:Null<String> = field.minUnit ?? field.range?.canonicalUnit;
				final outMaxUnit:Null<String> = field.maxUnit ?? field.range?.canonicalUnit;
				if (outMin != null) out.append('      min = ${formatBound(outMin, outMinUnit)}\n');
				if (outMax != null) out.append('      max = ${formatBound(outMax, outMaxUnit)}\n');
				if (field.description != null)
					out.append('      description = ${Json.print(Text(field.description))}\n');
				out.append('    }\n');
			}
			out.append('  }\n');
		}
		out.append('}\n');
		final raw = out.toString();
		return switch Document.parse(raw) {
			case Ok(doc): switch doc.format() {
					case Ok(formatted): formatted.source;
					case Err(_): raw;
				}
			case Err(_): raw;
		}
	}

	/** Render an HXON `Expression` back into valid HXON syntax. */
	public static function formatExpression(expr:Expression):String return formatExpr(expr, 0);

	static function deriveBlock(kind:String, structType:String, fields:ReadonlyArray<TypeInfoNode>,
			annotations:ReadonlyArray<TypeInfoAnnotation>, jsonObj:Null<JsonValue>, rules:Map<String, BlockRule>,
			kindSources:Map<String, String>,
			records:Map<String, ReadonlyArray<TypeInfoNode>>):Result<Void, String> {
		final existing = kindSources.get(kind);
		if (existing != null) {
			if (existing == structType) return Ok();
			return Err('Conflicting block definitions for kind "$kind"');
		}
		kindSources.set(kind, structType);
		final labels = try labelsAnnotation(annotations, kind);
		final fieldRules:Map<String, FieldRule> = [];
		final children:Array<String> = [];
		final pending:Array<{kind:String, node:TypeInfoNode, jsonObj:Null<JsonValue>}> = [];
		final jsonProps = jsonObj?.field("properties");
		for (field in fields) {
			if (field.name == "header" && isBlockHeader(field)) continue;
			final externalName = try fieldExternalName(kind, field);
			final childNode = childBlockElement(field, records);
			if (childNode != null) {
				if (!Hxon.identifier(externalName)) return Err('Invalid child block kind "$externalName" in $kind');
				if (children.contains(externalName) || fieldRules.exists(externalName))
					return Err('Duplicate member "$externalName" in $kind');
				children.push(externalName);
				final childJson = jsonProps?.field(externalName)?.field("items");
				pending.push({kind: externalName, node: childNode, jsonObj: childJson});
				continue;
			}
			if (!Hxon.identifier(externalName)) return Err('Invalid field name "$externalName" in $kind');
			if (fieldRules.exists(externalName) || children.contains(externalName))
				return Err('Duplicate field "$kind.$externalName"');
			final rule = try deriveField(kind, externalName, field, jsonProps?.field(externalName));
			fieldRules.set(externalName, rule);
		}
		rules.set(kind, {fields: fieldRules, children: children, labels: labels});
		for (child in pending) {
			_ = try deriveBlock(child.kind, child.node.type, records.get(child.node.type) ?? child.node.fields,
				child.node.annotationValues, child.jsonObj, rules, kindSources, records);
		}
		return Ok();
	}

	static function deriveField(kind:String, externalName:String, field:TypeInfoNode,
			jsonField:Null<JsonValue>):Result<FieldRule, String> {
		final qualified = '$kind.$externalName';
		final anns = field.annotationValues;
		final quantity = try quantityAnnotation(anns, qualified);
		final ref = try referenceAnnotation(anns, qualified);
		if (quantity != null && ref != null)
			return Err('Field $qualified cannot have both @:Quantity and @:Reference');
		final range = try rangeAnnotation(anns, qualified);
		final explicitChoices = try choiceAnnotation(anns, qualified);
		final defaultExprText = defaultAnnotation(anns);

		// Unwrap Null<>, Array<>, and scalar abstracts (detecting H5 physical quantity types and closed string enums).
		var cur = field;
		final wrappers:Array<String> = [];
		var topNullable = false;
		var first = true;
		var typeQuantity:Null<TypeInfoQuantity> = null;
		var typeEnumValues:Null<ReadonlyArray<String>> = null;
		while (true) {
			final t = cur.type;
			if (t.startsWith("Null<") && t.endsWith(">")) {
				final elem = findArgument(cur, "element");
				if (elem == null) break;
				if (first) topNullable = true;
				wrappers.push("Null");
				cur = elem;
				first = false;
			} else if (t.startsWith("Array<") && t.endsWith(">")) {
				final elem = findArgument(cur, "element");
				if (elem == null) break;
				wrappers.push("List");
				cur = elem;
				first = false;
			} else if (t.startsWith("abstract:")) {
				if (typeEnumValues == null && cur.enumValues != null && cur.enumValues.length > 0)
					typeEnumValues = cur.enumValues;
				if (cur.quantity != null) {
					typeQuantity = cur.quantity;
					break;
				}
				final rep = findArgument(cur, "representation");
				if (rep == null) break;
				cur = rep;
			} else {
				break;
			}
		}

		// Prefer explicit @:Doc, then the field's own doc comment from TypeInfo, then jsonSchema description
		// (without inheriting Quantity/unit type docs onto undocumented fields).
		final doc:Null<String> = docAnnotation(anns) ?? field.doc
			?? (isQuantityStruct(cur) || typeQuantity != null ? null : jsonDescription(jsonField));

		final effectiveQuantity = typeQuantity != null
			? {dimension: typeQuantity.dimension, unit: quantity?.unit ?? typeQuantity.canonicalUnit} : quantity;
		if (typeQuantity != null && ref != null)
			return Err('Field $qualified cannot combine physical quantity type with @:Reference');

		final leafType = typeQuantity != null
			? "quantity:" + typeQuantity.dimension : try resolveLeafType(cur, qualified, effectiveQuantity, ref);
		var resolvedType = leafType;
		var wi = wrappers.length;
		while (wi-- > 0) resolvedType = wrappers[wi] + "<" + resolvedType + ">";
		if (!Schema.knownType(resolvedType)) return Err('Unknown type $resolvedType for $qualified');

		final elemType = Schema.elementType(resolvedType);

		// Resolve allowed string choices: explicit @:Choice overrides TypeInfo enumValues and JSON Schema enum.
		var values:Null<ReadonlyArray<String>> = null;
		if (explicitChoices != null) {
			if (elemType != "String")
				return Err('Only a String field can list its values, and $qualified is $resolvedType');
			values = explicitChoices;
		} else if (elemType == "String") {
			if (typeEnumValues != null && typeEnumValues.length > 0) {
				values = typeEnumValues;
			} else if (jsonField != null) {
				final inferred = jsonStringEnum(jsonField);
				if (inferred != null && inferred.length > 0) values = inferred;
			}
		}

		// Resolve numeric bounds: explicit @:Range overrides JSON Schema minimum/maximum.
		final min:Null<Float> = range != null ? range.min : jsonBound(jsonField, "minimum");
		final max:Null<Float> = range != null ? range.max : jsonBound(jsonField, "maximum");
		if (min != null || max != null) {
			if (!Schema.isNumericType(elemType))
				return Err('Only a numeric field can declare min/max bounds, and $qualified is $resolvedType');
			if (min != null && max != null && min > max)
				return Err('Invalid range for $qualified: min ($min) exceeds max ($max)');
		}

		// Resolve default expression and required flag.
		var fallback:Null<Expression> = null;
		var required = !topNullable;
		if (defaultExprText != null) {
			fallback = try parseExpression(defaultExprText, qualified);
			required = false;
		} else if (field.defaultValue != null) {
			fallback = try defaultToExpression(field.defaultValue, elemType, effectiveQuantity, qualified);
			required = false;
		} else if (field.hasDefault) {
			// Only the record's decoder computes it.
			required = false;
		}

		if (values != null && fallback != null) {
			final stray = Schema.strayDefault(fallback, values);
			if (stray != null) return Err('Default of $qualified: ' + Schema.describeUnlisted(stray, values));
		}
		if (fallback != null && (min != null || max != null) && (elemType == "Int" || elemType == "Float")) {
			final boundErr = Schema.outOfRangeDefault(fallback, min, max);
			if (boundErr != null) return Err('Default of $qualified: $boundErr');
		}

		final fieldRange:Null<Schema.FieldRange> = (min != null && max != null && typeQuantity != null)
			? {min: min, max: max, canonicalUnit: typeQuantity.canonicalUnit} : null;
		final minUnit:Null<String> = (fieldRange == null && min != null && typeQuantity != null)
			? typeQuantity.canonicalUnit : null;
		final maxUnit:Null<String> = (fieldRange == null && max != null && typeQuantity != null)
			? typeQuantity.canonicalUnit : null;

		return Ok({
			type: resolvedType,
			required: required,
			fallback: fallback,
			values: values,
			min: fieldRange != null ? null : min,
			max: fieldRange != null ? null : max,
			minUnit: minUnit,
			maxUnit: maxUnit,
			description: doc,
			range: fieldRange
		});
	}

	static function resolveLeafType(cur:TypeInfoNode, qualified:String,
			quantity:Null<{dimension:String, unit:Null<String>}>, ref:Null<String>):Result<String, String> {
		final t = cur.type;
		if (t == "enum:std.json.JsonValue<>" || t == "enum:JsonValue<>") {
			if (quantity != null) return Err('@:Quantity on $qualified cannot be used on JsonValue');
			if (ref != null) return Err('@:Reference on $qualified cannot be used on JsonValue');
			return Ok("Any");
		}
		if (isQuantityStruct(cur)) {
			if (quantity == null) return Err('Quantity field $qualified requires @:Quantity("dimension")');
			return Ok("quantity:" + quantity.dimension);
		}
		if (t == "Float" || t == "native-scalar:f32") {
			if (ref != null) return Err('@:Reference on $qualified requires a String field');
			return Ok(quantity != null ? "quantity:" + quantity.dimension : "Float");
		}
		if (t == "Int" || t == "native-scalar:i8" || t == "native-scalar:u8" || t == "native-scalar:i16"
			|| t == "native-scalar:u16" || t == "native-scalar:i32" || t == "native-scalar:u32") {
			if (quantity != null)
				return Err('@:Quantity on $qualified requires Float, Quantity, or a Float-backed abstract');
			if (ref != null) return Err('@:Reference on $qualified requires a String field');
			return Ok("Int");
		}
		if (t == "Bool") {
			if (quantity != null) return Err('@:Quantity on $qualified cannot be used on Bool');
			if (ref != null) return Err('@:Reference on $qualified cannot be used on Bool');
			return Ok("Bool");
		}
		if (t == "String") {
			if (quantity != null) return Err('@:Quantity on $qualified cannot be used on String');
			if (ref != null) return Ok(ref == "" ? "reference" : "reference:" + ref);
			return Ok("String");
		}
		// The bind shape and the generated decoder check the fields of an anonymous structure, as of a struct.
		if (t.startsWith("class:") || t.startsWith("$anon:")) {
			if (quantity != null) return Err('@:Quantity on $qualified cannot be used on a nested record');
			if (ref != null) return Err('@:Reference on $qualified cannot be used on a nested record');
			return Ok("Record");
		}
		return Ok(t);
	}

	static function defaultToExpression(def:TypeInfoDefault, elemType:String,
			quantity:Null<{dimension:String, unit:Null<String>}>, qualified:String):Result<Expression, String> {
		return switch def.type {
			case "Null": Ok(Nil);
			case "Bool":
				final flag:Null<Bool> = def.value;
				flag == null ? Err('Invalid Bool default on $qualified') : Ok(Boolean(flag));
			case "String":
				final text:Null<String> = def.value;
				text == null ? Err('Invalid String default on $qualified') : Ok(Text(text));
			case "Int":
				final n:Null<Int> = def.value;
				if (n == null) return Err('Invalid Int default on $qualified');
				if (elemType.startsWith("quantity:")) {
					final unit = quantity?.unit;
					if (unit == null || unit == "")
						return Err('Quantity field $qualified has a numeric default without a unit; specify unit in @:Quantity("${quantity?.dimension ?? ""}", "mm") or use @:Default("...")');
					return Ok(numberExpression(n * 1.0, unit));
				}
				Ok(intExpression(n));
			case "Float":
				final n:Null<Float> = def.value;
				if (n == null || !n.isFinite()) return Err('Invalid Float default on $qualified');
				if (elemType.startsWith("quantity:")) {
					final unit = quantity?.unit;
					if (unit == null || unit == "")
						return Err('Quantity field $qualified has a numeric default without a unit; specify unit in @:Quantity("${quantity?.dimension ?? ""}", "mm") or use @:Default("...")');
					return Ok(numberExpression(n, unit));
				}
				Ok(numberExpression(n, ""));
			default: Err('Unsupported default type "${def.type}" on $qualified');
		}
	}

	static function intExpression(n:Int):Expression {
		if (n < 0) {
			final wide:Int64 = n;
			final abs:Int64 = -wide;
			return Negative(Decimal('$abs', ""));
		}
		return Decimal('$n', "");
	}

	static function numberExpression(n:Float, suffix:String):Expression {
		if (n < 0) return Negative(Decimal(formatNumber(-n), suffix));
		return Decimal(formatNumber(n), suffix);
	}

	static function parseExpression(exprText:String, qualified:String):Result<Expression, String> {
		return switch Document.parse('a { x = $exprText }') {
			case Ok(doc):
				final field = doc.roots[0].field("x");
				field == null ? Err('Invalid @:Default expression on $qualified') : Ok(field.expression);
			case Err(problem): Err('Invalid @:Default expression on $qualified: ${problem.message}');
		}
	}

	/** Whether `field` is `Array<ChildStruct>` where `ChildStruct` declares `header:BlockHeader`. */
	static function childBlockElement(field:TypeInfoNode,
			records:Map<String, ReadonlyArray<TypeInfoNode>>):Null<TypeInfoNode> {
		if (!field.type.startsWith("Array<") || !field.type.endsWith(">")) return null;
		final elem = findArgument(field, "element");
		// A typedef of a structure is a record list even with a `header`, as `Embed.hxon` reads it.
		if (elem == null || isStructure(elem)) return null;
		final fields = elem.recursive ? records.get(elem.type) : elem.fields;
		if (fields == null) return null;
		for (f in fields) {
			if (f.name == "header" && isBlockHeader(f)) return elem;
		}
		return null;
	}

	internal static function isBlockHeader(node:TypeInfoNode):Bool {
		return node.type == "class:std.schema.BlockHeader<>" || node.type == "class:BlockHeader<>";
	}

	/** Whether `node` is an anonymous structure, inline or through a typedef. */
	internal static function isStructure(node:TypeInfoNode):Bool
		return node.type.startsWith("$anon:");

	static function isQuantityStruct(node:TypeInfoNode):Bool {
		return node.type == "class:std.schema.Quantity<>" || node.type == "class:Quantity<>";
	}

	static function findArgument(node:TypeInfoNode, name:String):Null<TypeInfoNode> {
		for (arg in node.arguments) {
			if (arg.name == name) return arg;
		}
		return null;
	}

	static function shortName(name:String):String
		return name.splitOnceLast(".")?.after ?? name;

	static function findAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>, name:String):Null<TypeInfoAnnotation> {
		for (ann in anns) {
			if (shortName(ann.name) == name) return ann;
		}
		return null;
	}

	static function argString(ann:TypeInfoAnnotation, names:Array<String>, index:Int = 0):Null<String> {
		for (preferred in names) {
			for (arg in ann.arguments) {
				if (arg.name == preferred) return asString(arg);
			}
		}
		return index < ann.arguments.length ? asString(ann.arguments[index]) : null;
	}

	static function argFloat(ann:TypeInfoAnnotation, names:Array<String>, index:Int):Null<Float> {
		for (preferred in names) {
			for (arg in ann.arguments) {
				if (arg.name == preferred) return asFloat(arg);
			}
		}
		return index < ann.arguments.length ? asFloat(ann.arguments[index]) : null;
	}

	static function argInt(ann:TypeInfoAnnotation, names:Array<String>, index:Int = 0):Null<Int> {
		for (preferred in names) {
			for (arg in ann.arguments) {
				if (arg.name == preferred) return asInt(arg);
			}
		}
		return index < ann.arguments.length ? asInt(ann.arguments[index]) : null;
	}

	static function asString(arg:TypeInfoAnnotationArgument):Null<String> {
		if (arg.type != "String" && arg.type != "Null<String>") return null;
		final raw:Null<String> = arg.value;
		return raw;
	}

	static function asFloat(arg:TypeInfoAnnotationArgument):Null<Float> {
		if (arg.type == "Int" || arg.type == "Null<Int>") {
			final raw:Null<Int> = arg.value;
			return raw == null ? null : raw * 1.0;
		}
		if (arg.type == "Float" || arg.type == "Null<Float>" || arg.type.startsWith("abstract:")) {
			final raw:Null<Float> = arg.value;
			return raw;
		}
		return null;
	}

	static function asInt(arg:TypeInfoAnnotationArgument):Null<Int> {
		if (arg.type != "Int" && arg.type != "Null<Int>") return null;
		final raw:Null<Int> = arg.value;
		return raw;
	}

	static function blockKindAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>):Null<String> {
		final ann = findAnnotation(anns, "Block");
		return ann == null ? null : argString(ann, ["kind", "name", "value"], 0);
	}

	static function labelsAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			kind:String):Result<Null<Int>, String> {
		final ann = findAnnotation(anns, "Labels");
		if (ann == null) return Ok(null);
		final count = argInt(ann, ["count", "value"], 0);
		if (count == null || count < 0) return Err('Invalid @:Labels count on $kind');
		return Ok(count);
	}

	static function quantityAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			qualified:String):Result<Null<{
				dimension:String,
				unit:Null<String>
			}>, String> {
		final ann = findAnnotation(anns, "Quantity");
		if (ann == null) return Ok(null);
		final dim = argString(ann, ["dimension", "dim", "value"], 0);
		if (dim == null || dim.trim() == "") return Err('Empty dimension in @:Quantity on $qualified');
		final unit = argString(ann, ["unit", "defaultUnit"], 1);
		return Ok({dimension: dim.trim(), unit: unit == null || unit.trim() == "" ? null : unit.trim()});
	}

	static function referenceAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			qualified:String):Result<Null<String>, String> {
		final ann = findAnnotation(anns, "Reference");
		if (ann == null) return Ok(null);
		final kind = argString(ann, ["kind", "target", "value"], 0);
		if (kind == null) return Ok("");
		final trimmed = kind.trim();
		if (trimmed != "" && !Hxon.identifier(trimmed))
			return Err('Invalid reference block kind "$trimmed" in @:Reference on $qualified');
		return Ok(trimmed);
	}

	static function rangeAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			qualified:String):Result<Null<{
				min:Null<Float>,
				max:Null<Float>
			}>, String> {
		final ann = findAnnotation(anns, "Range");
		if (ann == null) return Ok(null);
		final min = argFloat(ann, ["min", "floor"], 0);
		final max = argFloat(ann, ["max", "ceiling"], 1);
		if (min != null && !min.isFinite()) return Err('Non-finite min in @:Range on $qualified');
		if (max != null && !max.isFinite()) return Err('Non-finite max in @:Range on $qualified');
		return Ok({min: min, max: max});
	}

	static function choiceAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			qualified:String):Result<Null<Array<String>>, String> {
		final ann = findAnnotation(anns, "Choice");
		if (ann == null) return Ok(null);
		final raw = argString(ann, ["values", "options", "choices", "value"], 0);
		if (raw == null || raw.trim() == "") return Err('Expected non-empty values in @:Choice on $qualified');
		final result:Array<String> = [];
		for (part in raw.split(",")) {
			final trimmed = part.trim();
			if (trimmed == "") return Err('Empty option in @:Choice on $qualified');
			if (result.contains(trimmed))
				return Err('Duplicate value ${Json.print(Text(trimmed))} in @:Choice on $qualified');
			result.push(trimmed);
		}
		return Ok(result);
	}

	static function docAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>):Null<String> {
		final ann = findAnnotation(anns, "Doc");
		return ann == null ? null : argString(ann, ["text", "description", "value"], 0);
	}

	static function defaultAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>):Null<String> {
		final ann = findAnnotation(anns, "Default");
		return ann == null ? null : argString(ann, ["expression", "value"], 0);
	}

	internal static function effectiveFieldName(field:TypeInfoNode):String {
		return switch renameAnnotation(field.annotationValues, field.name) {
			case Ok(renamed) if (renamed != null): renamed;
			default: field.name;
		}
	}

	static function fieldExternalName(kind:String, field:TypeInfoNode):Result<String, String> {
		final renamed = try renameAnnotation(field.annotationValues, '$kind.${field.name}');
		return Ok(renamed ?? field.name);
	}

	static function renameAnnotation(anns:ReadonlyArray<TypeInfoAnnotation>,
			qualified:String):Result<Null<String>, String> {
		var renamed:Null<String> = null;
		for (ann in anns) {
			final name = shortName(ann.name);
			if (name != "rename" && name != "name") continue;
			if (renamed != null) return Err('Duplicate @:$name annotation on $qualified');
			final value = argString(ann, ["name", "value"], 0);
			if (value == null || value.trim() == "") return Err('Empty @:$name value on $qualified');
			renamed = value;
		}
		return Ok(renamed);
	}

	/** Unwrap `anyOf: [inner, {"type":"null"}]` and `items` to reach the element JSON Schema node. */
	static function unwrapJsonElement(node:JsonValue):JsonValue {
		var cur = node;
		while (true) {
			final anyOf = cur.field("anyOf")?.asList();
			if (anyOf != null) {
				var nonNull:Null<JsonValue> = null;
				for (branch in anyOf) {
					if (branch.field("type")?.asText() != "null") {
						nonNull = branch;
						break;
					}
				}
				if (nonNull != null) {
					cur = nonNull;
					continue;
				}
			}
			final items = cur.field("items");
			if (items != null) {
				cur = items;
				continue;
			}
			return cur;
		}
	}

	static function jsonStringEnum(node:JsonValue):Null<Array<String>> {
		final elem = unwrapJsonElement(node);
		final list = elem.field("enum")?.asList();
		if (list == null || list.length == 0) return null;
		final values:Array<String> = [];
		for (item in list) {
			final text = item.asText();
			if (text == null) return null;
			if (!values.contains(text)) values.push(text);
		}
		return values;
	}

	static function jsonDescription(node:Null<JsonValue>):Null<String> {
		if (node == null) return null;
		return node.field("description")?.asText() ?? unwrapJsonElement(node).field("description")?.asText();
	}

	static function jsonBound(node:Null<JsonValue>, keyword:String):Null<Float> {
		if (node == null) return null;
		final value = node.field(keyword) ?? unwrapJsonElement(node).field(keyword);
		return value?.asNumber();
	}

	static function precedence(op:String):Int {
		return switch op {
			case "||": 1;
			case "&&": 2;
			case "==" | "!=" | "<" | "<=" | ">" | ">=" | "in": 3;
			case "+" | "-": 4;
			case "*" | "/": 5;
			default: 0;
		}
	}

	static function formatExpr(expr:Expression, parentPrec:Int):String {
		return switch expr {
			case Decimal(spelling, suffix): spelling + suffix;
			case Text(value): Json.print(Text(value));
			case Boolean(value): value ? "true" : "false";
			case Nil: "null";
			case Path(parts): parts.join(".");
			case Reference(id): "#" + id;
			case ReferencePath(id, parts): "#" + id + "." + parts.join(".");
			case Items(values): "[" + [for (v in values) formatExpr(v, 0)].join(", ") + "]";
			case Record(fields): "{" + [for (k => v in fields) k + " = " + formatExpr(v, 0)].join(", ") + "}";
			case Call(name, args): name + "(" + [for (a in args) formatExpr(a, 0)].join(", ") + ")";
			case Negative(operand):
				final inner = formatExpr(operand, 6);
				final text = operand.match(Negative(_)) ? '-($inner)' : '-$inner';
				parentPrec > 6 ? '($text)' : text;
			case Not(operand):
				final text = "!" + formatExpr(operand, 6);
				parentPrec > 6 ? '($text)' : text;
			case Binary(op, left, right):
				final p = precedence(op);
				final leftPrec = p == 3 ? p + 1 : p;
				final text = formatExpr(left, leftPrec) + " " + op + " " + formatExpr(right, p + 1);
				p < parentPrec ? '($text)' : text;
			case Conditional(cond, then, otherwise):
				final text = 'if (${formatExpr(cond, 0)}) ${formatExpr(then, 0)} else ${formatExpr(otherwise, 0)}';
				parentPrec > 0 ? '($text)' : text;
		}
	}

	static function formatBound(n:Float, unit:Null<String>):String {
		return unit == null || unit == "" ? formatNumber(n) : formatNumber(n) + unit;
	}

	internal static function formatNumber(n:Float):String {
		if (n == 0.0) return "0";
		if (n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0) return '${n.toInt()}';
		return '$n';
	}
}
