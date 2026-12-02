package components;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ValueView;
import haxeon.ui.core.ViewRoot;
import pages.GraphicsPage;
import pages.OverviewPage;
import pages.TextPage;

/** The explorer's live readings a caption can show (ExplorerState.live). */
enum LiveReading {
	FrameNodes;
	SubmitWork;
	RasterCache;
	TextDiagnostics;
	TextInputStatus;
}

/**
 * A caption showing one of the explorer's live readings: a component of its own, so a new sample (UiExplorer.
 * sampleLiveReadings) builds it again and not the page it is on, which is built by the explorer's root.
 */
struct LiveCaption implements ValueView {
	final explorer:Shared<UiExplorer>;
	final reading:LiveReading;

	public function new(explorer:UiExplorer, reading:LiveReading) {
		this.explorer = new Shared(explorer);
		this.reading = reading;
	}

	public function scopeKey():Null<String>
		return "live-caption";

	public function body(context:BuildContext):ViewRoot {
		var explorer = this.explorer.value;
		var text = switch reading {
			case FrameNodes: OverviewPage.frameNodesText(explorer);
			case SubmitWork: GraphicsPage.submitWorkText(explorer);
			case RasterCache: GraphicsPage.rasterCacheText(explorer);
			case TextDiagnostics: TextPage.diagnosticsText(explorer);
			case TextInputStatus: TextPage.textInputStatus(explorer);
		};
		return @:privateAccess ShowcaseKit.caption(text).build(context);
	}
}
