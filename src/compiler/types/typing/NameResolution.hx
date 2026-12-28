package compiler.types.typing;

import compiler.syntax.Ast.AstFunction;

/**
 * Answers to lookups of a name that depend only on the name and the program's declarations, which do not change while units
 * are typed (docs/design/INTEGER_IDENTITIES.md, "Name resolution before tables by id"). The first answer records the reads it
 * made, misses included, in the query database's frame on top; an answer is reused only within that frame (`frame`), which
 * already holds those reads, so a reuse records nothing and loses nothing. With no frame recording, nothing is recorded either
 * way, and the answers stand until the session binds another program (`clear`).
 */
class NameResolution {
	static inline final NONE = "";

	public static inline final KNOWN_SIGNATURE = 1;
	public static inline final IS_SIGNATURE = 2;
	public static inline final KNOWN_CLASS = 4;
	public static inline final IS_CLASS = 8;
	public static inline final KNOWN_ENUM = 16;
	public static inline final IS_ENUM = 32;
	public static inline final KNOWN_INTERFACE = 64;
	public static inline final IS_INTERFACE = 128;
	public static inline final KNOWN_STATICS = 256;
	public static inline final HAS_STATICS = 512;

	/** The stamp of the frame the answers were found in (`QueryDatabase.frameStamp`), 0 for none. */
	var frame = 0;

	/** Bitmask of which per-frame maps received entries in `frame`, so `clear()` skips empty maps. */
	var dirty = 0;

	/** By name, the name `TypingSession.staticReference` gives it. */
	final staticReferences:Map<String, String> = [];

	/** By name, the enum abstract `TypingSession.enumAbstractName` gives it, or `NONE`. */
	final enumAbstracts:Map<String, String> = [];

	/** By name, cached presence/kind bits for signatures, classes, enums, and interfaces. */
	final nameFlags:Map<String, Int> = [];

	/** By name, the resolved `AstFunction` when `IS_SIGNATURE` is set in `nameFlags`. */
	final signatures:Map<String, AstFunction> = [];

	public function new() {}

	/** Forgets every answer: the program the session types changed. */
	public function clear():Void {
		var mask = dirty;
		if (mask == 0)
			return;
		if ((mask & 1) != 0)
			staticReferences.clear();
		if ((mask & 2) != 0)
			enumAbstracts.clear();
		if ((mask & 4) != 0)
			nameFlags.clear();
		if ((mask & 8) != 0)
			signatures.clear();
		dirty = 0;
	}

	/** Keeps the answers when they were found in the frame `stamp`, else forgets them and starts on that frame. */
	public inline function enter(stamp:Int):Void
		if (stamp != frame) {
			clear();
			frame = stamp;
		}

	public inline function staticReference(name:String):Null<String>
		return (dirty & 1) == 0 ? null : staticReferences.get(name);

	public inline function setStaticReference(name:String, resolved:String):Void {
		dirty |= 1;
		staticReferences.set(name, resolved);
	}

	/** Whether `enumAbstractName` looked `name` up already: `enumAbstract` is then its answer. */
	public inline function knowsEnumAbstract(name:String):Bool
		return (dirty & 2) != 0 && enumAbstracts.exists(name);

	public inline function enumAbstract(name:String):Null<String> {
		if ((dirty & 2) == 0)
			return null;
		var known = enumAbstracts.get(name);
		return known == NONE ? null : known;
	}

	public inline function setEnumAbstract(name:String, resolved:Null<String>):Void {
		dirty |= 2;
		enumAbstracts.set(name, resolved == null ? NONE : resolved);
	}

	public inline function flagsOf(name:String):Int {
		if ((dirty & 4) == 0)
			return 0;
		var bits = nameFlags.get(name);
		return bits == null ? 0 : bits;
	}

	public inline function cachedSignature(name:String):Null<AstFunction>
		return (dirty & 8) == 0 ? null : signatures.get(name);

	public inline function setSignature(name:String, fn:Null<AstFunction>):Void {
		var bits = flagsOf(name) | KNOWN_SIGNATURE;
		if (fn != null) {
			bits |= IS_SIGNATURE;
			dirty |= 8;
			signatures.set(name, fn);
		}
		dirty |= 4;
		nameFlags.set(name, bits);
	}

	public inline function setFlag(name:String, knownBit:Int, valueBit:Int, value:Bool):Void {
		var bits = flagsOf(name) | knownBit;
		if (value)
			bits |= valueBit;
		dirty |= 4;
		nameFlags.set(name, bits);
	}
}
