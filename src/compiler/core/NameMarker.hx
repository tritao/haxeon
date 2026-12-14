package compiler.core;

import compiler.core.Diagnostic.UnresolvedName;

/**
 * The name a type name resolves to when the module may not use it as written: imports make it ambiguous, or it names a type
 * a root-package module declares beside its own, which the module neither declares nor imports. The canonical program names
 * types by strings, so the marker is a name that matches no declaration: whichever check first rejects it reports it at the
 * use's own span, and `Diagnostic` turns that diagnostic into the one the marker stands for (`diagnosticFor`).
 */
@:nullSafety(Strict)
class NameMarker {
	static inline final AMBIGUOUS = "Ambiguous$";
	static inline final AMBIGUOUS_IMPORTS = "AmbiguousImports$";
	static inline final UNIMPORTED = "Unimported$";
	static inline final SEPARATOR = "$$";

	/** `name`, which both a type the package declares, `own`, and one an import of a whole module or package brings in have. */
	public static function ambiguous(name:String, own:String, imported:String):String
		return AMBIGUOUS + name + SEPARATOR + encode(own) + SEPARATOR + encode(imported);

	/** `name`, which two imports of the same rank give to different types, `first` and `second` (`ModuleAnalyzer.importAliases`). */
	public static function ambiguousImports(name:String, first:String, second:String):String
		return AMBIGUOUS_IMPORTS + name + SEPARATOR + encode(first) + SEPARATOR + encode(second);

	/**
	 * `name`, a type a root-package module declares beside its own, in a module that neither declares nor imports it; or the
	 * declaration path of any type declared beside its module's own (`pkg.Widget`), which names no module.
	 */
	public static function unimported(name:String):String
		return UNIMPORTED + name;

	/** Whether `name` is a marker rather than a declaration. */
	public static function isMarker(name:Null<String>):Bool
		return name != null
			&& (StringTools.startsWith(name, AMBIGUOUS) || StringTools.startsWith(name, AMBIGUOUS_IMPORTS)
			|| StringTools.startsWith(name, UNIMPORTED));

	/**
	 * The diagnostic a diagnostic with `code`, `message` and the unresolved name `unresolved` stands for. An ambiguity is E1029
	 * with its own message and no name to suggest imports for. An unimported name keeps the check's diagnostic, which says the
	 * name is unknown, with the name as written in place of the marker, so the imports that declare it are suggested.
	 */
	public static function diagnosticFor(code:DiagnosticCode, message:String,
			unresolved:Null<UnresolvedName>):{
				code:DiagnosticCode,
				message:String,
				unresolved:Null<UnresolvedName>
			} {
		var ambiguity = describeAmbiguity(message);
		if (ambiguity != null)
			return {code: DiagnosticCode.AMBIGUOUS_IMPORT, message: ambiguity, unresolved: null};
		if (message.indexOf(UNIMPORTED) < 0 && (unresolved == null || unresolved.name.indexOf(UNIMPORTED) < 0))
			return {code: code, message: message, unresolved: unresolved};
		return {
			code: code,
			message: withoutUnimported(message),
			unresolved: unresolved == null ? null : {kind: unresolved.kind, name: withoutUnimported(unresolved.name)}
		};
	}

	static function withoutUnimported(text:String):String
		return text.split(UNIMPORTED).join("");

	/** The E1029 message for the first ambiguity marker in `text`, or null when it has none. */
	static function describeAmbiguity(text:String):Null<String> {
		var imports = text.indexOf(AMBIGUOUS_IMPORTS);
		if (imports >= 0) {
			var parts = markerParts(text, imports + AMBIGUOUS_IMPORTS.length);
			return parts == null ? null
				: 'Type name "${parts[0]}" is ambiguous: imports bring in both ${decode(parts[1])} and ${decode(parts[2])}; import the one you mean by name, or give one an alias';
		}
		var start = text.indexOf(AMBIGUOUS);
		if (start < 0)
			return null;
		var parts = markerParts(text, start + AMBIGUOUS.length);
		if (parts == null)
			return null;
		return 'Type name "${parts[0]}" is ambiguous: ${decode(parts[1])} is visible from this package, and an import of a whole module or package also brings in ${decode(parts[2])}; import the one you mean by name';
	}

	/** The name and the two candidates of the marker whose body starts at `start`, or null when it is malformed. */
	static function markerParts(text:String, start:Int):Null<Array<String>> {
		var end = start;
		while (end < text.length && isMarkerCharacter(StringTools.fastCodeAt(text, end)))
			end++;
		var parts = text.substring(start, end).split(SEPARATOR);
		return parts.length == 3 ? parts : null;
	}

	static inline function isMarkerCharacter(code:Int):Bool
		return code == "$".code
			|| code == "_".code
			|| (code >= "a".code && code <= "z".code)
			|| (code >= "A".code && code <= "Z".code)
			|| (code >= "0".code && code <= "9".code);

	/** Declaration paths contain dots, which would split a marker into path segments. */
	static function encode(path:String):String
		return path.split(".").join("$");

	static function decode(encoded:String):String
		return encoded.split("$").join(".");
}
