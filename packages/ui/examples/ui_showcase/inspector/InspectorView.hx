package inspector;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ValueView;
import haxeon.ui.core.ViewRoot;

/**
 * The inspector drawer as a component of its own: it shows the tree snapshot the explorer samples (ExplorerState.live),
 * so a new sample builds it again and not the explorer's root, which holds it.
 */
struct InspectorView implements ValueView {
	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function scopeKey():Null<String>
		return "inspector";

	public function body(context:BuildContext):ViewRoot
		return InspectorPanel.build(explorer.value).build(context);
}
