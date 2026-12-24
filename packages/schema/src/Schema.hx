package std.schema;

import std.document.Block;
import std.document.Document;
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
import std.expression.Value;

typedef FieldRule = {
	final type:String;
	final required:Bool;
	final fallback:Null<Expression>;
}

typedef BlockRule = {
	final fields:Map<String, FieldRule>;
	final children:Array<String>;
	final labels:Null<Int>;
}

/** One canonical contract, built from either a schema document or a type descriptor. */
class Schema {
	public final root:String;
	final rules:Map<String, BlockRule> = [];

	final defaults:Null<(Block, String) -> Null<Expression>>;

	function new(root:String, ?defaults:(Block, String) -> Null<Expression>) {
		this.root = root;
		this.defaults = defaults;
	}

	/** Derive a contract with contextual expressions for omitted fields.
	    Authored fields take precedence. Returning null keeps the static rule. */
	public function withDefaults(@:escaping resolve:(Block, String) -> Null<Expression>):Schema {
		final contract = new Schema(root, resolve);
		for (kind => rule in rules) contract.rules.set(kind, rule);
		return contract;
	}

	public function rule(kind:String):Null<BlockRule> return rules.get(kind);

	public static function bootstrap():Result<Schema, String> {
		final doc = Document.parse(Embed.text("hxon.schema.hxon")).unwrap();
		return read(doc);
	}

	/** Accept runtime schema text. Only the small trusted bootstrap bypasses structural validation. */
	public static function parse(source:String):Result<Schema, String> {
		final doc = switch Document.parse(source) {
			case Ok(d): d;
			case Err(problem): return Err(problem.describe(source));
		}
		final meta = try bootstrap();
		_ = try meta.check(doc, new Context(), schemaPath, true);
		return read(doc);
	}

	static function schemaPath(block:Block):String return block.kind + "_" + block.start;

	static function read(doc:Document):Result<Schema, String> {
		if (doc.roots.length != 1 || doc.roots[0].kind != "schema" || doc.roots[0].labels.length != 1)
			return Err("Expected one labeled schema");
		final top = doc.roots[0];
		final schema = new Schema(top.labels[0]);
		for (node in top.children) {
			if (node.labels.length != 1) return Err("Expected one block kind");
			final kind = node.labels[0];
			if (schema.rules.exists(kind)) return Err('Duplicate block rule $kind');
			final labels:Null<Int> = switch node.field("labels")?.expression {
				case null: null;
				case Decimal(text, ""): switch Int.parse(text) {
						case Ok(n) if (n >= 0): n;
						default: return Err("Invalid label count");
					}
				default: return Err("Expected nonnegative integer label count");
			};
			final children:Array<String> = [];
			switch node.field("children")?.expression {
				case null:
				case Items(items):
					for (item in items) switch item {
						case Text(child): children.push(child);
						default: return Err("Child kind must be a string literal");
					}
				default: return Err("Expected literal child list");
			}
			final fields:Map<String, FieldRule> = [];
			for (attr in node.children) {
				if (attr.labels.length != 1) return Err("Expected one field name");
				final name = attr.labels[0];
				if (fields.exists(name)) return Err('Duplicate field rule $kind.$name');
				final type = switch attr.field("type")?.expression {
					case Text(text): text;
					default: return Err('Missing literal type for $kind.$name');
				}
				if (!known(type)) return Err('Unknown type $type');
				final fallback = attr.field("default")?.expression;
				final required = switch attr.field("required")?.expression {
					case null: fallback == null;
					case Boolean(flag): flag;
					default: return Err("Expected literal boolean");
				}
				if (required && fallback != null) return Err('Required field $name has a default');
				fields.set(name, {type: type, required: required, fallback: fallback});
			}
			schema.rules.set(kind, {fields: fields, children: children, labels: labels});
		}
		if (!schema.rules.exists(schema.root)) return Err('Missing root rule ${schema.root}');
		for (rule in schema.rules) for (child in rule.children)
			if (!schema.rules.exists(child)) return Err('Unknown child rule $child');
		return Ok(schema);
	}

	/** Derive the root contract for a plain Haxeon record. Generated codecs check nested record fields. */
	@:generic public static function derive<T>():Result<Schema, String> {
		final info = typeInfo<T>();
		return fromFields(info.name, [for (f in info.fields) {
			var cur = f;
			final wrappers:Array<String> = [];
			while (true) {
				final t = cur.type;
				if (t.startsWith("Array<") && t.endsWith(">")) {
					var found = null;
					for (arg in cur.arguments) if (arg.name == "element") {
						found = arg;
						break;
					}
					if (found == null) break;
					wrappers.push("List");
					cur = found;
				} else if (t.startsWith("Null<") && t.endsWith(">")) {
					var found = null;
					for (arg in cur.arguments) if (arg.name == "element") {
						found = arg;
						break;
					}
					if (found == null) break;
					wrappers.push("Null");
					cur = found;
				} else if (t.startsWith("abstract:")) {
					var found = null;
					for (arg in cur.arguments) if (arg.name == "representation") {
						found = arg;
						break;
					}
					if (found == null) break;
					cur = found;
				} else break;
			}
			var resolved = descriptorType(cur.type);
			var i = wrappers.length;
			while (i-- > 0) resolved = wrappers[i] + "<" + resolved + ">";
			{
				name: f.name, type: resolved
			};
		}]);
	}

