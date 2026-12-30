package compiler.backend.wasm;

import compiler.core.DynamicJson;
import compiler.core.ErrorStream;
import compiler.ir.inspect.IrOpportunityCensus;
import runtime.ValueText;

/** The Wasm part of the `IrOpportunityCensus`: what the module builders emitted. */
class WasmOpportunityCensus {
	/** Report the final Wasm instruction model in the order `plan` writes it; linked pre-encoded functions are explicitly marked opaque. */
	public static function report(module:WasmModule, target:String, enabled = false, ?plan:WasmIndexPlan):Void {
		if (!enabled)
			return;
		var segments = [
			for (segment in module.data)
				'{"category":'
				+ DynamicJson.stringify(segment.censusCategory == null ? "unclassified data" : segment.censusCategory)
				+ ',"bytes":'
				+ WasmEncoder.encodedDataSegmentLength(segment)
				+ '}'
		];
		ErrorStream.write('SIZE_DATA_CENSUS {"target":' + DynamicJson.stringify(target) + ',"segments":['
			+ segments.join(",") + ']}\n');
		var functions = plan == null ? module.functions : [for (position in plan.functions) module.functions[position]];
		for (fn in functions) {
			var histogram:Map<String, Int> = [];
			for (op in fn.body)
				IrOpportunityCensus.addOpcode(histogram, IrOpportunityCensus.constructorName(ValueText.of(op)));
			ErrorStream.write("EMITTED_CENSUS {\"target\":"
				+ DynamicJson.stringify(target)
				+ ",\"name\":"
				+ DynamicJson.stringify(fn.name)
				+ ",\"instructions\":"
				+ fn.body.length
				+ ",\"locals\":"
				+ fn.locals.length
				+ ",\"opaqueBytes\":"
				+ (fn.encodedBody == null ? 0 : fn.encodedBody.length)
				+ ",\"bytes\":"
				+ WasmEncoder.encodeFunctionBody(fn, null, plan).length
				+ ",\"histogram\":"
				+ IrOpportunityCensus.encodeHistogram(IrOpportunityCensus.sortedHistogram(histogram))
				+ "}\n");
		}
	}
}
