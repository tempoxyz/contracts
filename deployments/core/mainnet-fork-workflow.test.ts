import { execFileSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "vitest";

const workflow = readFileSync(
  new URL("../../.github/workflows/mainnet-fork.yml", import.meta.url),
  "utf8",
);

/** Runs the fork step's script with stub commands first on PATH, returning its output and summary. */
function run(stubs: Record<string, string>) {
  const dir = mkdtempSync(join(tmpdir(), "mainnet-fork-"));
  for (const [command, body] of Object.entries(stubs)) {
    writeFileSync(join(dir, command), `#!/usr/bin/env bash\n${body}\n`);
    chmodSync(join(dir, command), 0o755);
  }
  const summary = join(dir, "summary");
  writeFileSync(summary, "");
  const start =
    workflow.indexOf("        run: |\n") + "        run: |\n".length;
  const script = workflow
    .slice(start)
    .split("\n")
    .filter((line) => line.startsWith("          ") || line === "")
    .map((line) => line.slice(10))
    .join("\n");
  const stdout = execFileSync("bash", ["-c", script], {
    encoding: "utf8",
    env: {
      ...process.env,
      FORK_URL: "https://rpc.example",
      GITHUB_STEP_SUMMARY: summary,
      PATH: `${dir}:${process.env.PATH}`,
    },
    stdio: "pipe",
  });
  return { stdout, summary: readFileSync(summary, "utf8") };
}

/** A curl stub answering the two RPC reads the step makes. */
const curl = (schedule: string, block = '{"result":"0x10"}') =>
  `case "$*" in *tempo_forkSchedule*) echo '${schedule}' ;; *) echo '${block}' ;; esac`;
const forge = 'echo "forge $* FORK_BLOCK=$FORK_BLOCK"';

describe("mainnet-fork workflow", () => {
  test("runs nightly and by hand from main, outside the required checks", () => {
    expect(workflow).toMatch(
      /^on:\n {2}schedule:\n {4}- cron: '[^']+'\n {2}workflow_dispatch:\n/m,
    );
    expect(workflow).toContain("if: github.ref == 'refs/heads/main'");
    expect(workflow).toMatch(/^permissions: \{\}$/m);
    expect(
      readFileSync(
        new URL("../../.github/workflows/pull-request.yml", import.meta.url),
        "utf8",
      ),
    ).not.toContain("mainnet-fork");
  });

  test("reads the public RPC with no secret and writes nothing", () => {
    expect(workflow).toContain("FORK_URL: https://rpc.tempo.xyz");
    expect(workflow).not.toMatch(
      /secrets\.|environment:|PRIVATE_KEY|contents: write/,
    );
    expect(workflow.match(/: write$/gm)).toEqual([": write"]);
    expect(workflow).toContain("persist-credentials: false");
    expect(workflow).toMatch(
      /steps:\n {6}- name: Secure runner\n {8}uses: tempoxyz\/gh-actions\/actions\/secure-runner@[0-9a-f]{40} /,
    );
  });

  test("runs the fork tests at one block under mainnet's active hardfork", () => {
    const { stdout, summary } = run({
      curl: curl('{"result":{"active":"T13"}}'),
      forge,
    });
    expect(stdout).toContain(
      "forge test --match-path test/earn/engines/*/*Fork.t.sol --hardfork tempo:T13 FORK_BLOCK=16\n",
    );
    expect(summary).toContain(
      "FORK_BLOCK=16 forge test --match-path 'test/earn/engines/*/*Fork.t.sol' --hardfork tempo:T13",
    );
  });

  test("refuses a malformed schedule or block number", () => {
    expect(() => run({ curl: curl('{"result":{}}'), forge })).toThrow();
    expect(() =>
      run({ curl: curl('{"result":{"active":"T13; true"}}'), forge }),
    ).toThrow();
    expect(() => run({ curl: curl("not json"), forge })).toThrow();
    expect(() =>
      run({
        curl: curl('{"result":{"active":"T13"}}', '{"result":"16; true"}'),
        forge,
      }),
    ).toThrow();
    // Block 0 and values past shell arithmetic would fork the latest block instead of a pinned one.
    for (const block of ["0x0", "0x00", `0x${"f".repeat(16)}`])
      expect(() =>
        run({
          curl: curl('{"result":{"active":"T13"}}', `{"result":"${block}"}`),
          forge,
        }),
      ).toThrow();
  });

  test("names the pin to update when Foundry does not know the hardfork", () => {
    const rejecting =
      'if [[ "$*" == *--help* ]]; then exit 2; fi\necho "forge $*"';
    let stderr = "";
    try {
      run({ curl: curl('{"result":{"active":"T99"}}'), forge: rejecting });
    } catch (error) {
      stderr = String((error as { stderr: string }).stderr);
    }
    expect(stderr).toContain("does not know mainnet's active hardfork T99");
    expect(stderr).toContain(".github/actions/setup/action.yml");
  });
});
