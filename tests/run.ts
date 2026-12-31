import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { createServer } from 'node:http';
import { checkDictation } from '../scripts/check-dictation.ts';

async function main(): Promise<void> {
  const files = readdirSync('src', {recursive:true, encoding:'utf8'});
  assert(!files.some(file => /\.[jt]s$/i.test(file)));
  for (const file of ['scripts/package-ios.sh', 'src/native/daemon/Makefile', 'src/native/daemon/main.m']) {
    assert.doesNotMatch(readFileSync(file, 'utf8'), /JavaScriptCore|JSContext|JS_BUNDLE|bundle\.js/);
  }
  let mode = 'idle';
  let empty = false;
  let cancels = 0;
  const server = createServer((req, res) => {
    if (req.url === '/start') mode = 'recording';
    if (req.url === '/stop') mode = 'idle';
    if (req.url === '/cancel') cancels++;
    res.end(JSON.stringify({enabled:true, mode, status:req.url === '/start' ? mode : 'ok', text:empty ? '' : '听写'}));
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  try {
    const addr = server.address();
    assert(addr && typeof addr === 'object');
    assert.equal(await checkDictation(addr.port, 1), 2);
    empty = true;
    await assert.rejects(checkDictation(addr.port, 1), /No speech/);
    assert.equal(cancels, 0);
  } finally {
    server.close();
  }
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

  console.log('\nNative packaging and diagnostic checks passed.');
}

main().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
