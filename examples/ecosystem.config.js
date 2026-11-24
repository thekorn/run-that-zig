// rtz start examples/ecosystem.config.js
// rtz start examples/ecosystem.config.js --env production
module.exports = {
  apps: [
    {
      name: "sample",
      script: "sample.js",
      cwd: __dirname,
      args: "foo bar",
      env: {
        INTERVAL_MS: 1000,
      },
      env_production: {
        INTERVAL_MS: 5000,
      },
    },
  ],
};
