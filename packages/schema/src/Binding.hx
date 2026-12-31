package std.schema;

import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.StructureEdit;
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Value;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.schema.Hxon;

/** One evaluated snapshot. Source and paths stay available alongside the typed projection. */
class Binding<T> {
	public final value:T;
	public final document:Document;
	public final model:Evaluator;
	public final schema:Schema;
	public final context:Context;
	public final path:(Block) -> String;
	final decode:(JsonValue) -> Result<T, String>;
	final headerKinds:Null<Map<String, Bool>>;
	final defaultHeader:Bool;
	final blocks:Map<String, Block>;
	final keys:Map<Block, String>;

	internal function new(value:T, document:Document, model:Evaluator, schema:Schema, context:Context,
			path:(Block) -> String, decode:(JsonValue) -> Result<T, String>, keys:Map<Block, String>,
			?headerKinds:Map<String, Bool>, defaultHeader:Bool = true) {
		this.value = value;
		this.document = document;
		this.model = model;
		this.schema = schema;
		this.context = context;
		this.path = path;
		this.decode = decode;
		this.headerKinds = headerKinds;
		this.defaultHeader = defaultHeader;
		this.keys = keys;
		blocks = [for (block => key in keys) key => block];
	}

	internal static function build<R>(document:Document, schema:Schema, context:Context, path:(Block) -> String,
			decode:(JsonValue) -> Result<R, String>, ?previous:Evaluator,
			?invalidate:Array<String>, ?projectEdit:(Evaluator) -> Null<R>,
			?headerKinds:Map<String, Bool>, defaultHeader:Bool = true):Result<Binding<R>, String> {
		final checked = try schema.check(document, context, path, previous, invalidate);
		final model = checked.model;
		final keys = checked.keys;
		if (projectEdit != null) {
			final updated = projectEdit(model);
			if (updated != null) {
				return Ok(new Binding(updated, document, model, schema, context, path, decode,
					keys, headerKinds, defaultHeader));
			}
		}
		final tree = try project(document.roots[0], schema, model, keys, headerKinds, defaultHeader);
		final value = try decode(tree);
		return Ok(new Binding(value, document, model, schema, context, path, decode, keys, headerKinds,
			defaultHeader));
	}

	/**
	 * The prefix of a block's fields in `model`: its path, or `path~2` for the second of several blocks that share one. Null for a
	 * block of another snapshot.
	 */
	public function key(block:Block):Null<String> return keys.get(block);

	/** The block with this `key`. */
	public function block(key:String):Null<Block> return blocks.get(key);

	/** Look up the source block owning a resolved field, including a default. */
	public function owner(key:String):Null<Block> {
		final parts = key.splitOnceLast(".");
		if (parts == null) return null;
		final block = blocks.get(parts.before);
		if (block == null) return null;
		return fieldProvenance(block, parts.after) == null ? null : block;
	}

	/**
	 * Where the value of a field of a block of this snapshot comes from: the block itself, a `defaults` block or a default of the
	 * host or schema. Null for a field without a value or that the schema does not know.
	 */
	public function fieldProvenance(block:Block, name:String):Null<FieldProvenance>
		return schema.fieldProvenance(block, name);

	/** Recheck host capabilities. Explicitly invalidate fields reading changed captured state. */
	public function refresh(?invalidate:Array<String>):Result<Binding<T>, String>
		return build(document, schema, context, path, decode, model, invalidate, null, headerKinds, defaultHeader);

	/** Rebind a modified document snapshot using this binding's schema, context, path mapping, and decoder. */
	public function rebind(nextDocument:Document, incremental:Bool = true):Result<Binding<T>, String>
		return build(nextDocument, schema, context, path, decode, incremental ? model : null, null, null,
			headerKinds, defaultHeader);

	/**
	 * Rebind raw HXON source text using this binding's schema, context, path mapping, and decoder. It replaces the main file;
	 * imported files stay as they are in this snapshot.
	 */
	public function rebindSource(nextSource:String, incremental:Bool = true):Result<Binding<T>, String> {
		final doc = switch document.withSource(nextSource) {
			case Ok(parsed): parsed;
			case Err(problem): return Err(problem.describe(nextSource));
		}
		return build(doc, schema, context, path, decode, incremental ? model : null, null, null, headerKinds,
			defaultHeader);
	}

	/** Apply all structural changes together and publish only a completely rebound tree. */
	public function restructure(changes:Array<StructureEdit>):Result<Binding<T>, String> {
		if (changes.length == 0) return Ok(this);
		final candidate = switch document.restructure(changes, path, defaultReferences) {
			case Ok(doc): doc;
			case Err(problem): return Err(problem.describe(document.source));
		}
		return build(candidate, schema, context, path, decode, model, null, null, headerKinds, defaultHeader);
	}

