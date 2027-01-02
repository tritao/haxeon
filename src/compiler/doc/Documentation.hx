package compiler.doc;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import std.regex.Regex;
import std.text.TextCursor;
import std.thread.Once;

/** Normalized Haxe documentation shared by editor and export tooling. */
typedef Documentation = {
	final raw:String;
	final lines:Array<String>;
	final markdown:String;
	final parameters:Map<String, String>;
	final deprecated:Bool;
}

/** A documentation comment paired with its source endpoint. */
typedef DocumentationComment = {
	final end:Int;
	final documentation:Documentation;
}

/** Extracts and associates Haxe `/** ... *\/` comments without affecting semantic artifacts. */
class DocumentationTools {
	public static function scan(file:SourceFile):Array<DocumentationComment> {
		var result:Array<DocumentationComment> = [], bytes = file.bytes, position = 0;
		while (position + 2 < bytes.length) {
			var code = bytes.get(position);
			if (code == "\"".code || code == "'".code) {
				position++;
				while (position < bytes.length)
					if (bytes.get(position) == "\\".code)
						position += 2;
					else if (bytes.get(position++) == code)
						break;
				continue;
			}
			if (code != "/".code || position + 1 >= bytes.length) {
				position++;
				continue;
			}
			var next = bytes.get(position + 1);
			if (next == "/".code) {
				position += 2;
				while (position < bytes.length && bytes.get(position) != "\n".code)
					position++;
				continue;
			}
			if (next != "*".code) {
				position++;
				continue;
			}
			var commentStart = position,
				documentation = position + 2 < bytes.length && bytes.get(position + 2) == "*".code;
			position += 2;
			while (position + 1 < bytes.length
				&& !(bytes.get(position) == "*".code && bytes.get(position + 1) == "/".code))
				position++;
			if (position + 1 >= bytes.length) {
				if (documentation)
					break;
				position = bytes.length;
				continue;
			}
			// Keep the historical `/**/` behavior: it is a block comment, not a
			// documentation comment, because the closing marker starts too early.
			if (documentation && position >= commentStart + 3)
				result.push({end: position + 2, documentation: normalize(file.slice(commentStart + 3, position))});
			position += 2;
		}
		return result;
	}

