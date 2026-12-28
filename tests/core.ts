import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import type { AudioPort } from '../src/port/audio-port.ts';
import type { HttpRequest } from '../src/port/http-port.ts';
import type { StoragePort } from '../src/port/storage-port.ts';
import type { TlsClientPort, TlsClientRequest } from '../src/port/tls-port.ts';
import {
  decodeBase64Utf8,
  encodeUtf8Base64,
  joinPosixPath,
  parseQueryParam,
  sanitizeFileName
} from '../src/shared/codec.ts';
import {
  createDictationService,
  matchWakeInstruction,
  normalizeDictationText
} from '../src/core/dictation.ts';
import { createAppRouter } from '../src/core/router.ts';
import { startAppSession } from '../src/core/session.ts';

function createMemoryStorage(root = '/mem'): StoragePort & { files: Map<string, Buffer> } {
  const files = new Map<string, Buffer>();
  return {
    files,
    baseDir: () => root,
    stat: p => {
      const data = files.get(p);
      if (!data) return { exists: false, isDirectory: false, isFile: false, size: 0, mtimeMs: 0 };
      return { exists: true, isDirectory: false, isFile: true, size: data.length, mtimeMs: 1700000000000 };
    },
    listDir: dir => {
      const prefix = dir.replace(/\/+$/, '') + '/';
      const out = [];
      for (const [k, v] of files.entries()) {
        if (k.startsWith(prefix)) {
          out.push({ name: k.slice(prefix.length), size: v.length, mtimeMs: 1700000000000, isDirectory: false });
        }
      }
      return out.sort((a, b) => a.name.localeCompare(b.name));
    },
    readBase64: p => files.get(p)?.toString('base64') ?? null,
    writeBase64: (p, b64, append) => {
      const chunk = Buffer.from(b64, 'base64');
      const prev = append ? files.get(p) : undefined;
      files.set(p, prev ? Buffer.concat([prev, chunk]) : chunk);
      return true;
    },
    mkdirp: () => true,
    remove: p => files.delete(p),
    moveFile: (src, dst, append) => {
      const chunk = files.get(src);
      if (!chunk) return false;
      files.delete(src);
      const prev = append ? files.get(dst) : undefined;
      files.set(dst, prev ? Buffer.concat([prev, chunk]) : chunk);
      return true;
    }
  };
}

function makeReq(partial: Partial<HttpRequest>): HttpRequest {
  return {
    method: 'GET',
    url: '/',
    path: '/',
    query: '',
    headers: {},
    bodyText: '',
    remoteAddress: '127.0.0.1',
    ...partial
  };
}

