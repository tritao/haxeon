package std.expression;

/** Evaluate a set of named expressions in a single pass, memoizing references within that pass. */
class Evaluator {
	final context:Context;
	final bindings:Map<String, Expression> = [];
	final aliases:Map<String, String> = [];
	final locals:Map<String, Map<String, String>> = [];
	final evaluated:Array<String> = [];
	final reused:Array<String> = [];
	final values:Map<String, Value> = [];
	final active:Map<String, Bool> = [];
	final edges:Map<String, Array<String>> = [];

	public function new(context:Context, bindings:Map<String, Expression>, ?aliases:Map<String, String>,
			?locals:Map<String, Map<String, String>>) {
		this.context = context.snapshot();
		for (key => expr in bindings) this.bindings.set(key, expr);
		if (aliases != null) {
			for (id => prefix in aliases) this.aliases.set(id, prefix);
		}
		if (locals != null) {
			for (owner => scope in locals) {
				final copy:Map<String, String> = [];
				for (name => target in scope) copy.set(name, target);
				this.locals.set(owner, copy);
			}
		}
	}

	/** Successful evaluations in completion order. Repeated reads within this pass do not count. */
	public function evaluatedKeys():Array<String> return evaluated.copy();

	/** Cached bindings inherited from the preceding pass. */
	public function reusedKeys():Array<String> return reused.copy();

	/** Start an independent pass. Supply all current expressions, including unchanged ones. */
	public function update(inputs:Map<String, Expression>, ?context:Context, ?invalidate:Array<String>,
			?aliases:Map<String, String>, ?locals:Map<String, Map<String, String>>):Evaluator {
		final next = new Evaluator(context ?? this.context, inputs, aliases ?? this.aliases, locals ?? this.locals);
		final compare = new ExpressionMatch(this.context, next.context, this.aliases, next.aliases, this.locals,
			next.locals);
		final reverse:Map<String, Array<String>> = [];
		final dirty:Map<String, Bool> = [];
		final queue:Array<String> = [];
		for (key in values.keys()) {
			final old = bindings.get(key);
			final current = next.bindings.get(key);
			if (old == null || current == null || !compare.same(old, current, key)) queue.push(key);
			final refs = edges.get(key);
			if (refs != null) {
				for (ref in refs) {
					final users = reverse.get(ref);
					if (users == null) reverse.set(ref, [key]);
					else users.push(key);
				}
			}
		}
		if (invalidate != null) {
			for (key in invalidate) queue.push(key);
		}

		// Traverse the old graph before carrying anything forward. Removed inputs and
		// rewired references must invalidate their former users, including shared chains.
		var cursor = 0;
		while (cursor < queue.length) {
			final key = queue[cursor++];
			if (dirty.exists(key)) continue;
			dirty.set(key, true);
			final users = reverse.get(key);
			if (users != null) {
				for (user in users) queue.push(user);
			}
		}
		for (key => value in values) {
			if (!dirty.exists(key)) {
				next.values.set(key, value);
				// Successful dependency lists never change. Public queries return a copy.
				final refs = edges.get(key);
				if (refs != null) next.edges.set(key, refs);
				next.reused.push(key);
			}
		}
		return next;
	}

	/** Direct references visited for this binding, in evaluation order. */
	public function hasBinding(key:String):Bool return bindings.exists(key);

	public function dependencies(key:String):Array<String> return edges.get(key)?.copy() ?? [];

	public function resolve(key:String):Result<Value, String> return lookup(key, 0);

	function lookup(key:String, depth:Int):Result<Value, String> {
		final cached = values.get(key);
		if (cached != null) return Ok(cached);
		if (active.exists(key)) return Err('Cyclic reference to $key');
		final expression = bindings.get(key);
		if (expression == null) {
			final hostValue = context.variables.get(key);
			if (hostValue != null) return Ok(hostValue);
			return Err('Unknown reference $key');
		}
		active.set(key, true);
		edges.set(key, []);
		final result = evaluate(key, expression, depth);
		active.remove(key);
		return switch result {
			case Ok(value):
				values.set(key, value);
				evaluated.push(key);
				Ok(value);
			case Err(message): Err('$key: $message');
		}
	}

