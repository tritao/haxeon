package std.schema;

import runtime.TypeInfo;
import std.document.Block;
import std.document.Document;
import std.document.ImportResolver;
import std.expression.Context;
import std.expression.Units;
import std.expression.Value;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

internal enum BindShape {
	Scalar;
	FloatAbstract;
	QuantityAbstract(dimension:String, canonicalUnit:String);
	Record(type:String, fields:Map<String, BindShape>);
	Recursive(type:String);
	Nullable(element:BindShape);
	ListOf(element:BindShape);

	/** A field with a default, which the generated reader gives it when the document omits it. */
	Defaulted(element:BindShape);
}

/** Serialize a plain record as a single HXON block. Use one authoritative schema per call. */
@:generic function encode<T>(value:T, ?schema:Schema, ?context:Context):Result<String, String> {
	final contract = schema ?? try Schema.derive<T>();
	final built = buildBindShape<T>();
	final ctx = context ?? (built.hasQuantities ? Units.si() : new Context());
	final json = try {
		Json.encode(value);
	} catch (error:Exception) {
		return Err(error.message);
	}
	return render(contract, json, built.shape, built.records, ctx, built.hasQuantities);
}

/** Resolve one HXON block into a typed record, including schema defaults and expressions. */
@:generic function decode<T>(source:String, ?schema:Schema, ?context:Context):Result<T, String> {
	final contract = schema ?? try Schema.derive<T>();
	final built = buildBindShape<T>();
	final ctx = context ?? (built.hasQuantities ? Units.si() : new Context());
	final tree = try payload(contract, source, ctx, built.hasQuantities);
	final adapted = try adaptForBind(tree, built.shape, built.records, ctx);
	return decodeTree<T>(adapted, contract.root, built.shape, built.records);
}

/**
 * Derive a schema directly from struct `T` (via `Schema.fromStruct`) and bind an HXON source
 * document into a typed `Binding<T>` with full provenance, validation, and lossless editing.
 */
@:generic function bindStruct<T>(source:String, ?context:Context, ?path:(Block) -> String,
		?rootKind:String):Result<Binding<T>, String> {
	final info = typeInfo<T>();
	final schema = try Schema.fromStruct(info, rootKind);
	final built = buildBindShapeFromInfo(info);
	final ctx = context ?? (built.hasQuantities ? Units.si() : new Context());
	final doc = switch Document.parse(source) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	return bindDocumentWithInfo<T>(doc, schema, ctx, path ?? HxonPath.blockPath, info, built);
}

/**
 * Derive a schema directly from struct `T` and bind a multi-file HXON document with `import`
 * directives into a typed `Binding<T>`.
 */
@:generic function bindStructWithImports<T>(source:String, @:escaping resolve:ImportResolver, ?context:Context,
		?path:(Block) -> String, ?rootKind:String, sourcePath:String = ""):Result<Binding<T>, String> {
	final info = typeInfo<T>();
	final schema = try Schema.fromStruct(info, rootKind);
	final built = buildBindShapeFromInfo(info);
	final ctx = context ?? (built.hasQuantities ? Units.si() : new Context());
	final doc = switch Document.parseWithImports(source, resolve, sourcePath) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	return bindDocumentWithInfo<T>(doc, schema, ctx, path ?? HxonPath.blockPath, info, built);
}

/** Derive a schema directly from struct `T` and bind a parsed `Document` into a typed `Binding<T>`. */
@:generic function bindStructDocument<T>(doc:Document, ?context:Context, ?path:(Block) -> String,
		?rootKind:String):Result<Binding<T>, String> {
	final info = typeInfo<T>();
	final schema = try Schema.fromStruct(info, rootKind);
	final built = buildBindShapeFromInfo(info);
	final ctx = context ?? (built.hasQuantities ? Units.si() : new Context());
	return bindDocumentWithInfo<T>(doc, schema, ctx, path ?? HxonPath.blockPath, info, built);
}

/** Bind a complete HXON hierarchy to a typed snapshot, retaining its source and reference graph. */
@:generic function bind<T>(source:String, schema:Schema, context:Context,
		path:(Block) -> String):Result<Binding<T>, String> {
	final doc = switch Document.parse(source) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	return bindDocument<T>(doc, schema, context, path);
}

