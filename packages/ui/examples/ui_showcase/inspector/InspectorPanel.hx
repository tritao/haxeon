package inspector;

import components.ShowcaseKit;

import UiExplorer;
import components.CodeSample;
import components.PropertyRow;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiInspector;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import inspector.InspectionOverlay;
import inspector.InspectorView.InspectorAudit;
import inspector.InspectorView.InspectorContent;
import inspector.WidgetDocsRegistry;

/** Inspector drawer: selected render node, state, semantics, and ancestry. */
class InspectorPanel {
	public static function build(explorer:UiExplorer):Column {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		style.padding = new Insets(12.0, 12.0, 12.0, 12.0);
		style.childGap = 8.0;
		style.background = explorer.paletteSidebar();
		var children:Array<KeyedView> = [
			explorer.keyed("title", titleRow(explorer)),
			explorer.keyed("subtitle", explorer.caption("Hover to preview · click to pin")),
			explorer.keyed("tab-row-one",
				new Row("inspector-tab-row-one",
				[
					explorer.keyed("preview", tabButton(explorer, "Preview", "preview")),
					explorer.keyed("state", tabButton(explorer, "State", "state"))
				],
				explorer.rowStyle(6.0))),
			explorer.keyed("tab-row-two",
				new Row("inspector-tab-row-two",
				[
					explorer.keyed("semantics", tabButton(explorer, "Semantics", "semantics")),
					explorer.keyed("tree", tabButton(explorer, "Tree", "tree"))
				],
				explorer.rowStyle(6.0)))
		];
		children.push(explorer.keyed("tab-row-three",
			new Row("inspector-tab-row-three",
			[
				explorer.keyed("layout", tabButton(explorer, "Layout", "layout")),
				explorer.keyed("style", tabButton(explorer, "Style", "style"))
			],
			explorer.rowStyle(6.0))));
		var contentStyle = new LayoutStyle();
		contentStyle.width = LayoutAxis.grow();
		contentStyle.height = LayoutAxis.grow();
		contentStyle.clipVertical = true;
		var body = new ScrollView("inspector-content-scroll", new InspectorContent(explorer), contentStyle,
			ScrollAxis.Vertical);
		children.push(explorer.keyed("content", body));
		children.push(explorer.keyed("audit-summary", new InspectorAudit(explorer)));
		return new Column("inspector-drawer", children, style);
	}

	/** The content for the inspected node, as `InspectorContent` builds it. */
	public static function content(explorer:UiExplorer):Column {
		var records:Array<UiNodeSnapshot> = explorer.state.live.records;
		return buildContent(explorer, InspectionOverlay.findSnapshot(records, explorer.state.live.inspectedId),
			records);
	}

	/** The audit's one line, as `InspectorAudit` builds it. */
	public static function auditSummary(explorer:UiExplorer):Text {
		var issues = explorer.state.live.issues, tokens = explorer.context.buildContext.theme.tokens;
		return explorer.text(issues.length == 0
			? "Accessibility audit · clean" : 'Accessibility audit · ${issues.length} issue(s)',
			issues.length == 0 ? tokens.success : tokens.warning);
	}

	/** The drawer's heading, and the button that closes it. */
	static function titleRow(explorer:UiExplorer):Row {
		var style = explorer.rowStyle(6.0);
		style.width = LayoutAxis.grow();
		return new Row("inspector-title-row", [
			explorer.keyed("heading", explorer.heading("INSPECT")),
			explorer.keyed("space", new Spacer("inspector-title-space", LayoutAxis.grow())),
			explorer.keyed("close",
				ShowcaseKit.button(explorer, "Close", "inspector-close", explorer.closeInspector, false, true,
				IconName.Close, compactButtonStyle()))
		], style);
	}

	/** The drawer's buttons are shorter than the explorer's, to fit its narrow column. */
	static function compactButtonStyle():LayoutStyle {
		var style = new LayoutStyle();
		style.height = LayoutAxis.fixed(30.0);
		style.padding = new Insets(7.0, 5.0, 7.0, 5.0);
		return style;
	}

	static function tabButton(explorer:UiExplorer, label:String, tab:String):Button {
		var style = compactButtonStyle();
		style.width = LayoutAxis.grow();
		return ShowcaseKit.button(explorer, label, "inspector-tab-" + tab, () -> {
			explorer.state.inspector.tab = tab;
		}, explorer.state.inspector.tab == tab, true, null, style);
	}

