package std.expression;

import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;

/** Compare syntax after reparsing, including the capabilities actually used by each expression. */
internal class ExpressionMatch {
	final before:Context;
	final after:Context;
	final beforeAliases:Map<String, String>;
	final afterAliases:Map<String, String>;

	public function new(before:Context, after:Context, beforeAliases:Map<String, String>,
			afterAliases:Map<String, String>) {
		this.before = before;
		this.after = after;
		this.beforeAliases = beforeAliases;
		this.afterAliases = afterAliases;
	}

	function sameUnit(name:String):Bool {
		if (name == "") return true;
		final a = before.units.get(name);
		final b = after.units.get(name);
		return a != null && b != null && a.factor == b.factor && a.dimension == b.dimension;
	}

	function sameItems(a:ReadonlyArray<Expression>, b:ReadonlyArray<Expression>):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length) {
			if (!same(a[i], b[i])) return false;
		}
		return true;
	}

	// The evaluator preserves record iteration order, which a host function can observe.
	function sameRecord(a:ReadonlyMap<String, Expression>, b:ReadonlyMap<String, Expression>):Bool {
		final keys = b.keys();
		for (key => value in a) {
			if (!keys.hasNext() || keys.next() != key) return false;
			final other = b.get(key);
			if (other == null || !same(value, other)) return false;
		}
		return !keys.hasNext();
	}

	public function same(a:Expression, b:Expression):Bool {
		return switch [a, b] {
			case [Decimal(x, u), Decimal(y, v)]: x == y && u == v && sameUnit(u);
			case [Text(x), Text(y)]: x == y;
			case [Reference(x), Reference(y)]: x == y;
			case [ReferencePath(x, xp), ReferencePath(y, yp)]:
				x == y && xp.join(".") == yp.join(".") && beforeAliases.get(x) == afterAliases.get(y);
			case [Boolean(x), Boolean(y)]: x == y;
			case [Nil, Nil]: true;
			case [Path(x), Path(y)]: x.join(".") == y.join(".");
			case [Items(x), Items(y)]: sameItems(x, y);
			case [Record(x), Record(y)]: sameRecord(x, y);
			case [Call(x, args), Call(y, other)]: x == y && before.functions.get(x) == after.functions.get(y)
				&& sameItems(args, other);
			case [Negative(x), Negative(y)] | [Not(x), Not(y)]: same(x, y);
			case [Binary(x, l, r), Binary(y, p, q)]: x == y && same(l, p) && same(r, q);
			case [Conditional(c, x, y), Conditional(d, p, q)]: same(c, d) && same(x, p) && same(y, q);
			default: false;
		}
	}
}
