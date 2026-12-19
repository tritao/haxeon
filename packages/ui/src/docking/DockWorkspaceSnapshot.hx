package haxeon.ui.docking;

import haxeon.ui.docking.DockNode;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Versioned value snapshot suitable for project or user layout persistence. */
class DockWorkspaceSnapshot {
	/** The format version this build writes and reads. */
	public static inline var CurrentVersion:Int = 1;

	/** The format version. */
	public final version:Int;

	/** The saved layout. */
	public final root:DockNode;

	/** The focused panel, or null. */
	public final activePanelId:Null<String>;

	/**
	 * A snapshot of a copy of `root`, without `excludedPanels`. Throws for a null root or a version that is not
	 * positive.
	 */
	public function new(root:DockNode, activePanelId:Null<String>,
			version:Int = CurrentVersion, ?excludedPanels:Array<String>) {
		if (root == null || version <= 0)
			throw new Exception("Dock workspace snapshots require a root and positive version");
		this.version = version;
		// Filter transient panels as part of the defensive copy when requested.
		this.root = excludedPanels == null ? root.clone() : root.copyExcluding(excludedPanels);
		this.activePanelId = activePanelId;
	}
}

/** Stable JSON representation for versioned dock workspace snapshots. */
class DockWorkspaceSnapshotCodec {
	/** The snapshot as JSON. Throws when its layout is invalid. */
	public static function encode(snapshot:DockWorkspaceSnapshot):String {
		if (snapshot == null)
			throw new Exception("Cannot encode a null dock workspace snapshot");
		var error = snapshot.root.validate(null);
		if (error != null)
			throw new Exception(error);
		return Json.print(object([
			new JsonField("version", Integer(snapshot.version)),
			new JsonField("activePanelId", optionalText(snapshot.activePanelId)),
			new JsonField("root", encodeNode(snapshot.root))
		]));
	}

	/** Returns null for malformed, unsupported, or structurally invalid data. */
	public static function decode(source:Null<String>):Null<DockWorkspaceSnapshot> {
		if (source == null || source.trim().isEmpty())
			return null;
		var raw = switch Json.parse(source) {
			case Ok(value): value;
			case Err(_): return null;
		}
		var version = raw.field("version");
		if (version == null || version.asNumber() != DockWorkspaceSnapshot.CurrentVersion)
			return null;
		var rootValue = raw.field("root"), root = rootValue == null ? null : decodeNode(rootValue);
		if (root == null || root.validate(null) != null)
			return null;
		var activePanelId:Null<String> = switch raw.field("activePanelId") {
			case null | Null: null;
			case Text(id): id;
			case _: return null;
		}
		return new DockWorkspaceSnapshot(root, activePanelId, DockWorkspaceSnapshot.CurrentVersion);
	}

	static function encodeNode(node:DockNode):JsonValue {
		return switch (node) {
			case DockNode.Empty: object([kind("empty")]);
			case DockNode.Panel(panelId): object([kind("panel"), new JsonField("id", Text(panelId))]);
			case DockNode.Tabs(panelIds, activePanelId):
				object([
					kind("tabs"),
					new JsonField("panels", List(panelIds == null ? [] : [for (id in panelIds) Text(id)])),
					new JsonField("active", optionalText(activePanelId))
				]);
			case DockNode.Split(axis, ratio, first, second):
				object([
					kind("split"),
					new JsonField("axis", Text(axisName(axis))),
					new JsonField("ratio", Number(ratio)),
					new JsonField("first", encodeNode(first)),
					new JsonField("second", encodeNode(second))
				]);
		};
	}

	static function decodeNode(raw:JsonValue):Null<DockNode> {
		return switch text(raw, "kind") {
			case "empty": DockNode.Empty;
			case "panel":
				var panelId = text(raw, "id");
				panelId == null ? null : DockNode.Panel(panelId);
			case "tabs":
				var rawPanels = raw.field("panels"), activePanelId = text(raw, "active");
				var panels = rawPanels == null ? null : rawPanels.asList();
				if (panels == null || activePanelId == null)
					return null;
				var panelIds:Array<String> = [];
				for (rawPanel in panels) {
					var panelId = rawPanel.asText();
					if (panelId == null)
						return null;
					panelIds.push(panelId);
				}
				DockNode.Tabs(panelIds, activePanelId);
			case "split":
				var axis = parseAxis(text(raw, "axis")),
					ratioValue = raw.field("ratio"),
					ratio = ratioValue == null ? null : ratioValue.asNumber(),
					firstValue = raw.field("first"),
					secondValue = raw.field("second");
				var first = firstValue == null ? null : decodeNode(firstValue),
					second = secondValue == null ? null : decodeNode(secondValue);
				axis == null || ratio == null || first == null || second == null ? null : DockNode.Split(axis, ratio,
					first, second);
			default: null;
		};
	}

	static function object(fields:Array<JsonField>):JsonValue
		return Object(JsonObject.of(fields));

	static function kind(name:String):JsonField
		return new JsonField("kind", Text(name));

	static function optionalText(value:Null<String>):JsonValue
		return value == null ? Null : Text(value);

	/** The text of the field `name`, or null when it is absent or not text. */
	static function text(raw:JsonValue, name:String):Null<String> {
		var value = raw.field(name);
		return value == null ? null : value.asText();
	}

	static function axisName(axis:DockSplitAxis):String
		return axis == DockSplitAxis.Horizontal ? "horizontal" : "vertical";

	static function parseAxis(value:Null<String>):Null<DockSplitAxis>
		return value == "horizontal" ? DockSplitAxis.Horizontal : value == "vertical" ? DockSplitAxis.Vertical : null;
}

/** Application-owned storage boundary for persisted workspace snapshots. */
interface DockWorkspacePersistence {
	/** The value saved under `key`, or null. */
	function load(key:String):Null<String>;

	/** Saves `value` under `key`. */
	function save(key:String, value:String):Void;
}

/** Adapts a workspace model to an application-owned persistence service. */
class DockWorkspaceStorage {
	/** Saves `model`'s layout under `key`. */
	public static function save(model:DockWorkspaceModel, storage:DockWorkspacePersistence,
			key:String):Void {
		validate(model, storage, key);
		storage.save(key, model.snapshotJson());
	}

	/** Restores `model`'s layout from `key`. Returns false when nothing valid is saved. */
	public static function restore(model:DockWorkspaceModel, storage:DockWorkspacePersistence,
			key:String):Bool {
		validate(model, storage, key);
		return model.restoreJson(storage.load(key));
	}

	/** Falls back to the model's default layout when saved state is invalid. */
	public static function restoreOrDefault(model:DockWorkspaceModel,
			storage:DockWorkspacePersistence, key:String):Bool {
		if (restore(model, storage, key))
			return true;
		model.reset();
		return false;
	}

	static function validate(model:DockWorkspaceModel, storage:DockWorkspacePersistence,
			key:String):Void {
		if (model == null || storage == null || key == null || key.isEmpty())
			throw new Exception("Dock workspace storage requires a model, storage, and stable key");
	}
}
