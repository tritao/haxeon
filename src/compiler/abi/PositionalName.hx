package compiler.abi;

import compiler.semantic.LambdaName;
import runtime.NumberText;
import std.text.StringBuilder;

/**
 * Generated functions named by their position among their siblings: lambdas (`$lambda:<enclosing>:<member>#<ordinal>`, see
 * `LambdaName`) and function adapters (`$function-adapter:<context>:<ordinal>`). Such a name says where a function sits, not what
 * it is, so an edit that inserts, deletes or reorders siblings moves names onto other functions. The patch planner checks every
 * group of siblings for that (see `PatchPlanner.renumberedGroups`).
 */
class PositionalName {
	/** Each lambda's code fingerprint, with the C natives it was taken against (`fingerprint`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final PRINTS =
		new compiler.ir.reuse.IrContributionKey<PositionalPrint>("ir-positional-prints",
		PositionalPrint.same, PositionalPrint.write, PositionalPrint.read);

	/**
	 * The code fingerprint of `fn` (`IrBodyCodec.codeFingerprint`), in a program whose C natives are `cNatives`: in a session kept
	 * by the function, with the store (`PRINTS`), and taken again under other C natives, as the assembly rewrites the calls to them
	 * in a body it owns.
	 */
	public static function fingerprint(fn:compiler.ir.IrFunction, cNatives:String,
			memos:Null<compiler.ir.reuse.IrStageMemos>):String {
		if (memos == null || fn.version == 0)
			return compiler.ir.codec.IrBodyCodec.codeFingerprint(fn);
		var kept = PRINTS.of(memos),
			known = kept.of(fn),
			take = (fn:compiler.ir.IrFunction) -> new PositionalPrint(cNatives,
				compiler.ir.codec.IrBodyCodec.codeFingerprint(fn));
		return (known != null && known.natives == cNatives ? kept.made(fn, take) : kept.keep(fn, take(fn))).print;
	}
	static inline final ADAPTER_PREFIX = "$function-adapter:";

	public static function is(name:String):Bool
		return LambdaName.isPositional(name) || name.startsWith(ADAPTER_PREFIX);

	/** The siblings of `name` share everything in their names but the ordinal. */
	public static function group(name:String):String {
		var parts = split(name);
		return parts == null ? "" : parts.before;
	}

	/** The position of `name` among its siblings. */
	public static function ordinal(name:String):Int {
		var parts = split(name);
		return NumberText.parseIntPrefix(parts == null ? name : parts.after)
			?? throw new compiler.core.InternalError('"$name" has no ordinal');
	}

	/** A function's place in its source, `<path>|<line>|<offset>`, as `place` gives it. */
	public static function place(path:String, line:Int, offset:Int):String
		return path + "|" + line + "|" + offset;

	/** The parts of a `place`, or null when `text` is not one. */
	public static function parsePlace(text:Null<String>):Null<{path:String, line:Int, offset:Int}> {
		if (text == null)
			return null;
		var last = text.splitOnceLast("|");
		if (last == null)
			return null;
		var head = last.before.splitOnceLast("|");
		if (head == null || head.before.isEmpty())
			return null;
		var line = NumberText.parseIntPrefix(head.after), offset = NumberText.parseIntPrefix(last.after);
		return line == null || offset == null ? null : {path: head.before, line: line, offset: offset};
	}

	/**
	 * Where `fn`'s code starts in `sources`: the earliest source location among its instructions, in the file most of them come
	 * from (code inlined from elsewhere aside); null when it has none. `known` holds the places the last build found, by name: one
	 * holds for `fn` while it is the same function and its anchors' files read the same (`PositionalPlace`); `found`, when given,
	 * gets the place for the next build. A function with a body is read from its rows: decoding its blocks would leave them on it.
	 */
	public static function placeOf(fn:compiler.ir.IrFunction, sources:compiler.core.SourceAnchor.SourceAnchors,
			?known:Map<String, PositionalPlace>, ?found:Map<String, PositionalPlace>):Null<String> {
		var kept = known == null ? null : known.get(fn.name);
		if (kept != null && kept.holds(fn, sources)) {
			if (found != null)
				found.set(fn.name, kept);
			return kept.place;
		}
		var counts:Map<String, Int> = [], earliest:Map<String, {line:Int, start:Int}> = [], anchors:Map<Int, Bool> = [];
		function count(anchor:Int, offset:Int, line:Int):Void {
			var path = sources.path(anchor), start = sources.offset(anchor) + offset;
			anchors.set(anchor, true);
			counts.set(path, (counts.exists(path) ? counts.get(path) : 0) + 1);
			var known = earliest.get(path);
			if (known == null || start < known.start)
				earliest.set(path, {line: sources.line(anchor) + line, start: start});
		}
		fn.encodedBody().eachLocated(position -> count(position.anchor(), position.start(), position.line()));
		var path:Null<String> = null, most = 0;
		for (candidate => count in counts)
			if (path == null || count > most || (count == most && std.Comparison.compare(candidate, path) < 0)) {
				path = candidate;
				most = count;
			}
		var location = path == null ? null : earliest.get(path),
			place = path == null || location == null ? null : place(path, location.line, location.start);
		if (found != null)
			found.set(fn.name,
				new PositionalPlace(fn.version, place, [for (anchor in anchors.keys()) anchor], sources));
		return place;
	}

