package compiler.core;

import compiler.core.Diagnostic.CompileError;
import compiler.core.DynamicJson;
import compiler.core.Source.SourceFile;
import std.hxon.HxonDialect;
import std.hxon.HxonReader;
import std.hxon.HxonSpan;

/** One HXON expression. */
enum HxonExpr {
	/** A number as written, with its unit suffix, empty for none. */
	Decimal(spelling:String, suffix:String);

	Text(value:String);
	Boolean(value:Bool);
	Nil;
	Path(parts:Array<String>);
	Reference(id:String);
	Items(values:Array<HxonTerm>);
	Record(fields:Array<HxonField>);
	Call(name:String, arguments:Array<HxonTerm>);
	Negative(operand:HxonTerm);
	Not(operand:HxonTerm);
	Binary(op:String, left:HxonTerm, right:HxonTerm);
	Conditional(condition:HxonTerm, then:HxonTerm, otherwise:HxonTerm);
}

/** An expression and its half-open byte range. */
typedef HxonTerm = {
	final start:Int;
	final end:Int;
	final expression:HxonExpr;
}

/** `name = value`, in a block or a record, and where its name is. */
typedef HxonField = {
	final name:String;
	final start:Int;
	final value:HxonTerm;
}

/** `import "target"`, standing before the child or root block `before`. */
typedef HxonImport = {
	final target:String;
	final start:Int;
	final end:Int;
	final before:Int;
}

typedef HxonBlock = {
	final file:SourceFile;
	final start:Int;
	final kind:String;
	final labels:Array<String>;
	final id:Null<String>;
	final fields:Array<HxonField>;
	final locals:Array<HxonField>;
	final children:Array<HxonBlock>;
	final imports:Array<HxonImport>;
}

/** One HXON file, and what it holds outside any block. */
typedef HxonFile = {
	final source:SourceFile;
	final roots:Array<HxonBlock>;
	final locals:Array<HxonField>;
	final imports:Array<HxonImport>;
}

/** A block being read. */
private class HxonFrame {
	public final start:Int;
	public final kind:String;
	public final labels:Array<String>;
	public final id:Null<String>;
	public final fields:Array<HxonField> = [];
	public final locals:Array<HxonField> = [];
	public final children:Array<HxonBlock> = [];
	public final imports:Array<HxonImport> = [];
	public final names:Map<String, Bool> = [];
	public final localNames:Map<String, Bool> = [];

	public function new(start:Int, kind:String, labels:Array<String>, id:Null<String>) {
		this.start = start;
		this.kind = kind;
		this.labels = labels;
		this.id = id;
	}
}

/**
 * The compiler's reading of HXON: the grammar is `std.hxon.HxonReader`, which `packages/document` reads with too, built here
 * into terms that hold their byte ranges. An error is a `CompileError` in the file read.
 */
class HxonParser extends HxonReader<HxonFrame, HxonTerm> {
	final file:SourceFile;
	final ids:Map<String, Bool> = [];

	/** The names `let` binds in this file, and in the scopes it is imported into. */
	final bound:Map<String, Bool> = [];

	/** The names read as the lower part of a unit over a unit. */
	final divisors:Array<String> = [];

	final roots:Array<HxonBlock> = [];
	final locals:Array<HxonField> = [];
	final imports:Array<HxonImport> = [];
	final localNames:Map<String, Bool> = [];

	/** `bound` are the names `let` binds where the file is imported: `4mm/s` divides by the `let s`, not by seconds. */
	public function new(file:SourceFile, dialect:HxonDialect, ?bound:Map<String, Bool>) {
		super(file.bytes, dialect);
		this.file = file;
		if (bound != null)
			for (name => _ in bound)
				this.bound.set(name, true);
	}

	/** The blocks, bindings and imports of the file. Only a file another imports may hold none. */
	public function parseFile(imported:Bool = false):HxonFile {
		skip();
		if (peek() < 0 && !imported)
			fail("Empty HXON document");
		while (peek() >= 0)
			item(null, 0);
		// A `let` may follow its use, so a name is only known to divide once the whole file is read.
		for (divisor in divisors)
			if (bound.exists(divisor))
				return new HxonParser(file, dialect, bound).parseFile(imported);
		return {source: file, roots: roots, locals: locals, imports: imports};
	}

