package compiler.core;

import compiler.core.Diagnostic.CompileError;
import compiler.core.HxonParser.HxonBlock;
import compiler.core.HxonParser.HxonField;
import compiler.core.HxonParser.HxonFile;
import compiler.core.HxonParser.HxonImport;
import compiler.core.HxonParser.HxonTerm;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import runtime.NumberText;
import std.hxon.HxonDialect;
import std.thread.Once;

private class HxonLocalScope {
	public final file:SourceFile;
	/** In the order they are written. */
	public final locals:Array<HxonField>;

	public final bindings:Map<String, HxonField> = [];
	public final outer:Null<HxonLocalScope>;

	public function new(file:SourceFile, locals:Array<HxonField>, outer:Null<HxonLocalScope>) {
		this.file = file;
		this.outer = outer;
		this.locals = locals;
		for (local in locals)
			bindings.set(local.name, local);
	}

	public function lookup(name:String):Null<{field:HxonField, scope:HxonLocalScope}> {
		var found = bindings.get(name);
		if (found != null)
			return {field: found, scope: this};
		return outer == null ? null : outer.lookup(name);
	}
}

/** One file of an embedded document: its path from the directory of the source that embeds it, and its text. */
typedef HxonEmbedFile = {
	final name:String;
	final text:String;
}

/** What an expression evaluates to. */
enum HxonValue {
	/** A number in the base of its unit, and what it measures, empty for a plain number. */
	Number(amount:Float, dimension:String);

	Text(value:String);
	Boolean(value:Bool);
	Nil;
	List(items:Array<HxonConstant>);
	Record(fields:Array<HxonConstantField>);
}

/** An evaluated expression and where it is written. */
typedef HxonConstant = {
	final value:HxonValue;
	final file:SourceFile;
	final start:Int;
	final end:Int;
}

/** `name = constant` in a block or a record, and where its name is. */
typedef HxonConstantField = {
	final name:String;
	final start:Int;
	final constant:HxonConstant;
}

/** A unit suffix: how many of its dimension's base unit one is. */
typedef HxonUnit = {
	final factor:Float;
	final dimension:String;
}

/**
 * A document `Embed.hxon` embeds, with the files it imports in place, and the constants its expressions write.
 *
 * An import stands for the blocks at the top level of the file it names, as `packages/document/src/Loader.hx` puts them: in a
 * block they join its children; at the top level of the main file they join its root block, ahead of the root's own children, when
 * the file has exactly one, and are roots themselves otherwise.
 */
class HxonEmbed {
	/**
	 * The call `Embed.hxon` parses to: of each file's name and text, the main file's first. No declaration can have the name, and
	 * no call of it is left once typed (`HxonTyper`).
	 */
	public static inline final CALL = "$embed-hxon";

	static inline final MAX_DEPTH = 64;
	static inline final MAX_EVALUATION_DEPTH = 128;

	/** The blocks at the top level, those of imported files among them, here and in each block's `children`. */
	public final roots:Array<HxonBlock>;

	/** The files read, the main one first. */
	public final files:Array<HxonEmbedFile> = [];

	final ids:Map<String, HxonBlock> = [];

	/** The scope of each file and block that has bindings, each once per place. */
	final scopes:Array<HxonLocalScope> = [];

	final blockScopes:Map<HxonBlock, HxonLocalScope> = [];
	final localValues:Map<HxonField, HxonValue> = [];
	final activeLocals:Map<HxonField, Bool> = [];
	final site:SourceSpan;
	final read:(name:String, at:SourceSpan) -> String;

	/** The block each imported file was merged into, by the file's name; null for the document's roots. */
	final homes:Map<String, {block:Null<HxonBlock>}> = [];

	final loading:Array<String> = [];

	/**
	 * The document `name` as `site`, the call that embeds it, reads it with `read`: a file's text by its path from the directory of
	 * the source `site` is in, `at` being where it is asked for. An error is one in the file that has it.
	 */
	public static function load(name:String, site:SourceSpan,
			@:escaping read:(name:String, at:SourceSpan) -> String):HxonEmbed {
		var embed = new HxonEmbed(site, read);
		embed.loadRoot(name);
		embed.check();
		return embed;
	}

