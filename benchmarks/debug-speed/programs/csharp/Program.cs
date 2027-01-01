// The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
using System;

struct Particle {
    public int id;
    public double x;
    public double y;
    public string label;
}

static class Program {
    const int Iterations = 200;

    static double clampValue(double value) {
        double limit = 1000.0;
        if (value > limit)
            return limit;
        return value;
    }

    static double weigh(Particle p, int[] samples, int i) {
        Particle snapshot = p;
        int[] window = { samples[0], samples[1], samples[2], samples[3] };
        int index = i % 4;
        string tag = "weigh";
        double raw = snapshot.x * 0.5 + window[index];
        return clampValue(raw); // BP_FRAME
    }

    static double advance(ref Particle p, int[] samples, int i) {
        Particle moved = p;
        moved.x = moved.x + 0.25;
        moved.y = moved.y + 0.5;
        double gain = weigh(moved, samples, i);
        p.x = moved.x;
        p.y = moved.y;
        return gain;
    }

    static double simulate(ref Particle p, int[] samples, int i) {
        double gain = advance(ref p, samples, i);
        double bonus = gain * 0.5;
        return bonus;
    }

    static void Main() {
        Particle particle = new Particle { id = 7, x = 1.0, y = 2.0, label = "probe" };
        int[] samples = { 3, 1, 4, 1, 5, 9, 2, 6 };
        string name = "debug-speed";
        double total = 0.0;
        int count = 0;
        for (int step = 0; step < Iterations; step++) {
            double delta = simulate(ref particle, samples, step); // BP_LOOP
            total = total + delta;
            count = count + 1;
            int squared = count * count;
            bool odd = squared % 2 == 1;
        }
        Console.WriteLine($"{name} {count} {total}");
    }
}