export async function runCoreTests(): Promise<void> {
  // 1. Codec & sanitizer unit tests
  const sample = '你好 iOS 7 JSC 🚀 <script>';
  assert.equal(decodeBase64Utf8(encodeUtf8Base64(sample)), sample);
  assert.equal(decodeBase64Utf8(Buffer.from(sample, 'utf8').toString('base64')), sample);
  assert.equal(parseQueryParam('?name=%E6%B5%8B%E8%AF%95+1.txt&append=1', 'name'), '测试 1.txt');
  assert.equal(parseQueryParam('name=a&append=1', 'append'), '1');
  assert.equal(sanitizeFileName('../../evil:name?.txt '), 'evil_name_.txt');
  assert.equal(sanitizeFileName('CON.txt'), '_CON.txt');
  assert.equal(joinPosixPath('/var/mobile/data/', '/a.txt'), '/var/mobile/data/a.txt');

  // 2. Wake-prefix & ASR normalization tests
  assert.equal(normalizeDictationText('<|zh|><|NEUTRAL|><|Speech|> 今天天气真不错 '), '今天天气真不错');
  const w1 = matchWakeInstruction('翻译成英文：你好世界', ['问一下', '翻译成英文', '润色']);
  assert.equal(w1.matched, true);
  assert.equal(w1.prefix, '翻译成英文');
  assert.equal(w1.instruction, '你好世界');
  const w2 = matchWakeInstruction('普通听写输入', ['问一下', '翻译成英文', '润色']);
  assert.equal(w2.matched, false);

  // 3. Dictation service + Core router tests (/start, /stop, /cancel, /health, proxy, items)
  const storage = createMemoryStorage('/mem/data');
  const logs: string[] = [];
  const releasedHandles: string[] = [];
  let isRec = false;
  let nextAsrText = '<|zh|>普通听写上屏文本';
  const outboundCalls: TlsClientRequest[] = [];

  const mockAudio: AudioPort = {
    startRecording: () => {
      isRec = true;
      return { ok: true };
    },
    stopRecording: () => {
      if (!isRec) return { ok: false, wavHandle: '', byteLength: 0, durationMs: 0, error: 'not recording' };
      isRec = false;
      return { ok: true, wavHandle: 'wav-mem-1', byteLength: 32044, durationMs: 1000 };
    },
    cancelRecording: () => {
      isRec = false;
      return true;
    },
    releaseWav: h => {
      releasedHandles.push(h);
    }
  };

  const mockTls: TlsClientPort = {
    readConfig: () => ({
      asrUrl: 'https://api.siliconflow.cn/v1/audio/transcriptions',
      asrApiKey: 'sk-asr-test',
      asrModel: 'FunAudioLLM/SenseVoiceSmall',
      llmUrl: 'https://api.deepseek.com/chat/completions',
      llmApiKey: 'sk-llm-test',
      llmModel: 'deepseek-chat',
      wakePrefixes: ['问一下', '翻译成英文', '润色']
    }),
    request: req => {
      outboundCalls.push(req);
      if (req.multipartAudio) {
        return {
          ok: true,
          status: 200,
          headers: { 'content-type': 'application/json' },
          bodyText: JSON.stringify({ text: nextAsrText })
        };
      }
      if (req.url.indexOf('api.deepseek.com/models') >= 0) {
        return {
          ok: true,
          status: 200,
          headers: { 'content-type': 'application/json' },
          bodyText: JSON.stringify({ data: [{ id: 'deepseek-chat' }] })
        };
      }
      return {
        ok: true,
        status: 200,
        headers: { 'content-type': 'application/json' },
        bodyText: JSON.stringify({
          choices: [{ message: { content: 'Hello world' } }]
        })
      };
    }
  };

  const dictation = createDictationService({
    audio: mockAudio,
    tls: mockTls,
    log: { info: m => logs.push(m), error: m => logs.push(m) }
  });

  const handler = createAppRouter({
    hostKind: 'ios7',
    appName: 'AirVoice7',
    version: '1.0.0',
    storage,
    log: { info: m => logs.push(m), error: m => logs.push(m) },
    indexHtmlBase64: encodeUtf8Base64('<html><body>ok</body></html>'),
    dictation,
    tls: mockTls
  });

  // Test plain dictation flow
  const startRes = handler(makeReq({ method: 'POST', path: '/start' }));
  assert.equal(startRes.status, 200);
  assert.deepEqual(JSON.parse(startRes.bodyText || '{}'), { status: 'recording' });
  assert.equal(JSON.parse(handler(makeReq({ method: 'GET', path: '/health' })).bodyText || '{}').mode, 'recording');

  const stopDictRes = handler(makeReq({ method: 'POST', path: '/stop' }));
  assert.equal(stopDictRes.status, 200);
  const stopDictPayload = JSON.parse(stopDictRes.bodyText || '{}');
  assert.equal(stopDictPayload.status, 'ok');
  assert.equal(stopDictPayload.mode, 'dictation');
  assert.equal(stopDictPayload.text, '普通听写上屏文本');
  assert.deepEqual(releasedHandles, ['wav-mem-1']);

  // Test AI wake-word flow
  nextAsrText = '翻译成英文，你好世界';
  handler(makeReq({ method: 'POST', path: '/start' }));
  const stopAiRes = handler(makeReq({ method: 'POST', path: '/stop' }));
  assert.equal(stopAiRes.status, 200);
  const stopAiPayload = JSON.parse(stopAiRes.bodyText || '{}');
  assert.equal(stopAiPayload.status, 'ok');
  assert.equal(stopAiPayload.mode, 'assistant');
  assert.equal(stopAiPayload.wakePrefix, '翻译成英文');
  assert.equal(stopAiPayload.text, 'Hello world');
  assert.equal(outboundCalls.length, 3);

  // Test cancel flow
  handler(makeReq({ method: 'POST', path: '/start' }));
  const cancelRes = handler(makeReq({ method: 'POST', path: '/cancel' }));
  assert.equal(cancelRes.status, 200);
  assert.deepEqual(JSON.parse(cancelRes.bodyText || '{}'), { status: 'cancelled' });
  assert.equal(dictation.currentMode(), 'idle');

  // Test TLS upgrade proxy prefix forwarding
  const proxyRes = handler(makeReq({ method: 'GET', path: '/https://api.deepseek.com/models' }));
  assert.equal(proxyRes.status, 200);
  assert.equal(JSON.parse(proxyRes.bodyText || '{}').data[0].id, 'deepseek-chat');

  const htmlRes = handler(makeReq({ method: 'GET', path: '/' }));
  assert.equal(htmlRes.status, 200);
  assert.equal(htmlRes.bodyText, '<html><body>ok</body></html>');

  // Simulate C/ObjC streamed temp file passed via bodyFilePath
  storage.files.set('/tmp/req-1.tmp', Buffer.from('streamed-payload', 'utf8'));
  const postRes = handler(
    makeReq({ method: 'POST', path: '/api/items', query: 'name=note.txt', bodyFilePath: '/tmp/req-1.tmp' })
  );
  assert.equal(postRes.status, 200);
  assert.deepEqual(JSON.parse(postRes.bodyText || '{}'), { ok: true, name: 'note.txt', viaFilePath: true });
  assert.equal(storage.files.get('/mem/data/note.txt')?.toString('utf8'), 'streamed-payload');

  const dlRes = handler(makeReq({ method: 'GET', path: '/api/items/download', query: 'name=note.txt' }));
  assert.equal(dlRes.status, 200);
  assert.equal(dlRes.filePath, '/mem/data/note.txt');

  const healthRes = handler(makeReq({ method: 'GET', path: '/api/health' }));
  assert.equal(JSON.parse(healthRes.bodyText || '{}').itemCount, 1);

  const delRes = handler(makeReq({ method: 'DELETE', path: '/api/items', query: 'name=note.txt' }));
  assert.equal(delRes.status, 200);
  assert.equal(storage.files.has('/mem/data/note.txt'), false);

  // 4. Session lifecycle coordinator (headless openBrowser=false vs explicit openBrowser=true)
  let openedUrl = '';
  let stopped = false;
  const headlessSession = startAppSession(
    {
      hostKind: 'ios7',
      server: { start: p => p, stop: () => { stopped = true; }, lanIp: () => '127.0.0.1' },
      storage,
      browser: { open: u => { openedUrl = u; return true; } },
      log: { info: m => logs.push(m), error: m => logs.push(m) },
      handler
    },
    { port: 18080, openBrowser: false }
  );
  assert.equal(headlessSession.status().running, true);
  assert.equal(openedUrl, '', 'Headless mode must not open browser UI');
  headlessSession.stop();
  assert.equal(stopped, true);
  assert.equal(headlessSession.status().running, false);

  console.log('[PASS] Shared codec, dictation ASR/AI router & headless session unit tests');
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runCoreTests().catch(err => {
    console.error(err);
    process.exitCode = 1;
  });
}