	function new(site:SourceSpan, @:escaping read:(name:String, at:SourceSpan) -> String) {
		this.site = site;
		this.read = read;
		this.roots = [];
	}

	/**
	 * What `std.schema.Schema` checks of a whole document: every `#id` it writes names a block, and every `let` has a value,
	 * whether or not anything uses them.
	 */
	function check():Void {
		for (scope in scopes)
			for (local in scope.locals)
				checkReferences(local.value, scope.file);
		var pending = roots.copy(), next = 0;
		while (next < pending.length) {
			var block = pending[next++];
			for (field in block.fields)
				checkReferences(field.value, block.file);
			for (child in block.children)
				pending.push(child);
		}
		for (scope in scopes)
			for (local in scope.locals)
				resolveLocal(local, scope, siUnit, local.value, scope.file, 0);
	}

	function checkReferences(term:HxonTerm, file:SourceFile):Void {
		switch term.expression {
			case Reference(id):
				if (!ids.exists(id))
					throw error('No block has the ID #$id', file.span(term.start, term.end));
			case Items(items) | Call(_, items):
				for (item in items)
					checkReferences(item, file);
			case Record(fields):
				for (field in fields)
					checkReferences(field.value, file);
			case Negative(operand) | Not(operand):
				checkReferences(operand, file);
			case Binary(_, left, right):
				checkReferences(left, file);
				checkReferences(right, file);
			case Conditional(condition, then, otherwise):
				checkReferences(condition, file);
				checkReferences(then, file);
				checkReferences(otherwise, file);
			case Decimal(_, _) | Text(_) | Boolean(_) | Nil | Path(_):
		}
	}

	/** The scope `locals`, written in `file`, open inside `outer`, which is `outer` itself when there are none. */
	function open(file:SourceFile, locals:Array<HxonField>, outer:Null<HxonLocalScope>):Null<HxonLocalScope> {
		if (locals.length == 0)
			return outer;
		var scope = new HxonLocalScope(file, locals, outer);
		scopes.push(scope);
		return scope;
	}

	function loadRoot(name:String):Void {
		var main = parse(name, Paths.normalize(name), site, null);
		var mainScope = open(main.file.source, main.file.locals, null);
		if (main.file.roots.length == 1) {
			var root = main.file.roots[0], imported:Array<HxonBlock> = [];
			var rootScope = open(root.file, root.locals, mainScope);
			for (directive in main.file.imports)
				include(directive, main.file.source, main.path, root, rootScope, imported);
			expand(root, main.path, mainScope);
			fill(root, imported.concat(root.children));
			roots.push(root);
		} else
			for (root in merged(main.file.roots, main.file.imports, main.file.source, main.path, null, mainScope))
				roots.push(root);
		loading.pop();
	}

	public function byId(id:String):Null<HxonBlock>
		return ids.get(id);

	/** Reads and parses a file, which is then being loaded until its imports are in place. */
	function parse(name:String, path:String, at:SourceSpan,
			importer:Null<{scope:Null<HxonLocalScope>}>):{
				path:String,
				file:HxonFile
			} {
		var text = read(name, at);
		files.push({name: path, text: text});
		loading.push(path);
		var source = new SourceFile(Paths.join([Paths.directory(site.file.path), path]), text);
		var bound:Map<String, Bool> = [];
		var scope = importer?.scope;
		while (scope != null) {
			for (local in scope.locals)
				bound.set(local.name, true);
			scope = scope.outer;
		}
		return {path: path, file: new HxonParser(source, Embedded, bound).parseFile(importer != null)};
	}