	public static function forSpan(file:SourceFile, comments:Array<DocumentationComment>,
			span:SourceSpan):Documentation {
		var low = 0, high = comments.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (comments[middle].end <= span.start)
				low = middle + 1;
			else
				high = middle;
		}
		var candidate:Null<DocumentationComment> = low == 0 ? null : comments[low - 1];
		return (candidate != null
			&& candidate.end >= 0
			&& span.start >= candidate.end
			&& span.start <= file.bytes.length
			&& !crossesDeclaration(file, candidate.end, span.start)
			&& isDocumentationGap(file.slice(candidate.end, span.start))) ? candidate.documentation : empty();
	}

	public static function empty():Documentation
		return {
			raw: "",
			lines: [],
			markdown: "",
			parameters: [],
			deprecated: false
		};

	public static function normalize(raw:String):Documentation {
		var body:Array<String> = [],
			parameters:Map<String, String> = [],
			deprecated = false,
			normalized:Array<String> = [];
		for (line in raw.split("\n")) {
			var value = line.trim();
			if (value.startsWith("*"))
				value = value.removePrefix("*").trim();
			normalized.push(value);
			if (value.startsWith("@param ")) {
				var content = value.removePrefix("@param ").trim(),
					parts = content.splitOnce(" ");
				parameters.set(parts == null ? content : parts.before,
					parts == null ? "" : parts.after.trim());
			} else if (value.startsWith("@return "))
				body.push("**Returns:** " + value.removePrefix("@return ").trim());
			else if (value.startsWith("@returns "))
				body.push("**Returns:** " + value.removePrefix("@returns ").trim());
			else if (value.startsWith("@deprecated")) {
				deprecated = true;
				var message = value.removePrefix("@deprecated").trim();
				body.push("**Deprecated.**" + (message.isEmpty() ? "" : " " + message));
			} else if (value.startsWith("@see "))
				body.push("**See:** " + value.removePrefix("@see ").trim());
			else if (value.startsWith("@throws "))
				body.push("**Throws:** " + value.removePrefix("@throws ").trim());
			else if (value.startsWith("@exception "))
				body.push("**Throws:** " + value.removePrefix("@exception ").trim());
			else if (value.startsWith("@since "))
				body.push("**Since:** " + value.removePrefix("@since ").trim());
			else
				body.push(value);
		}
		trimEmpty(body);
		trimEmpty(normalized);
		return {
			raw: normalized.join("\n"),
			lines: normalized,
			markdown: body.join("\n"),
			parameters: parameters,
			deprecated: deprecated
		};
	}

	/** Compiled by the first export of API documentation, not by every program that holds this class. */
	static final apiPatterns = new Once<{tag:Regex, parameter:Regex}>();

	/** Keeps prose and tags separate for renderers; editor Markdown retains its current presentation. */
	public static function forApi(documentation:Documentation):ApiModel.ApiDocumentation {
		var body:Array<String> = [],
			tags:Array<{name:String, parameter:Null<String>, text:String}> = [];
		final patterns = apiPatterns.get(() -> {
			tag: Regex.compile("^@([a-z]+)(?:[ \\t]+(.*))?$").unwrap(),
			parameter: Regex.compile("^([^ \\t]+)(?:[ \\t]+(.*))?$").unwrap()
		});
		for (line in documentation.lines) {
			var tag = patterns.tag.find(line);
			if (tag != null) {
				var name = tag.group(1) ?? "", value = tag.group(2) ?? "", parameter = null;
				switch name {
					case "param":
						var named = patterns.parameter.find(value);
						if (named != null) {
							parameter = named.group(1);
							value = named.group(2) ?? "";
						}
					case "returns": name = "return";
					case "exception": name = "throws";
					case "return" | "throws" | "see" | "deprecated" | "since":
					default:
						body.push(line);
						continue;
				}
				tags.push({name: name, parameter: parameter, text: value});
			} else
				body.push(line);
		}
		trimEmpty(body);
		return {markdown: body.join("\n"), tags: tags};
	}

	/**
	 * Whether a `;` or a brace is between `start` and `end` of `file`, which is no `isDocumentationGap`. Most declarations have the
	 * nearest comment far above them, and this finds it out at the first of those, without a copy of all the text between.
	 */
	static function crossesDeclaration(file:SourceFile, start:Int, end:Int):Bool {
		var bytes = file.bytes;
		if (end > bytes.length)
			return false;
		for (index in start...end) {
			var code = bytes.get(index);
			if (code == ";".code || code == "{".code || code == "}".code)
				return true;
		}
		return false;
	}

	static function isDocumentationGap(gap:String):Bool {
		var trimmed = gap.trim();
		if (trimmed.isEmpty())
			return true;
		if (trimmed.contains(";") || trimmed.contains("{") || trimmed.contains("}"))
			return false;
		// Declaration spans for members begin at their name, after modifiers and
		// the `function`/`var` keyword. Metadata may also precede that prefix.
		if (trimmed.startsWith("@:"))
			return true;
		var cursor = new TextCursor(trimmed);
		while (true) {
			cursor.skipWhile(isWhitespace);
			if (cursor.atEnd())
				return true;
			var start = cursor.index();
			cursor.skipWhile(code -> !isWhitespace(code));
			if (!isDeclarationWord(cursor.sliceFrom(start)))
				return false;
		}
	}

	static inline function isWhitespace(code:Int):Bool
		return code == " ".code || code == "\t".code || code == "\r".code || code == "\n".code;

	static function isDeclarationWord(value:String):Bool
		return switch value {
			// `?` marks an optional field: `final ?limit:Int`.
			case "?" | "public" | "private" | "internal" | "static" | "final" | "extern" | "override" | "inline"
				| "dynamic" | "abstract" | "async" | "unsafe"
				| "function" | "var": true;
			case _: false;
		};

	static function trimEmpty(lines:Array<String>):Void {
		while (lines.length > 0 && lines[0].isEmpty())
			lines.shift();
		while (lines.length > 0 && lines[lines.length - 1].isEmpty())
			lines.pop();
	}
}
