import runtime.ValueText;

enum NullaryStringCase {
	First;
	Second;
}

function main():Int {
	var value:Dynamic = NullaryStringCase.Second;
	return ValueText.of(value) == "Second" ? 42 : 1;
}
