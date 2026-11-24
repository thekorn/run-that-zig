// Sample long-running app for trying rtz:
//   rtz start examples/sample.js --name sample
//   rtz logs sample

const interval = Number(process.env.INTERVAL_MS) || 1000;
let ticks = 0;

console.log(`sample started: pid=${process.pid} args=${JSON.stringify(process.argv.slice(2))}`);

const timer = setInterval(() => {
  ticks += 1;
  console.log(`tick ${ticks}`);
  if (ticks % 10 === 0) console.error(`stderr line at tick ${ticks}`);
}, interval);

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => {
    console.log(`received ${signal}, exiting after ${ticks} ticks`);
    clearInterval(timer);
    process.exit(0);
  });
}
