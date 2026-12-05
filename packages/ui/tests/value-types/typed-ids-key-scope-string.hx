// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.KeyScope.child"
import haxeon.ui.core.Key;

function main():Int {
	KeyScope.root().child("raw-string");
	return 42;
}