/**
 * Bind a document and the files it imports as one hierarchy. `resolve` supplies the text of each file from its path, relative to
 * the document or continuing `sourcePath` when given; the host decides what a path means and which it allows.
 */
@:generic function bindWithImports<T>(source:String, schema:Schema, context:Context, path:(Block) -> String,
		@:escaping resolve:ImportResolver, sourcePath:String = ""):Result<Binding<T>, String> {
	final doc = switch Document.parseWithImports(source, resolve, sourcePath) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	return bindDocument<T>(doc, schema, context, path);
}

/** Bind a parsed document to a typed snapshot. */
@:generic function bindDocument<T>(doc:Document, schema:Schema, context:Context,
		path:(Block) -> String):Result<Binding<T>, String> {
	final info = typeInfo<T>();
	return bindDocumentWithInfo<T>(doc, schema, context, path, info, buildBindShapeFromInfo(info));
}

@:generic internal function bindDocumentWithInfo<T>(doc:Document, schema:Schema, context:Context,
		path:(Block) -> String,
		info:TypeInfo, built:{
			shape:BindShape,
			records:Map<String, Map<String, BindShape>>,
			hasQuantities:Bool
		}):Result<Binding<T>, String> {
	final rootHeader = hasBlockHeaderFields(info.fields);
	final headerKinds = collectHeaderKinds(schema.root, info, rootHeader);
	return Binding.build(doc, schema, context, path, tree -> switch adaptForBind(tree, built.shape, built.records,
		context) {
			case Ok(adapted): decodeTree<T>(adapted, schema.root, built.shape, built.records);
			case Err(message): Err(message);
		}, null, null, null, headerKinds, rootHeader);
}

@:generic internal function buildBindShape<T>():{
	shape:BindShape,
	records:Map<String, Map<String, BindShape>>,
	hasQuantities:Bool
} {
	return buildBindShapeFromInfo(typeInfo<T>());
}

internal function hasBlockHeaderFields(fields:std.collections.ReadonlyArray<runtime.TypeInfo.TypeInfoNode>):Bool {
	for (f in fields) {
		if (f.name == "header" && StructSchema.isBlockHeader(f)) return true;
	}
	return false;
}

internal function collectHeaderKinds(rootKind:String, info:TypeInfo, rootHeader:Bool):Map<String, Bool> {
	final rootFields = info.fields;
	final result:Map<String, Bool> = [rootKind => rootHeader];
	final queue = [{fields: rootFields}];
	final records = TypeInfo.recordFields(info);
	var cursor = 0;
	while (cursor < queue.length) {
		final item = queue[cursor++];
		for (f in item.fields) {
			if (!f.type.startsWith("Array<") || !f.type.endsWith(">")) continue;
			var elem:Null<runtime.TypeInfo.TypeInfoNode> = null;
			for (arg in f.arguments) {
				if (arg.name == "element") {
					elem = arg;
					break;
				}
			}
			final childKind = StructSchema.effectiveFieldName(f);
			if (elem == null || StructSchema.isStructure(elem) || result.exists(childKind)) continue;
			final elemFields = elem.recursive ? records.get(elem.type) : elem.fields;
			if (elemFields == null || elemFields.length == 0) continue;
			final childHasHeader = hasBlockHeaderFields(elemFields);
			result.set(childKind, childHasHeader);
			queue.push({fields: elemFields});
		}
	}
	return result;
}

internal function hasQuantityAnnotation(node:runtime.TypeInfo.TypeInfoNode):Bool {
	for (ann in node.annotationValues) {
		if (ann.name == "Quantity" || ann.name.endsWith(".Quantity")) return true;
	}
	return false;
}

