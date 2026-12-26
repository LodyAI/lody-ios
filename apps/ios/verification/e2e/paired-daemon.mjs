// Use the same real connected daemon and project setup as Lody's encrypted journeys.
import { randomBytes } from 'node:crypto';
import { existsSync, realpathSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join, resolve } from 'node:path';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';

function expandHome(value) {
  if (value === '~') return homedir();
  if (value.startsWith('~/')) return join(homedir(), value.slice(2));
  return value;
}

export function resolveRustBinaries(
  env = process.env,
  cliDir = join(process.cwd(), 'apps/cli-rs'),
  cwd = process.cwd(),
) {
  const baseCwd = resolve(cwd);
  const resolvedCliDir = resolve(cliDir);
  const cargoTarget = (env.CARGO_TARGET_DIR || '').trim();
  let targetDebugDir;
  if (cargoTarget) {
    const expanded = expandHome(cargoTarget);
    if (isAbsolute(expanded)) {
      targetDebugDir = join(resolve(expanded), 'debug');
    } else {
      const candidates = [
        join(resolve(baseCwd, expanded), 'debug'),
        join(resolve(resolvedCliDir, expanded), 'debug'),
      ];
      targetDebugDir =
        candidates.find((dir) => existsSync(dir)) ||
        candidates[candidates.length - 1];
    }
  } else {
    targetDebugDir = join(resolvedCliDir, 'target/debug');
  }

  const cliOverride = (env.LODY_RUST_CLI_BIN || '').trim();
  const lodyBin = cliOverride
    ? resolve(baseCwd, expandHome(cliOverride))
    : join(targetDebugDir, 'lody');

  const acpOverride = (env.LODY_SCRIPTED_ACP_BIN || env.ACP_BIN || '').trim();
  let scriptedAcpBin;
  if (acpOverride) {
    scriptedAcpBin = resolve(baseCwd, expandHome(acpOverride));
  } else if (cargoTarget) {
    scriptedAcpBin = join(targetDebugDir, 'lody-scripted-acp');
  } else if (
    cliOverride &&
    existsSync(join(dirname(lodyBin), 'lody-scripted-acp'))
  ) {
    scriptedAcpBin = join(dirname(lodyBin), 'lody-scripted-acp');
  } else {
    scriptedAcpBin = join(targetDebugDir, 'lody-scripted-acp');
  }

  return { lodyBin, scriptedAcpBin };
}

async function main() {
  const [root, machineId, workspaceId] = process.argv.slice(2);
  const cli = join(process.cwd(), 'apps/cli-rs');
  const { startDaemon } = await import(join(cli, 'parity-e2e/harness.mts'));
  const { journeyDeps } = await import(join(cli, 'parity-e2e/e2ee-rig.mts'));
  const { lodyBin: bin, scriptedAcpBin } = resolveRustBinaries(
    process.env,
    cli,
    process.cwd(),
  );
  const daemonEnv = {
    ...process.env,
    LODY_RUST_CLI_BIN: bin,
    LODY_SCRIPTED_ACP_BIN: scriptedAcpBin,
    ACP_BIN: scriptedAcpBin,
  };
  const { LODY_DATA_DIR: dataDir, LODY_HOME: homeDir } = daemonEnv;
  const handle = await startDaemon({
    target: 'rust',
    rustBin: bin,
    platform: 'cloud',
    tmpRoot: root,
    homeDir,
    dataDir,
    extraEnv: daemonEnv,
  });
  try {
    await journeyDeps.waitFor(
      async () => {
        const status = await journeyDeps.runDoctorJson(bin, daemonEnv);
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
}

if (
  process.argv[1] &&
  realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))
) {
  await main();
}