	/** `blocks`, of `source`, in order with what each of `imports` stands for in its place, the children of `home`. */
	function merged(blocks:Array<HxonBlock>, imports:Array<HxonImport>, source:SourceFile, path:String,
			home:Null<HxonBlock>, scope:Null<HxonLocalScope>):Array<HxonBlock> {
		var into:Array<HxonBlock> = [], next = 0;
		for (index in 0...blocks.length + 1) {
			while (next < imports.length && imports[next].before == index)
				include(imports[next++], source, path, home, scope, into);
			if (index < blocks.length) {
				expand(blocks[index], path, scope);
				into.push(blocks[index]);
			}
		}
		return into;
	}

	/** Records the ID of `block`, which `path` holds, and puts what its imports stand for among its children. */
	function expand(block:HxonBlock, path:String, outer:Null<HxonLocalScope>):Void {
		var id = block.id;
		if (id != null) {
			if (ids.exists(id))
				throw error('Duplicate block ID "#$id"', kindSpan(block));
			ids.set(id, block);
		}
		var scope = open(block.file, block.locals, outer);
		if (scope != null)
			blockScopes.set(block, scope);
		fill(block, merged(block.children, block.imports, block.file, path, block, scope));
	}

	static function fill(block:HxonBlock, children:Array<HxonBlock>):Void {
		block.children.truncate(0);
		for (child in children)
			block.children.push(child);
	}

	function include(directive:HxonImport, source:SourceFile, from:String, home:Null<HxonBlock>,
			outer:Null<HxonLocalScope>, into:Array<HxonBlock>):Void {
		var target = directive.target, at = source.span(directive.start, directive.end);
		if (target == "" || target.startsWith("/") || target.contains("\\")
			|| target.contains(":"))
			throw error('Invalid import "$target": write a relative path with "/" between its parts', at);
		var path = Paths.normalize(Paths.join([Paths.directory(from), target]));
		if (loading.indexOf(path) >= 0)
			throw error("Import cycle: " + loading.concat([path]).join(" -> "), at);
		var known = homes.get(path);
		if (known != null) {
			// Two files may both ask for a catalog they share.
			if (known.block == home)
				return;
			throw error('"$path" is already imported into another block: its blocks can only be in one place', at);
		}
		if (loading.length >= MAX_DEPTH)
			throw error("Import nesting limit", at);
		homes.set(path, {block: home});
		var file = parse(path, path, at, {scope: outer}).file;
		var fileScope = open(file.source, file.locals, outer);
		for (block in merged(file.roots, file.imports, file.source, path, home, fileScope))
			into.push(block);
		loading.pop();
	}

	/** Where `block` says its kind. */
	public static function kindSpan(block:HxonBlock):SourceSpan
		return block.file.span(block.start, block.start + block.kind.byteLength());

	/**
	 * The constant `term`, in `file`, writes, with the suffixes `unit` knows; a reference is the ID of a block of this document.
	 * A path resolves any lexical `let` in scope for `block`; any other path or a call has no constant value and is an error.
	 */
	public function evaluate(term:HxonTerm, file:SourceFile, unit:(suffix:String) -> Null<HxonUnit>,
			?block:HxonBlock):HxonConstant {
		var scope = block == null ? null : blockScopes.get(block);
		return evaluateInScope(term, file, unit, scope, 0);
	}

	function evaluateInScope(term:HxonTerm, file:SourceFile, unit:(suffix:String) -> Null<HxonUnit>,
			scope:Null<HxonLocalScope>, depth:Int):HxonConstant
		return {
			value: valueOf(term, file, unit, scope, depth),
			file: file,
			start: term.start,
			end: term.end
		};

	function resolveLocal(field:HxonField, scope:HxonLocalScope, unit:(suffix:String) -> Null<HxonUnit>,
			use:HxonTerm, useFile:SourceFile, depth:Int):HxonValue {
		var cached = localValues.get(field);
		if (cached != null)
			return cached;
		if (activeLocals.exists(field))
			throw error('Cyclic reference to let "${field.name}"', useFile.span(use.start, use.end));
		activeLocals.set(field, true);
		var value = try valueOf(field.value, scope.file, unit, scope, depth) catch (error:Exception) {
			activeLocals.remove(field);
			throw error;
		};
		activeLocals.remove(field);
		localValues.set(field, value);
		return value;
	}