internal function buildBindShapeFromInfo(info:TypeInfo):{
	shape:BindShape,
	records:Map<String, Map<String, BindShape>>,
	hasQuantities:Bool
} {
	final records:Map<String, Map<String, BindShape>> = [];
	final rootMap:Map<String, BindShape> = [];
	records.set(info.type, rootMap);
	final pending = [for (f in info.fields) {node: f, target: rootMap, key: StructSchema.effectiveFieldName(f)}];
	var hasQuantities = false;
	var idx = 0;
	while (idx < pending.length) {
		final item = pending[idx++];
		var cur = item.node;
		final annotatedQuantity = hasQuantityAnnotation(cur);
		final wrappers:Array<String> = [];
		var isFloatAbstract = false;
		var quantity:Null<runtime.TypeInfo.TypeInfoQuantity> = null;
		while (true) {
			final t = cur.type;
			if (t.startsWith("Null<") && t.endsWith(">")) {
				var found = null;
				for (arg in cur.arguments) {
					if (arg.name == "element") {
						found = arg;
						break;
					}
				}
				if (found == null) break;
				wrappers.push("Null");
				cur = found;
			} else if (t.startsWith("Array<") && t.endsWith(">")) {
				var found = null;
				for (arg in cur.arguments) {
					if (arg.name == "element") {
						found = arg;
						break;
					}
				}
				if (found == null) break;
				wrappers.push("List");
				cur = found;
			} else if (t.startsWith("abstract:")) {
				if (cur.quantity != null) {
					quantity = cur.quantity;
					hasQuantities = true;
					break;
				}
				var found = null;
				for (arg in cur.arguments) {
					if (arg.name == "representation") {
						found = arg;
						break;
					}
				}
				if (found == null) break;
				cur = found;
				if (cur.type == "Float") {
					isFloatAbstract = true;
					break;
				}
			} else {
				break;
			}
		}
		if (quantity == null && !isFloatAbstract && annotatedQuantity
			&& (cur.type == "Float" || cur.type == "native-scalar:f32")) {
			isFloatAbstract = true;
			hasQuantities = true;
		}
		var leaf:BindShape = if (quantity != null) {
			BindShape.QuantityAbstract(quantity.dimension, quantity.canonicalUnit);
		} else if (isFloatAbstract) {
			BindShape.FloatAbstract;
		} else if (cur.recursive) {
			BindShape.Recursive(cur.type);
		} else if (cur.fields.length > 0) {
			final childMap:Map<String, BindShape> = [];
			records.set(cur.type, childMap);
			for (child in cur.fields) {
				pending.push({
					node: child,
					target: childMap,
					key: StructSchema.effectiveFieldName(child)
				});
			}
			BindShape.Record(cur.type, childMap);
		} else {
			BindShape.Scalar;
		};
		var wi = wrappers.length;
		while (wi-- > 0) leaf = wrappers[wi] == "Null" ? BindShape.Nullable(leaf) : BindShape.ListOf(leaf);
		item.target.set(item.key, item.node.hasDefault ? BindShape.Defaulted(leaf) : leaf);
	}
	return {shape: BindShape.Record(info.type, rootMap), records: records, hasQuantities: hasQuantities};
}

/**
 * Adapts a projected HXON JSON tree to the target struct's shape:
 * - For `QuantityAbstract(dimension, canonicalUnit)` fields (`std.units` and any `abstract(Float)` declaring `unit`
 *   members + `DIMENSION`), validates that the HXON value carries `dimension` and converts from the HXON `Context`'s
 *   canonical scale to the type's canonical SI unit via `context.units.get(canonicalUnit).factor`.
 * - For plain `FloatAbstract` fields without `unit` declarations, unwraps `{"amount": n, "dimension": d}` to `n`.
 * - `Quantity` fields and untyped `Float` fields are left untouched.
 */