	function defaultReferences(block:Block):Array<String> {
		final refs:Array<String>= [];
		final rule = schema.rule(block.kind);
		// Those of fields and `defaults` blocks are in the document and rewritten there. A conditional counts whole: the
		// branch this snapshot did not take must still resolve in a later one.
		if (rule != null) {
			for (name in rule.fields.keys()) {
				switch schema.fieldProvenance(block, name) {
					case Contextual(value) | SchemaDefault(value):
						value.visit(part -> switch part {
							case Path(parts): refs.push(parts.join("."));
							case Reference(id): refs.push("#" + id);
							case ReferencePath(id, parts): refs.push("#" + id + "." + parts.join("."));
							default:
						});
					default:
				}
			}
		}
		return refs;
	}

	/** Replace scalar literals in a single transaction. Measured numbers are given in base units. */
	public function edit(changes:Array<{field:Field, value:Value}>):Result<Binding<T>, String>
		return editProjected(changes, null);

	/**
	 * A trusted typed projector may share unchanged branches after schema validation.
	 * Account for all evaluated keys, including transitive dependencies. Return null
	 * to use the standard decoder. Never mutate the preceding snapshot.
	 */
	public function editProjected(changes:Array<{field:Field, value:Value}>,
			projectEdit:Null<(Evaluator) -> Null<T>>):Result<Binding<T>, String> {
		if (changes.length == 0) return Ok(this);
		final edits:Array<{field:Field, text:String}> = [];
		for (change in changes) {
			final field = change.field;
			final text = switch [field.expression, change.value] {
				case [Text(_), Text(s)]: Json.print(Text(s));
				case [Reference(_), Text(id)]: "#" + id;
				case [Boolean(_), Boolean(flag)]: flag ? "true" : "false";
				case [Decimal(_, suffix), Number(n, d)], [Negative(Decimal(_, suffix)), Number(n, d)]:
					var amount = n;
					if (suffix == "") {
						if (d != "") return Err('Expected scalar for ${field.name}');
					} else {
						final unit = context.units.get(suffix);
						if (unit == null || unit.dimension != d || !unit.factor.isFinite() || unit.factor == 0)
							return Err('Incompatible unit for ${field.name}');
						amount = n / unit.factor;
					}
					if (!amount.isFinite()) return Err('Non-finite value for ${field.name}');
					'$amount' + suffix;
				default: return Err('Expected a matching literal for ${field.name}, edit its driving field instead');
			}
			edits.push({field: field, text: text});
		}
		final candidate = switch document.edit(edits) {
			case Ok(doc): doc;
			case Err(problem): return Err(problem.describe(document.source));
		}
		return build(candidate, schema, context, path, decode, model, null, projectEdit, headerKinds, defaultHeader);
	}

	static function project(block:Block, schema:Schema, model:Evaluator,
			keys:Map<Block, String>, headerKinds:Null<Map<String, Bool>>,
			defaultHeader:Bool):Result<JsonValue, String> {
		final rule = schema.rule(block.kind);
		final prefix = keys.get(block);
		if (rule == null || prefix == null) return Err('Missing contract for ${block.kind}');
		final includeHeader = headerKinds?.get(block.kind) ?? defaultHeader;
		final fields:Array<JsonField> = [];
		if (includeHeader) {
			final header = JsonObject.of([
				new JsonField("kind", Text(block.kind)),
				new JsonField("labels", List([for (label in block.labels) JsonValue.Text(label)])),
				new JsonField("id", block.id == null ? JsonValue.Null : Text(block.id))
			]);
			fields.push(new JsonField("header", Object(header)));
			if (rule.fields.exists("header")) return Err('Reserved binding field $prefix.header');
		}
		final groups:Map<String, Array<JsonValue>> = [];
		for (kind in rule.children) {
			if ((includeHeader && kind == "header") || rule.fields.exists(kind) || groups.exists(kind))
				return Err('Ambiguous child binding $prefix.$kind');
			groups.set(kind, []);
		}
		for (name in rule.fields.keys()) {
			// An omitted field is left to the decoder, which gives it its default.
			if (!model.hasBinding(prefix + "." + name)) continue;
			final value = try model.resolve(prefix + "." + name);
			fields.push(new JsonField(name, try Hxon.toJson(value, true)));
		}
		for (child in block.children) {
			final group = groups.get(child.kind);
			if (group == null) return Err('Unexpected child ${child.kind}');
			group.push(try project(child, schema, model, keys, headerKinds, defaultHeader));
		}
		for (name => items in groups) fields.push(new JsonField(name, List(items)));
		return Ok(Object(JsonObject.of(fields)));
	}
}
