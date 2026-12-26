// Use the same real connected daemon and project setup as Lody's encrypted journeys.
import { randomBytes } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { once } from 'node:events';

const [root, machineId, workspaceId] = process.argv.slice(2);
const cli = join(process.cwd(), 'apps/cli-rs');
const { startDaemon } = await import(join(cli, 'parity-e2e/harness.mts'));
const { journeyDeps } = await import(join(cli, 'parity-e2e/e2ee-rig.mts'));
const bin = process.env.LODY_RUST_CLI_BIN?.trim();
if (!bin) {
  throw new Error('Missing LODY_RUST_CLI_BIN');
}
if (!process.env.ACP_BIN?.trim()) {
  throw new Error('Missing ACP_BIN');
}
const { LODY_DATA_DIR: dataDir, LODY_HOME: homeDir } = process.env;
const handle = await startDaemon({
  target: 'rust',
  rustBin: bin,
  platform: 'cloud',
  tmpRoot: root,
  homeDir,
  dataDir,
  extraEnv: process.env,
});
try {
  await journeyDeps.waitFor(
    async () => {
      const status = await journeyDeps.runDoctorJson(bin, process.env);
      const ws = status?.e2ee?.workspaces?.find(
        (row) => row.workspaceId === workspaceId,
      );
      return ws?.state === 'unlocked' && ws.allowsWrites && !ws.sealingHeld;
    },
    30000,
    500,
    'paired daemon unlock',
  );
  const acpBin = join(root, 'scripted');
  writeFileSync(
    acpBin,
    '#!/bin/sh\nexec "$ACP_BIN" --event-log "$LODY_SCRIPTED_ACP_LOG" "$@"\n',
    { mode: 0o700 },
  );
  const setup = await journeyDeps.setupMachineProjectAndScriptedAcp({
    rig: {
      workspaceId,
      acpBin,
      sandbox: { root },
      rng: { hex: (n) => randomBytes(n).toString('hex') },
    },
    run: handle.runInfo,
    machineId,
  });
  writeFileSync(join(root, 'project'), setup.repoDir);
  process.stdin.resume();
  await once(process.stdin, 'end');
} finally {
  await handle.stop({ preserveTmp: true });
}