	static function descriptorType(type:String):String {
		if (type.startsWith("Array<") && type.endsWith(">"))
			return "List<" + descriptorType(type.substring(6, type.length - 1)) + ">";
		if (type.startsWith("Null<") && type.endsWith(">"))
			return "Null<" + descriptorType(type.substring(5, type.length - 1)) + ">";
		if (type.startsWith("class:")) return "Record";
		return type;
	}

	/** Pass typeInfo<T>().name and the name/type fields projected from its descriptor. */
	public static function fromFields(kind:String,
			descriptors:Array<{name:String, type:String}>):Result<Schema, String> {
		final schema = new Schema(kind);
		final fields:Map<String, FieldRule> = [];
		for (field in descriptors) {
			if (fields.exists(field.name)) return Err('Duplicate field ${field.name}');
			if (!known(field.type)) return Err('Unknown type ${field.type}');
			fields.set(field.name, {type: field.type, required: true, fallback: null});
		}
		schema.rules.set(kind, {fields: fields, children: [], labels: null});
		return Ok(schema);
	}

	static function known(type:String, depth:Int = 0):Bool {
		if (depth >= 64) return false;
		if ((type.startsWith("List<") || type.startsWith("Null<")) && type.endsWith(">"))
			return known(type.substring(5, type.length - 1), depth + 1);
		return switch type {
			case "String", "Bool", "Float", "Int", "Any", "Record": true;
			default: type.startsWith("quantity:") && type.length > 9;
		}
	}

	static function accepts(type:String, value:Value):Bool {
		if (type == "Any") return true;
		if (type.startsWith("Null<")) return value.match(Nil) || accepts(type.substring(5, type.length - 1), value);
		return switch value {
			case Number(n, d): d != "" ? type == "quantity:" + d : type == "Float"
				|| (type == "Int" && n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0);
			case Text(_): type == "String";
			case Boolean(_): type == "Bool";
			case Record(_): type == "Record";
			case List(items): type.startsWith("List<")
				&& items.all(v -> accepts(type.substring(5, type.length - 1), v));
			case Nil: false;
		}
	}

	public function validate(doc:Document, context:Context, path:Block->String, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Evaluator, String>
		return check(doc, context, path, false, previous, invalidate);

	function check(doc:Document, context:Context, path:Block->String, meta:Bool, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Evaluator, String> {
		if (doc.roots.length != 1 || doc.roots[0].kind != root) return Err('Expected one $root root');
		final pending = doc.roots.copy();
		final bindings:Map<String, Expression> = [];
		final types:Map<String, String> = [];
		final paths:Map<String, Bool> = [];
		var index = 0;
		while (index < pending.length) {
			final node = pending[index++];
			final rule = rules.get(node.kind);
			if (rule == null) return Err('Unknown block ${node.kind}');
			if (rule.labels != null && node.labels.length != rule.labels)
				return Err('Wrong label count for ${node.kind} at byte ${node.start}');
			final prefix = path(node);
			if (paths.exists(prefix)) return Err('Duplicate block path $prefix');
			paths.set(prefix, true);
			for (child in node.children) {
				if (!rule.children.contains(child.kind)) return Err('Unexpected ${child.kind} in $prefix');
				pending.push(child);
			}
			for (field in node.fields) if (!rule.fields.exists(field.name))
				return Err('Unknown $prefix.${field.name} at byte ${field.start}');
			for (name => field in rule.fields) {
				final key = prefix + "." + name;
				final resolver = defaults;
				var expr:Null<Expression> = node.field(name)?.expression;
				if (expr == null && resolver != null) expr = resolver(node, name);
				if (expr == null) expr = field.fallback;
				if (expr == null) {
					if (field.required) return Err('Missing $key');
					continue;
				}
				// Defaults are syntax owned by the destination contract. Resolve them in the consumer's context.
				if (meta && node.kind == "field" && name == "default") continue;
				bindings.set(key, expr);
				types.set(key, field.type);
			}
		}
		final evaluator = previous == null ? new Evaluator(context, bindings) : previous.update(bindings, context,
			invalidate);
		for (key => type in types) {
			final value = try evaluator.resolve(key);
			if (!accepts(type, value)) return Err('Expected $type for $key');
		}
		return Ok(evaluator);
	}
}
