package compiler.types.typing;

import compiler.syntax.Ast.AstFunction;

/**
 * Answers to lookups of a name that depend only on the name and the program's declarations, which do not change while units
 * are typed (docs/design/INTEGER_IDENTITIES.md, "Name resolution before tables by id"). The first answer records the reads it
 * made, misses included, in the query database's frame on top; an answer is reused only within that frame (`frame`), which
 * already holds those reads, so a reuse records nothing and loses nothing. With no frame recording, nothing is recorded either
 * way, and the answers stand until the session binds another program (`clear`).
 */
@:nullSafety(Strict)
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

	/** The stamp of the frame the answers were found in (`QueryDatabase.frameStamp`), 0 for none. */
	var frame = 0;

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
		staticReferences.clear();
		enumAbstracts.clear();
		nameFlags.clear();
		signatures.clear();
	}

	/** Keeps the answers when they were found in the frame `stamp`, else forgets them and starts on that frame. */
	public inline function enter(stamp:Int):Void
		if (stamp != frame) {
			clear();
			frame = stamp;
		}

	public inline function staticReference(name:String):Null<String>
		return staticReferences.get(name);

	public inline function setStaticReference(name:String, resolved:String):Void
		staticReferences.set(name, resolved);

	/** Whether `enumAbstractName` looked `name` up already: `enumAbstract` is then its answer. */
	public inline function knowsEnumAbstract(name:String):Bool
		return enumAbstracts.exists(name);

	public inline function enumAbstract(name:String):Null<String> {
		var known = enumAbstracts.get(name);
		return known == NONE ? null : known;
	}

	public inline function setEnumAbstract(name:String, resolved:Null<String>):Void
		enumAbstracts.set(name, resolved == null ? NONE : resolved);

	public inline function flagsOf(name:String):Int {
		var bits = nameFlags.get(name);
		return bits == null ? 0 : bits;
	}

	public inline function cachedSignature(name:String):Null<AstFunction>
		return signatures.get(name);

	public inline function setSignature(name:String, fn:Null<AstFunction>):Void {
		var bits = flagsOf(name) | KNOWN_SIGNATURE;
		if (fn != null) {
			bits |= IS_SIGNATURE;
			signatures.set(name, fn);
		}
		nameFlags.set(name, bits);
	}

	public inline function setFlag(name:String, knownBit:Int, valueBit:Int, value:Bool):Void {
		var bits = flagsOf(name) | knownBit;
		if (value)
			bits |= valueBit;
		nameFlags.set(name, bits);
	}
}
