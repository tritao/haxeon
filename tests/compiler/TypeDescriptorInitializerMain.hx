import compiler.Frontend;
import compiler.ir.model.IrOpcode;
import compiler.ir.passes.objects.IrTypeDescriptors;

/**
 * The boot functions that make the type descriptors make at most 128 each, and keep each descriptor live only while they
 * set its fields: bases are set afterwards, from the globals. A program can name thousands of declarations, and HashLink's
 * JIT spent more than a gigabyte compiling one function that made them all.
 */
class TypeDescriptorInitializerMain {
	static function main():Void {
		var count = 300, source = new StringBuf();
		source.add("class C0 { public function new() {} }\n");
		for (index in 1...count)
			source.add('class C$index extends C${index - 1} {}\n');
		source.add("function main():Int { var all:Array<Dynamic> = [");
		source.add([for (index in 0...count) 'C$index'].join(", "));
		source.add("]; return all.length; }\n");
		var program = Frontend.compile(source.toString()), parts = 0, made = 0, bases = 0;
		for (fn in program.functions) {
			if (!StringTools.startsWith(fn.name, IrTypeDescriptors.INITIALIZER))
				continue;
			parts++;
			var body = fn.encodedBody(), latest = -1, own = 0;
			for (row in body.rows()) {
				for (index in 0...body.operandCount(row)) {
					var operand = body.operand(row, index), defining = body.definingRow(operand);
					if (defining >= 0 && body.opcode(defining) == IrOpcode.NewObject && (operand : Int) != latest)
						throw '${fn.name}: descriptor value $operand is used after the next descriptor is made';
				}
				if (body.opcode(row) == IrOpcode.NewObject) {
					latest = body.output(row);
					own++;
				}
				if (body.opcode(row) == IrOpcode.FieldSet && body.symbol(row).name == "base")
					bases++;
			}
			if (own > 128)
				throw '${fn.name} makes $own descriptors';
			made += own;
		}
		if (made < count || bases < count - 1 || parts < 6)
			throw 'Expected $count descriptors and ${count - 1} bases in at least 6 parts, found $made and $bases in $parts';
		Sys.println("PASS: type descriptors are made 128 at a time, each live only while its own fields are set");
	}
}
