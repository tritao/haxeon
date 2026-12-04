import runtime.FloatBits;
import runtime.FloatTextTableData;
import runtime.RuntimeData;

function main():Int {
	var padded = StringTools.rpad("A", "bc", 5);
	var exponent = FloatBits.toInt64(1.0) >>> 52;
	var tableAddress = FloatTextTableData.address();
	var tableShape = FloatTextTableData.MAX_EXPONENT - FloatTextTableData.MIN_EXPONENT + 1 == 696;
	// 10^-348's mantissa: the low word of its lo, then the high word of its hi.
	var firstLowWord = RuntimeData.loadI32(tableAddress);
	var firstHighWord = RuntimeData.loadI32(tableAddress + 12);
	return padded == "Abcbc"
		&& exponent == 1023
		&& tableShape
		&& firstLowWord == 0x329f1bac
		&& firstHighWord == 0xfa8fd5a0 ? 42 : 0;
}
