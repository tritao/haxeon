// A typedef without type parameters naming a class, in a module declaring nothing else, is another name for the class in
// every use: extended, constructed, its statics read and called, imported, caught.
import othernames.Figure;

class Triangle extends Figure {
	public function new() {
		super(3);
	}
}

function main():Int {
	var triangle = new Triangle();
	var shape:othernames.Shape = triangle;
	var square = Figure.square();
	var caught = 0;
	try {
		throw new Figure(5);
	} catch (figure:Figure) {
		caught = figure.sides;
	}
	// 3 + 4 + 5 + made (triangle, square, thrown) 3 + 27
	return shape.sides + square.sides + caught + Figure.made + 27;
}
