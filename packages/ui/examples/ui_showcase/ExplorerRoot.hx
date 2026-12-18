import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
 * The explorer's whole UI as one component: a frame submits it, and its body (UiExplorer.buildRoot) runs again only when
 * state it read changed, so a frame whose input changed nothing builds nothing. Everything the body shows must therefore
 * come from observed state (ExplorerState) or from the build context; the explorer soak's retention check finds what does
 * not.
 */
struct ExplorerRoot implements Component implements Equatable {
	public static final Kind = new StyleType("explorer");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		var explorer = this.explorer.value;
		return context.build(@:privateAccess explorer.buildRoot(),
			inspector.InspectionOverlay.pickingModifier(explorer));
	}
}
