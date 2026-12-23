typedef Settings = {
	name:String,
	width:Int,
	?title:String
};

function resized(settings:Settings, width:Int):Settings
	return settings with {width: width};

function update(settings:Settings, frame:Frame):Settings {
	final wide = settings with {width: 10, title: "wide"};
	final moved = frame with {origin: frame.origin with {x: 2}, settings: wide with {title: null}};
	apply(settings with {name: "a"}, item -> item with {done: true});
	final described = settings with {
		name: "a settings record with a long name",
		width: 1200,
		title: "a title that is long"
	};
	var with = {with: 3};
	with = with with {with: 4};
	with.with(with.with);
	return make().settings with {} with {name: moved.settings.name};
}
