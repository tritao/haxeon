package std.schema;

import runtime.TypeInfo;
import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;
import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.LetBinding;
import std.document.Problem;
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
import std.expression.Value;
import std.json.Json;
import std.json.JsonValue;
import std.wire.JsonSchema;

/** Compile-time `@:Range(min, max)` bounds derived from a struct field, in canonical SI (or scalar) units. */
typedef FieldRange = {
	final min:Float;
	final max:Float;
	final canonicalUnit:Null<String>;
}

typedef FieldRule = {
	final type:String;
	final required:Bool;
	final fallback:Null<Expression>;
	/** The texts the field allows, or those of its elements, in the order an editor offers them. Null allows any. */
	final values:Null<ReadonlyArray<String>>;
	/** Optional inclusive minimum for numeric fields (in base units for quantities unless `minUnit` is set). */
	final min:Null<Float>;
	/** Optional inclusive maximum for numeric fields (in base units for quantities unless `maxUnit` is set). */
	final max:Null<Float>;
	/** Optional unit suffix for `min` on quantity fields (e.g. `"mm"`, `"m"`). */
	final ?minUnit:Null<String>;
	/** Optional unit suffix for `max` on quantity fields (e.g. `"mm"`, `"m"`). */
	final ?maxUnit:Null<String>;
	/** What the field means, for people. */
	final description:Null<String>;
	/** Optional numeric or physical-quantity bounds derived from `@:Range(min, max)`. */
	final ?range:Null<FieldRange>;
}

typedef BlockRule = {
	final fields:ReadonlyMap<String, FieldRule>;
	final children:ReadonlyArray<String>;
	final labels:Null<Int>;
}

/** A checked document: its evaluator, and the prefix each block's fields have in it. */
internal typedef Checked = {
	final model:Evaluator;
	final keys:Map<Block, String>;
}

/** What the value bound under a key has to satisfy, and where it comes from. */
private typedef Expected = {
	final rule:FieldRule;
	final node:Block;
	final field:Null<Field>;
}

private enum Inspection {
	/** For a binding: everything must resolve, and values are only looked at in a document that is otherwise sound. */
	Strict;
	/** A schema document, whose defaults are for its own documents to evaluate. */
	Meta;
	/** For an editor (`Schema.diagnose`). */
	Editor;
}

/** One canonical contract, built from either a schema document or a type descriptor. */
class Schema {
	public final root:String;
	final rules:ReadonlyMap<String, BlockRule>;

	final defaults:Null<(Block, String) -> Null<Expression>>;

	function new(root:String, rules:ReadonlyMap<String, BlockRule>, ?defaults:(Block, String) -> Null<Expression>) {
		this.root = root;
		this.rules = rules;
		this.defaults = defaults;
	}

	internal static function ofRules(root:String, rules:Map<String, BlockRule>):Schema {
		final copied:Map<String, BlockRule> = [];
		for (kind => rule in rules) copied.set(kind, rule);
		return new Schema(root, copied);
	}

	/** Derive a contract with contextual expressions for omitted fields.
	    Authored fields take precedence. Returning null keeps the static rule. */
	public function withDefaults(@:escaping resolve:(Block, String) -> Null<Expression>):Schema
		return new Schema(root, rules, resolve);

	public function rule(kind:String):Null<BlockRule> return rules.get(kind);

	/** The kinds with a rule, in the order the schema declares them. */
	public function kinds():Array<String> return [for (kind in rules.keys()) kind];

	public function fieldRule(kind:String, name:String):Null<FieldRule> {
		final rule = rules.get(kind);
		return rule?.fields?.get(name);
	}

	/** Where the value of a block's field comes from under this contract, or null when it has none. */
	public function fieldProvenance(block:Block, name:String):Null<FieldProvenance> {
		final own = block.field(name);
		if (own != null) return Explicit(own);
		final scope = block.inheritedFrom(name);
		final shared = scope?.field(name);
		if (scope != null && shared != null) return Inherited(shared, scope);
		final resolver = defaults;
		final contextual = resolver == null ? null : resolver(block, name);
		if (contextual != null) return Contextual(contextual);
		final fallback = fieldRule(block.kind, name)?.fallback;
		return fallback == null ? null : SchemaDefault(fallback);
	}

	/** The contract of schemas themselves, which `parse` checks them against. */
	public static function bootstrap():Result<Schema, String> {
		final source = Embed.text("hxon.schema.hxon");
		return read(Document.parse(source).unwrap()).mapErr(problem -> problem.describe(source));
	}

	/** Accept runtime schema text. Only the small trusted bootstrap bypasses structural validation. */
	public static function parse(source:String):Result<Schema, String> {
		return switch Document.parse(source) {
			case Ok(doc): ofDocument(doc).mapErr(problem -> problem.describe(source));
			case Err(problem): Err(problem.describe(source));
		}
	}

