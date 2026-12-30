function evalA(i, j) {
  return 1.0 / (((i + j) * (i + j + 1)) / 2 + i + 1);
}

function evalATimesU(n, u, au) {
  for (let i = 0; i < n; i++) {
    let sum = 0.0;
    for (let j = 0; j < n; j++) {
      sum += evalA(i, j) * u[j];
    }
    au[i] = sum;
  }
}

function evalAtTimesU(n, u, au) {
  for (let i = 0; i < n; i++) {
    let sum = 0.0;
    for (let j = 0; j < n; j++) {
      sum += evalA(j, i) * u[j];
    }
    au[i] = sum;
  }
}

const n = process.argv.length > 2 ? parseInt(process.argv[2], 10) : 100;
const u = new Float64Array(n);
const v = new Float64Array(n);
const w = new Float64Array(n);
for (let i = 0; i < n; i++) {
  u[i] = 1.0;
}

for (let i = 0; i < 10; i++) {
  evalATimesU(n, u, w);
  evalAtTimesU(n, w, v);
  evalATimesU(n, v, w);
  evalAtTimesU(n, w, u);
}

let vBv = 0.0;
let vv = 0.0;
for (let i = 0; i < n; i++) {
  vBv += u[i] * v[i];
  vv += v[i] * v[i];
}
console.log(Math.sqrt(vBv / vv).toFixed(9));
