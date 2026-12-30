package compiler.ffi.clang;

import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import std.regex.Regex;

/**
 * Which declarations of a header an import takes, by name: an interface may be a part of what its headers declare. In a
 * pattern, `*` stands for any characters.
 */
class CDeclarationFilter {
	final excluded:Array<Regex>;
	final kept:Array<Regex>;
	final dependencies:Null<Map<String, HxiDeclaration>>;

	/**
	 * `excluded` names what to leave out, and `kept` what to take all the same, from an excluded header too. What
	 * `dependencies` declares is theirs.
	 */
	public function new(excluded:Array<String>, kept:Array<String>, ?dependencies:Map<String, HxiDeclaration>) {
		this.excluded = [for (name in excluded) pattern(name)];
		this.kept = [for (name in kept) pattern(name)];
		this.dependencies = dependencies;
	}

	/** Whether to take the declaration `name`, of an excluded header or not. */
	public function takes(name:String, inExcludedHeader:Bool):Bool {
		if (dependencies != null && dependencies.exists(name))
			return false;
		return any(kept, name) || (!inExcludedHeader && !any(excluded, name));
	}

	static function any(patterns:Array<Regex>, name:String):Bool {
		for (pattern in patterns)
			if (pattern.isMatch(name))
				return true;
		return false;
	}

	static function pattern(name:String):Regex {
		if (!Regex.compile("^[A-Za-z0-9_*]+$").unwrap().isMatch(name))
			throw new compiler.core.InternalError('Invalid C declaration pattern "$name"');
		return Regex.compile("^" + name.split("*").join(".*") + "$").unwrap();
	}
}
