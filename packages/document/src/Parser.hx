package std.document;

import std.bytes.Bytes;
import std.document.Block.Item;
import std.document.Block.PathUse;
import std.document.Field.TrailingComma;
import std.expression.Expression;
import std.hxon.HxonDialect;
import std.hxon.HxonReader;
import std.hxon.HxonSpan;
import std.json.Json;

internal class ParseFailure extends Exception {
	public final problem:Problem;
	public function new(problem:Problem) {
		super(problem.message);
		this.problem = problem;
	}
}

/**
 * Reads the syntax of one file, by the grammar of `std.hxon.HxonReader`. `Loader` puts files together and checks what spans them,
 * such as repeated IDs.
 */
internal class Parser extends HxonReader<Block, Expression> {
	final file:SourceFile;
	var paths:Array<PathUse> = [];
	var references:Array<BlockReference> = [];
	var trailing:Array<TrailingComma> = [];

	public function new(file:SourceFile) {
		super(file.bytes, HxonDialect.Document);
		this.file = file;
	}

	internal static function identifier(text:String):Bool return HxonReader.identifier(text);

	internal static function blockId(text:String):Bool return HxonReader.blockId(text);

	public function document():Void {
		skip();
		while (peek() >= 0) item(null, 0);
	}

	public function replacement():Void {
		skip();
		expression(0, 0);
		if (peek() >= 0 || last != bytes.length) fail("Expected one expression without trailing trivia");
	}

	@:noReturn override function raise(message:String, start:Int, end:Int):Void
		throw new ParseFailure(new Problem(start, message, length: end - start, file:));

	override function decodeString(raw:String):Null<String> return switch Json.parse(raw) {
		case Ok(Text(value)): value;
		default: null;
	}

	override function openBlock(owner:Null<Block>, start:Int, kind:String, labels:Array<String>,
			labelSpans:Array<HxonSpan>, id:Null<String>, idSpan:Null<HxonSpan>):Block
		return new Block(file, start, kind, labels, id, labelSpans, idSpan);

	override function enterBlock(block:Block, headerEnd:Int, open:Int, plain:Bool):Void {
		block.plain = plain;
		block.headerEnd = headerEnd;
		block.open = open;
	}

	override function closeBlock(owner:Null<Block>, block:Block, end:Int):Void {
		block.end = end;
		(owner == null ? file.items : owner.body).push(Nested(block));
	}

	override function blockTitle(block:Block):String return block.title();

	override function hasDefaults(owner:Null<Block>, kind:String):Bool
		return (owner == null ? file.defaults : owner.defaults).exists(rule -> rule.kind == kind);

	override function closeDefaults(owner:Null<Block>, rule:Block, end:Int):Void {
		rule.end = end;
		(owner == null ? file.defaults : owner.defaults).push(rule);
		(owner == null ? file.items : owner.body).push(Defaults(rule));
	}

	override function hasField(owner:Block, name:String):Bool return owner.field(name) != null;

	override function beginValue(owner:Null<Block>, letName:Null<String>):Void {
		if (owner == null) {
			paths = file.localReferences;
			references = file.localBlockReferences;
		} else {
			paths = owner.references;
			references = owner.blockReferences;
		}
		trailing = [];
	}

	override function assign(owner:Block, keyStart:Int, name:String, value:Expression, start:Int, end:Int,
			plain:Bool):Void {
		final field = new Field(file, keyStart, name, value, start, end, plain, trailing);
		owner.fields.push(field);
		owner.body.push(Assign(field));
	}

	override function hasLet(owner:Null<Block>, name:String):Bool
		return (owner == null ? file.locals : owner.locals).exists(existing -> existing.name == name);

	override function bindLet(owner:Null<Block>, letStart:Int, nameStart:Int, name:String, value:Expression,
			start:Int, end:Int, plain:Bool):Void {
		final binding = new LetBinding(file, letStart, nameStart, name, value, start, end, plain, trailing);
		final all = (owner == null ? file.bindings : owner.bindings) ?? [];
		all.push(binding);
		if (owner == null) file.bindings = all;
		else owner.bindings = all;
		(owner == null ? file.items : owner.body).push(Let(binding));
	}

	override function include(owner:Null<Block>, target:String, start:Int, targetStart:Int, end:Int,
			plain:Bool):Void (owner == null
		? file.items : owner.body).push(Include(new Import(target, file, start, targetStart, end, plain)));

	override function trailingComma(open:Int, comma:Int, close:Int):Void
		trailing.push({open: open, comma: comma, close: close});

	override function blockReference(id:String, start:Int, end:Int):Void
		references.push(new BlockReference(id, file, start, end));

	override function decimal(spelling:String, suffix:String, start:Int, end:Int):Expression
		return Decimal(spelling, suffix);

	override function text(value:String, start:Int, end:Int):Expression return Text(value);

	override function boolean(value:Bool, start:Int, end:Int):Expression return Boolean(value);

	override function nil(start:Int, end:Int):Expression return Nil;

	override function path(parts:Array<String>, spans:Array<HxonSpan>, start:Int, end:Int):Expression {
		paths.push({parts: parts.copy(), spans: spans});
		return Path(parts);
	}

	override function reference(id:String, start:Int, end:Int):Expression return Reference(id);

	override function referencePath(id:String, parts:Array<String>, start:Int, end:Int):Expression
		return ReferencePath(id, parts);

	override function list(values:Array<Expression>, start:Int, end:Int):Expression return Items(values);

	override function record(keys:Array<String>, keyStarts:Array<Int>, values:Array<Expression>, start:Int,
			end:Int):Expression {
		final entries:Map<String, Expression> = [];
		for (i in 0...keys.length) entries.set(keys[i], values[i]);
		return Record(entries);
	}

	override function call(name:String, arguments:Array<Expression>, start:Int, end:Int):Expression
		return Call(name, arguments);

	override function negative(operand:Expression, start:Int, end:Int):Expression return Negative(operand);

	override function not(operand:Expression, start:Int, end:Int):Expression return Not(operand);

	override function binary(op:String, left:Expression, right:Expression, start:Int, end:Int):Expression
		return Binary(op, left, right);

	override function conditional(condition:Expression, then:Expression, otherwise:Expression, start:Int,
			end:Int):Expression
		return Conditional(condition, then, otherwise);
}
