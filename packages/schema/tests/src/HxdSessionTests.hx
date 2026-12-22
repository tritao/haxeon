import std.expression.Units;
import std.expression.Value;
import std.schema.BlockHeader;
import std.schema.HxdDocument;
import std.schema.HxdPath;
import std.schema.HxdSession;
import std.schema.Quantity;
import std.schema.Schema;
import std.test.Expect;

struct SessionParam {
	public final header:BlockHeader;
	public final value:Quantity;
	public final note:Null<String>;
}

struct SessionItem {
	public final header:BlockHeader;
	public final width:Quantity;
	public final depth:Quantity;
	public final tag:Null<String>;
}

struct SessionGroup {
	public final header:BlockHeader;
	public final item:Array<SessionItem>;
}

struct SessionRoot {
	public final header:BlockHeader;
	public final title:String;
	public final param:Array<SessionParam>;
	public final group:Array<SessionGroup>;
	public final item:Array<SessionItem>;
}

final SESSION_SCHEMA_TEXT = 'schema "scene" {
  block "scene" {
    labels = 1
    children = ["param", "group", "item"]
    field "title" { type = "String" default = "Untitled" }
  }
  block "param" {
    labels = 1
    field "value" { type = "quantity:length" }
    field "note" { type = "String" required = false }
  }
  block "group" {
    labels = 1
    children = ["item"]
  }
  block "item" {
    labels = 1
    field "width" { type = "quantity:length" }
    field "depth" { type = "quantity:length" default = 40mm }
    field "tag" { type = "String" required = false }
  }
}';

final SESSION_SOURCE = '// Leading comment
scene "Main" #a0 {
  title = "Workshop"
  param "Base Width" #a1 {
    value = 100mm // keep comment
  }
  group "Left" #b1 {
    item "Plate" #c1 {
      width = param.base_width.value * 2
    }
  }
  group "Right" #b2 {
  }
  item "Standalone" #c2 {
    width = 50mm
  }
}
';

function openFixture(?hooks:HxdSessionHooks<SessionRoot>):HxdSession<SessionRoot> {
	final schema = Schema.parse(SESSION_SCHEMA_TEXT).unwrap();
	return HxdSession.open<SessionRoot>(SESSION_SOURCE, schema, Units.metricMm(), null, "workshop.hxd", hooks).unwrap();
}

@:test function pathSlugAndBlockPath():Void {
	Expect.equal(HxdPath.slug("Base Width"), "base_width");
	Expect.equal(HxdPath.slug("  10mm Bolt!! "), "_10mm_bolt");
	Expect.equal(HxdPath.slug("___"), "_");
	final session = openFixture();
	final p1 = session.document.blockById("a1");
	Expect.that(p1 != null);
	if (p1 != null) Expect.equal(HxdPath.blockPath(p1), "param.base_width");
}

