package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;

/**
 * The members of `String` that are Haxe's API (ADR 0012): they count UTF-16 code units, and only a program built with
 * `--compat=haxe` has them. The standard library's own sources, the compatibility package among them, keep them.
 */
class HaxeStringApi {
	/** Their names. */
	public static final MEMBERS = ["length", "charCodeAt", "charAt", "substr", "substring", "indexOf", "lastIndexOf"];

	/** Whether code at `span` may use `String`'s member `name`. */
	public static function allows(session:TypingSession, name:String, span:SourceSpan):Bool
		return session.env.compatHaxe || replacement(name) == null || span.file.isStandardLibrarySource;

	/** Throws for a use at `span` of the member `name` of a `String` where it is not part of the language. */
	public static function require(session:TypingSession, name:String, span:SourceSpan):Void {
		if (!allows(session, name, span))
			throw new MissingMember(DiagnosticCode.NAME_OR_MEMBER,
				'String has no field $name: it is Haxe\'s API, which counts UTF-16 units; use ${replacement(name)}, or build with --compat=haxe (compat = ["haxe"] in haxeon.toml)',
				span);
	}

	/** What a program without the Haxe API uses in its place, or null for a member every program has. */
	static function replacement(name:String):Null<String>
		return switch name {
			case "length": "byteLength(), codePointCount() or isEmpty()";
			case "charCodeAt": "codePointAt(index), codePoints() or utf8Bytes()";
			case "charAt": "slice(from, to) or graphemes()";
			case "substr" | "substring": "slice(from, to) between TextIndex positions";
			case "indexOf": "find(needle, from) or contains(needle)";
			case "lastIndexOf": "findLast(needle, before)";
			default: null;
		};
}