internal function adaptForBind(tree:JsonValue, shape:BindShape, records:Map<String, Map<String, BindShape>>,
		context:Context):Result<JsonValue, String> {
	return switch shape {
		case Scalar: Ok(tree);
		case QuantityAbstract(expectedDim, canonicalUnit):
			switch tree {
				case Object(fields):
					final amount = tree.field("amount");
					final dimension = tree.field("dimension");
					var count = 0;
					for (_ in fields) count++;
					if (count == 2 && amount != null && dimension != null) {
						final rawAmount:Null<Float> = switch amount {
							case Number(n): n;
							case Integer(n): n.toFloat();
							default: null;
						};
						final actualDim:Null<String> = switch dimension {
							case Text(d): d;
							default: null;
						};
						if (rawAmount == null || actualDim == null)
							return Err('Expected quantity of dimension "$expectedDim"');
						if (actualDim != expectedDim)
							return Err('Quantity dimension mismatch: expected "$expectedDim", found "$actualDim"');
						final unit = context.units.get(canonicalUnit);
						if (unit == null || unit.dimension != expectedDim || !(unit.factor > 0.0)
							|| !unit.factor.isFinite()) {
							return Err('Unit context does not define canonical unit "$canonicalUnit" for dimension "$expectedDim"');
						}
						final si = rawAmount / unit.factor;
						if (!si.isFinite())
							return Err('Non-finite quantity conversion for dimension "$expectedDim"');
						Ok(Number(si));
					} else {
						Err('Expected quantity of dimension "$expectedDim"');
					}
				default: Err('Expected quantity of dimension "$expectedDim"');
			}
		case FloatAbstract:
			switch tree {
				case Object(fields):
					final amount = tree.field("amount");
					final dimension = tree.field("dimension");
					var count = 0;
					for (_ in fields) count++;
					if (count == 2 && amount != null && dimension != null) {
						switch [amount, dimension] {
							case [Number(_) | Integer(_), Text(_)]: Ok(amount);
							default: Ok(tree);
						}
					} else {
						Ok(tree);
					}
				default: Ok(tree);
			}
		case Nullable(element):
			switch tree {
				case Null: Ok(tree);
				default: adaptForBind(tree, element, records, context);
			}
		case ListOf(element):
			switch tree {
				case List(items):
					final adapted:Array<JsonValue> = [];
					for (item in items) adapted.push(try adaptForBind(item, element, records, context));
					Ok(List(adapted));
				default: Ok(tree);
			}
		case Record(_, fields):
			adaptRecordForBind(tree, fields, records, context);
		case Recursive(type):
			final fields = records.get(type);
			fields == null ? Ok(tree) : adaptRecordForBind(tree, fields, records, context);
		case Defaulted(element): adaptForBind(tree, element, records, context);
	}
}

internal function adaptRecordForBind(tree:JsonValue, fields:Map<String, BindShape>,
		records:Map<String, Map<String, BindShape>>, context:Context):Result<JsonValue, String> {
	return switch tree {
		case Object(entries):
			final out:Array<JsonField> = [];
			for (entry in entries) {
				final fieldShape = fields.get(entry.name);
				final value = fieldShape == null ? entry.value : try adaptForBind(entry.value, fieldShape, records,
					context);
				out.push(new JsonField(entry.name, value));
			}
			Ok(Object(JsonObject.of(out)));
		default: Ok(tree);
	}
}

@:generic internal function decodeTree<T>(tree:JsonValue, root:String, shape:BindShape,
		records:Map<String, Map<String, BindShape>>):Result<T, String> {
	return switch Json.decode<T>(Json.print(tree)) {
		case Ok(record):
			// Generated readers can skip unknown fields and fill omitted fields.
			// Compare the retained fields, including records nested inside arrays.
			final retained = switch Json.parse(Json.encode(record)) {
				case Ok(value): value;
				case Err(_): return Err("Invalid generated record");
			}
			_ = try checkFields(tree, retained, root, shape, records);
			Ok(record);
		case Err(error): Err('Cannot decode $root: $error');
	}
}

internal function checkFields(input:JsonValue, output:JsonValue, path:String, shape:Null<BindShape>,
		records:Map<String, Map<String, BindShape>>):Result<Void, String> {
	switch input {
		case Object(fields):
			final retained = output.asObject();
			if (retained == null) return Err('Expected record at $path');
			final shapes = recordShapes(shape, records);
			// An omitted field may only have decoded to its default, or to null, as `Embed.hxon` fills it: the
			// generated reader also zero-fills required scalars and containers.
			for (field in retained) {
				final defaulted = shapes?.get(field.name)?.match(Defaulted(_)) == true;
				if (!fields.has(field.name) && !field.value.match(Null) && !defaulted)
					return Err('Missing field $path.${field.name}');
			}
			for (field in fields) {
				final key = path + "." + field.name;
				final target = output.field(field.name);
				if (target == null) return Err('Unmapped field $key');
				_ = try checkFields(field.value, target, key, shapes?.get(field.name), records);
			}
		case List(items):
			final saved = output.asList();
			if (saved == null || saved.length != items.length) return Err('List length changed at $path');
			final element = elementShape(shape);
			for (i in 0...items.length) _ = try checkFields(items[i], saved[i], '$path[$i]', element, records);
		default:
	}
	return Ok();
}

