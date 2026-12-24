package std.schema;

import std.document.Block;
import std.text.StringBuilder;

/**
 * Standard 2-segment `<kind>.<slug>` block path helpers for HXON documents.
 *
 * Keeping every block path at a fixed 2-segment `<kind>.<slug>` depth ensures
 * `StructureTransaction` Rename and Move operations rewrite cross-block formula
 * references losslessly across arbitrary tree depths.
 */
class HxonPath {
	/** Map a block to its canonical 2-segment `<kind>.<slug>` reference path. */
	public static function blockPath(block:Block):String {
		final label = block.labels.length > 0 ? block.labels[0] : (block.id ?? block.kind);
		return block.kind + "." + slug(label);
	}

	/** Normalize a human-readable block label to a valid HXON identifier segment. */
	public static function slug(label:String):String {
		final lower = label.toLowerCase();
		final out = new StringBuilder();
		var lastUnderscore = true;
		for (unit in lower.utf16Units()) {
			final isLetter = unit >= 97 && unit <= 122;
			final isDigit = unit >= 48 && unit <= 57;
			if (isLetter || isDigit) {
				if (out.length == 0 && isDigit) out.append("_");
				out.appendChar(unit);
				lastUnderscore = false;
			} else if (!lastUnderscore) {
				out.appendChar(95);
				lastUnderscore = true;
			}
		}
		var result = out.toString();
		while (result.endsWith("_")) result = result.substring(0, result.length - 1);
		return result.length == 0 ? "_" : result;
	}
}