	static function buildContent(explorer:UiExplorer,
			record:Null<UiNodeSnapshot>,
			records:Array<UiNodeSnapshot>):Column {
		var children:Array<KeyedView> = [];
		if (record == null) {
			children.push(explorer.keyed("empty",
				explorer.caption("Move over a widget in the preview to inspect it. Click to keep it selected.")));
			return new Column("inspector-empty-content", children);
		}
		var label = record.label == null || record.label.length == 0 ? "Unnamed node" : record.label;
		children.push(explorer.keyed("selected-label", explorer.heading(label)));
		children.push(explorer.keyed("selected-id",
			explorer.caption('#${record.id} · ${WidgetDocsRegistry.visualName(record.visualKind)} · ${WidgetDocsRegistry.roleName(record.role)}')));
		switch explorer.state.inspector.tab {
			case "state":
				children.push(explorer.keyed("state-heading", explorer.label("LIVE STATE")));
				children.push(PropertyRow.build("state-focus",
					'focused=${record.focused}  focusable=${record.focusable}'));
				children.push(PropertyRow.build("state-pointer",
					'hovered=${record.hovered}  pressed=${record.pressed}'));
				children.push(PropertyRow.build("state-enabled",
					'enabled=${record.enabled}  visible=${record.visible}'));
				children.push(PropertyRow.build("state-value",
					'value=${record.value == null ? "(none)" : record.value}'));
				children.push(PropertyRow.build("state-semantic",
					'semantic states: ${WidgetDocsRegistry.semanticStateNames(record.semanticStates)}'));
				children.push(PropertyRow.build("state-bounds",
					'bounds: ${WidgetDocsRegistry.rectText(record.bounds)}\nclip: ${WidgetDocsRegistry.rectText(record.clipBounds)}\nz-order: ${record.zIndex}'));
			case "semantics":
				children.push(explorer.keyed("sem-heading", explorer.label("ACCESSIBILITY")));
				children.push(PropertyRow.build("sem-role", 'role: ${WidgetDocsRegistry.roleName(record.role)}'));
				children.push(PropertyRow.build("sem-label", 'label: ${label}'));
				children.push(PropertyRow.build("sem-value",
					'value: ${record.value == null ? "(none)" : record.value}'));
				children.push(PropertyRow.build("sem-states",
					'states: ${WidgetDocsRegistry.semanticStateNames(record.semanticStates)}'));
				children.push(PropertyRow.build("sem-actions",
					'actions: ${WidgetDocsRegistry.actionNames(record.actions)}'));
				// Only this tab reads the audit, so a new audit builds the content again only while it shows.
				var nodeIssues:Array<String> = [];
				for (issue in explorer.state.live.issues) if (issue.nodeId == record.id)
					nodeIssues.push(issue.code + ": " + issue.message);
				children.push(explorer.keyed("sem-audit-heading", explorer.label("AUDIT FINDINGS")));
				children.push(explorer.keyed("sem-audit",
					explorer.text(nodeIssues.length == 0
					? "No accessibility issues for this node." : nodeIssues.join("\n"),
					nodeIssues.length == 0 ? explorer.context.buildContext.theme.tokens.success
					: explorer.context.buildContext.theme.tokens.warning)));
			case "tree":
				children.push(explorer.keyed("tree-heading", explorer.label("ANCESTRY")));
				for (line in treeAncestry(record, records)) children.push(explorer.keyed("ancestor-" + children.length,
					explorer.caption(line)));
				children.push(explorer.keyed("children-heading", explorer.label("CHILD NODES")));
				var shown = 0;
				for (child in records) if (child.parentId == record.id && shown < 8) {
					children.push(explorer.keyed('child-${shown}', explorer.caption(treeNodeText(child))));
					shown++;
				}
				if (shown == 0) children.push(explorer.keyed("tree-leaf", explorer.caption("No child render nodes.")));
			case "layout":
				children.push(explorer.keyed("layout-heading", explorer.text("LAYOUT", explorer.paletteText())));
				children.push(PropertyRow.build("layout-bounds",
					'bounds: ${WidgetDocsRegistry.rectText(record.bounds)}\ncontent: ${WidgetDocsRegistry.rectText(record.contentBounds)}',
					explorer.paletteMuted()));
				children.push(PropertyRow.build("layout-clip",
					'clip: ${WidgetDocsRegistry.rectText(record.clipBounds)}\nvisible=${record.visible}  z-order=${record.zIndex}',
					explorer.paletteMuted()));
				children.push(PropertyRow.build("layout-identity",
					'type=${record.styleType == null ? "(none)" : record.styleType}\nparent=${record.parentId}',
					explorer.paletteMuted()));
			case "style":
				// Only the inspected node's record has its style details.
				var styled = record;
				children.push(explorer.keyed("style-heading", explorer.text("COMPUTED STYLE", explorer.paletteText())));
				children.push(PropertyRow.build("style-summary",
					'${styled.styleEntries.length} properties · ${styled.matchingStyleRules.length} matching rules',
					explorer.paletteMuted()));
				children.push(explorer.keyed("style-metrics-heading",
					explorer.text("FRAME METRICS", explorer.paletteText())));
				children.push(PropertyRow.build("style-metrics", explorer.state.live.frameMetrics,
					explorer.paletteMuted()));
				var shownProperties = 0;
				for (entry in styled.styleEntries) {
					if (shownProperties >= 14) break;
					var source = entry.source == null ? "framework default" : entry.source.toString();
					children.push(PropertyRow.build('style-property-$shownProperties',
						'${entry.name}: ${entry.describe()}\n  source: $source',
						explorer.paletteMuted()));
					shownProperties++;
				}
				children.push(explorer.keyed("style-rules-heading",
					explorer.text("MATCHING RULES", explorer.paletteText())));
				var shownRules = 0;
				for (rule in styled.matchingStyleRules) {
					if (shownRules >= 8) break;
					children.push(explorer.keyed('style-rule-$shownRules',
						explorer.text(rule.toString(), explorer.paletteMuted())));
					shownRules++;
				}
				if (shownRules == 0) children.push(explorer.keyed("style-no-rules",
					explorer.text("No matching stylesheet rules.", explorer.paletteMuted())));
			default:
				var synopsis = WidgetDocsRegistry.describe(record.role);
				children.push(explorer.keyed("preview-heading", explorer.label("WHAT THIS IS")));
				children.push(explorer.keyed("preview-description", explorer.caption(synopsis.description)));
				children.push(explorer.keyed("behavior-heading", explorer.label("BEHAVIOR")));
				children.push(explorer.keyed("behavior-description", explorer.caption(synopsis.behavior)));
				children.push(explorer.keyed("code-heading", explorer.label("HAXE")));
				children.push(CodeSample.build("code-snippet", synopsis.code,
					explorer.context.buildContext.theme.tokens.accent));
				children.push(explorer.keyed("geometry-heading", explorer.label("RESOLVED GEOMETRY")));
				children.push(explorer.keyed("geometry",
					explorer.caption('bounds ${WidgetDocsRegistry.rectText(record.bounds)}\nclip ${WidgetDocsRegistry.rectText(record.clipBounds)}\nz ${record.zIndex}')));
		}
		return new Column("inspector-content-" + explorer.state.inspector.tab, children, explorer.panelStyle());
	}

