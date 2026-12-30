import compiler.Frontend;
import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.types.CompilerTypeCodec.CompilerTypeReader;
import compiler.types.CompilerTypeCodec.CompilerTypeWriter;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;

/**
 * Every type a typed program's functions and fields have, written to a query store segment and read back (ADR 0025, F3): each
 * reads as a type equal to the one written, an anonymous type that names itself included, and the second sight of one anonymous
 * type reads as the same field list. A field's read-only mark reads as it was written, absent where there was none: a restart
 * compares types as text too.
 */
@:access(compiler.query.QueryStoreWriter)
@:access(compiler.query.QueryStoreReader)
class CompilerTypeCodecMain {
	static final SOURCE =
		'
		typedef Tree = {value:Int, ?children:Array<Tree>};
		abstract Meters(Float) from Float to Float {}
		interface Shape { function area():Float; }
		enum Choice<T> { Some(value:T); None; }
		class Box<T> implements Shape {
			public var item:T;
			public var size:Null<Int>;
			public var tags:Map<String, Array<Bool>>;
			public function new(item:T) { this.item = item; size = null; tags = []; }
			public function area():Float return 1.0;
			public function map<R>(f:T->R):Box<R> return new Box(f(item));
		}
		function walk(tree:Tree, ?depth:Int):Int return tree.value + (depth ?? 0);
		function pick(choice:Choice<String>, fallback:Meters):Dynamic return choice;
		function seen(entry:{var id(default, null):Int; final name:String; var count:Int;}):Int return entry.id + entry.count;
		function big(value:Int64, bytes:std.bytes.Bytes):Void {}
		function each(values:Iterator<Int>, visit:(Int, ?String) -> Bool):Void {}
		function main():Void {
			var box = new Box("a").map(s -> s.byteLength());
			walk({value: box.item});
		}
	';

	static function main():Void {
		var program = Frontend.type(SOURCE), types:Array<CompilerType> = [];
		function functionTypes(fn:compiler.types.TypedAst.TypedFunction):Void {
			for (argument in fn.arguments)
				types.push(argument.type);
			types.push(fn.result);
		}
		for (fn in program.functions)
			functionTypes(fn);
		for (owner in program.classes) {
			for (field in owner.fields)
				types.push(field.type);
			for (method in owner.methods)
				functionTypes(method);
		}
		var tree:Null<CompilerType> = null;
		for (type in types)
			switch type {
				case TAnonymous(_, fields) if (fields.length == 2):
					tree = type;
				case _:
			}
		if (tree == null)
			throw new InternalError("no anonymous Tree type among the program's types");
		types.push(tree);

		var output = new QueryStoreWriter(), writer = new CompilerTypeWriter(output);
		writer.types(types);
		var input = QueryStoreReader.open(output.finish([]).bytes());
		if (input == null)
			throw new InternalError("the written segment does not open");
		var read = new CompilerTypeReader(input).types();
		if (read.length != types.length)
			throw new InternalError('read ${read.length} types of ${types.length}');
		for (index in 0...types.length)
			if (!TypeRelations.equals(types[index], read[index]))
				throw new InternalError('type $index reads back as another type');
		var marked = 0;
		for (index in 0...types.length)
			switch [types[index], read[index]] {
				case [TAnonymous(_, written), TAnonymous(_, again)]:
					for (position in 0...written.length) {
						if (written[position].readOnly != again[position].readOnly)
							throw new InternalError('the read-only mark of "${written[position].name}" reads back as another');
						if (written[position].readOnly == true)
							marked++;
					}
				case _:
			}
		if (marked == 0)
			throw new InternalError("no read-only structure field among the program's types");
		var first = read.length - 1, repeated:Null<Array<compiler.types.Type.AnonymousField>> = null;
		for (index in 0...first)
			switch [types[index], read[index]] {
				case [TAnonymous(_, written), TAnonymous(_, again)] if (written == treeFields(tree)):
					repeated = again;
				case _:
			}
		if (repeated == null || repeated != treeFields(read[first]))
			throw new InternalError("an anonymous type written twice did not read back as one field list");
		trace("ok: " + types.length + " types");
	}

	static function treeFields(type:CompilerType):Null<Array<compiler.types.Type.AnonymousField>>
		return switch type {
			case TAnonymous(_, fields): fields;
			case _: null;
		};
}