	function valueOf(term:HxonTerm, file:SourceFile, unit:(suffix:String) -> Null<HxonUnit>,
			scope:Null<HxonLocalScope>, depth:Int):HxonValue {
		function fault(message:String, at:HxonTerm):CompileError
			return error(message, file.span(at.start, at.end));
		function number(amount:Float, dimension:String):HxonValue {
			if (!Math.isFinite(amount))
				throw fault("Non-finite number", term);
			return Number(amount, dimension);
		}
		function inner(operand:HxonTerm):HxonValue
			return valueOf(operand, file, unit, scope, depth + 1);
		function boolean(operand:HxonTerm, op:String):Bool
			return switch inner(operand) {
				case Boolean(flag): flag;
				case other: throw fault('Expected a boolean for $op, found ${describe(other)}', operand);
			};
		if (depth >= MAX_EVALUATION_DEPTH)
			throw fault("Expression depth exceeded", term);
		return switch term.expression {
			case Decimal(spelling, ""): number(NumberText.parseFloat(spelling), "");
			case Decimal(spelling, suffix):
				var known = unit(suffix);
				if (known == null)
					throw fault('Unknown unit "$suffix"', term);
				number(NumberText.parseFloat(spelling) * known.factor, known.dimension);
			case Text(text): Text(text);
			case Boolean(flag): Boolean(flag);
			case Nil: Nil;
			case Reference(id):
				if (!ids.exists(id))
					throw fault('No block has the ID #$id', term);
				Text(id);
			case Path(parts):
				if (parts.length == 1 && scope != null) {
					var local = scope.lookup(parts[0]);
					if (local != null)
						return resolveLocal(local.field, local.scope, unit, term, file, depth + 1);
				}
				throw fault('"${parts.join(".")}" is not a constant, which embedded HXON needs: write a text in quotes',
					term);
			case Call(name, arguments):
				// The functions of `std.expression.Units`, which are the only ones whose value is known here.
				var wanted = switch name {
					case "period": "frequency";
					case "frequency": "time";
					default: throw fault('"$name(...)" is not a constant, which embedded HXON needs', term);
				};
				var values = [for (argument in arguments) inner(argument)];
				if (values.length != 1)
					throw fault('$name() expects one $wanted argument', term);
				switch values[0] {
					case Number(amount, dimension) if (dimension == wanted):
						if (!(amount > 0.0) || !Math.isFinite(amount))
							throw fault('$name() requires a positive finite $wanted', term);
						number(1.0 / amount, name == "period" ? "time" : "frequency");
					default:
						throw fault('$name() expects a $wanted quantity (e.g. ${name == "period" ? "50Hz" : "20ms"})',
							term);
				}
			case Negative(operand):
				switch inner(operand) {
					case Number(amount, dimension): number(-amount, dimension);
					case other: throw fault('Expected a number for -, found ${describe(other)}', operand);
				}
			case Not(operand): Boolean(!boolean(operand, "!"));
			case Binary(op, left, right) if (op == "&&" || op == "||"):
				var first = boolean(left, op);
				// The left side alone decides `false && x` and `true || x`.
				Boolean(first == (op == "||") ? first : boolean(right, op));
			case Binary(op, left, right):
				var first = inner(left), second = inner(right);
				if (op == "in") {
					switch second {
						case List(items):
							var found = false;
							for (item in items) {
								var matched = valuesEqual(first, item.value);
								if (matched == null)
									throw fault('Cannot compare ${describe(first)} with ${describe(item.value)} for in',
										term);
								if (matched)
									found = true;
							}
							return Boolean(found);
						default:
							throw fault('Expected a list for in, found ${describe(second)}', right);
					}
				}
				if (op == "/" && second.match(Number(0, _)))
					throw fault("Division by zero", term);
				if (op == "-" && first.match(List(_)) && second.match(List(_))) {
					switch [first, second] {
						case [List(a), List(b)]:
							var kept:Array<HxonConstant> = [];
							for (item in a) {
								var excluded = false;
								for (other in b) {
									var matched = valuesEqual(item.value, other.value);
									if (matched == null)
										throw fault('Cannot compare ${describe(item.value)} with ${describe(other.value)} for -',
											term);
									if (matched)
										excluded = true;
								}
								if (!excluded)
									kept.push(item);
							}
							return List(kept);
						default:
					}
				}
				var result = binary(op, first, second);
				if (result == null)
					throw fault('Cannot apply $op to ${describe(first)} and ${describe(second)}', term);
				switch result {
					case Number(amount, dimension): number(amount, dimension);
					default: result;
				}
			case Conditional(condition, then, otherwise):
				inner(boolean(condition, "a condition") ? then : otherwise);
			case Items(items): List([for (item in items) evaluateInScope(item, file, unit, scope, depth + 1)]);
			case Record(fields): Record([for (field in fields)
				{
					name: field.name, start: field.start,
					constant: evaluateInScope(field.value, file, unit, scope, depth + 1)
				}]);
		};
	}