	/** `name` around the separator before its ordinal, or null when it has none. */
	static function split(name:String):Null<{before:String, after:String}>
		return name.splitOnceLast(LambdaName.is(name) ? "#" : ":");

	/**
	 * `prints` (each function's own code fingerprint, `IrBodyCodec.codeFingerprint`) with every lambda's fingerprint
	 * folded together with those of the lambdas written in it, in order, all the way down. A lambda's own code names the
	 * lambdas written in it without their ordinals, so on its own `() -> () -> 1` and `() -> () -> 2` look alike: their
	 * difference lives in the nested lambdas. Folded, two lambdas have the same fingerprint only when they and everything
	 * written in them run the same code.
	 */
	public static function nested(prints:Map<String, String>):Map<String, String> {
		var children:Map<String, Array<String>> = [];
		for (name in prints.keys()) {
			var outer = LambdaName.enclosing(name);
			if (outer == null || !prints.exists(outer))
				continue;
			var list = children.get(outer);
			if (list == null) {
				list = [];
				children.set(outer, list);
			}
			list.push(name);
		}
		var result:Map<String, String> = [];
		function fold(name:String):String {
			var known = result.get(name);
			if (known != null)
				return known;
			var found = prints.get(name), inner = children.get(name);
			var own:String = found == null ? "" : found;
			if (inner == null) {
				result.set(name, own);
				return own;
			}
			inner.sort((a, b) -> {
				var left = group(a), right = group(b);
				return left != right ? std.Comparison.compare(compiler.ir.codec.IrTypeCodec.withoutOrdinals(left),
					compiler.ir.codec.IrTypeCodec.withoutOrdinals(right)) : ordinal(a) - ordinal(b);
			});
			var text = new StringBuilder();
			text.append(own);
			for (child in inner) {
				text.append(";");
				text.append(compiler.ir.codec.IrTypeCodec.withoutOrdinals(group(child)));
				text.append("=");
				text.append(fold(child));
			}
			var print =
				std.encoding.Base64.encode(std.crypto.Sha256.digest(std.bytes.Bytes.ofString(text.toString())));
			result.set(name, print);
			return print;
		}
		for (name in prints.keys())
			fold(name);
		return result;
	}
}

/** A lambda's code fingerprint and the C natives of the program it was taken in (`PositionalName.fingerprint`). */
class PositionalPrint {
	public final natives:String;
	public final print:String;

	public function new(natives:String, print:String) {
		this.natives = natives;
		this.print = print;
	}

	public static function same(left:PositionalPrint, right:PositionalPrint):Bool
		return left.natives == right.natives && left.print == right.print;

	public static function write(value:PositionalPrint, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.text(value.natives);
		output.text(value.print);
	}

	public static function read(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):PositionalPrint {
		var natives = input.text();
		return new PositionalPrint(natives, input.text());
	}
}

/**
 * A function's place (`PositionalName.placeOf`), with the function it was read from (`IrFunction.version`) and the texts of the
 * files of its anchors: an anchor is placed alike while its file's text is the same (`SourceAnchors.fileHash`).
 */
class PositionalPlace {
	public final place:Null<String>;

	final version:Int;
	final anchors:Array<Int>;
	final hashes:Array<Int>;

	public function new(version:Int, place:Null<String>, anchors:Array<Int>,
			sources:compiler.core.SourceAnchor.SourceAnchors) {
		this.version = version;
		this.place = place;
		this.anchors = anchors;
		hashes = [for (anchor in anchors) sources.fileHash(anchor)];
	}

	/** Whether this is the place of `fn` in `sources`: it is the function read, and every anchor's file reads the same. */
	public function holds(fn:compiler.ir.IrFunction, sources:compiler.core.SourceAnchor.SourceAnchors):Bool {
		if (fn.version != version)
			return false;
		for (index in 0...anchors.length)
			if (hashes[index] == 0 || sources.fileHash(anchors[index]) != hashes[index])
				return false;
		return true;
	}
}
