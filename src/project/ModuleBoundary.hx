package project;

import std.regex.Regex;

/** A root of a boundary that names none of the modules it could. */
typedef BoundaryRoots = {
	final roots:Array<String>;
	final unmatched:Array<String>;
}

/**
 * A declarative module boundary (`[[boundaries]]` of haxeon.toml): what the modules its `roots` name may not reach. A program is
 * every module its sources import or name, so the check follows each module's dependencies from the roots, and reports each
 * module `deny` names that they reach with a shortest chain of imports to it.
 *
 * Each entry of `roots`, `deny` and `allow` is a module's name (`compiler.Compiler`) or a package and all below it
 * (`compiler.backend.*`). `allow` takes modules back from `deny`, and every entry of it must take one the roots reach, so that
 * the list only shrinks.
 */
class ModuleBoundary {
	public final name:String;
	public final roots:Array<String>;
	public final deny:Array<String>;
	public final allow:Array<String>;

	public function new(name:String, roots:Array<String>, deny:Array<String>, allow:Array<String>) {
		this.name = name;
		this.roots = roots.copy();
		this.deny = deny.copy();
		this.allow = allow.copy();
	}

	/** Whether `pattern` is a module's name or `package.*`. */
	public static function isPattern(pattern:String):Bool {
		var parts = pattern.split(".");
		if (parts.length > 1 && parts[parts.length - 1] == "*")
			parts.pop();
		for (part in parts)
			if (!isIdentifier(part))
				return false;
		return true;
	}

	static function isIdentifier(text:String):Bool
		return Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().find(text) != null;

	public static function matches(pattern:String, module:String):Bool
		return pattern.endsWith(".*") ? module.startsWith(pattern.removeSuffix("*")) : pattern == module;

	/**
	 * The modules `roots` name: each exact name as it is, and for a `package.*` those of `known` below it, sorted. A pattern that
	 * matches none of `known` is in `unmatched`.
	 */
	public function rootModules(known:Array<String>):BoundaryRoots {
		var found:Array<String> = [], unmatched:Array<String> = [], seen:Map<String, Bool> = [];
		for (pattern in roots) {
			var named = pattern.endsWith(".*")
				? [for (module in known) if (matches(pattern, module)) module] : [pattern];
			if (named.length == 0)
				unmatched.push(pattern);
			std.Comparison.sort(named);
			for (module in named)
				if (!seen.exists(module)) {
					seen.set(module, true);
					found.push(module);
				}
		}
		return {roots: found, unmatched: unmatched};
	}

	/**
	 * What breaks the boundary in the program of `from` (`rootModules`), whose modules' dependencies are `dependencies`: each
	 * denied module reached and not allowed, the first `limit` with their chains, and each entry of `allow` that takes back none.
	 * A root `dependencies` does not hold is a finding too, since nothing below it was checked.
	 */
	public function check(from:Array<String>, dependencies:Map<String, Array<String>>, limit:Int = 5):Array<String> {
		// Breadth first, so that a chain is a shortest one; a root's parent is "".
		var parents:Map<String, String> = [], pending:Array<String> = [], next = 0, failures:Array<String> = [];
		for (root in from) {
			if (!dependencies.exists(root))
				failures.push('boundary "$name": root module $root was not loaded');
			else if (!parents.exists(root)) {
				parents.set(root, "");
				pending.push(root);
			}
		}
		while (next < pending.length) {
			var module = pending[next++], found = dependencies.get(module);
			if (found == null)
				continue;
			var sorted = found.copy();
			std.Comparison.sort(sorted);
			for (dependency in sorted)
				if (!parents.exists(dependency)) {
					parents.set(dependency, module);
					pending.push(dependency);
				}
		}
		var used:Map<String, Bool> = [], violations = 0;
		for (module in pending) {
			if (!matchesAny(deny, module))
				continue;
			var allowed = false;
			for (pattern in allow)
				if (matches(pattern, module)) {
					used.set(pattern, true);
					allowed = true;
				}
			// The first few chains say which edge to cut; a whole package behind it would be hundreds of lines.
			if (!allowed && ++violations <= limit)
				failures.push('boundary "$name" reaches $module:\n    ${chain(parents, module)}');
		}
		if (violations > limit)
			failures.push('boundary "$name" reaches ${violations - limit} more denied modules');
		for (pattern in allow)
			if (!used.exists(pattern))
				failures.push('boundary "$name" allows $pattern, which no denied module it reaches matches: remove it from "allow"');
		return failures;
	}

	static function matchesAny(patterns:Array<String>, module:String):Bool {
		for (pattern in patterns)
			if (matches(pattern, module))
				return true;
		return false;
	}

	static function chain(parents:Map<String, String>, module:String):String {
		var steps = [module], current = parents.get(module);
		while (current != null && current != "") {
			steps.push(current);
			current = parents.get(current);
		}
		steps.reverse();
		return steps.join(" -> ");
	}
}
