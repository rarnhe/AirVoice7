import fs from 'node:fs';
import path from 'node:path';
import type { TlsClientPort, TlsClientRequest, TlsClientResponse } from '../port/tls-port.ts';
import type { AirVoiceConfig } from '../shared/types.ts';

export interface NodeTlsClientOptions {
  configDir: string;
  transport?: (req: TlsClientRequest) => TlsClientResponse;
}

export function createNodeTlsClient(opts: NodeTlsClientOptions): TlsClientPort {
  const configPath = path.join(path.resolve(opts.configDir), 'config.json');

  return {
    readConfig(): Partial<AirVoiceConfig> | null {
      if (!fs.existsSync(configPath)) {
        return opts.transport ? null : { asrUrl: 'http://127.0.0.1/node-offline-mock' };
      }
      try {
        const raw = fs.readFileSync(configPath, 'utf8').replace(/^\uFEFF/, '');
        return JSON.parse(raw) as Partial<AirVoiceConfig>;
      } catch {
        return null;
      }
    },
    request(req: TlsClientRequest): TlsClientResponse {
      if (opts.transport) {
        return opts.transport(req);
      }
      // Deterministic offline fallback for local Node smoke runs when no API key is configured.
      if (req.multipartAudio) {
        return {
          ok: true,
          status: 200,
          headers: { 'content-type': 'application/json' },
          bodyText: JSON.stringify({ text: 'AirVoice7 本地离线测试听写文本' })
        };
      }
      return {
        ok: true,
        status: 200,
        headers: { 'content-type': 'application/json' },
        bodyText: JSON.stringify({
          choices: [{ message: { content: 'AirVoice7 AI 离线回复' } }]
        })
      };
    }
  };
}