	/** The contract a parsed schema document declares, or the first problem in it. */
	public static function ofDocument(doc:Document):Result<Schema, Problem> {
		final found = schemaProblems(doc);
		return found.length > 0 ? Err(found[0]) : read(doc);
	}

	/** Everything wrong with a schema document, for an editor. */
	public static function diagnoseSchema(doc:Document):Array<Problem> {
		final found = schemaProblems(doc);
		if (found.length == 0) {
			switch read(doc) {
				case Err(problem): found.push(problem);
				case Ok(_):
			}
		}
		return found;
	}

	static function schemaProblems(doc:Document):Array<Problem>
		return bootstrap().unwrap().inspect(doc, new Context(), schemaPath, Meta).problems;

	static function schemaPath(block:Block):String return block.kind + "_" + block.start;

	static function read(doc:Document):Result<Schema, Problem> {
		if (doc.imports.length > 0) {
			final first = doc.imports[0];
			return Err(new Problem(first.start, "A schema is one file and cannot import",
				length: first.end - first.start, file: first.file));
		}
		if (doc.roots.length != 1 || doc.roots[0].kind != "schema" || doc.roots[0].labels.length != 1)
			return Err(new Problem(doc.roots[0].start, "Expected one labeled schema", file: doc.roots[0].file));
		final top = doc.roots[0];
		_ = try rejectDefaults(doc.files[0].defaultBlocks());
		_ = try rejectDefaults(top.defaults);
		final root = top.labels[0];
		final rules:Map<String, BlockRule> = [];
		for (node in top.children) {
			if (node.labels.length != 1) return Err(about(node, "Expected one block kind"));
			_ = try rejectDefaults(node.defaults);
			final kind = node.labels[0];
			if (rules.exists(kind)) return Err(about(node, 'Duplicate block rule $kind'));
			final labels:Null<Int> = switch node.field("labels")?.expression {
				case null: null;
				case Decimal(text, ""): switch Int.parse(text) {
						case Ok(n) if (n >= 0): n;
						default: return Err(about(node, "Invalid label count", "labels"));
					}
				default: return Err(about(node, "Expected nonnegative integer label count", "labels"));
			};
			final children:Array<String> = [];
			switch node.field("children")?.expression {
				case null:
				case Items(items):
					for (item in items) {
						switch item {
							case Text(child): children.push(child);
							default: return Err(about(node, "Child kind must be a string literal", "children"));
						}
					}
				default: return Err(about(node, "Expected literal child list", "children"));
			}
			final fields:Map<String, FieldRule> = [];
			for (attr in node.children) {
				if (attr.labels.length != 1) return Err(about(attr, "Expected one field name"));
				_ = try rejectDefaults(attr.defaults);
				final name = attr.labels[0];
				if (fields.exists(name)) return Err(about(attr, 'Duplicate field rule $kind.$name'));
				fields.set(name, try readFieldRule(attr, kind, name));
			}
			rules.set(kind, {fields: fields, children: children, labels: labels});
		}
		if (!rules.exists(root)) return Err(about(top, 'Missing root rule $root'));
		for (node in top.children) {
			for (child in rules.get(node.labels[0])?.children ?? []) {
				if (!rules.exists(child)) return Err(about(node, 'Unknown child rule $child', "children"));
			}
		}
		final schema = new Schema(root, rules);
		for (node in top.children) {
			for (attr in node.children) {
				final kind = node.labels[0], name = attr.labels[0];
				final target = referenceKind(schema.fieldRule(kind, name)?.type ?? "");
				if (target != null && target != "" && !rules.exists(target))
					return Err(about(attr, 'Unknown block kind $target in the type of $kind.$name', "type"));
			}
		}
		return Ok(schema);
	}

	static function readFieldRule(attr:Block, kind:String, name:String):Result<FieldRule, Problem> {
		final type = switch attr.field("type")?.expression {
			case Text(text): text;
			default: return Err(about(attr, 'Missing literal type for $kind.$name', "type"));
		}
		if (!known(type)) return Err(about(attr, 'Unknown type $type', "type"));
		final fallback = attr.field("default")?.expression;
		final required = switch attr.field("required")?.expression {
			case null: fallback == null;
			case Boolean(flag): flag;
			default: return Err(about(attr, "Expected literal boolean", "required"));
		}
		if (required && fallback != null) return Err(about(attr, 'Required field $name has a default', "default"));
		final values = try choices(attr, '$kind.$name', type);
		final stray = values == null || fallback == null ? null : strayLiteral(fallback, values);
		if (values != null && stray != null)
			return Err(about(attr, 'Default of $kind.$name: ' + unlisted(stray, values), "default"));
		final minBound = try bound(attr, '$kind.$name', type, "min");
		final maxBound = try bound(attr, '$kind.$name', type, "max");
		final min = minBound?.value;
		final max = maxBound?.value;
		final minUnit = minBound?.unit;
		final maxUnit = maxBound?.unit;
		if (min != null && max != null && minUnit == maxUnit && min > max)
			return Err(about(attr, 'Invalid range for $kind.$name: min ($min) exceeds max ($max)', "min"));
		final elem = elementType(type);
		if (fallback != null && (min != null || max != null) && (elem == "Int" || elem == "Float")) {
			final boundErr = outOfRangeDefault(fallback, min, max);
			if (boundErr != null) return Err(about(attr, 'Default of $kind.$name: $boundErr', "default"));
		}
		final description = switch attr.field("description")?.expression {
			case null: null;
			case Text(text): text;
			default: return Err(about(attr, 'Expected a literal description of $kind.$name', "description"));
		}
		final fieldRange:Null<FieldRange> = (min != null && max != null && minUnit != null && minUnit == maxUnit)
			? {min: min, max: max, canonicalUnit: minUnit} : null;
		return Ok({
			type: type,
			required: required,
			fallback: fallback,
			values: values,
			min: fieldRange != null ? null : min,
			max: fieldRange != null ? null : max,
			minUnit: fieldRange != null ? null : minUnit,
			maxUnit: fieldRange != null ? null : maxUnit,
			description: description,
			range: fieldRange
		});
	}

