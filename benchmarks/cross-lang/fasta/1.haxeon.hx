/*
	The Computer Language Benchmarks Game
	http://shootout.alioth.debian.org/
	contributed by Ian Martins
	modified by hanabi1224
 */
#if !wasm
import std.process.Environment;
#end
import runtime.NumberText;
import std.bytes.Bytes;
import std.io.Stdio;

class App {
	static function main() {
		var nn = NumberText.parseIntPrefix(Environment.arguments()[0]);
		var fasta = new Fasta();
		fasta.run(nn);
	}
}

class Fasta {
	private static inline var WIDTH = 60;
	private final output = Stdio.stdout();
	private final buffer = Bytes.alloc((WIDTH + 1) * 1024);
	private var used = 0;

	private var rnd:Int;

	private var aluChar:String;

	private var iubChar:String;
	private var iubProb:Array<Float>;

	private var homosapiensChar:String;
	private var homosapiensProb:Array<Float>;

	public function new() {
		rnd = 42;

		aluChar = 'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG' + 'GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA'
			+ 'CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT'
			+ 'ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA' + 'GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG'
			+ 'AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC'
			+ 'AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA';

		iubChar = 'acgtBDHKMNRSVWY';
		iubProb = [
			0.27, 0.12, 0.12, 0.27, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02
		];

		homosapiensChar = 'acgt';
		homosapiensProb = [0.3029549426680, 0.1979883004921, 0.1975473066391, 0.3015094502008];
	}

	public function run(nn:Int):Void {
		output.writeText('>ONE Homo sapiens alu\n').unwrap();
		repeatFasta(aluChar, nn * 2);

		output.writeText('>TWO IUB ambiguity codes\n').unwrap();
		randomFasta(iubChar, iubProb, nn * 3);

		output.writeText('>THREE Homo sapiens frequency\n').unwrap();
		randomFasta(homosapiensChar, homosapiensProb, nn * 5);
		output.flush().unwrap();
	}

	private function writeBuffer():Void {
		if (used > 0) {
			output.write(buffer, 0, used).unwrap();
			used = 0;
		}
	}

	private function endLine(count:Int):Void {
		used += count;
		buffer.set(used++, 10);
		if (used == buffer.length)
			writeBuffer();
	}

	public function repeatFasta(src:String, nn:Int):Void {
		// The repeat is longer than a line. A second copy covers lines that wrap.
		var sequence = Bytes.ofString(src + src);
		var length = Bytes.ofString(src).length;
		var offset = 0;
		while (nn > 0) {
			var count = nn < WIDTH ? nn : WIDTH;
			buffer.blit(used, sequence, offset, count);
			endLine(count);
			offset = (offset + count) % length;
			nn -= count;
		}
		writeBuffer();
	}

	public function randomFasta(tableChar:String, tableProb:Array<Float>, nn:Int):Void {
		var probList = makeCumulative(tableProb);
		var table = Bytes.ofString(tableChar);
		var codes = [for (i in 0...table.length) table.get(i)];
		while (nn > 0) {
			var count = nn < WIDTH ? nn : WIDTH;
			for (i in 0...count) {
				var item = genRandom();
				var pick = 0;
				while (pick < probList.length - 1 && item >= probList[pick])
					pick++;
				buffer.set(used + i, codes[pick]);
			}
			endLine(count);
			nn -= count;
		}
		writeBuffer();
	}

	private function genRandom():Float {
		rnd = (rnd * 3877 + 29573) % 139968;
		return rnd / 139968;
	}

	private function makeCumulative(tableProb:Array<Float>):Array<Float> {
		var probList = new Array<Float>();
		var prob = 0.0;
		for (ii in 0...tableProb.length) {
			prob += tableProb[ii];
			probList.push(prob);
		}
		return probList;
	}
}