	/** How messages name what a value is. */
	public static function describe(value:HxonValue):String
		return switch value {
			case Number(_, ""): "a number";
			case Number(_, dimension): "a quantity of " + dimension;
			case Text(_): "text";
			case Boolean(_): "a boolean";
			case Nil: "null";
			case List(_): "a list";
			case Record(_): "a record";
		};

	/**
	 * Equal up to the rounding of unit conversions, four units in the last place, as `std.expression.Evaluator` compares:
	 * `3mm == 0.3cm` holds in every base unit.
	 */
	static function near(a:Float, b:Float):Bool
		return a == b || Math.abs(a - b) <= Math.max(Math.abs(a), Math.abs(b)) * 8.881784197001252e-16;

	/** Whether two constant values compare equal under HXON's rules, or null when they cannot compare. */
	static function valuesEqual(left:HxonValue, right:HxonValue):Null<Bool> {
		return switch [left, right] {
			case [Boolean(a), Boolean(b)]: a == b;
			case [Nil, Nil]: true;
			case [Nil, _] | [_, Nil]: false;
			case [Number(a, x), Number(b, y)] if (x == y): near(a, b);
			case [Text(a), Text(b)]: a == b;
			default: null;
		};
	}

	/** The value of a comparison or an arithmetic operator, null when it does not take these operands. */
	static function binary(op:String, left:HxonValue, right:HxonValue):Null<HxonValue> {
		var order:Null<Int> = switch [left, right] {
			case [Number(a, x), Number(b, y)] if (x == y): near(a, b) ? 0 : a < b ? -1 : 1;
			case [Text(a), Text(b)]: a == b ? 0 : a < b ? -1 : 1;
			default: null;
		};
		var equal = valuesEqual(left, right);
		if (op == "==" || op == "!=")
			return equal == null ? null : Boolean(equal == (op == "=="));
		if (op.startsWith("<") || op.startsWith(">")) {
			if (order == null)
				return null;
			return Boolean(order == 0 ? op.byteLength() == 2 : (order < 0) == op.startsWith("<"));
		}
		return switch [left, right] {
			case [List(a), List(b)] if (op == "+"): List(a.concat(b));
			case [Number(a, x), Number(b, y)]:
				switch op {
					case "+" if (x == y): Number(a + b, x);
					case "-" if (x == y): Number(a - b, x);
					case "*" if (x == "" || y == ""): Number(a * b, x + y);
					case "/" if (x == y): Number(a / b, "");
					case "/" if (y == ""): Number(a / b, x);
					default: null;
				}
			default: null;
		};
	}

	/**
	 * The unit `suffix` in SI base units, as `std.expression.Units.si()` has it, or one over another (`kg/m3`), which measures
	 * what the two do: a density, a velocity, else `mass/area` as written.
	 */
	public static function siUnit(suffix:String):Null<HxonUnit> {
		var parts = suffix.splitOnce("/");
		if (parts == null)
			return siUnits().get(suffix);
		var units = siUnits(), over = units.get(parts.before), under = units.get(parts.after);
		if (over == null || under == null)
			return null;
		var measured = over.dimension + "/" + under.dimension;
		return {factor: over.factor / under.factor, dimension: quotientName(measured)};
	}

