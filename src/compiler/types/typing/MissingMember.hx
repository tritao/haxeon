package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.syntax.ArgumentFlags;
import compiler.types.Monomorphs;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;

/**
 * A method call whose receiver has no member of that name (`String has no field trim`). The call (`CallResolver.typeMethodCall`)
 * then tries the static extensions (`StaticExtensions`), as Haxe tries them only once the value's own members have none; when no
 * extension applies either, the error stands as it is. `span` is the call's, which tells the call that failed apart from a call
 * among its arguments.
 */
class MissingMember extends CompileError {
	public final span:SourceSpan;

	/** `at` is where the error is reported when it stands, when that is not the call itself (the member's name). */
	public function new(code:DiagnosticCode, message:String, span:SourceSpan, ?at:SourceSpan) {
		super(new Diagnostic(code, message, at == null ? span : at));
		this.span = span;
	}

	/**
	 * Haxe's error for a member `owner` lacks (`haxe.io.Bytes has no field fill`, `Class<Foo> has no field make`), with the code
	 * of a missing field, at the member's name in `span`. For a `String`, a name of Haxe's UTF-16 API says what to use instead.
	 */
	public static function field(owner:String, name:String, span:SourceSpan):MissingMember {
		var replacement = owner == "String" ? stringReplacement(name) : null;
		return new MissingMember(DiagnosticCode.NAME_OR_MEMBER,
			replacement == null ? '$owner has no field $name' : '$owner has no field $name: $replacement', span,
			AbstractProperties.nameSpan(span, name, true));
	}

	/** What a program uses for a member of Haxe's `String`, which counted UTF-16 units, or null for any other name. */
	public static function stringReplacement(name:String):Null<String>
		return switch name {
			case "length": "use byteLength(), codePointCount() or isEmpty(), or std.text.Utf16.unitCount for UTF-16 units";
			case "charCodeAt": "use codePointAt(index), codePoints() or utf8Bytes()";
			case "charAt": "use slice(from, to), view() or graphemes()";
			case "substr" | "substring": "use slice(from, to) or view() between TextIndex positions";
			case "indexOf": "use find(needle, from) or contains(needle)";
			case "lastIndexOf": "use findLast(needle, before)";
			default: null;
		};

	/** The error for a use of a member `@:only` left out of this build (`TargetOnly`). */
	public static function leftOut(declaration:compiler.semantic.TargetOnly.LeftOutDeclaration,
			span:SourceSpan):MissingMember
		return new MissingMember(DiagnosticCode.NAME_OR_MEMBER, compiler.semantic.TargetOnly.unavailable(declaration),
			span,
			declaration.member == null ? span : AbstractProperties.nameSpan(span, declaration.member, true));

	/**
	 * `type` as Haxe spells it in that error: platform types by their Haxe paths, a structure by its fields (or by its
	 * typedef when recursive), a function type as `Int -> Int` or `(Int, String) -> Void`.
	 */
	public static function haxeType(type:CompilerType):String
		return haxeTypeWithin(type, null);

	/**
	 * `visiting` tracks the anonymous structures currently being formatted, so a recursive typedef is shown by its
	 * declaration name and any other structural cycle closes locally instead of recursing forever.
	 */
	static function haxeTypeWithin(type:CompilerType, visiting:Null<Array<Array<AnonymousField>>>):String
		return switch Monomorphs.follow(type) {
			case TBytes: StdlibNames.BYTES;
			case TNullable(element): 'Null<${haxeTypeWithin(element, visiting)}>';
			case TArray(element): 'Array<${haxeTypeWithin(element, visiting)}>';
			case TIterator(element): 'Iterator<${haxeTypeWithin(element, visiting)}>';
			case TMap(key, value): 'haxe.ds.Map<${haxeTypeWithin(key, visiting)}, ${haxeTypeWithin(value, visiting)}>';
			case TKeyPath(root, value, writable):
				(writable ? "WritableKeyPath<" : "KeyPath<") + haxeTypeWithin(root, visiting) + ", "
					+ haxeTypeWithin(value, visiting) + ">";
			case TAbstract(name, arguments, _), TInstance(_, name, arguments):
				var shown = StdlibNames.displayName(name.name);
				arguments.length == 0
					? shown : '$shown<${[for (argument in arguments) haxeTypeWithin(argument, visiting)].join(", ")}>';
			case TAnonymous(name, _) if (SemanticSignature.isRecursiveAnonymousName(name)):
				SemanticSignature.recursiveAnonymousDeclaration(name);
			case TAnonymous(_, fields) if (fields.length == 0): "{ }";
			case TAnonymous(_, fields):
				if (visiting != null && visiting.indexOf(fields) >= 0) "{ ... }";
				else {
					var active = visiting == null ? [] : visiting;
					active.push(fields);
					var shown =
						'{ ${[for (field in fields) (field.optional ? "?" : "") + field.name + " : " + haxeTypeWithin(field.type, active)].join(", ")} }';
					active.pop();
					shown;
				}
			case TFunction(arguments, result, flags):
				var spelled = [
					for (index in 0...arguments.length)
						(ArgumentFlags.isOptional(flags, index) ? "?" : "") + functionPart(arguments[index], visiting)
				];
				(arguments.length == 1 ? spelled[0] : '(${spelled.join(", ")})') + " -> "
					+ functionPart(result, visiting);
			case followed: SemanticSignature.display(followed);
		};

	/** A function type's argument or result, parenthesized when it is a function type itself. */
	static function functionPart(type:CompilerType, visiting:Null<Array<Array<AnonymousField>>>):String
		return switch Monomorphs.follow(type) {
			case TFunction(_, _, _): '(${haxeTypeWithin(type, visiting)})';
			default: haxeTypeWithin(type, visiting);
		};
}
