package compiler.ffi.clang;

import runtime.NumberText;
import std.regex.Regex;

typedef VtableEntry = {
	final owner:String;
	final method:String;
	final index:Int;
	final thisAdjustment:Int;
}

typedef VtableLayout = {
	final owner:String;
	final entries:Array<VtableEntry>;
}

/** Parses Clang's Itanium/MSVC-independent vtable-index dump. */
class ClangVtableLayouts {
	public static function parse(text:String):Map<String, VtableLayout> {
		var result:Map<String, VtableLayout> = [],
			current:Null<String> = null,
			entries:Array<VtableEntry> = [],
			pendingAdjustment = 0;
		final vtable = Regex.compile("^VTable indices for '([^']+)' \\([0-9]+ entries\\)\\.").unwrap(),
			adjustment = Regex.compile("this adjustment:\\s*(-?[0-9]+)").unwrap(),
			entry = Regex.compile("^\\s*([0-9]+) \\|\\s+.*\\s+([A-Za-z_][A-Za-z0-9_:~]*)\\([^)]*\\)").unwrap();
		for (rawLine in text.split("\n")) {
			var line = rawLine.removeSuffix("\r");
			var table = vtable.find(line);
			if (table != null) {
				if (current != null) {
					var ownerName:String = current;
					result.set(ownerName, {owner: ownerName, entries: entries});
				}
				current = table.group(1);
				entries = [];
				pendingAdjustment = 0;
				continue;
			}
			if (current == null)
				continue;
			var currentOwner:String = current;
			var adjusted = adjustment.find(line);
			if (adjusted != null) {
				pendingAdjustment = NumberText.parseIntPrefix(adjusted.group(1)) ?? 0;
				continue;
			}
			var slot = entry.find(line);
			if (slot != null) {
				var method = slot.group(2) ?? "",
					qualified = method.splitOnceLast("::"),
					owner = qualified == null ? currentOwner : qualified.before,
					name = qualified == null ? method : qualified.after;
				entries.push({
					owner: owner,
					method: name,
					index: NumberText.parseIntPrefix(slot.group(1)) ?? 0,
					thisAdjustment: pendingAdjustment
				});
				pendingAdjustment = 0;
			}
		}
		if (current != null) {
			var ownerName:String = current;
			result.set(ownerName, {owner: ownerName, entries: entries});
		}
		return result;
	}
}