	@:noReturn override function raise(message:String, start:Int, end:Int):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, file.span(start, end)));

	override function decodeString(raw:String):Null<String> {
		var decoded:Dynamic;
		try {
			decoded = DynamicJson.parse(raw);
		} catch (_:Exception) {
			return null;
		}
		if (!(decoded is String))
			return null;
		return cast decoded;
	}

	override function openBlock(owner:Null<HxonFrame>, start:Int, kind:String, labels:Array<String>,
			labelSpans:Array<HxonSpan>, id:Null<String>, idSpan:Null<HxonSpan>):HxonFrame
		return new HxonFrame(start, kind, labels, id);

	override function closeBlock(owner:Null<HxonFrame>, block:HxonFrame, end:Int):Void {
		final read:HxonBlock = {
			file: file,
			start: block.start,
			kind: block.kind,
			labels: block.labels,
			id: block.id,
			fields: block.fields,
			locals: block.locals,
			children: block.children,
			imports: block.imports
		};
		if (owner == null)
			roots.push(read);
		else
			owner.children.push(read);
	}

	override function blockTitle(block:HxonFrame):String {
		if (block.labels.length > 0)
			return block.kind + ' "' + block.labels[0] + '"';
		return block.id == null ? block.kind : block.kind + " #" + block.id;
	}

	override function declareId(id:String, start:Int):Void {
		if (ids.exists(id))
			fail('Duplicate block ID "#$id"', start);
		ids.set(id, true);
	}

	override function hasField(owner:HxonFrame, name:String):Bool
		return owner.names.exists(name);

	override function assign(owner:HxonFrame, keyStart:Int, name:String, value:HxonTerm, start:Int, end:Int,
			plain:Bool):Void {
		owner.names.set(name, true);
		owner.fields.push({name: name, start: keyStart, value: value});
	}

	override function hasLet(owner:Null<HxonFrame>, name:String):Bool
		return (owner == null ? localNames : owner.localNames).exists(name);

	override function beginValue(owner:Null<HxonFrame>, letName:Null<String>):Void {
		if (letName == null)
			return;
		(owner == null ? localNames : owner.localNames).set(letName, true);
		bound.set(letName, true);
	}

	override function bindLet(owner:Null<HxonFrame>, letStart:Int, nameStart:Int, name:String, value:HxonTerm,
			start:Int, end:Int, plain:Bool):Void (owner == null ? locals : owner.locals).push({
				name: name,
				start: nameStart,
				value: value
			});

	override function include(owner:Null<HxonFrame>, target:String, start:Int, targetStart:Int, end:Int,
			plain:Bool):Void (owner == null ? imports : owner.imports).push({
				target: target,
				start: targetStart,
				end: end,
				before: (owner == null ? roots : owner.children).length
			});

	/** Written without a space, `/unit` belongs to the suffix, unless a `let` gives the name a value to divide by. */
	override function quantitySuffix(unitStart:Int, suffix:String):String {
		if (dialect != Embedded || pos != last || peek() != "/".code || !HxonReader.letter(at(pos + 1)))
			return suffix;
		final divisorStart = pos + 1;
		var end = divisorStart;
		while (HxonReader.letter(at(end)) || HxonReader.digit(at(end)))
			end++;
		final divisor = slice(divisorStart, end);
		if (HxonEmbed.siUnit(divisor) == null || bound.exists(divisor))
			return suffix;
		divisors.push(divisor);
		final joined = slice(unitStart, end);
		pos = end;
		skip();
		return joined;
	}

	static inline function term(expression:HxonExpr, start:Int, end:Int):HxonTerm
		return {expression: expression, start: start, end: end};

	override function decimal(spelling:String, suffix:String, start:Int, end:Int):HxonTerm
		return term(Decimal(spelling, suffix), start, end);

	override function text(value:String, start:Int, end:Int):HxonTerm
		return term(Text(value), start, end);

	override function boolean(value:Bool, start:Int, end:Int):HxonTerm
		return term(Boolean(value), start, end);

	override function nil(start:Int, end:Int):HxonTerm
		return term(Nil, start, end);

	override function path(parts:Array<String>, spans:Array<HxonSpan>, start:Int, end:Int):HxonTerm
		return term(Path(parts), start, end);

	override function reference(id:String, start:Int, end:Int):HxonTerm
		return term(Reference(id), start, end);

	override function grouped(value:HxonTerm, start:Int, end:Int):HxonTerm
		return term(value.expression, start, end);

	override function list(values:Array<HxonTerm>, start:Int, end:Int):HxonTerm
		return term(Items(values), start, end);

	override function record(keys:Array<String>, keyStarts:Array<Int>, values:Array<HxonTerm>, start:Int,
			end:Int):HxonTerm
		return term(Record([for (i in 0...keys.length)
			{
				name: keys[i], start: keyStarts[i], value: values[i]
			}]), start, end);

	override function call(name:String, arguments:Array<HxonTerm>, start:Int, end:Int):HxonTerm
		return term(Call(name, arguments), start, end);

	override function negative(operand:HxonTerm, start:Int, end:Int):HxonTerm
		return term(Negative(operand), start, end);

	override function not(operand:HxonTerm, start:Int, end:Int):HxonTerm
		return term(Not(operand), start, end);

	override function binary(op:String, left:HxonTerm, right:HxonTerm, start:Int, end:Int):HxonTerm
		return term(Binary(op, left, right), start, end);

	override function conditional(condition:HxonTerm, then:HxonTerm, otherwise:HxonTerm, start:Int,
			end:Int):HxonTerm
		return term(Conditional(condition, then, otherwise), start, end);
}
