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
	public final path:Block->String;
	final decode:JsonValue->Result<T, String>;
	final blocks:Map<String, Block>;

	internal function new(value:T, document:Document, model:Evaluator, schema:Schema, context:Context,
			path:Block->String, decode:JsonValue->Result<T, String>, blocks:Map<String, Block>) {
		this.value = value;
		this.document = document;
		this.model = model;
		this.schema = schema;
		this.context = context;
		this.path = path;
		this.decode = decode;
		this.blocks = blocks;
	}

	internal static function build<R>(document:Document, schema:Schema, context:Context, path:Block->String,
			decode:JsonValue->Result<R, String>, ?previous:Evaluator,
			?invalidate:Array<String>, ?projectEdit:Evaluator->Null<R>):Result<Binding<R>, String> {
		final blocks:Map<String, Block> = [];
		final prefixes:Map<Int, String> = [];
		final model = try schema.validate(document, context, block -> {
			final prefix = path(block);
			blocks.set(prefix, block);
			prefixes.set(block.start, prefix);
			return prefix;
		}, previous, invalidate);
		if (projectEdit != null) {
			final updated = projectEdit(model);
			if (updated != null) return Ok(new Binding(updated, document, model, schema, context, path, decode,
				blocks));
		}
		final tree = try project(document.roots[0], schema, model, prefixes);
		final value = try decode(tree);
		return Ok(new Binding(value, document, model, schema, context, path, decode, blocks));
	}

	/** Look up the source block owning a resolved field, including a default. */
	public function owner(key:String):Null<Block> {
		final dot = key.lastIndexOf(".");
		if (dot < 0) return null;
		final block = blocks.get(key.substring(0, dot));
		if (block == null) return null;
		final field = key.substring(dot + 1);
		final rule = schema.rule(block.kind);
		if (block.field(field) != null || (rule != null && rule.fields.get(field)?.fallback != null)) return block;
		return null;
	}

	/** Recheck host capabilities. Explicitly invalidate fields reading changed captured state. */
	public function refresh(?invalidate:Array<String>):Result<Binding<T>, String>
		return build(document, schema, context, path, decode, model, invalidate);

	/** Rebind a modified document snapshot using this binding's schema, context, path mapping, and decoder. */
	public function rebind(nextDocument:Document, incremental:Bool = true):Result<Binding<T>, String>
		return build(nextDocument, schema, context, path, decode, incremental ? model : null);

	/** Rebind raw HXON source text using this binding's schema, context, path mapping, and decoder. */
	public function rebindSource(nextSource:String, incremental:Bool = true):Result<Binding<T>, String> {
		final doc = switch Document.parse(nextSource) {
			case Ok(parsed): parsed;
			case Err(problem): return Err(problem.describe(nextSource));
		}
		return build(doc, schema, context, path, decode, incremental ? model : null);
	}

	/** Apply all structural changes together and publish only a completely rebound tree. */
	public function restructure(changes:Array<StructureEdit>):Result<Binding<T>, String> {
		if (changes.length == 0) return Ok(this);
		final candidate = switch document.restructure(changes, path, defaultReferences) {
			case Ok(doc): doc;
			case Err(problem): return Err('Byte ${problem.offset}: ${problem.message}');
		}
		return build(candidate, schema, context, path, decode, model);
	}

	function defaultReferences(block:Block):Array<String> {
		final refs:Array<String>= [];
		final rule = schema.rule(block.kind);
		if (rule != null) for (name in rule.fields.keys())
			if (block.field(name) == null)
			for (ref in model.dependencies(path(block) + "." + name)) refs.push(ref);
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
			projectEdit:Null<Evaluator->Null<T>>):Result<Binding<T>, String> {
		if (changes.length == 0) return Ok(this);
		final edits:Array<{field:Field, text:String}> = [];
		for (change in changes) {
			final field = change.field;
			final text = switch [field.expression, change.value] {
				case [Text(_), Text(s)]: Json.print(Text(s));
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
			case Err(problem): return Err('Byte ${problem.offset}: ${problem.message}');
		}
		return build(candidate, schema, context, path, decode, model, null, projectEdit);
	}

	static function project(block:Block, schema:Schema, model:Evaluator,
			prefixes:Map<Int, String>):Result<JsonValue, String> {
		final rule = schema.rule(block.kind);
		final prefix = prefixes.get(block.start);
		if (rule == null || prefix == null) return Err('Missing contract for ${block.kind}');
		final header = JsonObject.of([
			new JsonField("kind", Text(block.kind)),
			new JsonField("labels", List([for (label in block.labels) JsonValue.Text(label)])),
			new JsonField("id", block.id == null ? JsonValue.Null : Text(block.id))
		]);
		final fields = [new JsonField("header", Object(header))];
		if (rule.fields.exists("header")) return Err('Reserved binding field $prefix.header');
		final groups:Map<String, Array<JsonValue>> = [];
		for (kind in rule.children) {
			if (kind == "header" || rule.fields.exists(kind) || groups.exists(kind))
				return Err('Ambiguous child binding $prefix.$kind');
			groups.set(kind, []);
		}
		for (name in rule.fields.keys()) {
			var json = JsonValue.Null;
			if (model.hasBinding(prefix + "." + name)) {
				final value = try model.resolve(prefix + "." + name);
				json = try Hxon.toJson(value, true);
			}
			fields.push(new JsonField(name, json));
		}
		for (child in block.children) {
			final group = groups.get(child.kind);
			if (group == null) return Err('Unexpected child ${child.kind}');
			group.push(try project(child, schema, model, prefixes));
		}
		for (name => items in groups) fields.push(new JsonField(name, List(items)));
		return Ok(Object(JsonObject.of(fields)));
	}
}
