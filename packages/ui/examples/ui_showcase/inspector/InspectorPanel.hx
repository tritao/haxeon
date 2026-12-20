package inspector;

import UiExplorer;
import components.CodeSample;
import components.PropertyRow;
import components.ShowcaseKit;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiInspector;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Tabs;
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
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(12.0, 12.0, 12.0, 12.0),
			childGap = 8.0,
			background = explorer.paletteSidebar()
		};
		var tabsStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		};
		var tabs = Tabs([
			TabItem("overview", "Overview", tabScroll(explorer)),
			TabItem("layout-style", "Layout & Style", tabScroll(explorer)),
			TabItem("semantics", "Semantics", tabScroll(explorer)),
			TabItem("tree", "Tree", tabScroll(explorer))
		], normalizeTab(explorer.state.inspector.tab), next -> {
			explorer.state.inspector.tab = next;
		}, tabsStyle, selectionMode: TabsSelectionMode.Controlled);
		var children:Array<Keyed> = [
			explorer.keyed("title", titleRow(explorer)),
			explorer.keyed("subtitle", explorer.caption("Hover to preview · click to pin")),
			explorer.keyed("inspector-tabs", tabs),
			explorer.keyed("audit-summary", InspectorAudit(explorer))
		];
		return Column(children, style);
	}

	static function tabScroll(explorer:UiExplorer):ScrollView {
		var contentStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(0.0, 8.0, 0.0, 0.0),
			clipVertical = true
		};
		return ScrollView(InspectorContent(explorer), contentStyle, ScrollAxis.Vertical);
	}

	public static function normalizeTab(tab:String):String {
		return switch tab {
			case "layout", "style", "layout-style": "layout-style";
			case "semantics": "semantics";
			case "tree": "tree";
			default: "overview";
		};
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
		return Row([
			explorer.keyed("heading", explorer.heading("INSPECT")),
			explorer.keyed("space", Spacer(LayoutAxis.grow())),
			explorer.keyed("close",
				ShowcaseKit.button(explorer, "Close", "inspector-close", explorer.closeInspector, false, true,
				IconName.Close, compactButtonStyle()))
		], style);
	}

	/** The drawer's buttons are shorter than the explorer's, to fit its narrow column. */
	static function compactButtonStyle():LayoutStyle {
		return LayoutStyle {height = LayoutAxis.fixed(30.0), padding = Insets(7.0, 5.0, 7.0, 5.0)};
	}

	static function treeRowButton(explorer:UiExplorer, node:UiNodeSnapshot, depth:Int, selected:Bool):Button {
		var targetId = node.id;
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(30.0),
			padding = Insets(8.0 + depth * 10.0, 4.0, 8.0, 4.0)
		};
		return Button(treeNodeText(node), rowStyle, () -> {
			explorer.selectInspectedNode(targetId);
		}, variant: ButtonVariant.Navigation, selected:, ellipsizeLabel: true);
	}

	static function buildContent(explorer:UiExplorer,
			record:Null<UiNodeSnapshot>,
			records:Array<UiNodeSnapshot>):Column {
		var children:Array<Keyed> = [];
		if (record == null) {
			children.push(explorer.keyed("empty",
				explorer.caption("Move over a widget in the preview to inspect it. Click to keep it selected.")));
			return Column(children, explorer.panelStyle());
		}
		var label = record.label == null || record.label.length == 0 ? "Unnamed node" : record.label;
		children.push(explorer.keyed("selected-label", explorer.heading(label)));
		children.push(explorer.keyed("selected-id",
			explorer.caption('#${record.id} · ${WidgetDocsRegistry.visualName(record.visualKind)} · ${WidgetDocsRegistry.roleName(record.role)}')));
		switch normalizeTab(explorer.state.inspector.tab) {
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
				var ancestry = treeAncestry(record, records);
				for (index in 0...ancestry.length) {
					var entry = ancestry[index];
					children.push(explorer.keyed('ancestor-${entry.node.id}-$index',
						treeRowButton(explorer, entry.node, entry.depth, entry.node.id == record.id)));
				}
				children.push(explorer.keyed("children-heading", explorer.label("CHILD NODES")));
				var shown = 0;
				for (child in records) if (child.parentId == record.id && shown < 8) {
					children.push(explorer.keyed('child-${child.id}-$shown',
						treeRowButton(explorer, child, 0, false)));
					shown++;
				}
				if (shown == 0) children.push(explorer.keyed("tree-leaf", explorer.caption("No child render nodes.")));
			case "layout-style":
				children.push(explorer.keyed("layout-heading", explorer.label("LAYOUT")));
				children.push(PropertyRow.build("layout-bounds",
					'bounds: ${WidgetDocsRegistry.rectText(record.bounds)}\ncontent: ${WidgetDocsRegistry.rectText(record.contentBounds)}',
					explorer.paletteMuted()));
				children.push(PropertyRow.build("layout-clip",
					'clip: ${WidgetDocsRegistry.rectText(record.clipBounds)}\nvisible=${record.visible}  z-order=${record.zIndex}',
					explorer.paletteMuted()));
				children.push(PropertyRow.build("layout-identity",
					'type=${record.styleType == null ? "(none)" : record.styleType}\nparent=${record.parentId}',
					explorer.paletteMuted()));
				// Only the inspected node's record has its style details.
				children.push(explorer.keyed("style-heading", explorer.label("COMPUTED STYLE")));
				children.push(PropertyRow.build("style-summary",
					'${record.styleEntries.length} properties · ${record.matchingStyleRules.length} matching rules',
					explorer.paletteMuted()));
				var shownProperties = 0;
				for (entry in record.styleEntries) {
					if (shownProperties >= 14) break;
					var source = entry.source == null ? "framework default" : entry.source.toString();
					children.push(PropertyRow.build('style-property-$shownProperties',
						'${entry.name}: ${entry.describe()}\n  source: $source',
						explorer.paletteMuted()));
					shownProperties++;
				}
				children.push(explorer.keyed("style-rules-heading", explorer.label("MATCHING RULES")));
				var shownRules = 0;
				for (rule in record.matchingStyleRules) {
					if (shownRules >= 8) break;
					children.push(explorer.keyed('style-rule-$shownRules',
						explorer.caption(rule.toString())));
					shownRules++;
				}
				if (shownRules == 0) children.push(explorer.keyed("style-no-rules",
					explorer.caption("No matching stylesheet rules.")));
				children.push(explorer.keyed("style-metrics-heading", explorer.label("FRAME METRICS")));
				children.push(PropertyRow.build("style-metrics", explorer.state.live.frameMetrics,
					explorer.paletteMuted()));
			default:
				var synopsis = WidgetDocsRegistry.describe(record.role);
				var copied = explorer.state.inspector.copiedSnippet == synopsis.code;
				children.push(explorer.keyed("preview-heading", explorer.label("WHAT THIS IS")));
				children.push(explorer.keyed("preview-description", explorer.caption(synopsis.description)));
				children.push(explorer.keyed("behavior-heading", explorer.label("BEHAVIOR")));
				children.push(explorer.keyed("behavior-description", explorer.caption(synopsis.behavior)));
				var codeHeaderStyle = explorer.rowStyle(6.0);
				codeHeaderStyle.childAlignY = LayoutAlignmentY.Center;
				children.push(explorer.keyed("code-header",
					Row([explorer.keyed("code-heading", explorer.label("HAXEON")),
					explorer.keyed("code-space", Spacer(LayoutAxis.grow())),
					explorer.keyed("copy-snippet", ShowcaseKit.button(explorer,
					copied ? "Copied" : "Copy snippet", "inspector-copy-snippet", () -> {
						explorer.copyInspectorSnippet(synopsis.code);
					}, copied, true, copied ? IconName.Check : IconName.Copy, compactButtonStyle()))],
						codeHeaderStyle)));
				children.push(CodeSample.build("code-snippet", synopsis.code,
					explorer.context.buildContext.theme.tokens.accent));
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
		}
		return Column(children, explorer.panelStyle());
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

	static function treeAncestry(record:UiNodeSnapshot,
			records:Array<UiNodeSnapshot>):Array<{
				node:UiNodeSnapshot,
				depth:Int
			}> {
		var chain:Array<UiNodeSnapshot> = [record];
		var parentId = record.parentId;
		while (parentId != 0 && chain.length < 32) {
			var parent = InspectionOverlay.findSnapshot(records, parentId);
			if (parent == null) break;
			chain.push(parent);
			parentId = parent.parentId;
		}
		chain.reverse();
		var result:Array<{node:UiNodeSnapshot, depth:Int}> = [];
		for (index in 0...chain.length)
			result.push({node: chain[index], depth: index});
		return result;
	}

	static function treeNodeText(record:UiNodeSnapshot):String {
		var label = record.label == null || record.label.length == 0 ? "" : ' · ${record.label}';
		return '#${record.id} ${WidgetDocsRegistry.visualName(record.visualKind)}${label} · ${WidgetDocsRegistry.roleName(record.role)}';
	}

	static function percent(value:Float):String return ((value * 1000.0).toInt() / 10.0) + "%";

	static function milliseconds(seconds:Float):String return '${(seconds * 1000.0 * 100.0).toInt() / 100.0}';
}