/** The fields of the record `shape` holds, through `Null` and a default; null when it holds none. */
internal function recordShapes(shape:Null<BindShape>,
		records:Map<String, Map<String, BindShape>>):Null<Map<String, BindShape>> {
	if (shape == null) return null;
	return switch shape {
		case Record(_, fields): fields;
		case Recursive(type): records.get(type);
		case Nullable(element) | Defaulted(element): recordShapes(element, records);
		default: null;
	};
}

/** The shape of the items of the list `shape` holds, through `Null` and a default; null when it holds none. */
internal function elementShape(shape:Null<BindShape>):Null<BindShape> {
	if (shape == null) return null;
	return switch shape {
		case ListOf(element): element;
		case Nullable(element) | Defaulted(element): elementShape(element);
		default: null;
	};
}

internal function payload(schema:Schema, source:String, ctx:Context,
		quantities:Bool = false):Result<JsonValue, String> {
	final doc = switch Document.parse(source) {
		case Ok(value): value;
		case Err(problem): return Err(problem.describe(source));
	}
	final root = doc.roots[0];
	if (root.children.length != 0 || root.labels.length != 0 || root.id != null)
		return Err("Typed records require an unlabeled root without an ID or child blocks");
	final model = try schema.validate(doc, ctx, node -> node.kind);
	final rule = schema.rule(schema.root);
	if (rule == null) return Err("Missing root contract");
	final fields:Array<JsonField> = [];
	for (name in rule.fields.keys()) {
		// An omitted field is left to the decoder, which gives it its default.
		if (!model.hasBinding(schema.root + "." + name)) continue;
		final value = try model.resolve(schema.root + "." + name);
		fields.push(new JsonField(name, try toJson(value, quantities)));
	}
	return Ok(Object(JsonObject.of(fields)));
}

internal function toJson(value:Value, quantities:Bool = false):Result<JsonValue, String> {
	return switch value {
		case Nil: Ok(Null);
		case Boolean(b): Ok(Bool(b));
		case Text(text): Ok(Text(text));
		case Number(n, dimension):

			if (!n.isFinite()) return Err("Non-finite number");
			if (dimension != "") {
				if (!quantities) return Err('Cannot discard quantity dimension $dimension');
				return Ok(Object(JsonObject.of([
					new JsonField("amount", Number(n)),
					new JsonField("dimension", Text(dimension))
				])));
			}
			if (n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0) Ok(Integer(n.toInt()));
			else Ok(Number(n));
		case List(items):
			final result:Array<JsonValue> = [];
			for (item in items) result.push(try toJson(item, quantities));
			Ok(List(result));
		case Record(fields):
			final entries:Array<JsonField> = [];
			for (name => item in fields) entries.push(new JsonField(name, try toJson(item, quantities)));
			Ok(Object(JsonObject.of(entries)));
	}
}

internal function render(schema:Schema, json:String, shape:BindShape, records:Map<String, Map<String, BindShape>>,
		context:Context, quantities:Bool = false):Result<String, String> {
	final fields = switch Json.parse(json) {
		case Ok(Object(obj)): obj;
		default: return Err("Expected a record");
	}
	if (!identifier(schema.root)) return Err("Invalid block name");
	final fieldShapes = recordShapes(shape, records);
	final lines = [schema.root + " {"];
	for (field in fields) {
		if (!identifier(field.name)) return Err('Invalid field name ${field.name}');
		final fieldShape = fieldShapes == null ? BindShape.Scalar : (fieldShapes.get(field.name) ?? BindShape.Scalar);
		lines.push('  ${field.name} = ' + (try literal(field.value, fieldShape, records, context)));
	}
	lines.push("}");
	final source = lines.join("\n") + "\n";
	// Check generated syntax and the same schema the reader will apply.
	_ = try payload(schema, source, context, quantities);
	return Ok(source);
}

