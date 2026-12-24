package std.expression;

/** Evaluate a set of named expressions in a single pass, memoizing references within that pass. */
class Evaluator {
	final context:Context;
	final bindings:Map<String, Expression> = [];
	final evaluated:Array<String> = [];
	final reused:Array<String> = [];
	final values:Map<String, Value> = [];
	final active:Map<String, Bool> = [];
	final edges:Map<String, Array<String>> = [];

	public function new(context:Context, bindings:Map<String, Expression>) {
		this.context = context.snapshot();
		for (key => expr in bindings) this.bindings.set(key, expr);
	}

	/** Successful evaluations in completion order. Repeated reads within this pass do not count. */
	public function evaluatedKeys():Array<String> return evaluated.copy();

	/** Cached bindings inherited from the preceding pass. */
	public function reusedKeys():Array<String> return reused.copy();

	/** Start an independent pass. Supply all current expressions, including unchanged ones. */
	public function update(inputs:Map<String, Expression>, ?context:Context, ?invalidate:Array<String>):Evaluator {
		final next = new Evaluator(context ?? this.context, inputs);
		final compare = new ExpressionMatch(this.context, next.context);
		final reverse:Map<String, Array<String>> = [];
		final dirty:Map<String, Bool> = [];
		final queue:Array<String> = [];
		for (key in values.keys()) {
			final old = bindings.get(key);
			final current = next.bindings.get(key);
			if (old == null || current == null || !compare.same(old, current)) queue.push(key);
			final refs = edges.get(key);
			if (refs != null) for (ref in refs) {
				final users = reverse.get(ref);
				if (users == null) reverse.set(ref, [key]);
				else users.push(key);
			}
		}
		if (invalidate != null) for (key in invalidate) queue.push(key);

		// Traverse the old graph before carrying anything forward. Removed inputs and
		// rewired references must invalidate their former users, including shared chains.
		var cursor = 0;
		while (cursor < queue.length) {
			final key = queue[cursor++];
			if (dirty.exists(key)) continue;
			dirty.set(key, true);
			final users = reverse.get(key);
			if (users != null) for (user in users) queue.push(user);
		}
		for (key => value in values) if (!dirty.exists(key)) {
			next.values.set(key, value);
			// Successful dependency lists never change. Public queries return a copy.
			final refs = edges.get(key);
			if (refs != null) next.edges.set(key, refs);
			next.reused.push(key);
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
		if (expression == null) return Err('Unknown reference $key');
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
				if (suffix == "") number(n, "");
				else {
					final unit = context.units.get(suffix);
					if (unit == null) return Err('Unknown suffix $suffix');
					number(n * unit.factor, unit.dimension);
				}
			case Text(s): Ok(Text(s));
			case Reference(id): Ok(Text(id));
			case Boolean(b): Ok(Boolean(b));
			case Nil: Ok(Nil);
			case Path(parts):
				final key = parts.join(".");
				final names = edges.get(owner);
				if (names != null) names.push(key);
				lookup(key, next);
			case Negative(arg):
				switch evaluate(owner, arg, next) {
					case Ok(Number(n, d)): number(-n, d);
					case Ok(_): Err("Expected number");
					case Err(e): Err(e);
				}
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

	static function number(n:Float, d:String):Result<Value, String>
		return n.isFinite() ? Ok(Number(n, d)) : Err("Non-finite number");

	static function binary(op:String, left:Value, right:Value):Result<Value, String> {
		return switch [left, right] {
			case [Number(a, x), Number(b, y)]:
				switch op {
					case "+" if (x == y): number(a + b, x);
					case "-" if (x == y): number(a - b, x);
					case "*" if (x == "" || y == ""): number(a * b, x + y);
					case "/" if (b == 0): Err("Division by zero");
					case "/" if (x == y || y == ""): number(a / b, x == y ? "" : x);
					default: Err('Incompatible dimensions for $op');
				}
			default: Err('Expected numbers for $op');
		}
	}
}