	/** The `values` of a field rule. */
	static function choices(attr:Block, name:String, type:String):Result<Null<ReadonlyArray<String>>, Problem> {
		final field = attr.field("values");
		if (field == null) return Ok(null);
		if (elementType(type) != "String")
			return Err(about(attr, 'Only a String field can list its values, and $name is $type', "values"));
		final values:Array<String> = [];
		switch field.expression {
			case Items(items) if (items.length > 0):
				for (item in items) {
					switch item {
						case Text(text):
							if (values.contains(text)) {
								return Err(about(attr, 'Duplicate value ${quote(text)} of $name',
									"values"));
							}
							values.push(text);
						default: return Err(about(attr, 'Expected literal strings in the values of $name', "values"));
					}
				}
			default: return Err(about(attr, 'Expected a list of at least one value for $name', "values"));
		}
		return Ok(values);
	}

	/** The first text a literal default can give that is not one of `values`. Formulas are checked where they are evaluated. */
	static function strayLiteral(expr:Expression, values:ReadonlyArray<String>):Null<String> {
		return switch expr {
			case Text(text): values.contains(text) ? null : text;
			case Items(items):
				for (item in items) {
					final stray = strayLiteral(item, values);
					if (stray != null) return stray;
				}
				null;
			case Conditional(_, then, otherwise): strayLiteral(then, values) ?? strayLiteral(otherwise, values);
			default: null;
		}
	}

	/** The first text in a value of a String type that is not one of `values`. */
	static function stray(value:Value, values:ReadonlyArray<String>):Null<String> {
		return switch value {
			case Text(text): values.contains(text) ? null : text;
			case List(items):
				for (item in items) {
					final found = stray(item, values);
					if (found != null) return found;
				}
				null;
			default: null;
		}
	}

	static function quote(text:String):String return Json.print(Text(text));

	static function unlisted(text:String, values:ReadonlyArray<String>):String {
		final listed = [for (value in values) quote(value)].join(", ");
		return '${quote(text)} is not allowed, expected ' + (values.length == 1 ? listed : "one of " + listed);
	}

	internal static function strayDefault(expr:Expression, values:ReadonlyArray<String>):Null<String>
		return strayLiteral(expr, values);

	internal static function describeUnlisted(text:String, values:ReadonlyArray<String>):String
		return unlisted(text, values);

	internal static function isNumericType(element:String):Bool
		return element == "Int" || element == "Float" || element.startsWith("quantity:");

	static function literalNumber(expr:Expression):Null<Float> {
		return switch expr {
			case Decimal(text, ""): switch Float.parse(text) {
					case Ok(n) if (n.isFinite()): n;
					default: null;
				}
			case Negative(Decimal(text, "")): switch Float.parse(text) {
					case Ok(n) if (n.isFinite()): -n;
					default: null;
				}
			default: null;
		}
	}

	static function literalBound(expr:Expression):Null<{value:Float, unit:Null<String>}> {
		return switch expr {
			case Decimal(text, suffix): switch Float.parse(text) {
					case Ok(n) if (n.isFinite()): {value: n, unit: suffix == "" ? null : suffix};
					default: null;
				}
			case Negative(Decimal(text, suffix)): switch Float.parse(text) {
					case Ok(n) if (n.isFinite()): {value: -n, unit: suffix == "" ? null : suffix};
					default: null;
				}
			default: null;
		}
	}

	static function bound(attr:Block, name:String, type:String,
			key:String):Result<Null<{value:Float, unit:Null<String>}>, Problem> {
		final field = attr.field(key);
		if (field == null) return Ok(null);
		final elem = elementType(type);
		if (!isNumericType(elem))
			return Err(about(attr, 'Only a numeric field can declare $key, and $name is $type', key));
		final parsed = literalBound(field.expression);
		if (parsed == null) return Err(about(attr, 'Expected a literal number or quantity for $key of $name', key));
		if (parsed.unit != null && !elem.startsWith("quantity:"))
			return Err(about(attr, 'Unexpected unit "${parsed.unit}" for $key of non-quantity field $name', key));
		return Ok(parsed);
	}

