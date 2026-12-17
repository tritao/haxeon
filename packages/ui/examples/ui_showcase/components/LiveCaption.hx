package components;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;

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
struct LiveCaption implements Component implements Equatable {
	final explorer:Shared<UiExplorer>;
	final reading:LiveReading;

	public function new(explorer:UiExplorer, reading:LiveReading) {
		this.explorer = new Shared(explorer);
		this.reading = reading;
	}

	public function scopeKey():String
		return "live-caption";

	public function body(context:BuildContext):ViewRoot {
		var live = explorer.value.state.live;
		var text = switch reading {
			case FrameNodes: live.frameNodes;
			case SubmitWork: live.submitWork;
			case RasterCache: live.rasterCache;
			case TextDiagnostics: live.textDiagnostics;
			case TextInputStatus: live.textInputStatus;
		};
		return @:privateAccess ShowcaseKit.caption(text).build(context);
	}
}
