package std.expression;

import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;

/** Compare syntax after reparsing, including the capabilities actually used by each expression. */
internal class ExpressionMatch {
	final before:Context;
	final after:Context;
	final beforeAliases:Map<String, String>;
	final afterAliases:Map<String, String>;
	final beforeLocals:Map<String, Map<String, String>>;
	final afterLocals:Map<String, Map<String, String>>;

	public function new(before:Context, after:Context, beforeAliases:Map<String, String>,
			afterAliases:Map<String, String>, ?beforeLocals:Map<String, Map<String, String>>,
			?afterLocals:Map<String, Map<String, String>>) {
		this.before = before;
		this.after = after;
		this.beforeAliases = beforeAliases;
		this.afterAliases = afterAliases;
		this.beforeLocals = beforeLocals ?? [];
		this.afterLocals = afterLocals ?? [];
	}

	function sameUnit(name:String):Bool {
		if (name == "") return true;
		final a = before.units.get(name);
		final b = after.units.get(name);
		return a != null && b != null && a.factor == b.factor && a.dimension == b.dimension;
	}

	function sameVariable(name:String):Bool {
		final a = before.variables.get(name);
		final b = after.variables.get(name);
		if (a == null && b == null) return true;
		return a != null && b != null && a.equals(b);
	}

	function sameItems(a:ReadonlyArray<Expression>, b:ReadonlyArray<Expression>,
			beforeScope:Null<Map<String, String>>, afterScope:Null<Map<String, String>>):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length) {
			if (!sameIn(a[i], b[i], beforeScope, afterScope)) return false;
		}
		return true;
	}

	// The evaluator preserves record iteration order, which a host function can observe.
	function sameRecord(a:ReadonlyMap<String, Expression>, b:ReadonlyMap<String, Expression>,
			beforeScope:Null<Map<String, String>>, afterScope:Null<Map<String, String>>):Bool {
		final keys = b.keys();
		for (key => value in a) {
			if (!keys.hasNext() || keys.next() != key) return false;
			final other = b.get(key);
			if (other == null || !sameIn(value, other, beforeScope, afterScope)) return false;
		}
		return !keys.hasNext();
	}

	public function same(a:Expression, b:Expression, ?owner:String):Bool {
		final beforeScope = owner == null ? null : beforeLocals.get(owner);
		final afterScope = owner == null ? null : afterLocals.get(owner);
		return sameIn(a, b, beforeScope, afterScope);
	}

	function sameIn(a:Expression, b:Expression, beforeScope:Null<Map<String, String>>,
			afterScope:Null<Map<String, String>>):Bool {
		return switch [a, b] {
			case [Decimal(x, u), Decimal(y, v)]: x == y && u == v && sameUnit(u);
			case [Text(x), Text(y)]: x == y;
			case [Reference(x), Reference(y)]: x == y;
			case [ReferencePath(x, xp), ReferencePath(y, yp)]:
				x == y && xp.join(".") == yp.join(".") && beforeAliases.get(x) == afterAliases.get(y);
			case [Boolean(x), Boolean(y)]: x == y;
			case [Nil, Nil]: true;
			case [Path(x), Path(y)]:
				final joined = x.join(".");
				final beforeLocal = x.length == 1 ? beforeScope?.get(x[0]) : null;
				final afterLocal = y.length == 1 ? afterScope?.get(y[0]) : null;
				joined == y.join(".") && beforeLocal == afterLocal
					&& (beforeLocal != null || sameVariable(joined));
			case [Items(x), Items(y)]: sameItems(x, y, beforeScope, afterScope);
			case [Record(x), Record(y)]: sameRecord(x, y, beforeScope, afterScope);
			case [Call(x, args), Call(y, other)]: x == y && before.functions.get(x) == after.functions.get(y)
				&& sameItems(args, other, beforeScope, afterScope);
			case [Negative(x), Negative(y)] | [Not(x), Not(y)]: sameIn(x, y, beforeScope, afterScope);
			case [Binary(x, l, r), Binary(y, p, q)]:
				x == y && sameIn(l, p, beforeScope, afterScope) && sameIn(r, q, beforeScope, afterScope);
			case [Conditional(c, x, y), Conditional(d, p, q)]:
				sameIn(c, d, beforeScope, afterScope) && sameIn(x, p, beforeScope, afterScope)
					&& sameIn(y, q, beforeScope, afterScope);
			default: false;
		}
	}
}