	internal static function outOfRangeDefault(expr:Expression, min:Null<Float>, max:Null<Float>):Null<String> {
		return switch expr {
			case Decimal(_, "") | Negative(Decimal(_, "")):
				final n = literalNumber(expr);
				n == null ? null : outOfRangeNumber(n, min, max);
			case Items(items):
				for (item in items) {
					final fault = outOfRangeDefault(item, min, max);
					if (fault != null) return fault;
				}
				null;
			case Conditional(_, then, otherwise): outOfRangeDefault(then, min, max)
				?? outOfRangeDefault(otherwise, min, max);
			default: null;
		}
	}

	static function outOfRangeNumber(n:Float, min:Null<Float>, max:Null<Float>):Null<String> {
		if (min != null
			&& n < min) {
			return '${StructSchema.formatNumber(n)} is below minimum ${StructSchema.formatNumber(min)}';
		}
		if (max != null
			&& n > max) {
			return '${StructSchema.formatNumber(n)} exceeds maximum ${StructSchema.formatNumber(max)}';
		}
		return null;
	}

	static function outOfRange(value:Value, min:Null<Float>, max:Null<Float>):Null<String> {
		return switch value {
			case Number(n, _): outOfRangeNumber(n, min, max);
			case List(items):
				for (item in items) {
					final fault = outOfRange(item, min, max);
					if (fault != null) return fault;
				}
				null;
			default: null;
		}
	}

	/** A default there would read as part of the contract, and which one wins would be unclear. */
	static function rejectDefaults(defaults:Array<Block>):Result<Void, Problem>
		return defaults.length == 0 ? Ok()
			: Err(about(defaults[0], "A schema cannot hold a defaults block: give the field a default"));

	/** A problem at the value of a block's field when it has that field, else at the block's kind. */
	static function about(block:Block, message:String, ?name:String):Problem {
		final field = name == null ? null : block.field(name);
		return field == null ? new Problem(block.start, message, length: block.kind.byteLength(), file: block.file)
			: new Problem(field.start, message, length: field.end - field.start, file: field.file);
	}

	/** Derive a complete `Schema` from a struct's `TypeInfo` descriptor (with annotations, bounds, defaults, and nested block structs). */
	public static function fromStruct(info:TypeInfo, ?rootKind:String,
			?jsonSchema:JsonValue):Result<Schema, String>
		return StructSchema.fromTypeInfo(info, rootKind, jsonSchema);

	/** Derive a complete `Schema` directly from a Haxeon struct type `T`, including `enum:String` choices and doc comments. */
	@:generic public static function fromType<T>(?rootKind:String):Result<Schema, String>
		return StructSchema.fromTypeInfo(typeInfo<T>(), rootKind, JsonSchema.of<T>());

	/** Export a `Schema` as deterministic canonical `.schema.hxon` text. */
	public static function exportHxon(schema:Schema):String return StructSchema.exportHxon(schema);

	/** Export this schema as deterministic canonical `.schema.hxon` text. */
	public function toHxon():String return StructSchema.exportHxon(this);

	/** Derive the root contract for a plain Haxeon record. Generated codecs check nested record fields. */
	@:generic public static function derive<T>():Result<Schema, String> return fromType<T>();

	/** Pass typeInfo<T>().name and the name/type fields projected from its descriptor. */
	public static function fromFields(kind:String,
			descriptors:Array<{name:String, type:String}>):Result<Schema, String> {
		final fields:Map<String, FieldRule> = [];
		for (field in descriptors) {
			if (fields.exists(field.name)) return Err('Duplicate field ${field.name}');
			if (!known(field.type)) return Err('Unknown type ${field.type}');
			fields.set(field.name, {
				type: field.type,
				required: true,
				fallback: null,
				values: null,
				min: null,
				max: null,
				description: null
			});
		}
		final rules:Map<String, BlockRule> = [kind => {fields: fields, children: [], labels: null}];
		return Ok(new Schema(kind, rules));
	}

	internal static function knownType(type:String):Bool return known(type);

	static function known(type:String, depth:Int = 0):Bool {
		if (depth >= 64) return false;
		if ((type.startsWith("List<") || type.startsWith("Null<")) && type.endsWith(">"))
			return known(inside(type), depth + 1);
		return switch type {
			case "String", "Bool", "Float", "Int", "Any", "Record", "reference": true;
			default: (type.startsWith("quantity:") && type != "quantity:")
				|| (type.startsWith("reference:") && type != "reference:");
		}
	}

	/** The type in the brackets of `List<>` or `Null<>`. */
	static function inside(type:String):String
		return type.splitOnce("<")?.after?.removeSuffix(">") ?? type;

