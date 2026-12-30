package compiler.backend.hl;

import compiler.core.DynamicJson;
import compiler.core.ErrorStream;
import compiler.ir.inspect.IrOpportunityCensus;
import runtime.ValueText;

/** The HashLink part of the `IrOpportunityCensus`: what lowering emitted. */
class HlOpportunityCensus {
	/**
	 * Report the actual lowered HashLink operations, after register allocation, and the sizes of the module's parts: of `sections`
	 * when the build writes module sections, else of `code` as HlWriter writes it.
	 */
	public static function report(code:HlCode, indices:Map<String, Int>, ?sections:std.bytes.SegmentedBytes,
			enabled = false):Void {
		if (!enabled)
			return;
		if (sections == null)
			HlWriter.reportSize(code);
		else
			reportSectionSizes(sections.toBytes());
		var names:Map<Int, String> = [];
		for (name => index in indices)
			names.set(index, name);
		// A sectioned build's functions keep the indices of the builds that lowered them: their indices here are the layout's.
		var relocations = code.relocations,
			order = [for (position in 0...code.functions.length) position],
			indexOf = (position:Int) -> {
				var rel = relocations;
				rel == null ? code.functions[position].functionIndex : rel.functionIndices[position];
			};
		order.sort((a, b) -> indexOf(a) - indexOf(b));
		for (position in order) {
			var fn = code.functions[position], index = indexOf(position), histogram:Map<String, Int> = [];
			for (op in fn.opcodes)
				IrOpportunityCensus.addOpcode(histogram, IrOpportunityCensus.constructorName(ValueText.of(op)));
			var name = names.get(index);
			ErrorStream.write("EMITTED_CENSUS {\"target\":\"hl\",\"name\":"
				+ DynamicJson.stringify(name == null ? "#" + index : name)
				+ ",\"index\":"
				+ index
				+ ",\"instructions\":"
				+ fn.opcodes.length
				+ ",\"registers\":"
				+ fn.registers.length
				+ ",\"bytes\":"
				+ HlWriter.encodeFunction(fn).length
				+ ",\"histogram\":"
				+ IrOpportunityCensus.encodeHistogram(IrOpportunityCensus.sortedHistogram(histogram))
				+ "}\n");
		}
	}

	/** The parts of a module of sections, summed over its sections (`HlStaticLink.linkWithParts`); the header counts the magic. */
	static function reportSectionSizes(bytes:std.bytes.Bytes):Void {
		var parts = HlStaticLink.linkWithParts(bytes).parts;
		var fields = [
			for (index in 0...parts.length)
				DynamicJson.stringify(parts[index].name) + ":" + (parts[index].bytes + (index == 0 ? 4 : 0))
		];
		ErrorStream.write('SIZE_CENSUS {"target":"hl",' + fields.join(",")
			+ ',"sections":[],"topTypes":[],"topStrings":[],"topStringUses":[],"topFunctionDebug":[]}\n');
	}
}