	static function quotientName(measured:String):String
		return switch measured {
			case "mass/volume": "density";
			case "length/time": "linear_velocity";
			case "angle/time": "angular_velocity";
			case "force/length": "stiffness";
			case "torque/angle": "rotational_stiffness";
			case "force/area": "pressure";
			case "energy/time": "power";
			default: measured;
		}

	/** Built by the first unit a program embeds: most never embed one. */
	static final unitTable = new Once<Map<String, HxonUnit>>();

	static function siUnits():Map<String, HxonUnit>
		return unitTable.get(buildSiUnits);

	static function buildSiUnits():Map<String, HxonUnit> {
		var units:Map<String, HxonUnit> = [];
		function measure(dimension:String, factors:Map<String, Float>):Void
			for (suffix => factor in factors)
				units.set(suffix, {factor: factor, dimension: dimension});
		measure("length",
			["m" => 1.0, "cm" => 0.01, "mm" => 0.001, "um" => 1e-6, "km" => 1e3, "in" => 0.0254, "ft" => 0.3048]);
		measure("area", [
			"m2" => 1.0, "cm2" => 1e-4, "mm2" => 1e-6, "in2" => 0.0254 * 0.0254, "ft2" => 0.3048 * 0.3048
		]);
		measure("volume", [
			"m3" => 1.0, "cm3" => 1e-6, "mm3" => 1e-9, "in3" => 0.0254 * 0.0254 * 0.0254,
			"ft3" => 0.3048 * 0.3048 * 0.3048
		]);
		measure("angle", ["rad" => 1.0, "mrad" => 1e-3, "deg" => Math.PI / 180.0, "rev" => 2.0 * Math.PI]);
		measure("time", ["s" => 1.0, "ms" => 1e-3, "us" => 1e-6, "ns" => 1e-9, "min" => 60.0]);
		measure("frequency", ["Hz" => 1.0, "kHz" => 1e3, "MHz" => 1e6]);
		measure("mass", ["kg" => 1.0, "g" => 1e-3, "mg" => 1e-6]);
		measure("force", ["N" => 1.0, "mN" => 1e-3, "kN" => 1e3]);
		measure("energy", ["J" => 1.0, "mJ" => 1e-3, "kJ" => 1e3, "MJ" => 1e6, "Wh" => 3600.0, "kWh" => 3.6e6]);
		measure("torque", ["Nm" => 1.0, "mNm" => 1e-3, "Nmm" => 1e-3]);
		measure("power", ["W" => 1.0, "mW" => 1e-3, "kW" => 1e3, "MW" => 1e6]);
		measure("pressure", ["Pa" => 1.0, "kPa" => 1e3, "MPa" => 1e6, "GPa" => 1e9, "bar" => 1e5]);
		measure("voltage", ["V" => 1.0, "mV" => 1e-3, "kV" => 1e3]);
		measure("current", ["A" => 1.0, "mA" => 1e-3, "uA" => 1e-6]);
		measure("rotational_stiffness", ["Nm_rad" => 1.0]);
		measure("stiffness", ["N_m" => 1.0, "N_mm" => 1e3]);
		measure("damping", ["Nms_rad" => 1.0, "Ns_m" => 1.0]);
		measure("linear_velocity", ["m_s" => 1.0, "mm_s" => 1e-3]);
		measure("angular_velocity", ["rad_s" => 1.0, "deg_s" => Math.PI / 180.0, "rpm" => Math.PI / 30.0]);
		measure("linear_acceleration", ["m_s2" => 1.0, "mm_s2" => 1e-3]);
		measure("angular_acceleration", ["rad_s2" => 1.0, "deg_s2" => Math.PI / 180.0]);
		return units;
	}

	static function error(message:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, span));
}