	function evaluate(owner:String, expr:Expression, depth:Int):Result<Value, String> {
		if (depth >= 128) return Err("Expression depth exceeded");
		final next = depth + 1;
		return switch expr {
			case Decimal(spelling, suffix):
				final n = switch Float.parse(spelling) {
					case Ok(value): value;
					case Err(_): return Err("Invalid number");
				};
				if (suffix == "") {
					number(n, "");
				}
				else {
					final unit = context.units.get(suffix);
					if (unit == null) return Err('Unknown suffix $suffix');
					number(n * unit.factor, unit.dimension);
				}
			case Text(s): Ok(Text(s));
			case Reference(id): Ok(Text(id));
			case ReferencePath(id, parts):
				final prefix = aliases.get(id);
				final key = (prefix ?? ('#$id')) + "." + parts.join(".");
				final names = edges.get(owner);
				names?.push(key);
				lookup(key, next);
			case Boolean(b): Ok(Boolean(b));
			case Nil: Ok(Nil);
			case Path(parts):
				final key = parts.length == 1 ? (locals.get(owner)?.get(parts[0]) ?? parts[0]) : parts.join(".");
				final names = edges.get(owner);
				names?.push(key);
				lookup(key, next);
			case Negative(arg):
				switch evaluate(owner, arg, next) {
					case Ok(Number(n, d)): number(-n, d);
					case Ok(_): Err("Expected number");
					case Err(e): Err(e);
				}
			case Not(arg): Ok(Boolean(!(try boolean(owner, arg, next, "!"))));
			case Binary(op, a, b) if (op == "&&" || op == "||"):
				final left = try boolean(owner, a, next, op);
				// The left side alone decides `false && x` and `true || x`.
				Ok(Boolean(left == (op == "||") ? left : try boolean(owner, b, next, op)));
			case Conditional(condition, then, otherwise):
				evaluate(owner, (try boolean(owner, condition, next, "if")) ? then : otherwise, next);
			case Binary(op, a, b):
				final left = try evaluate(owner, a, next);
				final right = try evaluate(owner, b, next);
				binary(op, left, right);
			case Items(items):
				final values:Array<Value> = [];
				for (item in items) values.push(try evaluate(owner, item, next));
				Ok(List(values));
			case Record(fields):
				final result:Map<String, Value> = [];
				for (key => value in fields) result.set(key, try evaluate(owner, value, next));
				Ok(Record(result));
			case Call(name, args):
				final fn = context.functions.get(name);
				if (fn == null) return Err('Unknown function $name');
				final values:Array<Value> = [];
				for (arg in args) values.push(try evaluate(owner, arg, next));
				fn(values);
		}
	}

	function boolean(owner:String, expr:Expression, depth:Int, op:String):Result<Bool, String> {
		return switch try evaluate(owner, expr, depth) {
			case Boolean(flag): Ok(flag);
			case other: Err('Expected a boolean for $op, found ${describe(other)}');
		}
	}

	static function number(n:Float, d:String):Result<Value, String>
		return n.isFinite() ? Ok(Number(n, d)) : Err("Non-finite number");

	/** How messages name what a value is. */
	static function describe(value:Value):String {
		return switch value {
			case Number(_, ""): "a number";
			case Number(_, dimension): "a quantity of " + dimension;
			case Text(_): "text";
			case Boolean(_): "a boolean";
			case Nil: "null";
			case List(_): "a list";
			case Record(_): "a record";
		}
	}

	/**
	 * Equal up to the rounding of unit conversions, four units in the last place: `3mm == 0.3cm` holds in every base unit.
	 * Whole numbers below 2^50 compare exactly.
	 */
	static function near(a:Float, b:Float):Bool
		return a == b || (a - b).abs() <= a.abs().max(b.abs()) * 8.881784197001252e-16;

	/** Below, at or above zero as `left` is before, equal to or after `right`. */
	static function compare(op:String, left:Value, right:Value):Result<Int, String> {
		return switch [left, right] {
			case [Number(a, x), Number(b, y)] if (x == y): Ok(near(a, b) ? 0 : a < b ? -1 : 1);
			case [Text(a), Text(b)]: Ok(a == b ? 0 : a < b ? -1 : 1);
			default: Err('Cannot compare ${describe(left)} with ${describe(right)} for $op');
		}
	}

	static function equal(op:String, left:Value, right:Value):Result<Bool, String> {
		return switch [left, right] {
			case [Boolean(a), Boolean(b)]: Ok(a == b);
			case [Nil, _] | [_, Nil]: Ok(left.match(Nil) && right.match(Nil));
			default: Ok((try compare(op, left, right)) == 0);
		}
	}

	static function binary(op:String, left:Value, right:Value):Result<Value, String> {
		switch op {
			case "==": return Ok(Boolean(try equal(op, left, right)));
			case "!=": return Ok(Boolean(!(try equal(op, left, right))));
			case "<": return Ok(Boolean((try compare(op, left, right)) < 0));
			case "<=": return Ok(Boolean((try compare(op, left, right)) <= 0));
			case ">": return Ok(Boolean((try compare(op, left, right)) > 0));
			case ">=": return Ok(Boolean((try compare(op, left, right)) >= 0));
			case "in":
				return switch right {
					case List(items):
						var found = false;
						for (item in items) {
							if (try equal("in", left, item)) found = true;
						}
						Ok(Boolean(found));
					default: Err('Expected a list for in, found ${describe(right)}');
				};
			default:
		}
		return switch [left, right] {
			case [List(a), List(b)] if (op == "+"): Ok(List(a.concat(b)));
			case [List(a), List(b)] if (op == "-"):
				final kept:Array<Value> = [];
				for (item in a) {
					var excluded = false;
					for (other in b) {
						if (try equal("-", item, other)) excluded = true;
					}
					if (!excluded) kept.push(item);
				}
				Ok(List(kept));
			case [Number(a, x), Number(b, y)]:
				switch op {
					case "+" if (x == y): number(a + b, x);
					case "-" if (x == y): number(a - b, x);
					case "*" if (x == "" || y == ""): number(a * b, x + y);
					case "/" if (b == 0): Err("Division by zero");
					case "/" if (x == y || y == ""): number(a / b, x == y ? "" : x);
					default: Err('Incompatible dimensions for $op');
				}
			default:
				op == "+" || op == "-"
					? Err('Expected numbers or lists for $op')
					: Err('Expected numbers for $op');
		}
	}
}
