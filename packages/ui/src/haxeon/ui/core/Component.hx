package haxeon.ui.core;

/** A component without state of its own: its body is a function of its inputs and of what it reads (`ScopedView`). */
interface Component extends ScopedView {
	/** Describes the component as a render node; it runs inside the component's scope. */
	function body(context:BuildContext):ViewRoot;
}