internal function identifier(name:String):Bool {
	if (name.isEmpty()) return false;
	var first = true;
	for (c in name.utf16Units()) {
		if (!(c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (!first && c >= 48 && c <= 57))) return false;
		first = false;
	}
	return true;
}

internal function literal(value:JsonValue, shape:BindShape, records:Map<String, Map<String, BindShape>>,
		context:Context):Result<String, String> {
	switch shape {
		case Defaulted(element):
			return literal(value, element, records, context);
		case Nullable(element):
			return switch value {
				case Null: Ok("null");
				default: literal(value, element, records, context);
			};
		case QuantityAbstract(dimension, canonicalUnit):
			final si:Null<Float> = switch value {
				case Number(n): n;
				case Integer(n): n.toFloat();
				default: null;
			};
			if (si == null || !si.isFinite()) return Err('Non-finite quantity for dimension "$dimension"');
			final siUnit = context.units.get(canonicalUnit);
			if (siUnit == null || siUnit.dimension != dimension || !(siUnit.factor > 0.0) || !siUnit.factor.isFinite())
				return Err('Unit context does not define canonical unit "$canonicalUnit" for dimension "$dimension"');
			final outSuffix = siUnit.factor == 1.0 ? canonicalUnit
				: (Units.canonicalSuffix(context, dimension) ?? canonicalUnit);
			final scale = outSuffix == canonicalUnit && siUnit.factor != 1.0 ? 1.0 : siUnit.factor;
			final scaled = si * scale;
			if (!scaled.isFinite()) return Err('Non-finite quantity for dimension "$dimension"');
			final numText = scaled.floor() == scaled && scaled >= -2147483648.0 && scaled <= 2147483647.0
				? '${scaled.toInt()}' : Json.print(Number(scaled));
			return Ok(numText + outSuffix);
		case ListOf(element):
			return switch value {
				case List(items):
					final entries:Array<String> = [];
					for (item in items) entries.push(try literal(item, element, records, context));
					Ok("[" + entries.join(", ") + "]");
				default: Err("Expected a list");
			};
		case Record(_, fields):
			return literalRecord(value, fields, records, context);
		case Recursive(type):
			final fields = records.get(type);
			return fields == null ? literalScalar(value, records, context)
				: literalRecord(value, fields, records, context);
		case Scalar | FloatAbstract:
			return literalScalar(value, records, context);
	}
}

internal function literalRecord(value:JsonValue, fieldShapes:Map<String, BindShape>,
		records:Map<String, Map<String, BindShape>>, context:Context):Result<String, String> {
	return switch value {
		case Object(fields):
			final entries:Array<String> = [];
			for (field in fields) {
				if (!identifier(field.name)) return Err('Invalid record key ${field.name}');
				final fieldShape = fieldShapes.get(field.name) ?? BindShape.Scalar;
				entries.push(field.name + " = " + (try literal(field.value, fieldShape, records, context)));
			}
			Ok("{" + entries.join(", ") + "}");
		default: literalScalar(value, records, context);
	}
}

internal function literalScalar(value:JsonValue, records:Map<String, Map<String, BindShape>>,
		context:Context):Result<String, String> {
	return switch value {
		case Object(fields):
			final entries:Array<String> = [];
			for (field in fields) {
				if (!identifier(field.name)) return Err('Invalid record key ${field.name}');
				entries.push(field.name + " = " + (try literalScalar(field.value, records, context)));
			}
			Ok("{" + entries.join(", ") + "}");
		case List(items):
			final entries:Array<String> = [];
			for (item in items) entries.push(try literalScalar(item, records, context));
			Ok("[" + entries.join(", ") + "]");
		case Integer(n) if (n > 9007199254740991 || n < -9007199254740991):
			Err("Integer exceeds exact HXON evaluation range");
		default: Ok(Json.print(value));
	}
}
