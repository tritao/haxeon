package haxeon.ui.sidebar;

import haxeon.ui.core.View;
import std.regex.Regex;

/** View-independent sidebar registration and validated persistent presentation. */
class SidebarModel {
	/** The registered destinations, in display order. */
	public final modes:Array<SidebarMode> = [];

	/** The selected destination's ID. */
	public private(set) var activeId:String = "";

	/** Whether the sidebar is shown. */
	public private(set) var visible:Bool = true;

	/** Called after every change, so the host rebuilds and saves. */
	public var onChange:() -> Void = () -> {};

	/** Counts the changes, so a description of the sidebar made before one differs from one made after. */
	public private(set) var revision:Int = 0;
	var savedActive:String = "";
	var sequence:Int = 0;
	static final widthPattern = Regex.compile("^[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?$").unwrap();

	/** The sidebar's width, shared by every destination. */
	public private(set) var width:Float = 240;
	var savedVisible:Map<String, Bool> = [];
	/** The user's destination order, including saved ids that are not registered yet. Empty keeps the default order. */
	var savedOrder:Array<String> = [];
	var defaultOrder:(SidebarMode, SidebarMode) -> Int = registrationOrder;
	/** True once the user has moved a destination; the saved order then overrides the default one. */
	public var customOrder:Bool {
		get return savedOrder.length > 0;
	}

	/** An empty sidebar. */
	public function new() {}

	/** Adds the destination `id`, built by `provider`. Throws when `id` is invalid or taken, or the label is empty. */
	public function register(id:String, escaping provider:() -> View, options:SidebarModeOptions):Void {
		if (!validId(id) || provider == null || options == null || options.label.isEmpty()
			|| find(id) != null) {
			throw Exception("Invalid or duplicate sidebar mode");
		}
		var mode = SidebarMode(id, provider, options, sequence++);
		if (savedVisible.exists(id)) mode.visible = savedVisible.get(id);
		modes.push(mode);
		arrange();
		if (mode.visible && (activeId == "" || savedActive == id)) activeId = id;
		changed();
	}

	/** Removes the destination `id`, remembering whether it was listed. Returns whether it was registered. */
	public function unregister(id:String):Bool {
		var mode = find(id);
		if (mode == null) return false;
		savedVisible.set(id, mode.visible);
		modes.remove(mode);
		var active = selected();
		activeId = active == null ? "" : active.id;
		savedActive = activeId;
		changed();
		return true;
	}

	/** The destination `id`, or null. */
	public function find(id:String):Null<SidebarMode> {
		for (mode in modes) {
			if (mode.id == id) return mode;
		}
		return null;
	}

	/** The destination shown: the selected one if listed, or the first listed; null when none is. */
	public function selected():Null<SidebarMode> {
		var active = find(activeId);
		if (active != null && active.visible) return active;
		for (mode in modes) {
			if (mode.visible) return mode;
		}
		return null;
	}

	/** Shows the destination `id`, and the sidebar. Returns false when it is not registered or not listed. */
	public function select(id:String):Bool {
		var mode = find(id);
		if (mode == null || !mode.visible) return false;
		activeId = id;
		savedActive = id;
		visible = true;
		changed();
		return true;
	}

	/** Shows or hides the sidebar. */
	public function setVisible(value:Bool):Void {
		if (visible == value) return;
		visible = value;
		changed();
	}
	/** Container width is shared by every destination. Resolution records it without a rebuild. */
	public function rememberWidth(width:Float):Void {
		if (validWidth(width)) this.width = width;
	}

