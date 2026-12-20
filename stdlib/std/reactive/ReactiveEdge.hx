package std.reactive;

/** One reusable source-to-reader dependency link. */
internal class ReactiveEdge {
	public var stamp:Int = 0;
	public var seenVersion:Int = 0;
	public var sourcePrevious:Null<ReactiveEdge>;
	public var sourceNext:Null<ReactiveEdge>;
	public var readerPrevious:Null<ReactiveEdge>;
	public var readerNext:Null<ReactiveEdge>;

	public function new(public final source:ReactiveSource, public final reader:ReactiveDependencySet,
			public final fieldBit:Int) {}
}