	/** A frame's metrics as the style tab shows them (UiExplorer.sampleLiveReadings). */
	public static function frameMetricsText(metrics:Null<haxeon.ui.core.UiFrameMetrics>):String {
		return metrics
			== null
			? "No completed frame metrics." : 'frame ${metrics.frameNumber} · ${metrics.nodeCount} nodes\n'
			+ 'style resolutions: ${metrics.styleResolutions}\n'
			+ 'style changed: ${metrics.styleChangedNodes} · unchanged: ${metrics.styleUnchangedNodes}\n'
			+ 'invalidation: layout ${metrics.layoutInvalidatedNodes} · text ${metrics.textLayoutInvalidatedNodes} · '
			+ 'paint ${metrics.paintInvalidatedNodes} · composite ${metrics.compositeInvalidatedNodes} · '
			+ 'semantics ${metrics.semanticsInvalidatedNodes}\n'
			+ 'paint work: ${metrics.paintedNodes} rebuilt · ${metrics.paintSkippedNodes} skipped · ${metrics.emptyPaintNodes} empty\n'
			+ 'cache: ${metrics.styleCacheHits} hits · ${metrics.styleCacheMisses} misses · '
			+ '${percent(metrics.cacheHitRate())} hit rate\n' + 'entries: ${metrics.cachedStyleCount}\n'
			+ 'submit mode: ${metrics.reusedSubmission ? "reused tree/layout" : "full tree/layout"}\n'
			+ 'submit: ${milliseconds(metrics.submitSeconds)} ms · '
			+ 'render: ${milliseconds(metrics.renderSeconds)} ms · '
			+ 'total: ${milliseconds(metrics.totalSeconds)} ms';
	}

	static function treeAncestry(record:UiNodeSnapshot, records:Array<UiNodeSnapshot>):Array<String> {
		var chain:Array<UiNodeSnapshot> = [record];
		var parentId = record.parentId;
		while (parentId != 0 && chain.length < 32) {
			var parent = InspectionOverlay.findSnapshot(records, parentId);
			if (parent == null) break;
			chain.push(parent);
			parentId = parent.parentId;
		}
		chain.reverse();
		var result:Array<String> = [];
		for (index in 0...chain.length) {
			var indent = "";
			for (_ in 0...index) indent += "  ";
			result.push(indent + treeNodeText(chain[index]));
		}
		return result;
	}

	static function treeNodeText(record:UiNodeSnapshot):String {
		var label = record.label == null || record.label.length == 0 ? "" : ' · ${record.label}';
		return '#${record.id} ${WidgetDocsRegistry.visualName(record.visualKind)}${label} · ${WidgetDocsRegistry.roleName(record.role)} · z=${record.zIndex}';
	}

	static function percent(value:Float):String return ((value * 1000.0).toInt() / 10.0) + "%";

	static function milliseconds(seconds:Float):String return '${(seconds * 1000.0 * 100.0).toInt() / 100.0}';
}
