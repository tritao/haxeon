// Rejected with: E1009: Type mismatch for argument 1 to "haxeon.ui.core.StateStore.scopeOwner"
import haxeon.ui.core.StateStore;
import haxeon.ui.core.WidgetId;

function main():Int {
	var store = new StateStore();
	store.scopeOwner(new WidgetId(1));
	return 42;
}