	/** A type without the `List<>` and `Null<>` around it: what a literal in the field can be. */
	public static function elementType(type:String):String {
		return (type.startsWith("List<")
			|| type.startsWith("Null<")) ? elementType(inside(type)) : type;
	}

	/** The block kind a reference type names, empty for a block of any kind, or null for a type of something else. */
	public static function referenceKind(type:String):Null<String> {
		final element = elementType(type);
		if (element == "reference") return "";
		return element.startsWith("reference:") ? element.removePrefix("reference:") : null;
	}

	/** What is wrong with the IDs in a value of a reference type, however they were written. */
	static function misdirected(kind:String, value:Value, doc:Document):Null<String> {
		return switch value {
			case Text(id):
				final block = doc.byId(id);
				if (block == null) 'no block has the ID #$id';
				else if (kind != "" && block.kind != kind) '#$id is a ${block.kind}, expected $kind';
				else null;
			case List(items):
				for (item in items) {
					final wrong = misdirected(kind, item, doc);
					if (wrong != null) return wrong;
				}
				null;
			default: null;
		}
	}

	static function accepts(type:String, value:Value):Bool {
		if (type == "Any") return true;
		if (type.startsWith("Null<")) return value.match(Nil) || accepts(inside(type), value);
		return switch value {
			case Number(n, d): d != "" ? type == "quantity:" + d : type == "Float"
				|| (type == "Int" && n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0);
			case Text(_): type == "String" || type == "reference" || type.startsWith("reference:");
			case Boolean(_): type == "Bool";
			case Record(_): type == "Record";
			case List(items): type.startsWith("List<")
				&& items.all(v -> accepts(inside(type), v));
			case Nil: false;
		}
	}

