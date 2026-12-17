package haxeon.ui.style;

import haxeon.Hashing;
import haxeon.ui.theme.ThemeTokens;

/**
 * The sheets scoped to the subtree being built: a container's sheet, over those of the containers around it. A chain is
 * made when its container builds, reading the sheet then; two chains are the same when they hold the same sheets at the
 * same revisions, taking the same token values, so a style resolved under one holds under the other.
 */
final class StyleScope {
	/** The nearest sheet. */
	public final sheet:StyleSheet;

	/** The sheets of the containers around this one, or null at the outermost. */
	public final outer:Null<StyleScope>;

	/** A hash of the chain's sheets and revisions, for the resolver's cache. */
	public final hash:Int;

	/** Whether a sheet in the chain animates a property. */
	public final hasTransitions:Bool;

	/** Whether a sheet in the chain has rules that select by key or ID. */
	public final hasIdentityRules:Bool;

	final revision:Int;
	final tokenValues:Null<Array<Float>>;

	/** `sheet` scoped within `outer`, its token values read from `tokens`, which a tracked build then depends on. */
	public function new(sheet:StyleSheet, outer:Null<StyleScope>, tokens:ThemeTokens) {
		if (sheet == null || tokens == null) throw new Exception("Style scopes require a sheet and theme tokens");
		this.sheet = sheet;
		this.outer = outer;
		revision = sheet.revision;
		tokenValues = sheet.tokenValues(tokens);
		var seed = outer == null ? 0x5c09e : outer.hash;
		hash = Hashing.mix(Hashing.mix(seed, sheet.identity), revision);
		hasTransitions = sheet.transitions.length > 0 || (outer != null && outer.hasTransitions);
		hasIdentityRules = sheet.hasIdentityRules() || (outer != null && outer.hasIdentityRules);
	}

	/** Whether `left` and `right` are the same chain: the same sheets, at the same revisions and token values. */
	public static function same(left:Null<StyleScope>, right:Null<StyleScope>):Bool {
		var a = left, b = right;
		while (a != b) {
			if (a == null || b == null) return false;
			if (a.hash != b.hash || a.sheet != b.sheet || a.revision != b.revision
				|| !sameValues(a.tokenValues, b.tokenValues)) return false;
			a = a.outer;
			b = b.outer;
		}
		return true;
	}

	/** Whether a sheet in the chain has a rule or transition that can match a widget of `type`. */
	public function hasRulesForType(type:String):Bool
		return sheet.hasRulesForType(type) || (outer != null && outer.hasRulesForType(type));

	/** Whether a sheet in the chain selects on `key`. */
	public function referencesKey(key:String):Bool
		return sheet.referencesKey(key) || (outer != null && outer.referencesKey(key));

	/** Whether a sheet in the chain selects on `id`. */
	public function referencesId(id:String):Bool
		return sheet.referencesId(id) || (outer != null && outer.referencesId(id));

	static function sameValues(left:Null<Array<Float>>, right:Null<Array<Float>>):Bool {
		if (left == right) return true;
		if (left == null || right == null || left.length != right.length) return false;
		for (index in 0...left.length)
			if (left[index] != right[index] && !(left[index] != left[index] && right[index] != right[index]))
				return false;
		return true;
	}
}
