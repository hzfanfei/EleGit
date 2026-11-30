import { execFileSync } from "node:child_process";
import { accessSync, constants, mkdirSync, openSync, closeSync, writeFileSync } from "node:fs";
import path from "node:path";

const [tunnel, stateDir] = process.argv.slice(2);
if (process.platform !== "darwin" || !/^[a-z0-9][a-z0-9-]*$/.test(tunnel || "") || !stateDir) {
  throw new Error("用法（macOS）：node scripts/prepare-macos-companion-agents.mjs 隧道名 实例目录");
}

const state = path.resolve(stateDir);
const server = path.join(state, "current", "server");
const envFile = path.join(state, ".env");
const cpolar = path.join(state, "cpolar");
const cpolarConfig = path.join(state, "cpolar.yml");
accessSync(path.join(server, "src", "server.js"));
accessSync(path.join(server, "node_modules", "dotenv", "package.json"));
accessSync(envFile);
accessSync(cpolar, constants.X_OK);
accessSync(cpolarConfig);

const output = path.join(state, "launch-agents");
mkdirSync(output, { recursive: true, mode: 0o700 });
const jobs = [
  {
    name: "companion",
    args: [process.execPath, path.join(server, "src", "server.js")],
    cwd: server,
    environment: {
      WENXIANG_ENV_FILE: envFile,
      PATH: [path.dirname(process.execPath), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
        "/usr/sbin", "/sbin"].join(":"),
    },
  },
  {
    name: "cpolar",
    args: [cpolar, "start", tunnel, `-config=${cpolarConfig}`, "-log=stdout", "-log-level=INFO"],
    cwd: state,
  },
];

for (const { name, args, cwd, environment } of jobs) {
  const label = `io.wenxiang.elegit.${tunnel}.${name}`;
  const log = path.join(state, `${name}.log`);
  closeSync(openSync(log, "a", 0o600));
  const settings = {
    Label: label,
    ProgramArguments: args,
    WorkingDirectory: cwd,
    RunAtLoad: true,
    KeepAlive: true,
    ThrottleInterval: 5,
    ExitTimeOut: 8,
    StandardOutPath: log,
    StandardErrorPath: log,
    ...(environment ? { EnvironmentVariables: environment } : {}),
  };
  const plist = execFileSync("plutil", ["-convert", "xml1", "-o", "-", "--", "-"], {
    input: JSON.stringify(settings),
  });
  const file = path.join(output, `${label}.plist`);
  writeFileSync(file, plist, { mode: 0o644 });
  console.log(file);
}
