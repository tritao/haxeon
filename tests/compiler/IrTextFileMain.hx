import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrObjectTable;
import compiler.ir.IrPassScratch;
import compiler.ir.IrText;

/**
 * The IR pass tests written as text (docs/design/IR_CORE_COLUMNS.md, 6a): each `tests/ir/<pass>/*.ir` file names a pass and its
 * options (`test <pass> [option ...]`), gives objects and functions, then, after a line `expect`, the functions the pass must
 * make of them, renumbered. Each function must also print as it was written, and a pass's result must keep a sound layout and
 * freeze to a copy that prints the same. With `IR_TEXT_BLESS=1` a file whose result differs gets the result as its expectation.
 */
class IrTextFileMain {
	static inline final ROOT = "tests/ir";

	static function main():Void {
		var bless = Sys.getEnv("IR_TEXT_BLESS") == "1", files:Array<String> = [], failures:Array<String> = [];
		collect(ROOT, files);
		files.sort(Reflect.compare);
		if (files.length == 0)
			throw 'IR text tests: no files under $ROOT';
		syntax();
		for (file in files) {
			var problem = run(file, bless);
			if (problem != null)
				failures.push('$file: $problem');
		}
		if (failures.length > 0)
			throw "IR text tests failed:\n" + failures.join("\n\n");
		Sys.println('IR text tests: ${files.length} files');
	}

	static function collect(directory:String, files:Array<String>):Void
		for (entry in sys.FileSystem.readDirectory(directory)) {
			var path = '$directory/$entry';
			if (sys.FileSystem.isDirectory(path))
				collect(path, files);
			else if (StringTools.endsWith(entry, ".ir"))
				files.push(path);
		}

	/** A problem with `file`, or null; when `bless`, a file whose result differs is rewritten with it. */
	static function run(file:String, bless:Bool):Null<String> {
		var content = sys.io.File.getContent(file), lines = content.split("\n"), header = -1, split = -1;
		for (index in 0...lines.length) {
			var line = StringTools.trim(lines[index]);
			if (header < 0 && StringTools.startsWith(line, "test "))
				header = index;
			else if (line == "expect")
				split = index;
		}
		if (header < 0 || split < 0)
			return "a test file needs a `test <pass>` line and an `expect` line";
		var words = StringTools.trim(lines[header]).split(" ").filter(word -> word.length > 0);
		var input = IrText.parse(lines.slice(header + 1, split).join("\n")),
			expected = lines.slice(split + 1).join("\n");
		var roundTrip = written(input.objects, input.functions, lines.slice(header + 1, split).join("\n"));
		if (roundTrip != null)
			return roundTrip;
		var results:Array<IrBody> = [];
		try {
			results = pass(words[1], words.slice(2), input.objects, input.functions);
		} catch (error:haxe.Exception) {
			return 'the pass failed: ${error.message}';
		}
		var scratch = new IrPassScratch(), printed:Array<IrBody> = [];
		for (body in results) {
			var layout = body.layoutDifference();
			if (layout != null)
				return '${body.name}: the result has a broken layout: $layout';
			var renumbered = IrBodyBuilder.renumbered(body);
			if (IrText.printBody(IrBodyBuilder.renumbered(body.freeze(true, scratch.bodyBuilder)))
				!= IrText.printBody(renumbered))
				return '${body.name}: the frozen result differs from the result';
			printed.push(renumbered);
		}
		var actual = IrText.printModule([], printed);
		if (canonical(expected) == actual)
			return null;
		if (bless) {
			sys.io.File.saveContent(file, lines.slice(0, split + 1).join("\n") + "\n" + actual);
			Sys.println('IR text tests: blessed $file');
			return null;
		}
		return 'the result differs from the expectation.\n--- expected\n$expected\n--- actual\n$actual';
	}

	/** `text` as the printer writes it, or the text itself when it does not parse (a mismatch then shows it). */
	static function canonical(text:String):String {
		try {
			var module = IrText.parse(text);
			return IrText.printModule(module.objects, module.functions);
		} catch (_:haxe.Exception) {
			return text;
		}
	}