@:test function sceneTreeAndFormulaInspectorRows():Void {
	final session = openFixture();
	final tree = session.sceneTree();
	Expect.equal(tree.length, 6);
	Expect.equal(tree[0].id, "a0");
	Expect.equal(tree[0].depth, 0);
	Expect.that(tree[0].parentId == null && tree[0].hasExplicitId);
	Expect.equal(tree[0].childIds.join(","), "a1,b1,b2,c2");

	final plateNode = session.sceneNode("c1");
	Expect.that(plateNode != null);
	if (plateNode != null) {
		Expect.equal(plateNode.kind, "item");
		Expect.equal(plateNode.label, "Plate");
		Expect.that(plateNode.parentId == "b1");
		Expect.equal(plateNode.depth, 2);
		Expect.equal(plateNode.path, "item.plate");
	}

	// Lookup by path also resolves
	Expect.that(session.sceneNode("param.base_width") != null);

	// Inspector rows: authored fields first, then defaulted/unset schema fields sorted alphabetically
	final rows = session.inspectorRows("c1");
	Expect.equal(rows.length, 3);
	Expect.equal(rows[0].fieldName, "width");
	Expect.that(rows[0].isSet && rows[0].isFormula && !rows[0].isEditableLiteral);
	Expect.equal(rows[0].displayValue, "200mm");
	Expect.that(rows[0].rawExpression == "param.base_width.value * 2");
	Expect.equal(rows[0].drivingTargets.length, 1);
	Expect.equal(rows[0].drivingTargets[0].blockId, "a1");
	Expect.equal(rows[0].drivingTargets[0].fieldName, "value");
	Expect.equal(rows[0].drivingTargets[0].blockPath, "param.base_width");

	// Defaulted field
	Expect.equal(rows[1].fieldName, "depth");
	Expect.that(!rows[1].isSet && !rows[1].isFormula && !rows[1].isEditableLiteral);
	Expect.equal(rows[1].displayValue, "40mm");

	// Unset optional field
	Expect.equal(rows[2].fieldName, "tag");
	Expect.that(!rows[2].isSet && !rows[2].required && rows[2].evaluatedValue == null);
	Expect.equal(rows[2].displayValue, "");

	// Literal field on driver block
	final p1Row = session.inspectorRow("a1", "value");
	Expect.that(p1Row != null);
	if (p1Row != null) {
		Expect.that(p1Row.isSet && !p1Row.isFormula && p1Row.isEditableLiteral);
		Expect.that(p1Row.unitSuffix == "mm");
		Expect.equal(p1Row.displayValue, "100mm");
	}
	Expect.equal(session.drivingTargets("c1", "width").length, 1);
}

@:test function dragPreviewCommitAndCancel():Void {
	final session = openFixture();
	Expect.that(!session.dirty && !session.isDragging && !session.canUndo);

	// Rejects dragging a formula field
	Expect.that(session.beginDrag("c1", "width").isErr());

	// Drag driver parameter: preview updates live value without touching committed source or undo
	Expect.that(session.beginDrag("a1", "value").isOk());
	Expect.that(session.isDragging && !session.canUndo);

	Expect.that(session.updateDrag(Units.lengthMm(120)).isOk());
	Expect.that(session.updateDrag(Units.lengthMm(150)).isOk());
	Expect.equal(session.value.group[0].item[0].width.amount, 300.0);
	Expect.equal(session.source, SESSION_SOURCE);
	Expect.that(session.previewSource.contains("150mm // keep comment"));
	Expect.equal(session.undoCount, 0);

	// Commit produces single undo entry and updates committed source
	Expect.that(session.commitDrag().isOk());
	Expect.that(!session.isDragging && session.dirty && session.canUndo);
	Expect.equal(session.undoCount, 1);
	Expect.that(session.source.contains("150mm // keep comment"));

	// Start another drag and cancel: restores exact pre-drag state without adding undo entry
	final committedBeforeCancel = session.source;
	Expect.that(session.beginDrag("a1", "value").isOk());
	Expect.that(session.updateDrag(Units.lengthMm(250)).isOk());
	Expect.equal(session.value.group[0].item[0].width.amount, 500.0);
	Expect.that(session.cancelDrag().isOk());
	Expect.that(!session.isDragging);
	Expect.equal(session.source, committedBeforeCancel);
	Expect.equal(session.previewSource, committedBeforeCancel);
	Expect.equal(session.value.group[0].item[0].width.amount, 300.0);
	Expect.equal(session.undoCount, 1);

	// Undo restores original source cleanly
	Expect.that(session.undo().unwrap());
	Expect.equal(session.source, SESSION_SOURCE);
	Expect.that(!session.dirty && session.canRedo && !session.canUndo);
	Expect.equal(session.value.group[0].item[0].width.amount, 200.0);

	// Redo restores 150mm commit
	Expect.that(session.redo().unwrap());
	Expect.equal(session.value.group[0].item[0].width.amount, 300.0);
	Expect.that(session.dirty);
	session.markSaved();
	Expect.that(!session.dirty);
}

