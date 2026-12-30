package compiler.semantic;

import compiler.core.TextDigest;
import std.text.Format;

/**
 * The names of the functions a lambda is compiled to: `$lambda:<enclosing>:<identity>`, where `<enclosing>` is the name of the
 * function or lambda it is written in and `<identity>` the one the parser gave it, `<member>#<anchor>#<ordinal>` (see
 * `Parser.openLambda`): the class member or module function it is written in, where in that body it is written (the variable
 * or field it is assigned to and the calls it is an argument of, like `hover=/resourceState(1)`), and its position among the
 * lambdas written directly in the same body at the same anchor. A lambda with no anchor is `<member>#<ordinal>`. Code that moves
 * around a lambda, and lambdas added or removed at other anchors, leave its name alone, so a running module can adopt the edit
 * as a patch; only adding or removing an earlier lambda at the same anchor renames it. The member keeps lambdas from different
 * declarations apart when they compile into one function (field initializers into the class initializer or constructor).
 *
 * A lambda that captures variables carries a hash of its captures before the ordinal, or at the end of a declared identity
 * (`withCaptures`), so it is a different
 * function, with a different environment type, once its captures change.
 *
 * A lambda is a function of its own, but it is typed, cached and invalidated with the function it is written in, and the
 * stored state that refers to it (call graphs, purity records) is keyed by name. This is the one place that knows the
 * format: build names with `of` and take them apart with `enclosing` and `outermost`, never by matching on the text.
 * The enclosing name can contain colons itself (a generic specialization, another lambda), so it is everything between the
 * prefix and the last colon. An identity contains no colon.
 */
/** What a lambda the compiler generates stands for (`LambdaName.declared`). */
enum abstract DeclaredLambda(String) to String {
	/** A method read as a value, bound to its receiver. */
	var Bound = "bound";

	/** An enum case with a payload used as a function. */
	var Case = "case";

	/** A method of an RPC service, as its client stub or its handler. */
	var Rpc = "rpc";
}

class LambdaName {
	public static inline final PREFIX:String = "$lambda:";

	/** The prefix of the object name of a lambda's closure environment: `$lambda-env:<enclosing>:<identity>` (`ClosureTyper`). */
	public static inline final ENVIRONMENT_PREFIX:String = "$lambda-env:";

	/** The prefix of the object name of a function adapter's environment, which holds the function it adapts (`ConversionResolver`). */
	public static inline final ADAPTER_ENVIRONMENT_PREFIX:String = "$function-adapter-env:";

	/** The prefix of the object name of the cell of a local that closures share: `$cell:<lambda>:<local>` (`ClosureTyper`). */
	public static inline final CELL_PREFIX:String = "$cell:";

	/**
	 * Whether object `name` only holds what a closure captures: an environment or a cell. No source can name its class, and no value
	 * of it is converted to another type, so no type test, cast or method call ever asks for it.
	 */
	public static function isCapture(name:String):Bool
		return name.startsWith(ENVIRONMENT_PREFIX) || name.startsWith(CELL_PREFIX)
			|| name.startsWith(ADAPTER_ENVIRONMENT_PREFIX);

	public static function of(enclosing:String, identity:String):String
		return PREFIX + enclosing + ":" + identity;

	/**
	 * The identity of a lambda the compiler generates for a declaration, not one written in the source: `<kind>.<subject>@<start>`,
	 * or `@<start>+<length>` given a length, where `subject` is the declaration (a method or enum case name, dotted) and `place`
	 * where it is used (`SourceFile.placeName`). It has no ordinal, since lambdas written elsewhere do not move it
	 * (`isPositional`), and code added outside the member using it leaves it as it is.
	 */
	public static function declared(kind:DeclaredLambda, subject:String, place:String, ?length:Int):String
		return '$kind.$subject@$place' + (length == null ? "" : '+$length');

	/**
	 * `identity` for a lambda that captures `captures` (each `<name>:<storage type>`, in environment order): a hash of them goes
	 * before the ordinal. A lambda that captures nothing keeps its identity.
	 */
	public static function withCaptures(identity:String, captures:Array<String>):String {
		if (captures.length == 0)
			return identity;
		var hash:Int = cast 0x811C9DC5, key = captures.join(",");
		var bytes = key.utf8Bytes();
		for (index in 0...bytes.length)
			hash = (hash ^ bytes.get(index)) * 16777619;
		return suffix(identity, "@" + Format.hex(hash & 0x7FFFFFFF, 8).toUpperCase());
	}

	/**
	 * `identity` for the `ordinal`th typing of a lambda written once but compiled again (a switch arm with several patterns is
	 * typed once per pattern, and the copies can capture different locals): `~<ordinal>` ends the member and anchor, so the copy
	 * is a sibling group of its own and the positional ordinal stays a plain number.
	 */
	public static function variant(identity:String, ordinal:Int):String {
		return suffix(identity, "~" + ordinal);
	}

	/** A closure retained across an edit must keep a name with the same calling convention. */
	public static function specialization(identity:String, key:String):String {
		var digest = TextDigest.sha256(key);
		return suffix(identity, "~" + digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32)));
	}

	static function suffix(identity:String, suffix:String):String {
		var position = identity.findLast("#");
		// An identity without an ordinal (none is built today) keeps all of itself rather than losing its last character.
		return position == null ? identity + suffix : identity.slice(identity.startIndex(),
			position) + suffix + identity.slice(position);
	}

	public static inline function is(name:String):Bool
		return name.startsWith(PREFIX);

	/**
	 * Whether `name` is a lambda named by its position among its siblings: its identity ends in `#<ordinal>`. A lambda the
	 * compiler generates for a declaration (a bound method, an enum case or an RPC stub as a function value) is named by that
	 * declaration instead, and no edit elsewhere renames it.
	 */
	public static function isPositional(name:String):Bool {
		if (!is(name))
			return false;
		var ordinal = name.findLast("#"), member = name.findLast(":");
		return ordinal != null && (member == null || member.isBefore(ordinal));
	}

	/** The function or lambda `name` is written in, or null when `name` is not a lambda. */
	public static function enclosing(name:String):Null<String> {
		if (!is(name))
			return null;
		var end = name.findLast(":"), start = name.utf8Bytes().textIndex(PREFIX.byteLength());
		return end == null || !start.isBefore(end) ? null : name.slice(start, end);
	}

	/** The function that contains `name` once every level of lambda nesting is removed; `name` itself when it is not a lambda. */
	public static function outermost(name:String):String {
		var outer = enclosing(name);
		while (outer != null) {
			name = outer;
			outer = enclosing(name);
		}
		return name;
	}
}
