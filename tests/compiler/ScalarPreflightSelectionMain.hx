import compiler.core.AllocationMeter;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.passes.values.IrValuePhiScalarization;

/** A value declaration must not make unrelated scalar CFGs pay for value analyses. */
class ScalarPreflightSelectionMain {
	static final scalarScratch = new compiler.ir.model.IrPassScratch();

	static function main():Void {
		for (count in [0, 250]) {
			var program = new IrProgram("f0");
			program.objects.push({
				name: "Value",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "x", type: I32}]
			});
			for (i in 0...count + 1) {
				var builder = new IrBuilder(),
					value = builder.argument("v", I32);
				for (j in 0...64) {
					var next = builder.createBlock();
					builder.jump(next);
					builder.select(next);
					value = builder.add(value, builder.constInt(j));
				}
				builder.returnValue(value);
				program.functions.push(builder.finish("f" + i, I32, Ordinary));
			}
			var original = program.functions.copy();
			var expected = compiler.ir.codec.CanonicalIrCodec.encode(program);
			var before = AllocationMeter.sample();
			IrValuePhiScalarization.rewrite(program);
			var table = IrObjectTable.of([for (object in program.objects) object.name => object]);
			program.functions = [
				for (fn in program.functions)
					IrScalarReplacement.rewriteBody(fn, table, scalarScratch, false, true)
			];
			IrNullableScalarFlow.rewrite(program);
			var bytes = AllocationMeter.sample().bytes - before.bytes;
			if (bytes > 5 * 1024 * 1024)
				throw 'Scalar preflights allocated $bytes bytes; expected less than 5 MiB';
			if (compiler.ir.codec.CanonicalIrCodec.encode(program).compare(expected) != 0)
				throw "Unrelated scalar IR changed";
			for (i in 0...original.length)
				if (program.functions[i] != original[i])
					throw "Unrelated function identity changed";
			compiler.ir.verify.IrVerifier.verify(program);
		}
		Sys.println("PASS: scalar analyses skip unrelated CFGs without changing their IR or identity");
	}
}
