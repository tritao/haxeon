import CodePalette;
import EditorOverlays.ClickableRow;
import LspModels.DiagnosticLevel;
import LspModels.OutputLineKind;
import PlaygroundFile.PanelTab;
import PlaygroundNavigation;
import PlaygroundState;
import PreviewSurface;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.Length;
import haxeon.ui.Rect;
import haxeon.ui.StyledText;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.SelectionArea;
import haxeon.ui.widgets.text.Text;

/**
 * Side and embed-bottom panels for the Haxeon web playground:
 * Output (with single cross-line selectable `StyledText`), IR, Docs, Preview, Problems tray, and Wasm artifact bar.
 */
class PlaygroundSidePanel {
	public static function buildSidePanel(app:PlaygroundState, palette:CodePalette):View {
		final panelStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.gutterBg
		};

		final tabBarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			padding = Insets(10.0, 6.0, 10.0, 6.0),
			childGap = 6.0,
			background = palette.toolbarBg
		};

		final refCount = app.nav.references.length;
		final refsLabel = refCount > 0 ? 'Refs ($refCount)' : "Refs";
		final tabItems:Array<Keyed> = [Keyed("tab-output", Button("Output",
			onClick: () -> {
				app.activeTab = Output;
			},
				variant: ButtonVariant.Secondary,
				selected: app.activeTab == Output,
				styleId: "tab-output")),
				Keyed("tab-docs", Button("Docs",
				onClick: () -> {
			app.activeTab = Docs;
			app.requestCursorDocs();
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Docs,
			styleId: "tab-docs")),
			Keyed("tab-refs", Button(refsLabel,
			onClick: () -> {
			app.activeTab = Refs;
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Refs,
			styleId: "tab-refs")),
			Keyed("tab-ir", Button("IR",
			onClick: () -> {
			app.activeTab = Ir;
			app.requestIrIfNeeded();
		},
			variant: ButtonVariant.Secondary,
			selected: app.activeTab == Ir,
			styleId: "tab-ir"))];
		if (app.preview.active) {
			tabItems.push(Keyed("tab-preview", Button("Preview",
				onClick: () -> {
					app.activeTab = Preview;
				},
					variant: ButtonVariant.Secondary,
					selected: app.activeTab == Preview,
					styleId: "tab-preview")));
		}

		final tabBar = Row(tabItems, tabBarStyle);

		final panelBody:View = switch app.activeTab {
			// Not scrolled at the outer level: Preview fills its body, while Output and IR pin their action headers.
			case Preview: buildPreviewPanel(app, palette);
			case Output: buildOutputPanel(app, palette);
			case Ir: buildIrPanel(app, palette);
			case Docs: ScrollView(buildDocsBody(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true);
			case Refs: ScrollView(PlaygroundNavigation.buildReferencesBody(palette,
				app.nav.referencesSymbol,
				app.nav.referencesLoading,
				app.nav.references,
				() -> app.requestReferences(),
				idx -> app.jumpToReference(idx)),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true);
		};

		return Column([
			Keyed("panel-tabs", tabBar),
			Keyed("panel-div", Divider()),
			Keyed("panel-body", panelBody),
			Keyed("problems-div", Divider()),
			Keyed("problems-tray", buildProblemsTray(app, palette))
		], panelStyle);
	}

	/** The preview's controls over the program's frame: drawn here, or by the page's frame over this area. */
	public static function buildPreviewPanel(app:PlaygroundState, palette:CodePalette):View {
		final header = Row([
			Keyed("pv-status", Text(app.preview.status,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("pv-restart", Button("Restart",
				onClick: () -> app.preview.restart(),
				variant: ButtonVariant.Secondary,
				styleId: "pv-restart")),
			Keyed("pv-close", Button("Close",
				onClick: () -> app.closePreview(),
				variant: ButtonVariant.Secondary,
				styleId: "pv-close"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0,
			padding = Insets(10.0, 4.0, 10.0, 4.0),
			background = palette.gutterBg
		});
		final content:Array<Keyed> = app.preview.inCanvas && app.preview.frame != null
			? [Keyed("pv-frame", PreviewSurface(app))]
			: [];
		final stage = ResolvedTracker(Column(content, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.editorBg
		}), rect -> app.preview.setRect(app, rect));
		return Column([
			Keyed("pv-header", header),
			Keyed("pv-div", Divider()),
			Keyed("pv-stage", stage)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
	}

	public static function buildEmbedBottomPanel(app:PlaygroundState, palette:CodePalette):View {
		final errs = app.workspace.errorCount();
		final warns = app.workspace.warningCount();
		final statusText = errs > 0
			? (errs == 1 ? "1 error" : '$errs errors')
			: (warns > 0 ? '$warns warn' : app.runStatus);
		final statusColor = errs > 0
			? palette.errorColor
			: (warns > 0 ? palette.warningColor : palette.muted);
		final chevron = app.outputCollapsed ? "▸" : "▾";
		final header = ClickableRow(Row([
			Keyed("em-out-lbl", Text("Output", null, palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("em-out-status", Text(statusText,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				statusColor,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))),
			Keyed("em-out-toggle", Text(chevron, null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(30.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(10.0, 0.0, 10.0, 0.0),
			background = palette.toolbarBg
		}), () -> app.toggleEmbedOutput(), CursorShape.Hand);

		if (app.outputCollapsed)
			return header;

		final body:View = switch app.activeTab {
			case Refs: ScrollView(PlaygroundNavigation.buildReferencesBody(palette,
				app.nav.referencesSymbol,
				app.nav.referencesLoading,
				app.nav.references,
				() -> app.requestReferences(),
				idx -> app.jumpToReference(idx)),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true);
			default: buildEmbedOutputPanel(app, palette);
		};
		return Column([
			Keyed("em-hdr", header),
			Keyed("em-div", Divider()),
			Keyed("em-body", body)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			background = palette.gutterBg
		});
	}

	static function buildProblemsTray(app:PlaygroundState, palette:CodePalette):View {
		final problems = app.workspace.allProblems();
		final errs = app.workspace.errorCount();
		final warns = app.workspace.warningCount();
		final expanded = app.problemsExpanded();

		final countLabel = if (problems.length == 0) {
			"0 issues";
		} else if (errs > 0 && warns > 0) {
			'$errs err · $warns warn';
		} else if (errs > 0) {
			errs == 1 ? "1 error" : '$errs errors';
		} else {
			warns == 1 ? "1 warning" : '$warns warnings';
		};
		final badgeColor = errs > 0 ? palette.errorColor : (warns > 0 ? palette.warningColor : palette.successColor);
		final chevron = expanded ? "▾" : "▸";

		final header = ClickableRow(Row([
			Keyed("prob-title", Text("Problems", null, palette.text,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("prob-count", Text(countLabel, null, badgeColor,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))),
			Keyed("prob-spacer", Spacer()),
			Keyed("prob-toggle", Text(chevron, null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0), wrap: TextWrap.None)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(10.0, 6.0, 10.0, 6.0),
			background = palette.toolbarBg
		}), () -> app.toggleProblemsTray());

		if (!expanded)
			return header;

		final trayHeight = problems.length == 0 ? 48.0
			: (problems.length == 1 ? 94.0 : (problems.length == 2 ? 164.0 : 216.0));
		return Column([
			Keyed("prob-hdr", header),
			Keyed("prob-hdr-div", Divider()),
			Keyed("prob-scroll", ScrollView(buildProblemsBody(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(trayHeight)},
				ScrollAxis.Vertical,
				controller: app.problemsScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			background = palette.gutterBg
		});
	}

	static function buildWasmArtifactBar(app:PlaygroundState, palette:CodePalette, prefix:String):View {
		final hasWasm = app.hasWasm();
		final sizeText = hasWasm ? app.wasmSizeLabel() : "No .wasm yet";
		return Row([
			Keyed('$prefix-wasm-size', Text(sizeText,
				LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true},
				hasWasm ? palette.text : palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.0), wrap: TextWrap.None),
				selectable: true)),
			Keyed('$prefix-wasm-dl', Button("Download .wasm",
				onClick: () -> app.downloadWasm(),
				enabled: hasWasm,
				variant: ButtonVariant.Secondary,
				styleId: '$prefix-wasm-dl'))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0,
			padding = Insets(8.0, 4.0, 6.0, 4.0),
			background = palette.editorBg,
			radius = CornerRadii.all(5.0)
		});
	}

	static function buildOutputPanel(app:PlaygroundState, palette:CodePalette):View {
		final topRow = Row([
			Keyed("out-title", Text("Console", null, palette.muted,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("out-hdr-spacer", Spacer()),
			Keyed("out-copy", Button("Copy",
				onClick: () -> app.copyOutput(),
				enabled: app.hasCopyableOutput(),
				variant: ButtonVariant.Secondary,
				styleId: "out-copy")),
			Keyed("out-clear", Button("Clear",
				onClick: () -> app.clearOutput(),
				variant: ButtonVariant.Secondary,
				styleId: "out-clear"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		});
		final header = Column([
			Keyed("out-top", topRow),
			Keyed("out-wasm", buildWasmArtifactBar(app, palette, "out"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 7.0, 10.0, 7.0),
			childGap = 6.0,
			background = palette.gutterBg
		});
		return Column([
			Keyed("out-panel-hdr", header),
			Keyed("out-panel-div", Divider()),
			Keyed("out-panel-scroll", ScrollView(buildOutputLines(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
	}

	static function buildEmbedOutputPanel(app:PlaygroundState, palette:CodePalette):View {
		final hasWasm = app.hasWasm();
		final actions:Array<Keyed> = [
			Keyed("em-out-title", Text("Console", null, palette.muted,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None)))
		];
		if (hasWasm) {
			actions.push(Keyed("em-wasm-size", Text(app.wasmSizeLabel(), null, palette.muted,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(11.5), wrap: TextWrap.None))));
		}
		actions.push(Keyed("em-out-spacer", Spacer()));
		actions.push(Keyed("em-out-copy", Button("Copy",
			onClick: () -> app.copyOutput(),
			enabled: app.hasCopyableOutput(),
			variant: ButtonVariant.Secondary,
			styleId: "em-out-copy")));
		actions.push(Keyed("em-out-clear", Button("Clear",
			onClick: () -> app.clearOutput(),
			variant: ButtonVariant.Secondary,
			styleId: "em-out-clear")));
		if (hasWasm) {
			actions.push(Keyed("em-wasm-dl", Button("Download .wasm",
				onClick: () -> app.downloadWasm(),
				variant: ButtonVariant.Secondary,
				styleId: "em-wasm-dl")));
		}
		final header = Row(actions, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0,
			padding = Insets(10.0, 5.0, 10.0, 5.0),
			background = palette.gutterBg
		});
		return Column([
			Keyed("em-out-bar", header),
			Keyed("em-out-div", Divider()),
			Keyed("em-out-scroll", ScrollView(buildOutputLines(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
	}

	/**
	 * Renders all console output lines inside one selectable `StyledText` so users can drag-select
	 * seamlessly across stdout, stderr, and system lines while allocating a single text node.
	 */
	static function buildOutputLines(app:PlaygroundState, palette:CodePalette):View {
		final containerStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 12.0)
		};
		if (app.outputLines.length == 0)
			return Column([], containerStyle);

		var styled = StyledText.of();
		for (i in 0...app.outputLines.length) {
			if (i > 0)
				styled = styled.plain("\n");
			final entry = app.outputLines[i];
			final color = switch entry.kind {
				case Stdout: palette.text;
				case Stderr: palette.errorColor;
				case System: palette.muted;
			};
			if (!entry.text.isEmpty())
				styled = styled.styled(entry.text, TextStyleOverride.foreground(color));
		}
		return Column([
			Keyed("out-text", Text(styled,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.text,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(13.0),
				wrap: TextWrap.WordCharacter, lineHeight: Length.px(20.0)),
				selectable: true))
		], containerStyle);
	}

	static function buildProblemsBody(app:PlaygroundState, palette:CodePalette):View {
		final problems = app.workspace.allProblems();
		if (problems.length == 0) {
			return Column([
				Keyed("no-problems", Text("No problems detected across workspace.",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.successColor,
					TextStyleOverride(fontSize: Length.px(13.0)),
					selectable: true))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 10.0, 12.0, 12.0)
			});
		}
		final rows:Array<Keyed> = [];
		for (i in 0...problems.length) {
			final p = problems[i];
			final d = p.diagnostic;
			final sevColor = d.severity == Error ? palette.errorColor : palette.warningColor;
			final prefix = d.severity == Error ? "ERROR" : "WARN";
			final header = '$prefix ${d.code}  (${p.path}:${d.line + 1}:${d.column + 1})';
			final cardStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(10.0, 8.0, 10.0, 8.0),
				childGap = 3.0,
				background = palette.editorBg,
				radius = CornerRadii.all(5.0)
			};
			final targetFile = p.fileIndex;
			final targetOffset = d.start;
			final targetEnd = d.end;
			final headerRow = Row([
				Keyed("hdr", Text(header, LayoutStyle {width = LayoutAxis.grow()}, sevColor,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0)))),
				Keyed("fix", Button("Fix",
					onClick: () -> app.requestQuickFixForProblem(targetFile, targetOffset, targetEnd),
					variant: ButtonVariant.Secondary))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center,
				childGap = 6.0
			});
			final card = Column([
				Keyed("hdr-row", headerRow),
				Keyed("msg", Text(d.message, LayoutStyle {width = LayoutAxis.grow()}, palette.text,
					TextStyleOverride(fontSize: Length.px(13.0), wrap: TextWrap.WordCharacter),
					selectable: true))
			], cardStyle);
			rows.push(Keyed('prob-$i', ClickableRow(card, () -> app.jumpToProblem(targetFile, targetOffset))));
		}
		return Column(rows, LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 10.0, 10.0, 12.0),
			childGap = 8.0
		});
	}

	static function buildDocsBody(app:PlaygroundState, palette:CodePalette):View {
		if (app.cursorDocs.isEmpty()) {
			return SelectionArea(Column([
				Keyed("docs-empty-title", Text("Cursor Documentation",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.text,
					TextStyleOverride(fontSize: Length.px(13.5)))),
				Keyed("docs-empty-hint",
					Text("Move the cursor onto any Haxeon type, method, field, or variable to inspect its signature and documentation live.",
					LayoutStyle {width = LayoutAxis.grow()},
					palette.muted,
					TextStyleOverride(fontSize: Length.px(12.5), wrap: TextWrap.WordCharacter)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 12.0, 12.0, 12.0),
				childGap = 6.0
			}), LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit()
			});
		}

		final title = !app.cursorDocsSymbol.isEmpty() ? app.cursorDocsSymbol : "Symbol Info";
		return SelectionArea(Column([
			Keyed("docs-sym", Text(title,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.accent,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(13.5)))),
			Keyed("docs-card", Column([
				Keyed("docs-content", Text(app.cursorDocs,
					LayoutStyle {width = LayoutAxis.grow()},
					palette.text,
					TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.5),
					wrap: TextWrap.WordCharacter)))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(10.0, 10.0, 10.0, 10.0),
				background = palette.editorBg,
				radius = CornerRadii.all(6.0)
			}))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 12.0),
			childGap = 8.0
		}), LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit()
		});
	}

	static function buildIrPanel(app:PlaygroundState, palette:CodePalette):View {
		final topRow = Row([
			Keyed("ir-title", Text("Optimized SSA IR", null, palette.muted,
				TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None))),
			Keyed("ir-hdr-spacer", Spacer()),
			Keyed("ir-copy", Button("Copy",
				onClick: () -> app.copyIr(),
				enabled: !app.irText.isEmpty(),
				variant: ButtonVariant.Secondary,
				styleId: "ir-copy"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 6.0
		});
		final header = Column([
			Keyed("ir-top", topRow),
			Keyed("ir-wasm", buildWasmArtifactBar(app, palette, "ir"))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(10.0, 7.0, 10.0, 7.0),
			childGap = 6.0,
			background = palette.gutterBg
		});
		return Column([
			Keyed("ir-panel-hdr", header),
			Keyed("ir-panel-div", Divider()),
			Keyed("ir-panel-scroll", ScrollView(buildIrBody(app, palette),
				LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
				ScrollAxis.Vertical,
				controller: app.outputScroll,
				fillViewport: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
	}

	static function buildIrBody(app:PlaygroundState, palette:CodePalette):View {
		if (app.irText.isEmpty()) {
			final msg = app.irLoading
				? "Compiling workspace to inspect Haxeon's optimized SSA IR…"
				: "Click Run (or open IR) to inspect Haxeon's optimized SSA IR for your types and functions.";
			return Column([
				Keyed("ir-empty", Text(msg,
					LayoutStyle {width = LayoutAxis.grow()},
					palette.muted,
					TextStyleOverride(fontSize: Length.px(13.0), wrap: TextWrap.WordCharacter),
					selectable: true))
			], LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				padding = Insets(12.0, 12.0, 12.0, 12.0)
			});
		}
		return Column([
			Keyed("ir-code", Text(app.irText,
				LayoutStyle {width = LayoutAxis.grow()},
				palette.text,
				TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(12.0),
				wrap: TextWrap.WordCharacter),
				selectable: true))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(12.0, 10.0, 12.0, 14.0)
		});
	}
}

/** Reports a child's resolved viewport rect: popups anchor to it, and the page places the preview frame by it. */
class ResolvedTracker implements View {
	final onRect:(Rect) -> Void;

	public function new(final child:View, escaping onRect:(Rect) -> Void) {
		this.onRect = onRect;
	}

	public function build(context:BuildContext):ViewRoot {
		final mod = RootModifier();
		mod.onResolved(item -> onRect(item.viewportBounds()));
		return context.build(child, mod);
	}
}