	/**
	 * Check a document and evaluate it, or return the first error. `path` gives each block the prefix formulas name its fields by.
	 * Blocks may share one as long as no formula uses it.
	 */
	public function validate(doc:Document, context:Context, path:(Block) -> String, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Evaluator, String> {
		final checked = try check(doc, context, path, previous, invalidate);
		return Ok(checked.model);
	}

	/**
	 * Everything wrong with a document, for an editor, which knows neither the units and functions of the host nor how it names
	 * blocks in formulas. A value that depends on one `context` lacks, or on a path that names no field, is not judged.
	 */
	public function diagnose(doc:Document, context:Context, path:(Block) -> String):Array<Problem> {
		// A `defaults` field is one mistake, however many blocks take it.
		final distinct:Array<Problem> = [];
		for (problem in inspect(doc, context, path, Editor).problems) {
			if (!distinct.exists(other -> other.offset == problem.offset && other.file == problem.file))
				distinct.push(problem);
		}
		return distinct;
	}

	internal function check(doc:Document, context:Context, path:(Block) -> String, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Checked, String> {
		final found = inspect(doc, context, path, Strict, previous, invalidate);
		if (found.problems.length > 0) return Err(found.problems[0].describe(doc.source));
		return Ok(found.checked);
	}

	/** All problems of a document in the order validation meets them. Values are only evaluated in one that is otherwise sound. */
	function inspect(doc:Document, context:Context, path:(Block) -> String, mode:Inspection, ?previous:Evaluator,
			?invalidate:Array<String>):{
				checked:Checked,
				problems:Array<Problem>
			} {
		final problems:Array<Problem> = [];
		final keys:Map<Block, String> = [];
		function finish(model:Evaluator) return {checked: {model: model, keys: keys}, problems: problems};
		function abandon() return finish(new Evaluator(context, []));
		final unresolved = doc.unresolvedImport();
		if (unresolved != null && mode != Meta) {
			problems.push(new Problem(unresolved.targetStart,
				'"${unresolved.target}" is not imported: parse the document with imports',
				length: unresolved.end - unresolved.targetStart, file: unresolved.file));
			return abandon();
		}
		if (doc.roots.length != 1 || doc.roots[0].kind != root) {
			final wrong = doc.roots.find(block -> block.kind != root) ?? doc.roots[doc.roots.length - 1];
			problems.push(wrong == null ? new Problem(0, 'Expected one $root root', file: doc.files[0])
				: about(wrong, 'Expected one $root root'));
			return abandon();
		}
		for (file in doc.files) checkDefaults(doc, file.defaultBlocks(), problems);
		final nodes = [doc.roots[0]];
		final prefixes:Array<String> = [];
		final sharing:Map<String, Int> = [];
		collectBlocks(doc, path, nodes, prefixes, sharing, problems);
		final aliases:Map<String, String> = [];
		nameBlocks(nodes, prefixes, sharing, keys, aliases);
		// A block that shares its path is only ambiguous to a formula that is not being edited.
		final ambiguous:Map<String, Int> = mode == Editor ? [] : sharing;
		final bindings:Map<String, Expression> = [];
		final locals:Map<String, Map<String, String>> = [];
		final lets = bindLets(doc, nodes, keys, ambiguous, bindings, locals, problems);
		final expected = bindFields(doc, nodes, keys, mode, ambiguous, lets, bindings, locals, problems);
		if (problems.length > 0 && mode != Editor) return abandon();
		final evaluator = previous == null
			? new Evaluator(context, bindings, aliases, locals) : previous.update(bindings,
			context, invalidate, aliases, locals);
		final foreign:Map<String, Bool> = mode == Editor ? beyond(context, bindings, aliases, locals) : [];
		checkLets(evaluator, lets, bindings, foreign, mode, problems);
		if (problems.length == 0 || mode == Editor)
			checkValues(evaluator, expected, foreign, doc, context, mode, problems);
		return finish(evaluator);
	}

	/**
	 * Adds to `nodes`, which starts with the root, the blocks below it that the rules list, with the path of each and how
	 * many share it, and reports what is wrong with their shape.
	 */
	function collectBlocks(doc:Document, path:(Block) -> String, nodes:Array<Block>, prefixes:Array<String>,
			sharing:Map<String, Int>, problems:Array<Problem>):Void {
		var index = 0;
		while (index < nodes.length) {
			final node = nodes[index++];
			// Children the parent's rule does not list are not visited, and the root has a rule.
			final rule = rules.get(node.kind);
			if (rule == null) continue;
			final labelled = rule.labels == null || node.labels.length == rule.labels;
			if (!labelled) {
				problems.push(about(node,
					'Wrong label count for ${node.kind}: expected ${rule.labels}, found ${node.labels.length}'));
			}
			// A host's path may read the labels it was promised.
			final prefix = labelled ? path(node) : node.kind;
			prefixes.push(prefix);
			sharing.set(prefix, (sharing.get(prefix) ?? 0) + 1);
			for (child in node.children) {
				if (rule.children.contains(child.kind)) nodes.push(child);
				else problems.push(about(child, 'Unexpected ${child.kind} in $prefix'));
			}
			checkFields(node, rule, prefix, problems);
			checkDefaults(doc, node.defaults, problems);
		}
	}

	/** Blocks that share a path are told apart by their order. No formula can spell such a key. */
	static function nameBlocks(nodes:Array<Block>, prefixes:Array<String>, sharing:Map<String, Int>,
			keys:Map<Block, String>, aliases:Map<String, String>):Void {
		final order:Map<String, Int> = [];
		for (i in 0...nodes.length) {
			final node = nodes[i];
			final prefix = prefixes[i];
			final key = if (sharing.get(prefix) == 1) {
				prefix;
			} else {
				final place = (order.get(prefix) ?? 0) + 1;
				order.set(prefix, place);
				'$prefix~$place';
			};
			keys.set(node, key);
			if (node.id != null) aliases.set(node.id, key);
		}
	}

	/** Binds the `let`s of the files, then of the blocks. Each is named before any is bound, so one may use another. */
	static function bindLets(doc:Document, nodes:Array<Block>, keys:Map<Block, String>, ambiguous:Map<String, Int>,
			bindings:Map<String, Expression>, locals:Map<String, Map<String, String>>,
			problems:Array<Problem>):LetKeys {
		final lets = new LetKeys();
		for (file in doc.files) {
			for (binding in file.localBindings()) lets.register(binding, file.path);
		}
		for (node in nodes) {
			final prefix = keys.get(node);
			if (prefix == null) continue;
			for (binding in node.locals) lets.register(binding, prefix);
		}
		for (file in doc.files) {
			final scope = lets.scope(file.resolvedLocals());
			for (binding in file.localBindings())
				bindLet(doc, binding, lets.key(binding), scope, ambiguous, bindings, locals, problems);
		}
		for (node in nodes) {
			final scope = lets.scope(node.resolvedLocals());
			for (binding in node.locals)
				bindLet(doc, binding, lets.key(binding), scope, ambiguous, bindings, locals, problems);
		}
		return lets;
	}

	static function bindLet(doc:Document, binding:LetBinding, key:Null<String>, scope:Map<String, String>,
			ambiguous:Map<String, Int>, bindings:Map<String, Expression>, locals:Map<String, Map<String, String>>,
			problems:Array<Problem>):Void {
		if (key == null) return;
		final fault = misreference(binding.expression, doc, ambiguous);
		if (fault != null) {
			problems.push(letProblem(binding, '$fault in let ${binding.name}'));
			return;
		}
		bindings.set(key, binding.expression);
		if (scope.keys().hasNext()) locals.set(key, scope);
	}

	/** Binds the value of each field a rule lists, and returns what each bound one has to satisfy. */
	function bindFields(doc:Document, nodes:Array<Block>, keys:Map<Block, String>, mode:Inspection,
			ambiguous:Map<String, Int>, lets:LetKeys, bindings:Map<String, Expression>,
			locals:Map<String, Map<String, String>>, problems:Array<Problem>):Map<String, Expected> {
		final expected:Map<String, Expected> = [];
		for (node in nodes) {
			final rule = rules.get(node.kind);
			final prefix = keys.get(node);
			if (rule == null || prefix == null) continue;
			final nodeScope = lets.scope(node.resolvedLocals());
			for (name => field in rule.fields) {
				final key = prefix + "." + name;
				final source = fieldProvenance(node, name);
				if (source == null) {
					if (field.required) problems.push(about(node, 'Missing $key'));
					continue;
				}
				// Defaults and unit-bearing bounds are syntax owned by the destination contract; resolve in the consumer's context.
				if (mode == Meta && node.kind == "field" && (name == "default" || name == "min" || name == "max"))
					continue;
				final value = source.value();
				final written = source.assignment();
				final fault = misreference(value, doc, ambiguous);
				if (fault != null) {
					problems.push(valueProblem(node, written, '$fault in $key'));
					continue;
				}
				bindings.set(key, value);
				final fieldScope = switch source {
					case Explicit(_): nodeScope;
					case Inherited(_, ruleBlock): lets.scope(ruleBlock.resolvedLocals());
					case Contextual(_) | SchemaDefault(_): null;
				};
				if (fieldScope != null && fieldScope.keys().hasNext()) locals.set(key, fieldScope);
				expected.set(key, {rule: field, node: node, field: written});
			}
		}
		return expected;
	}

	/** Reports the `let`s that do not evaluate, used or not. */
	static function checkLets(evaluator:Evaluator, lets:LetKeys, bindings:Map<String, Expression>,
			foreign:Map<String, Bool>, mode:Inspection, problems:Array<Problem>):Void {
		for (key => binding in lets.bindings) {
			if (!bindings.exists(key) || foreign.exists(key)) continue;
			switch evaluator.resolve(key) {
				case Err(message):
					problems.push(letProblem(binding, message));
					if (mode == Strict) break;
				case Ok(_):
			}
		}
	}

	static function checkValues(evaluator:Evaluator, expected:Map<String, Expected>, foreign:Map<String, Bool>,
			doc:Document, context:Context, mode:Inspection, problems:Array<Problem>):Void {
		for (key => target in expected) {
			if (!foreign.exists(key)) {
				final fault = switch evaluator.resolve(key) {
					case Err(message): message;
					case Ok(value): misfit(target.rule, value, key, doc, mode == Editor ? context : null, context);
				}
				if (fault == null) continue;
				problems.push(valueProblem(target.node, target.field, fault));
				if (mode == Strict) break;
			}
		}
	}

	static function letProblem(binding:LetBinding, message:String):Problem {
		return new Problem(binding.start, message, length: binding.end - binding.start, file: binding.file);
	}

	static function valueProblem(node:Block, field:Null<Field>, message:String):Problem {
		return field == null ? about(node, message) : new Problem(field.start, message,
			length: field.end - field.start, file: field.file);
	}

	/** What is wrong with a field's value, or null. An editor passes its `known` units, and takes others for the host's. */
	static function misfit(rule:FieldRule, value:Value, key:String, doc:Document, known:Null<Context>,
			evalContext:Context):Null<String> {
		if (!accepts(rule.type, value)) {
			final element = elementType(rule.type);
			if (known != null && element.startsWith("quantity:") && !measures(known, element.removePrefix("quantity:")))
				return null;
			return 'Expected ${rule.type} for $key';
		}
		final range = rule.range;
		final element = elementType(rule.type);
		if (range != null) {
			final unitName = range.canonicalUnit;
			var factor = 1.0;
			var skipRange = false;
			if (unitName != null) {
				final unit = evalContext.units.get(unitName);
				if (unit == null || !(unit.factor > 0.0) || !unit.factor.isFinite()) {
					if (known != null) skipRange = true;
					else return 'Unknown unit $unitName in range of $key';
				} else {
					if (element.startsWith("quantity:") && unit.dimension != element.removePrefix("quantity:"))
						return 'Unit $unitName does not match ${rule.type} in range of $key';
					factor = unit.factor;
				}
			}
			if (!skipRange) {
				final rangeFault = outOfFieldRange(value, range.min, range.max, factor);
				if (rangeFault != null) return 'Value of $key $rangeFault';
			}
		}
		final kind = referenceKind(rule.type);
		final fault = kind == null ? null : misdirected(kind, value, doc);
		if (fault != null) return 'Wrong reference in $key: $fault';
		final values = rule.values;
		final text = values == null ? null : stray(value, values);
		if (values != null && text != null) return 'Wrong value of $key: ' + unlisted(text, values);
		if (range == null && (rule.min != null || rule.max != null)) {
			final minResolved = resolveBoundLimit(rule.min, rule.minUnit, element, rule.type, key, "min", known,
				evalContext);
			if (minResolved.error != null) return minResolved.error;
			final maxResolved = resolveBoundLimit(rule.max, rule.maxUnit, element, rule.type, key, "max", known,
				evalContext);
			if (maxResolved.error != null) return maxResolved.error;
			if (minResolved.limit != null || maxResolved.limit != null) {
				final rangeFault = outOfRange(value, minResolved.limit, maxResolved.limit);
				if (rangeFault != null) return 'Value of $key out of range: $rangeFault';
			}
		}
		return null;
	}

	static function outOfFieldRange(value:Value, min:Float, max:Float, factor:Float):Null<String> {
		return switch value {
			case Number(n, _):
				final canonical = n / factor;
				canonical < min || canonical > max ? 'is outside allowed range [$min, $max]' : null;
			case List(items):
				for (item in items) {
					final fault = outOfFieldRange(item, min, max, factor);
					if (fault != null) return fault;
				}
				null;
			default: null;
		}
	}

	static function resolveBoundLimit(boundVal:Null<Float>, unitName:Null<String>, element:String, fieldType:String,
			key:String, boundKey:String, known:Null<Context>,
			evalContext:Context):{
				limit:Null<Float>,
				error:Null<String>
			} {
		if (boundVal == null) return {limit: null, error: null};
		if (unitName == null) return {limit: boundVal, error: null};
		final unit = evalContext.units.get(unitName);
		if (unit == null || !(unit.factor > 0.0) || !unit.factor.isFinite()) {
			return known != null ? {limit: null, error: null}
				: {limit: null, error: 'Unknown unit $unitName in $boundKey bound of $key'};
		}
		if (element.startsWith("quantity:") && unit.dimension != element.removePrefix("quantity:"))
			return {limit: null, error: 'Unit $unitName does not match $fieldType in $boundKey bound of $key'};
		return {limit: boundVal * unit.factor, error: null};
	}

	static function measures(context:Context, dimension:String):Bool {
		for (unit in context.units) {
			if (unit.dimension == dimension) return true;
		}
		return false;
	}

	/** The fields whose value depends on a unit, function or field that is not known here. */
	static function beyond(context:Context, bindings:Map<String, Expression>,
			aliases:Map<String, String>, locals:Map<String, Map<String, String>>):Map<String, Bool> {
		final users:Map<String, Array<String>> = [];
		final queue:Array<String> = [];
		function track(key:String, target:String):Void {
			if (context.variables.exists(target)) return;
			if (!bindings.exists(target)) {
				queue.push(key);
			}
			else {
				final others = users.get(target);
				if (others == null) users.set(target, [key]);
				else others.push(key);
			}
		}
		for (key => expr in bindings) {
			final scope = locals.get(key);
			expr.visit(part -> switch part {
				case Decimal(_, suffix) if (suffix != "" && !context.units.exists(suffix)): queue.push(key);
				case Call(name, _) if (!context.functions.exists(name)): queue.push(key);
				case Path(parts):
					final target = parts.length == 1 ? (scope?.get(parts[0]) ?? parts[0]) : parts.join(".");
					track(key, target);
				case ReferencePath(id, parts):
					final prefix = aliases.get(id);
					track(key, (prefix ?? ('#$id')) + "." + parts.join("."));
				default:
			});
		}
		final found:Map<String, Bool> = [];
		var cursor = 0;
		while (cursor < queue.length) {
			final key = queue[cursor++];
			if (found.exists(key)) continue;
			found.set(key, true);
			for (user in users.get(key) ?? []) queue.push(user);
		}
		return found;
	}

	static function checkFields(node:Block, rule:BlockRule, prefix:String, problems:Array<Problem>):Void {
		for (field in node.fields) {
			if (!rule.fields.exists(field.name)) {
				problems.push(new Problem(field.keyStart, 'Unknown $prefix.${field.name}',
					length: field.name.byteLength(),
					file: field.file));
			}
		}
	}

	/** A `defaults` block is checked against its kind even where no block takes anything from it. */
	function checkDefaults(doc:Document, defaults:Array<Block>, problems:Array<Problem>):Void {
		for (node in defaults) {
			final rule = rules.get(node.kind);
			if (rule == null) problems.push(about(node, 'Unknown block ${node.kind} in defaults'));
			else checkFields(node, rule, "defaults " + node.kind, problems);
		}
		// Those no block takes are never evaluated, but may still name a block that is gone.
		for (node in defaults) {
			for (field in node.fields) {
				final fault = misreference(field.expression, doc, []);
				if (fault != null) problems.push(valueProblem(node, field, '$fault in defaults ${node.kind}'));
			}
		}
	}

	/** The first `#id` in an expression that names no block, or path that names several. */
	static function misreference(expr:Expression, doc:Document, sharing:Map<String, Int>):Null<String> {
		var fault:Null<String> = null;
		expr.visit(part -> {
			if (fault == null) {
				switch part {
					case Reference(id) | ReferencePath(id, _) if (doc.byId(id) == null):
						fault = 'No block has the ID #$id, used';
					case Path(parts):
						final owner = parts.slice(0, parts.length - 1).join(".");
						final count = sharing.get(owner) ?? 0;
						if (count > 1) fault = 'Ambiguous reference ${parts.join(".")} ($count blocks are $owner)';
					default:
				}
			}
		});
		return fault;
	}
}