	/** Lists or hides the destination `id`. Returns whether it changed. */
	public function setModeVisible(id:String, value:Bool):Bool {
		var mode = find(id);
		if (mode == null || mode.visible == value) return false;
		mode.visible = value;
		savedVisible.set(id, value);
		var selected = selected();
		activeId = selected == null ? "" : selected.id;
		savedActive = activeId;
		changed();
		return true;
	}
	/** Move a destination before another one, or to the end when `before` is null. Returns false when nothing moved. */
	public function moveMode(id:String, before:Null<String>):Bool {
		var mode = find(id);
		if (mode == null || before == id) return false;
		var target = before == null ? null : find(before);
		if (before != null && target == null) return false;
		var from = modes.indexOf(mode);
		modes.remove(mode);
		var index = target == null ? modes.length : modes.indexOf(target);
		modes.insert(index, mode);
		if (index == from) return false;
		var order = [for (each in modes) each.id];
		var present:Map<String, Bool> = Map();
		for (each in modes) present.set(each.id, true);
		for (saved in savedOrder) {
			if (!present.exists(saved)) order.push(saved);
		}
		savedOrder = order;
		changed();
		return true;
	}
	/** Replace the default order, such as a layout preset's; a user's saved order still wins. Does not notify. */
	public function setDefaultOrder(escaping compare:Null<(SidebarMode, SidebarMode) -> Int>):Void {
		defaultOrder = compare ?? registrationOrder;
		arrange();
	}
	/** Forget the user's order and return to the default one. */
	public function resetOrder():Bool {
		if (savedOrder.length == 0) return false;
		savedOrder = [];
		arrange();
		changed();
		return true;
	}
	function changed():Void {
		revision++;
		onChange();
	}

	static function registrationOrder(a:SidebarMode, b:SidebarMode):Int
		return a.order == b.order ? a.sequence - b.sequence : a.order - b.order;
	/** Default order first; then the slots held by destinations with a saved place take them in saved order.
		Destinations without one, such as newly added ones, keep their default slots. */
	function arrange():Void {
		modes.sort(defaultOrder);
		if (savedOrder.length == 0) return;
		var rank:Map<String, Int> = Map();
		for (i in 0...savedOrder.length) {
			if (!rank.exists(savedOrder[i])) rank.set(savedOrder[i], i);
		}
		var slots:Array<Int> = [], placed:Array<SidebarMode> = [];
		for (i in 0...modes.length) {
			if (rank.exists(modes[i].id)) {
				slots.push(i);
				placed.push(modes[i]);
			}
		}
		placed.sort((a, b) -> (rank.get(a.id) ?? 0) - (rank.get(b.id) ?? 0));
		for (i in 0...slots.length) modes[slots[i]] = placed[i];
	}

