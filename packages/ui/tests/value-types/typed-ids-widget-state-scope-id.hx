// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.StateStore.contains"
import haxeon.ui.core.StateStore;

function main():Int {
	var store = new StateStore();
	store.contains(store.beginScope());
	return 42;
}
