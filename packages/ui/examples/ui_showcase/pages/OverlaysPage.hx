package pages;

import UiExplorer;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.Shared;
import haxeon.ui.core.BuildContext;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.navigation.BottomSheet;
import haxeon.ui.widgets.navigation.Chip;
import haxeon.ui.widgets.navigation.ChoiceList;
import haxeon.ui.widgets.navigation.NavigationController;
import haxeon.ui.widgets.navigation.NavigationController.NavigationEntry;
import haxeon.ui.widgets.navigation.NavigationStack;
import haxeon.ui.widgets.navigation.Snackbar;
import haxeon.ui.widgets.overlays.Tooltip;

/** Tabs, transient overlays, navigation stack, sheets, snackbars, and filter chips. */
class OverlaysPage {
	static final chipCatalog:Array<{id:String, label:String}> = [
		{id: "components", label: "Components"},
		{id: "reactive", label: "Reactive"},
		{id: "gpu", label: "GPU"},
		{id: "docking", label: "Docking"},
		{id: "text", label: "Text"}
	];

	static final targetChoices:Array<ChoiceItem> = [
		ChoiceItem("desktop", "Desktop Targets", "Native HashLink host", 0),
		ChoiceItem("hl-linux", "Linux (HL)", "X11 / Wayland native host", 1),
		ChoiceItem("hl-macos", "macOS (HL)", "Metal + Cocoa native host", 1),
		ChoiceItem("hl-windows", "Windows (HL)", "Direct3D + Win32 host", 1),
		ChoiceItem("web", "Web Targets", "Browser WebAssembly runtimes", 0),
		ChoiceItem("wasm32", "Wasm32", "Linear-memory WebAssembly", 1),
		ChoiceItem("wasm-gc", "WasmGC", "Managed WebAssembly GC", 1),
		ChoiceItem("android", "Android", "NativeKit mobile host", 0)
	];

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Navigation & Overlays",
			"Tabs, menus, popups, tooltips, dialogs, drill-down navigation stacks, snackbars, bottom sheets, and filter chips.");

		items.push(explorer.keyed("tabs-card",
			explorer.panel("tabs-card", [explorer.keyed("heading", explorer.heading("Tabs")),
			explorer.keyed("tabs", Tabs([
				TabItem("preview", "Preview",
					Padding(explorer.caption("Selected content is built lazily and keeps a stable keyed identity."),
					Insets(0.0, 8.0, 0.0, 0.0))),
				TabItem("details", "Details",
					Padding(explorer.caption("Tab navigation supports arrow keys and visible focus."),
					Insets(0.0, 8.0, 0.0, 0.0))),
				TabItem("disabled", "Disabled",
					Padding(explorer.caption("This tab is not enabled."), Insets(0.0, 8.0, 0.0, 0.0)), false)
			], explorer.state.controls.selectedTab, value -> {
				explorer.state.controls.selectedTab = value;
			}))])));

		items.push(explorer.keyed("overlay-actions",
			explorer.panel("overlay-actions", [explorer.keyed("heading", explorer.heading("Open an overlay")),
			explorer.keyed("actions",
			Row([explorer.keyed("dialog", explorer.button("Show dialog", "show-dialog", () -> {
				explorer.state.overlays.dialogOpen = true;
			})),
				explorer.keyed("popup", explorer.button("Show popup", "show-popup", () -> {
			for (record in explorer.context.inspect()) {
				if (record.focusable && record.label == "Show popup") {
					explorer.state.overlays.popupAnchorX = record.bounds.x;
					explorer.state.overlays.popupAnchorTop = record.bounds.y;
					explorer.state.overlays.popupAnchorBottom =
						record.bounds.y + record.bounds.height;
					break;
				}
			}
			explorer.state.overlays.popupOpen = true;
		})),
			explorer.keyed("menu", explorer.button("Show menu", "show-menu", () -> {
			for (record in explorer.context.inspect()) {
				if (record.focusable && record.label == "Show menu") {
					explorer.state.overlays.menuAnchorX = record.bounds.x;
					explorer.state.overlays.menuAnchorTop = record.bounds.y;
					explorer.state.overlays.menuAnchorBottom =
						record.bounds.y + record.bounds.height;
					break;
				}
			}
			explorer.state.overlays.menuOpen = true;
		}))], explorer.rowStyle(10.0))),
			explorer.keyed("menu-state", explorer.caption(explorer.state.controls.menuSelection)),
			explorer.keyed("tooltip", Tooltip(explorer.button("Hover for tooltip", "tooltip-anchor", () -> {}),
			explorer.caption("Tooltip content is positioned in a Stack layer."),
			0.0, -32.0))])));

		items.push(explorer.keyed("nav-stack-card", NavigationCard(explorer)));
		items.push(explorer.keyed("snackbar-sheet-card", buildSnackbarAndSheetCard(explorer)));
		items.push(explorer.keyed("chips-choices-card", buildChipsAndChoiceListCard(explorer)));
	}

	/** The navigation demo's first screen, which its stack starts from and returns to. */
	internal static function rootEntry(explorer:UiExplorer):NavigationEntry
		return {id: "settings-root", build: nav -> buildNavRootScreen(explorer, nav)};

	internal static function buildNavigationCard(explorer:UiExplorer, nav:NavigationController):View {
		var _ = nav.revision;
		var depth = nav.depth;
		var frameStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(196.0),
			clipHorizontal = true,
			clipVertical = true,
			padding = Insets(1.0, 1.0, 1.0, 1.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.82, 0.86, 0.92) : UiExplorer.color(0.20, 0.25, 0.34),
			radius = CornerRadii.all(6.0)
		};
		return explorer.panel("nav-stack-card", [explorer.keyed("heading", explorer.heading("NavigationStack")),
			explorer.keyed("nav-meta",
			Row([explorer.keyed("depth", explorer.caption('Stack depth: $depth · active: ${nav.top.id}')),
			explorer.keyed("pop", explorer.button("Pop screen", "nav-pop", () -> {
				nav.pop();
			}))], explorer.rowStyle(12.0))),
				explorer.keyed("nav-frame", Column([
					explorer.keyed("stack", NavigationStack(nav))
				], frameStyle))]);
	}

	static function navScreenStyle(explorer:UiExplorer):LayoutStyle {
		return LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(14.0, 12.0, 14.0, 12.0),
			childGap = 10.0,
			background = explorer.state.lightTheme
				? UiExplorer.color(0.95, 0.97, 1.0) : UiExplorer.color(0.11, 0.15, 0.23)
		};
	}

	static function buildNavRootScreen(explorer:UiExplorer, nav:NavigationController):View {
		return Column([explorer.keyed("title", explorer.heading("Settings (Root)")),
			explorer.keyed("copy", explorer.caption("Push a nested screen to animate a horizontal slide transition.")),
			explorer.keyed("actions",
			Row([explorer.keyed("appearance", explorer.button("Appearance →", "nav-push-appearance", () -> {
				nav.push({
					id: "appearance",
					build: stack -> buildNavCategoryScreen(explorer, stack, "Appearance",
						"Configure theme tokens, density presets, and typography scale.")
				});
			})),
				explorer.keyed("shortcuts", explorer.button("Shortcuts →", "nav-push-shortcuts", () -> {
			nav.push({
				id: "shortcuts",
				build: stack -> buildNavCategoryScreen(explorer, stack, "Keyboard Shortcuts",
					"Inspect command scopes, keycap chords, and platform bindings.")
			});
		}))], explorer.rowStyle(10.0)))], navScreenStyle(explorer));
	}

	static function buildNavCategoryScreen(explorer:UiExplorer, nav:NavigationController,
			title:String, summary:String):View {
		return Column([explorer.keyed("title", explorer.heading(title)),
			explorer.keyed("copy", explorer.caption(summary)),
			explorer.keyed("actions", Row([explorer.keyed("back", explorer.button("← Back", "nav-back-level2", () -> {
				nav.pop();
			})),
				explorer.keyed("detail", explorer.button("Inspect detail →", "nav-push-detail", () -> {
			nav.push({
				id: 'detail-${title.toLowerCase()}',
				build: stack -> buildNavDetailScreen(explorer, stack, title)
			});
		}))], explorer.rowStyle(10.0)))], navScreenStyle(explorer));
	}

	static function buildNavDetailScreen(explorer:UiExplorer, nav:NavigationController,
			parentTitle:String):View {
		return Column([explorer.keyed("title", explorer.heading('$parentTitle · Detail')),
			explorer.keyed("copy",
			explorer.caption("Screens beneath the top stay mounted so scroll and form state survive pop.")),
			explorer.keyed("actions", Row([explorer.keyed("back", explorer.button("← Back", "nav-back-level3", () -> {
				nav.pop();
			})),
				explorer.keyed("root", explorer.button("Return to Root", "nav-reset-root", () -> {
			nav.replaceRoot(rootEntry(explorer));
		}))], explorer.rowStyle(10.0)))], navScreenStyle(explorer));
	}

	static function buildSnackbarAndSheetCard(explorer:UiExplorer):View {
		var overlays = explorer.state.overlays;
		var children:Array<Keyed> = [explorer.keyed("heading", explorer.heading("Snackbar & BottomSheet")),
			explorer.keyed("copy",
			explorer.caption("Trigger a transient toast with an Undo action or slide up a draggable BottomSheet.")),
			explorer.keyed("actions", Row([explorer.keyed("show-snackbar",
			explorer.button(overlays.snackbarVisible ? "Hide snackbar" : "Show snackbar",
			"toggle-snackbar", () -> {
				overlays.snackbarVisible = !overlays.snackbarVisible;
				if (overlays.snackbarVisible)
					overlays.snackbarMessage = "Workspace snapshot saved.";
			}, overlays.snackbarVisible)),
				explorer.keyed("show-sheet", explorer.button("Show bottom sheet", "show-bottom-sheet", () -> {
			overlays.bottomSheetOpen = true;
		}, overlays.bottomSheetOpen))], explorer.rowStyle(10.0))),
			explorer.keyed("undo-count",
			explorer.caption('Snackbar undo actions triggered: ${overlays.snackbarUndoCount}'))];

		if (overlays.snackbarVisible) {
			var barStyle = LayoutStyle {width = LayoutAxis.grow()};
			children.push(explorer.keyed("snackbar", Snackbar(overlays.snackbarMessage, "Undo", () -> {
				overlays.snackbarUndoCount++;
				overlays.snackbarMessage = 'Reverted change #${overlays.snackbarUndoCount}.';
			}, barStyle)));
		}

		if (overlays.bottomSheetOpen) {
			var stageStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(250.0),
				clipHorizontal = true,
				clipVertical = true,
				background = explorer.state.lightTheme
					? UiExplorer.color(0.90, 0.93, 0.97) : UiExplorer.color(0.08, 0.11, 0.17),
				radius = CornerRadii.all(6.0)
			};
			var sheetContent = Column([explorer.keyed("sheet-copy",
				explorer.caption("Drag the top handle down, click the scrim, or press Escape to dismiss.")),
				explorer.keyed("sheet-actions",
				Row([explorer.keyed("apply", explorer.button("Apply & Close", "sheet-apply", () -> {
					overlays.bottomSheetOpen = false;
					overlays.snackbarMessage = "Sheet settings applied.";
					overlays.snackbarVisible = true;
				})),
					explorer.keyed("cancel", explorer.button("Dismiss", "sheet-dismiss", () -> {
				overlays.bottomSheetOpen = false;
			}))], explorer.rowStyle(10.0)))], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				childGap = 12.0
			});
			var sheet = BottomSheet("Quick Export Sheet", sheetContent, () -> {
				overlays.bottomSheetOpen = false;
			});
			var stage = Stack([
				StackChild("stage-bg", Padding(explorer.caption("BottomSheet overlay stage"),
					Insets(14.0, 12.0, 14.0, 12.0))),
				StackChild("bottom-sheet", sheet, 0.0, 0.0, 10)
			], stageStyle);
			children.push(explorer.keyed("sheet-stage", stage));
		}

		return explorer.panel("snackbar-sheet-card", children);
	}

	static function buildChipsAndChoiceListCard(explorer:UiExplorer):View {
		var overlays = explorer.state.overlays;
		var chipViews:Array<Keyed> = [];
		for (entry in chipCatalog) {
			var chipId = entry.id;
			var isActive = overlays.activeChips.contains(chipId);
			var trailing = isActive ? ChipTrailing.Clear(() -> {
				var next = overlays.activeChips.copy();
				next.remove(chipId);
				overlays.activeChips = next;
			}) : ChipTrailing.None;
			chipViews.push(explorer.keyed('chip-$chipId', Chip(entry.label, () -> {
				var next = overlays.activeChips.copy();
				if (!next.remove(chipId))
					next.push(chipId);
				overlays.activeChips = next;
			}, isActive, trailing)));
		}
		var targetsLabel = 'Targets (${overlays.selectedChoices.length})';
		chipViews.push(explorer.keyed("chip-more", Chip(targetsLabel, () -> {
			overlays.choiceListOpen = !overlays.choiceListOpen;
		}, overlays.choiceListOpen, ChipTrailing.Chevron)));

		var activeSummary = overlays.activeChips.length == 0
			? "No filter chips active"
			: "Active filters: " + overlays.activeChips.join(", ");

		var choiceSummary = overlays.selectedChoices.length == 0
			? "No targets selected"
			: "Selected targets (" + overlays.selectedChoices.length + "): "
			+ overlays.selectedChoices.join(", ");

		var choiceBoxStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			padding = Insets(0.0, 4.0, 0.0, 4.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.94, 0.96, 0.99) : UiExplorer.color(0.08, 0.11, 0.17),
			radius = CornerRadii.all(6.0)
		};

		var cardChildren = [
			explorer.keyed("heading", explorer.heading("Filter Chips & ChoiceList")),
			explorer.keyed("chips-row", Row(chipViews, explorer.rowStyle(8.0))),
			explorer.keyed("chips-summary", explorer.caption(activeSummary))
		];
		if (overlays.choiceListOpen) {
			cardChildren.push(explorer.keyed("choice-wrap",
				Column([explorer.keyed("choice-list",
				ChoiceList(targetChoices, overlays.selectedChoices, true, next -> {
					overlays.selectedChoices = next;
				}, "Filter build targets...", null, 220.0))], choiceBoxStyle)));
		}
		cardChildren.push(explorer.keyed("choice-summary", explorer.caption(choiceSummary)));
		return explorer.panel("chips-choices-card", cardChildren);
	}
}

/** The navigation demo's card; its stack is the mount's own state, made when the card is first shown. */
private struct NavigationCard implements Stateful<NavigationController> implements Equatable {
	/** The kind of component it is, "navigation-card". */
	public static final Kind = StyleType("navigation-card");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):NavigationController
		return NavigationController(OverlaysPage.rootEntry(explorer.value));

	public function body(context:BuildContext, nav:NavigationController):ViewRoot
		return OverlaysPage.buildNavigationCard(explorer.value, nav).build(context);
}