	/**
	 * The whole presentation, as text for `restore`: the selection, visibility, width, listed destinations and order.
	 */
	public function encode():String {
		return "3|" + (savedActive == "" ? activeId : savedActive) + "|" + (visible ? "1" : "0") + "|" + width + "|"
			+ encodeShown() + "|" + savedOrder.join(",");
	}
	/** True when the user hid a destination or moved one, including destinations not registered now. */
	public var customDestinations:Bool {
		get {
			if (savedOrder.length > 0) return true;
			var present:Map<String, Bool> = Map();
			for (mode in modes) {
				if (!mode.visible) return true;
				present.set(mode.id, true);
			}
			for (id => shown in savedVisible) {
				if (!present.exists(id) && !shown) return true;
			}
			return false;
		}
	}
	/** The user's own destination choices alone, which destinations show and their order, without the selection, width
		or sidebar visibility; an application can keep them once for every window. */
	public function encodeDestinations():String return "1|" + encodeShown() + "|" + savedOrder.join(",");
	/** Apply choices from encodeDestinations, keeping the selection where it is still shown. Parses atomically. */
	public function restoreDestinations(value:String):Bool {
		if (value.byteLength() > 65536) return false;
		var parts = value.split("|");
		if (parts.length != 3 || parts[0] != "1") return false;
		var shown = parseShown(parts[1], false), order = parseOrder(parts[2]);
		if (shown == null || order == null) return false;
		savedVisible = shown;
		savedOrder = order;
		for (mode in modes) {
			if (shown.exists(mode.id)) mode.visible = shown.get(mode.id);
		}
		arrange();
		var active = selected();
		activeId = active == null ? "" : active.id;
		changed();
		return true;
	}
	function encodeShown():String {
		var shown:Map<String, Bool> = [];
		for (id in savedVisible.keys()) shown.set(id, savedVisible.get(id));
		for (mode in modes) shown.set(mode.id, mode.visible);
		var values = [for (id in shown.keys()) id + "," + (shown.get(id) ? "1" : "0")];
		std.Comparison.sort(values);
		return values.join(";");
	}
	/** `id,flag` rows separated by `;`, or null when malformed. */
	static function parseShown(rows:String, legacy:Bool):Null<Map<String, Bool>> {
		var shown:Map<String, Bool> = [];
		if (rows != "") {
			for (row in rows.split(";")) {
				var fields = row.split(",");
				if (fields.length != (legacy ? 3 : 2) || !validId(fields[0]) || shown.exists(fields[0])) return null;
				var flag = fields[legacy ? 2 : 1];
				if (flag != "0" && flag != "1") return null;
				shown.set(fields[0], flag == "1");
			}
		}
		return shown;
	}
	/** Comma-separated distinct ids, or null when malformed. */
	static function parseOrder(value:String):Null<Array<String>> {
		var order:Array<String> = [], seen:Map<String, Bool> = [];
		if (value != "") {
			for (id in value.split(",")) {
				if (!validId(id) || seen.exists(id)) return null;
				seen.set(id, true);
				order.push(id);
			}
		}
		return order;
	}
	/** Parse atomically. Legacy layouts migrate using the saved active destination's width; layouts before
		version 3 carry no order and restore the default one. */
	public function restore(value:String):Bool {
		if (value.byteLength() > 65536) return false;
		var parts = value.split("|");
		var legacy = parts[0] == "1";
		var expected = legacy ? 4 : parts[0] == "2" ? 5 : parts[0] == "3" ? 6 : -1;
		if (parts.length != expected || (parts[1] != "" && !validId(parts[1]))
			|| (parts[2] != "0" && parts[2] != "1")) {
			return false;
		}
		var nextWidth = width;
		if (!legacy) {
			if (!widthPattern.matchesWhole(parts[3])) return false;
			nextWidth = switch Float.parse(parts[3]) {
				case Ok(parsed): parsed;
				case Err(_): return false;
			}
			if (!validWidth(nextWidth)) return false;
		}
		var rows = parts[legacy ? 3 : 4];
		var shown = parseShown(rows, legacy);
		if (shown == null) return false;
		if (legacy && rows != "") {
			for (row in rows.split(";")) {
				var fields = row.split(",");
				if (!widthPattern.matchesWhole(fields[1])) return false;
				var oldWidth = switch Float.parse(fields[1]) {
					case Ok(parsed): parsed;
					case Err(_): return false;
				}
				if (!validWidth(oldWidth)) return false;
				if (fields[0] == parts[1]) nextWidth = oldWidth;
			}
		}
		var order = parts.length == 6 ? parseOrder(parts[5]) : [];
		if (order == null) return false;
		savedActive = parts[1];
		savedVisible = shown;
		width = nextWidth;
		savedOrder = order;
		visible = parts[2] == "1";
		for (mode in modes) {
			if (shown.exists(mode.id)) mode.visible = shown.get(mode.id);
		}
		arrange();
		activeId = savedActive;
		var active = selected();
		activeId = active == null ? "" : active.id;
		changed();
		return true;
	}
	static function validWidth(width:Float):Bool return (width == width && width - width == 0.0) && width >= 80.0
		&& width <= 4096.0;
	static function validId(id:String):Bool {
		if (id.isEmpty() || id.byteLength() > 128) return false;
		for (c in id.codePoints()) {
			if (!((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 45 || c == 95))
				return false;
		}
		return true;
	}
}

/** A stable mode with a provider evaluated only while its page is mounted. */
class SidebarMode {
	/** Identifies the destination. */
	public final id:String;

	/** Builds its content, only while it is shown. */
	public final provider:() -> View;

	/** Its name in the strip. */
	public final label:String;

	/** Its place in the default order: lower first. */
	public final order:Int;

	/** Whether it is listed; change it with `SidebarModel.setModeVisible`. */
	public var visible:Bool;
	internal function new(id:String, escaping provider:() -> View, options:SidebarModeOptions,
			internal final sequence:Int) {
		this.id = id;
		this.provider = provider;
		label = options.label;
		order = options.order;
		visible = options.visible;
	}
}

/** Registration metadata; sizing belongs to the sidebar container. */
class SidebarModeOptions {
	/** The destination's name in the strip: required. */
	public final label:String;

	/** Its place in the default order: lower first. */
	public final order:Int;

	/** Whether it starts listed. */
	public final visible:Bool;

	/** Options for a destination named `label`. */
	public function new(label:String, order:Int = 0, visible:Bool = true) {
		this.label = label;
		this.order = order;
		this.visible = visible;
	}
}
