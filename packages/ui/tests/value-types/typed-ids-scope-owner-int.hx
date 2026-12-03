// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.StateStore.touchScope"
import haxeon.ui.core.StateStore;

function main():Int {
	new StateStore().touchScope(1);
	return 42;
}
