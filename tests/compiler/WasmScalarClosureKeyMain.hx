import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;

/** Scalar closure signatures use the same key when planned by either compiler runtime. */
class WasmScalarClosureKeyMain {
	static function plan(exposed:Bool, nullable:Bool = false):WasmScalarAbi {
		var compiler = new Compiler("stdlib");
		compiler.configure("scalar-key", "scalar-key", BackendTargets.defines("wasm32"));
		compiler.options = new compiler.CompileOptions({inlining: false});
		var boundary = exposed ? '@:expose function boundary(f:R->Int->Int):Int return 42;' : '';
		compiler.update("Main.hx", 'struct R { public var x:Int; public function new(x:Int) this.x=x; } '
			+ 'function apply(f:R->Int->Int):Int return f(new R(40),2); '
			+ boundary + 'function main():Int return apply((r,n)->r.x+n);');
		var program = compiler.compile("Main").ir;
		if (nullable) {
			var found = false;
			program.functions = [for (fn in program.functions) {
				if (fn.name.contains("boundary")) {
					found = true;
					// Retyped in place, the argument's debug binding still names it.
					var body = IrBodyEdit.acquireBody(fn.encodedBody(), null, false, true), argument = fn.arguments[0];
					body.setValueType(IrValueId.of(argument.id), IrTypeIds.id(Nullable(argument.type)));
					IrFunction.ofOwnedBody(body);
				} else fn;
			}];
			if (!found) throw "Missing exposed boundary";
			IrVerifier.verify(program);
		}
		return new WasmScalarAbi(program, [], false);
	}

	static function main():Void {
		var keyId = compiler.core.Symbol.SymbolTable.intern(IrTypeIdentity.text(Function([
			Obj(SymbolTable.intern("R")),
			I32
		], I32)));
		if (!plan(false).scalarClosures.exists(keyId)) throw "Internal value closure should use scalar ABI";
		if (plan(true).scalarClosures.exists(keyId)) throw "Exposed value closure must keep its boundary ABI";
		if (plan(true, true).scalarClosures.exists(keyId)) throw "Nullable exposed closure must keep its boundary ABI";
		println("PASS: scalar closure keys agree across boundary planning");
	}
}
