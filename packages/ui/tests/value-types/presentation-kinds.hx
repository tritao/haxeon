import haxeon.ui.docking.DockNode;
import haxeon.ui.icons.IconName;
import haxeon.ui.theme.TextRole;
import runtime.DynamicAccess;

struct PresentationChoices implements Hashable {
	public var role:TextRole;
	public var icon:IconName;
	public var header:DockPanelHeaderMode;
	public var marker:Int;
	public function new() {
		role = TextRole.Body;
		icon = IconName.Search;
		header = DockPanelHeaderMode.Dock;
		marker = 42;
	}
}

class OptionalIcon {
	public var icon:Null<IconName>;
	public function new() icon = null;
	public function current():Null<IconName> return icon;
}

function main():Int {
	if (sizeof<PresentationChoices>() != 16 || alignof<PresentationChoices>() != 4
		|| offsetof<PresentationChoices>("marker") != 12) {
		return 1;
	}
	var initial = new PresentationChoices(), values = [initial], copy = values[0];
	if (initial != copy || std.Hashing.hash(initial) != std.Hashing.hash(copy)) return 2;
	values[0].role = TextRole.Button;
	values[0].icon = IconName.CollapseAll;
	values[0].header = DockPanelHeaderMode.Content;
	if (copy.role != TextRole.Body || copy.icon != IconName.Search
		|| copy.header != DockPanelHeaderMode.Dock || values[0] == copy) {
		return 3;
	}
	if (values[0].icon != IconName.CollapseAll
		|| values[0].header != DockPanelHeaderMode.Content) {
		return 4;
	}
	var optional = new OptionalIcon();
	if (optional.current() != null) return 5;
	optional.icon = IconName.NewFile;
	if (optional.current() != IconName.NewFile) return 6;
	var root:Dynamic = optional;
	DynamicAccess.setField(root, "icon", IconName.Close);
	var actual:IconName = cast DynamicAccess.field(root, "icon");
	if (actual != IconName.Close || optional.current() != IconName.Close) return 7;
	DynamicAccess.setField(root, "icon", null);
	if (optional.current() != null) return 8;
	var rejected = false;
	try DynamicAccess.setField(root, "icon", TextRole.Body) catch (_:Exception) rejected = true;
	if (!rejected || optional.current() != null) return 9;
	return 42;
}
