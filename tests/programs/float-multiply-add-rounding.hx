// A multiply and an add each round by themselves. A C compiler allowed to contract them into one fused operation gives
// 2^-54 instead of 0 for 0.1 * 10.0 - 1.0 on a target with FMA. Each product here has one use, as a compiler fuses those.
import runtime.NumberText;

function main():Int {
	// Parsed from text, so that neither the compiler nor the C compiler folds the operations.
	var a = NumberText.parseFloat("0.1"), b = NumberText.parseFloat("10"), c = NumberText.parseFloat("-1");
	return a * b + c == 0.0 ? 42 : 1;
}
