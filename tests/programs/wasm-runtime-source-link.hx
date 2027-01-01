import runtime.FloatBits;
import runtime.FloatTextTableData;
import runtime.RuntimeData;

function main():Int {
	var padded = "A".padEnd(5, "bc");
	var exponent = FloatBits.toInt64(1.0) >>> 52;
	var tableAddress = FloatTextTableData.address();
	var tableShape = FloatTextTableData.MAX_EXPONENT - FloatTextTableData.MIN_EXPONENT + 1 == 696
		&& FloatTextTableData.ENTRY_BYTES == 24
		&& FloatTextTableData.STEP == 27;
	// 10^-351's 192-bit coarse mantissa: lowest 32-bit word (w0 low), then highest 32-bit word (w2 high).
	var firstLowWord = RuntimeData.loadI32(tableAddress);
	var firstHighWord = RuntimeData.loadI32(tableAddress + 20);
	return padded == "Abcbc"
		&& exponent == 1023
		&& tableShape
		&& firstLowWord == 0x5141430c
		&& firstHighWord == 0x8049a4ac ? 42 : 0;
}
