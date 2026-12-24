package std.schema;

import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.Problem;
import std.document.SourceFile;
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

/** A checked document: its evaluator, and the prefix each block's fields have in it. */
internal typedef Checked = {
	final model:Evaluator;
	final keys:Map<Block, String>;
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
		if (doc.imports.length > 0) return Err(locate(doc, doc.imports[0].file, doc.imports[0].start,
			"A schema is one file and cannot import"));
		final top = doc.roots[0];
		_ = try rejectDefaults(doc, doc.files[0].defaultBlocks());
		_ = try rejectDefaults(doc, top.defaults);
		final schema = new Schema(top.labels[0]);
		for (node in top.children) {
			if (node.labels.length != 1) return Err("Expected one block kind");
			_ = try rejectDefaults(doc, node.defaults);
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
				_ = try rejectDefaults(doc, attr.defaults);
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
		for (kind => rule in schema.rules) for (name => field in rule.fields) {
			final target = referenceKind(field.type);
			if (target != null && target != "" && !schema.rules.exists(target))
				return Err('Unknown block kind $target in the type of $kind.$name');
		}
		return Ok(schema);
	}

	/** A default there would read as part of the contract, and which one wins would be unclear. */
	static function rejectDefaults(doc:Document, defaults:Array<Block>):Result<Void, String> {
		if (defaults.length == 0) return Ok();
		return Err(locate(doc, defaults[0].file, defaults[0].start,
			"A schema cannot hold a defaults block: give the field a default"));
	}

	static function locate(doc:Document, file:SourceFile, offset:Int, message:String):String
		return new Problem(offset, message, file:).describe(doc.source);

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
			case "String", "Bool", "Float", "Int", "Any", "Record", "reference": true;
			default: (type.startsWith("quantity:") && type.length > 9)
				|| (type.startsWith("reference:") && type.length > 10);
		}
	}

	/** The block kind a reference type names, empty for a block of any kind, or null for a type of something else. */
	static function referenceKind(type:String):Null<String> {
		if (type.startsWith("List<")
			|| type.startsWith("Null<")) return referenceKind(type.substring(5, type.length - 1));
		if (type == "reference") return "";
		return type.startsWith("reference:") ? type.substring(10) : null;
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
		if (type.startsWith("Null<")) return value.match(Nil) || accepts(type.substring(5, type.length - 1), value);
		return switch value {
			case Number(n, d): d != "" ? type == "quantity:" + d : type == "Float"
				|| (type == "Int" && n.floor() == n && n >= -2147483648.0 && n <= 2147483647.0);
			case Text(_): type == "String" || type == "reference" || type.startsWith("reference:");
			case Boolean(_): type == "Bool";
			case Record(_): type == "Record";
			case List(items): type.startsWith("List<")
				&& items.all(v -> accepts(type.substring(5, type.length - 1), v));
			case Nil: false;
		}
	}

	/**
	 * Check a document and evaluate it, or return the first error. `path` gives each block the prefix formulas name its fields by.
	 * Blocks may share one as long as no formula uses it.
	 */
	public function validate(doc:Document, context:Context, path:Block->String, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Evaluator, String> {
		final checked = try check(doc, context, path, false, previous, invalidate);
		return Ok(checked.model);
	}

	internal function check(doc:Document, context:Context, path:Block->String, meta:Bool, ?previous:Evaluator,
			?invalidate:Array<String>):Result<Checked, String> {
		final unresolved = doc.unresolvedImport();
		if (unresolved != null && !meta) return Err(locate(doc, unresolved.file, unresolved.start,
			'"${unresolved.target}" is not imported: parse the document with imports'));
		if (doc.roots.length != 1 || doc.roots[0].kind != root) return Err('Expected one $root root');
		final nodes = doc.roots.copy();
		final prefixes:Array<String> = [];
		final sharing:Map<String, Int> = [];
		for (file in doc.files) _ = try checkDefaults(doc, file.defaultBlocks());
		var index = 0;
		while (index < nodes.length) {
			final node = nodes[index++];
			function wrong(message:String):String return locate(doc, node.file, node.start, message);
			final rule = rules.get(node.kind);
			if (rule == null) return Err(wrong('Unknown block ${node.kind}'));
			if (rule.labels != null && node.labels.length != rule.labels)
				return Err(wrong('Wrong label count for ${node.kind}: expected ${rule.labels}, found ${node.labels.length}'));
			final prefix = path(node);
			prefixes.push(prefix);
			sharing.set(prefix, (sharing.get(prefix) ?? 0) + 1);
			for (child in node.children) {
				if (!rule.children.contains(child.kind))
					return Err(locate(doc, child.file, child.start, 'Unexpected ${child.kind} in $prefix'));
				nodes.push(child);
			}
			_ = try checkFields(doc, node, rule, prefix);
			_ = try checkDefaults(doc, node.defaults);
		}

		// Blocks that share a path are told apart by their order. No formula can spell such a key.
		final keys:Map<Block, String> = [];
		final order:Map<String, Int> = [];
		for (i in 0...nodes.length) {
			final prefix = prefixes[i];
			if (sharing.get(prefix) == 1) {
				keys.set(nodes[i], prefix);
				continue;
			}
			final place = (order.get(prefix) ?? 0) + 1;
			order.set(prefix, place);
			keys.set(nodes[i], '$prefix~$place');
		}
		final bindings:Map<String, Expression> = [];
		final types:Map<String, {type:String, node:Block, field:Null<Field>}> = [];
		for (node in nodes) {
			final rule = rules.get(node.kind);
			final prefix = keys.get(node);
			if (rule == null || prefix == null) continue;
			for (name => field in rule.fields) {
				final key = prefix + "." + name;
				final written = node.field(name) ?? node.inherited(name);
				final resolver = defaults;
				var expr:Null<Expression> = written?.expression;
				if (expr == null && resolver != null) expr = resolver(node, name);
				if (expr == null) expr = field.fallback;
				if (expr == null) {
					if (field.required) return Err(locate(doc, node.file, node.start, 'Missing $key'));
					continue;
				}
				// Defaults are syntax owned by the destination contract. Resolve them in the consumer's context.
				if (meta && node.kind == "field" && name == "default") continue;
				final fault = misreference(expr, doc, sharing);
				if (fault != null)
					return Err(locate(doc, written?.file ?? node.file, written?.start ?? node.start, '$fault in $key'));
				bindings.set(key, expr);
				types.set(key, {type: field.type, node: node, field: written});
			}
		}
		final evaluator = previous == null ? new Evaluator(context, bindings) : previous.update(bindings, context,
			invalidate);
		for (key => expected in types) {
			final value = try evaluator.resolve(key);
			final field = expected.field;
			function wrong(message:String):String
				return locate(doc, field?.file ?? expected.node.file, field?.start ?? expected.node.start, message);
			if (!accepts(expected.type, value)) return Err(wrong('Expected ${expected.type} for $key'));
			final kind = referenceKind(expected.type);
			final fault = kind == null ? null : misdirected(kind, value, doc);
			if (fault != null) return Err(wrong('Wrong reference in $key: $fault'));
		}
		return Ok({model: evaluator, keys: keys});
	}

	static function checkFields(doc:Document, node:Block, rule:BlockRule, prefix:String):Result<Void, String> {
		for (field in node.fields) if (!rule.fields.exists(field.name))
			return Err(locate(doc, field.file, field.keyStart, 'Unknown $prefix.${field.name}'));
		return Ok();
	}

	/** A `defaults` block is checked against its kind even where no block takes anything from it. */
	function checkDefaults(doc:Document, defaults:Array<Block>):Result<Void, String> {
		for (node in defaults) {
			final rule = rules.get(node.kind);
			if (rule == null) return Err(locate(doc, node.file, node.start, 'Unknown block ${node.kind} in defaults'));
			_ = try checkFields(doc, node, rule, "defaults " + node.kind);
		}
		// Those no block takes are never evaluated, but may still name a block that is gone.
		for (node in defaults) for (field in node.fields) {
			final fault = misreference(field.expression, doc, []);
			if (fault != null) return Err(locate(doc, field.file, field.start, '$fault in defaults ${node.kind}'));
		}
		return Ok();
	}

	/** The first `#id` in an expression that names no block, or path that names several. */
	static function misreference(expr:Expression, doc:Document, sharing:Map<String, Int>):Null<String> {
		var fault:Null<String> = null;
		expr.visit(part -> {
			if (fault == null) switch part {
				case Reference(id) if (doc.byId(id) == null): fault = 'No block has the ID #$id, used';
				case Path(parts):
					final owner = parts.slice(0, parts.length - 1).join(".");
					final count = sharing.get(owner) ?? 0;
					if (count > 1) fault = 'Ambiguous reference ${parts.join(".")} ($count blocks are $owner)';
				default:
			}
		});
		return fault;
	}
}
