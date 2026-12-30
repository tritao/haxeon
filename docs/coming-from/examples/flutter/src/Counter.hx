var count = 0;

function view():View {
	return Column([
		Keyed("count", Text('Count: $count')),
		Keyed("inc", Button("Increment", onClick: () -> count++))
	]);
}
