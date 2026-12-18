// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.Slot.child"
import haxeon.ui.core.Key;

function main():Int {
	Slot.root().child("raw-string");
	return 42;
}