	/** Whether the input prints as written: a problem, or null. */
	static function written(objects:Array<IrObject>, functions:Array<IrBody>, text:String):Null<String> {
		var printed = IrText.printModule(objects, functions),
			trimmed = [
				for (line in text.split("\n"))
					if (StringTools.trim(line).length > 0 && !StringTools.startsWith(StringTools.trim(line), ";")) line
			].join("\n");
		var compact = [for (line in printed.split("\n")) if (line.length > 0) line].join("\n");
		return compact == trimmed ? null : 'the input does not print as written:\n$compact';
	}

	/** The functions `name` makes of `functions`, each a body of its own. */
	static function pass(name:String, options:Array<String>, objects:Array<IrObject>,
			functions:Array<IrBody>):Array<IrBody> {
		var table = IrObjectTable.of([for (object in objects) object.name => object]), scratch = new IrPassScratch();
		for (option in options)
			if (!(KNOWN_OPTIONS.get(name) ?? []).contains(option))
				throw 'pass $name has no option $option';
		return switch name {
			case "scalar-replacement":
				[for (fn in functions) {
					var body = IrBodyBuilder.copy(fn);
					compiler.ir.passes.scalars.IrScalarReplacement.runBody(body, table, scratch,
						options.contains("force-phis"), options.contains("construct-fields"));
					body;
				}];
			case "value-phi-scalarization":
				var layouts = new compiler.ir.passes.values.IrInlineValueLayout(table);
				[for (fn in functions)
					compiler.ir.passes.values.IrValuePhiScalarization.runBody(IrBodyBuilder.copy(fn), table, layouts,
					null,
					scratch)];
			default:
				throw 'no pass $name';
		};
	}

	static final KNOWN_OPTIONS:Map<String, Array<String>> = ["scalar-replacement" => ["force-phis",
		"construct-fields"]];

	/** The text form's own checks: every type prints and parses back, names and floats that need it are written exactly. */
	static function syntax():Void {
		var types:Array<IrType> = [
			Void, I32, I64, Bool, F32, F64, Bytes, I8, U8, I16, U16, U32, U64, RawPtr, ManagedBytes, Dyn, TypeRef,
			Nullable(Obj(SymbolTable.intern("a.B"))), Array(EnumTag(SymbolTable.intern("E"))),
			Iterator(Enum(SymbolTable.intern("$e"))), Abstract(SymbolTable.intern("A")),
			Virtual(SymbolTable.intern("V")),
			Function([I32, Obj(SymbolTable.intern("odd name<T>"))], Function([], Void)),
			Obj(SymbolTable.intern("\"quoted\"\n"))
		];
		var builder = new IrBodyBuilder(), where = compiler.ir.IrPosition.generated("ir-text-test");
		builder.beginBlock(0);
		for (index in 0...types.length) {
			builder.defineValue(compiler.ir.IrValueId.of(index), 'v $index',
				compiler.ir.IrTypeIds.id(types[index]));
			builder.row(compiler.ir.IrOpcode.ConstNull, index, 0, where);
		}
		var floats = [0.1, -0.0, 1e300, 5e-324, Math.NaN, Math.POSITIVE_INFINITY, Math.NEGATIVE_INFINITY, 3.0];
		for (index in 0...floats.length) {
			var id = types.length + index;
			builder.defineValue(compiler.ir.IrValueId.of(id), "f", compiler.ir.IrTypeIds.id(F64));
			builder.row(compiler.ir.IrOpcode.ConstFloat, id, builder.float(floats[index]), where);
		}
		builder.row(compiler.ir.IrOpcode.Return, -1, 0, where);
		var body = builder.finish("$lambda:odd#0", Ordinary, Void, false, Reachable), text = IrText.printBody(body);
		var parsed = IrText.parse(text).functions[0];
		if (IrText.printBody(parsed) != text)
			throw 'IR text: a body does not print as it was parsed:\n$text\n${IrText.printBody(parsed)}';
		for (index in 0...types.length)
			if (!compiler.ir.IrVerifier.sameType(parsed.valueType(compiler.ir.IrValueId.of(index)),
				types[index]))
				throw 'IR text: type ${IrText.printType(types[index])} did not read back';
		var row = parsed.firstRow(0);
		for (_ in 0...types.length)
			row = parsed.nextRow(row);
		for (value in floats) {
			var read = parsed.float(row);
			if (Math.isNaN(value) ? !Math.isNaN(read) : (read != value || 1 / read != 1 / value))
				throw 'IR text: float $value read back as $read';
			row = parsed.nextRow(row);
		}
	}
}
