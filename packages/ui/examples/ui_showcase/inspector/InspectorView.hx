package inspector;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
 * The inspector drawer as a component of its own: its title, tabs and scroll frame. What it shows of the tree snapshot the
 * explorer samples (ExplorerState.live) is in `InspectorContent` and `InspectorAudit`, so a new sample, as on every hover,
 * builds those again and not the drawer.
 */
struct InspectorView implements Component implements Equatable {
	public static final Kind = new StyleType("inspector");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return InspectorPanel.build(explorer.value).build(context);
}

/** The inspected node's details in the drawer's current tab: built again for each new sample of the tree. */
struct InspectorContent implements Component implements Equatable {
	public static final Kind = new StyleType("inspector-content");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return InspectorPanel.content(explorer.value).build(context);
}

/** The drawer's accessibility audit line: built again when the sampled issues change. */
struct InspectorAudit implements Component implements Equatable {
	public static final Kind = new StyleType("inspector-audit");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return InspectorPanel.auditSummary(explorer.value).build(context);
}
