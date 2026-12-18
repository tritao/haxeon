// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.StateStore.scopeOwner"
import haxeon.ui.core.NodeId;
import haxeon.ui.core.StateStore;

function main():Int {
	var store = new StateStore();
	store.scopeOwner(new NodeId(1));
	return 42;
}
