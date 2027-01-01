package compiler.backend.wasm;

import compiler.core.ErrorStream;
import compiler.core.JsonText;
import compiler.ir.inspect.IrOpportunityCensus;
import runtime.ValueText;

/** The Wasm part of the `IrOpportunityCensus`: what the module builders emitted. */
class WasmOpportunityCensus {
	/** Report the final Wasm instruction model in the order `plan` writes it; linked pre-encoded functions are explicitly marked opaque. */
	public static function report(module:WasmModule, target:String, enabled = false, ?plan:WasmIndexPlan):Void {
		if (!enabled)
			return;
		var data = JsonText.writer().beginObject();
		data.name("target").string(target).name("segments").beginArray();
		for (segment in module.data) {
			data.beginObject().name("category").string(segment.censusCategory ?? "unclassified data");
			data.name("bytes").int(WasmEncoder.encodedDataSegmentLength(segment)).endObject();
		}
		ErrorStream.write("SIZE_DATA_CENSUS " + data.endArray().endObject().toString() + "\n");
		var functions = plan == null ? module.functions : [for (position in plan.functions) module.functions[position]];
		for (fn in functions) {
			var histogram:Map<String, Int> = [];
			for (op in fn.body)
				IrOpportunityCensus.addOpcode(histogram, IrOpportunityCensus.constructorName(ValueText.of(op)));
			var out = JsonText.writer().beginObject();
			out.name("target").string(target).name("name").string(fn.name).name("instructions").int(fn.body.length);
			out.name("locals").int(fn.locals.length);
			out.name("opaqueBytes").int(fn.encodedBody == null ? 0 : fn.encodedBody.length);
			out.name("bytes").int(WasmEncoder.encodeFunctionBody(fn, null, plan).length).name("histogram");
			IrOpportunityCensus.writeHistogram(out, IrOpportunityCensus.sortedHistogram(histogram));
			ErrorStream.write("EMITTED_CENSUS " + out.endObject().toString() + "\n");
		}
	}
}
