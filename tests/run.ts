import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { buildRelease } from '../build.ts';
import { runArchitectureTests } from './architecture.ts';
import { runCompatTests } from './compat.ts';
import { runCoreTests } from './core.ts';
import { runHostTests } from './hosts.ts';

async function main(): Promise<void> {
  await buildRelease();
  await runArchitectureTests();
  await runCompatTests();
  await runCoreTests();
  if (process.platform !== 'win32') {
    const temp = mkdtempSync(join(tmpdir(), 'airvoice-'));
    try {
      const bin = join(temp, 'meter');
      execFileSync('cc', ['-std=c11', '-Wall', '-Werror', 'tests/audio-meter.c', '-lm', '-o', bin]);
      execFileSync(bin);
      console.log('[PASS] Native control routing, PCM level, duration and WAV validation');
    } finally {
      rmSync(temp, { recursive: true, force: true });
    }
  }
  await runHostTests();
  console.log('\nAll template gates and host tests passed.');
}

main().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
