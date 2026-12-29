package compiler.ffi.clang;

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
		final vtable = ~/^VTable indices for '([^']+)' \([0-9]+ entries\)\./,
			adjustment = ~/this adjustment:\s*(-?[0-9]+)/,
			entry = ~/^\s*([0-9]+) \|\s+.*\s+([A-Za-z_][A-Za-z0-9_:~]*)\([^)]*\)/;
		for (rawLine in text.split("\n")) {
			var line = rawLine.removeSuffix("\r");
			if (vtable.match(line)) {
				if (current != null) {
					var ownerName:String = current;
					result.set(ownerName, {owner: ownerName, entries: entries});
				}
				current = vtable.matched(1);
				entries = [];
				pendingAdjustment = 0;
				continue;
			}
			if (current == null)
				continue;
			var currentOwner:String = current;
			if (adjustment.match(line)) {
				pendingAdjustment = Std.parseInt(adjustment.matched(1)) ?? 0;
				continue;
			}
			if (entry.match(line)) {
				var method = entry.matched(2),
					qualified = method.splitOnceLast("::"),
					owner = qualified == null ? currentOwner : qualified.before,
					name = qualified == null ? method : qualified.after;
				entries.push({
					owner: owner,
					method: name,
					index: Std.parseInt(entry.matched(1)) ?? 0,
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
