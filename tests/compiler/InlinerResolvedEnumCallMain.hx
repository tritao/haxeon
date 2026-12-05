import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.passes.inlining.IrInliner;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.ir.verify.IrVerifier;

/** A resolved enum boundary stays a call to its provider when an adapter is inlined. */
class InlinerResolvedEnumCallMain {
	static function main():Void {
		for (profile in [compiler.ir.pipeline.TargetProfile.hashLink, compiler.ir.pipeline.TargetProfile.wasm])
			for (box in [true, false]) {
				var program = new IrProgram("main");
				program.enums = [{name: "Choice", cases: [{name: "A", params: []}, {name: "B", params: []}]}];
				var tag:IrType = EnumTag("Choice"),
					inputType:IrType = box ? tag : Dyn,
					resultType:IrType = box ? Dyn : tag;
				program.natives = [
					{
						name: "provider_body",
						library: "test",
						symbol: "provider_body",
						arguments: [inputType],
						result: resultType
					}
				];
				var provider = new IrBuilder(),
					providerInput = provider.argument("value", inputType);
				var result = provider.call("provider_body", [providerInput], resultType);
				for (_ in 0...200)
					result = provider.call("provider_body", [providerInput], resultType);
				provider.returnValue(result);
				var adapter = new IrBuilder(),
					input = adapter.argument("value", inputType);
				adapter.returnValue(adapter.call("resolved_provider", [input], resultType));
				var caller = new IrBuilder(),
					callerInput = caller.argument("value", inputType);
				caller.returnValue(caller.call("adapter", [callerInput], resultType));
				program.functions = [
					caller.finish("main", resultType, Ordinary),
					adapter.finish("adapter", resultType, GeneratedHelper, null, true),
					provider.finish("resolved_provider", resultType, EnumTagAdapter(tag, box))
				];
				IrVerifier.verify(program);
				var cache = new IrInlineCache();
				IrInliner.run(program, cache, profile);
				IrVerifier.verify(program);
				IrInliner.run(program, cache, profile);
				IrVerifier.verify(program);
				var caller = program.functions[0],
					body = caller.body,
					adapterCalls = IrRows.count(caller, IrOpcode.Call,
						(body, row) -> body.symbol(row).name == "adapter"),
					providers = [for (row in IrRows.of(caller, IrOpcode.Call)) if (body.symbol(row).name
						== "resolved_provider") row],
					providerCalls = providers.length;
				for (row in providers)
					if (body.operandCount(row) != 1
						|| body.operand(row, 0) != callerInput.id
						|| !IrVerifier.sameType(body.valueType(body.operand(row, 0)), inputType))
						throw "Inlining changed the resolved enum provider operand";
				if (adapterCalls != 0 || providerCalls != 1)
					throw 'Expected the inlined adapter to preserve one provider call, got $adapterCalls adapters and $providerCalls providers';
			}
		Sys.println("PASS: inlining preserves resolved enum provider calls");
	}
}
