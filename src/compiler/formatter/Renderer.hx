package compiler.formatter;

import std.text.StringBuilder;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.LayoutSolver.LineLayout;
import std.text.TextCursor;

/** Renders a solved logical line without consulting the original whitespace. */
class Renderer {
	public static function render(line:UnwrappedLine, layout:LineLayout, boundaries:Array<Boundary>,
			config:FormatConfig):Array<String> {
		var result:Array<String> = [];
		for (physical in layout.lines) {
			var output = new StringBuilder();
			var verbatim = line.tokens.length == 1 && line.tokens[0].kind.match(FormatTokenKind.FormatterOff);
			var indentText = verbatim ? "" : FormatConfigTools.indentation(physical.indent, config);
			if (!verbatim)
				output.append(indentText);
			for (index in physical.start...physical.end + 1) {
				if (index > physical.start)
					addSpaces(output, boundaries[index - 1].spaces);
				var token = line.tokens[index];
				if (token.kind == FormatTokenKind.DocComment && token.text.contains("\n"))
					output.append(reindentDocComment(token.text, indentText, config));
				else
					output.append(token.text);
			}
			result.push(output.toString());
		}
		return result;
	}

	/** Normalizes continuation-line indentation of a multi-line doc comment to match `config`. */
	static function reindentDocComment(text:String, baseIndent:String, config:FormatConfig):String {
		var hasCrLf = text.contains("\r\n");
		var newline = hasCrLf ? "\r\n" : "\n";
		var lines = hasCrLf ? text.split("\r\n") : text.split("\n");
		var unit = FormatConfigTools.indentation(1, config);
		var out = new StringBuilder();
		out.append(lines[0]);
		for (i in 1...lines.length) {
			out.append(newline);
			var raw = lines[i];
			var trimmed = StringTools.ltrim(raw);
			if (trimmed.isEmpty())
				continue;
			if (StringTools.startsWith(trimmed, "*")) {
				out.append(baseIndent);
				out.append(" ");
				out.append(trimmed);
			} else if (!config.useTabs && raw.contains("\t")) {
				var cursor = new TextCursor(raw);
				while (true)
					if (cursor.skip("\t".code))
						out.append(unit);
					else if (cursor.skip(" ".code))
						out.append(" ");
					else
						break;
				out.append(raw.slice(cursor.index()));
			} else {
				out.append(raw);
			}
		}
		return out.toString();
	}

	static function addSpaces(output:StringBuilder, count:Int):Void
		for (_ in 0...count)
			output.append(" ");
}
