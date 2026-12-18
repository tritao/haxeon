// Rejected with: E1009: Type mismatch for argument 3 to "haxeon.ui.core.RenderNode.on"
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;

function main():Int {
	var node = new RenderNode(new NodeId(1));
	node.on(UiEventKind.Click, _ -> {}, "capture");
	return 42;
}
