/** A fixed workload the Graphics Lab runs for a benchmark, chosen by the web page. */
enum ShowcaseBenchmark:Int {
	None = -1;
	Full = 0;
	Static = 1;
	TextHeavy = 2;
	Editing = 3;
}

/** What a showcase run does beside showing the explorer or the lab: a person's session, or a test that ends itself. */
enum ShowcaseRun {
	/** Runs until the window closes. */
	Interactive;

	/** Renders this many frames, as a visual case's capture does, then ends. */
	Frames(count:Int);

	/** Walks the explorer's smoke sequence, or animates the lab, for `TEST_FRAMES` frames. */
	Smoke;

	/** The lab's first frame at time zero; for the explorer, the smoke sequence's first state for `TEST_FRAMES` frames. */
	StaticFrame;

	/** Scrolls the lists page a little each frame for `SCROLL_FRAMES` frames, with `fillerRows` rows above the list. */
	ScrollMeasure(fillerRows:Int);

	/**
	 * Shows the Styled Text page with a long paragraph of mixed runs whose styles shift by a word each frame, so each of
	 * `SCROLL_FRAMES` frames shapes, lays out and paints it again: the render-cost scene of styled text (ADR 0048).
	 */
	StyledMeasure;

	/**
	 * A seeded random walk of real input over the explorer (`ExplorerSoak`) for `frames` frames, with two memory
	 * checkpoints, and an allocation census between them written to `allocationCensus` when one is named.
	 */
	Soak(frames:Int, seed:Int, allocationCensus:Null<String>);

	/** Opens the window-chrome demo, renders it a few frames and ends with its verdict. */
	WindowChromeTest;
}

/** What a showcase run shows and does. */
class ShowcaseConfig {
	/** The Graphics Lab instead of the explorer. */
	public final graphics:Bool;

	/** What the run does. */
	public final run:ShowcaseRun;

	/** The explorer's visual case to show (`ExplorerVisualCases`), or -1. */
	public final visualCase:Int;

	/** `--page=` and `--theme=` start options the explorer applies. */
	public final startOptions:Array<String>;

	/** The lab's benchmark workload; `None` outside web benchmarks. */
	public final benchmark:ShowcaseBenchmark;

	/** The platform and graphics API the explorer names in its header. */
	public final platformLabel:String;

	/** Prints the explorer's or the lab's counters when the run ends. */
	public final printStats:Bool;

	/** A configuration of every part. */
	public function new(graphics:Bool, run:ShowcaseRun, visualCase:Int, startOptions:Array<String>,
			benchmark:ShowcaseBenchmark, platformLabel:String, printStats:Bool) {
		this.graphics = graphics;
		this.run = run;
		this.visualCase = visualCase;
		this.startOptions = startOptions;
		this.benchmark = benchmark;
		this.platformLabel = platformLabel;
		this.printStats = printStats;
	}
}