@:test function setRemoveAndStructuralOperationsWithUndoRedo():Void {
	final session = openFixture();

	// Set unset optional field with expression
	Expect.that(session.setFieldExpression("c1", "tag", '"steel"').isOk());
	Expect.that(session.value.group[0].item[0].tag == "steel");

	// Remove optional field
	Expect.that(session.removeField("c1", "tag").isOk());
	Expect.that(session.value.group[0].item[0].tag == null);

	// Rename referenced param block: formula in Plate is rewritten automatically!
	Expect.that(session.renameBlock("a1", "Master Span").isOk());
	Expect.that(session.source.contains("width = param.master_span.value * 2"));
	Expect.equal(session.value.group[0].item[0].width.amount, 200.0);

	// Move Plate from Left group (#b1) to Right group (#b2)
	Expect.that(session.moveBlock("c1", "b2").isOk());
	Expect.equal(session.value.group[0].item.length, 0);
	Expect.equal(session.value.group[1].item.length, 1);
	Expect.that(session.value.group[1].item[0].header.id == "c1");

	// Guarded deleteBlock: rejects deleting referenced param #a1 and rejects deleting root #a0
	Expect.that(session.deleteBlock("a1").isErr());
	Expect.that(session.deleteBlock("a0").isErr());

	// Delete unreferenced Standalone item #c2 succeeds
	Expect.that(session.deleteBlock("c2").isOk());
	Expect.equal(session.value.item.length, 0);

	// Insert new item referencing renamed param
	Expect.that(session.insertBlock("b1", 'item "Bracket" #c3 {\n  width = param.master_span.value / 2\n}').isOk());
	Expect.equal(session.value.group[0].item.length, 1);
	Expect.equal(session.value.group[0].item[0].width.amount, 50.0);

	// Unwind full undo stack back to initial source
	Expect.equal(session.undoCount, 6);
	while (session.canUndo) Expect.that(session.undo().unwrap());
	Expect.equal(session.source, SESSION_SOURCE);
	Expect.equal(session.redoCount, 6);

	// Replay full redo stack
	while (session.canRedo) Expect.that(session.redo().unwrap());
	Expect.equal(session.value.group[0].item[0].width.amount, 50.0);
}

@:test function hooksAndDisposal():Void {
	var previewChanges = 0;
	var commitChanges = 0;
	var disposed = false;
	final session = openFixture({
		onValidate: (_, candidate, _) -> {
			if (candidate.value.param[0].value.amount <= 0.0) return Err("param value must stay positive");
			return Ok();
		},
		onChange: (_, _, isPreview) -> {
			if (isPreview) previewChanges++ else commitChanges++;
		},
		onDispose: _ -> {
			disposed = true;
		}
	});

	// Hook rejects negative value without mutating session
	Expect.that(session.editField("a1", "value", Units.lengthMm(-10)).isErr());
	Expect.equal(session.value.param[0].value.amount, 100.0);
	Expect.equal(commitChanges, 0);

	// Valid drag fires preview and commit change hooks
	Expect.that(session.beginDrag("a1", "value").isOk());
	Expect.that(session.updateDrag(Units.lengthMm(80)).isOk());
	Expect.that(session.commitDrag().isOk());
	Expect.equal(previewChanges, 1);
	Expect.equal(commitChanges, 1);

	session.dispose();
	Expect.that(disposed && session.isDisposed);
	Expect.that(session.editField("a1", "value", Units.lengthMm(90)).isErr());
	Expect.equal(session.sceneTree().length, 0);
}

@:test function standaloneHxdDocumentAndSiFormatting():Void {
	final schema = Schema.parse(SESSION_SCHEMA_TEXT).unwrap();
	final doc = HxdDocument.open<SessionRoot>(SESSION_SOURCE, schema, Units.si()).unwrap();
	// In SI context, 100mm = 0.1m, Plate width = 0.2m
	Expect.that(Math.abs(doc.value.group[0].item[0].width.amount - 0.2) < 1e-9);
	final edited = doc.editField("a1", "value", Units.lengthM(0.25)).unwrap();
	Expect.that(edited.source.contains("250mm // keep comment"));
	Expect.that(Math.abs(edited.value.group[0].item[0].width.amount - 0.5) < 1e-9);

	// Formula display uses canonical SI unit `m` when no preferred literal suffix exists
	final siSession = new HxdSession(edited);
	final row = siSession.inspectorRow("c1", "width");
	Expect.that(row != null);
	if (row != null) Expect.equal(row.displayValue, "0.5m");
}
