import type { TlsClientPort, TlsClientRequest, TlsClientResponse } from '../port/tls-port.ts';
import type { AirVoiceConfig } from '../shared/types.ts';
import { getIos7Bridge } from './cocoa-bridge.ts';

export function createCocoaTlsClient(): TlsClientPort {
  var g = getIos7Bridge();
  return {
    request: function (req: TlsClientRequest): TlsClientResponse {
      var fn =
        typeof g.__nativeHttpRequest === 'function'
          ? g.__nativeHttpRequest
          : typeof g.__ios7TlsRequest === 'function'
            ? g.__ios7TlsRequest
            : null;
      if (!fn) {
        return {
          ok: false,
          status: 0,
          headers: {},
          bodyText: '',
          error: 'Missing native mbedTLS bridge'
        };
      }
      var res = fn(req);
      return {
        ok: !!(res && res.ok),
        status: res && typeof res.status === 'number' ? res.status : 0,
        headers: (res && res.headers) || {},
        bodyText: res && typeof res.bodyText === 'string' ? res.bodyText : '',
        error: res && res.error ? String(res.error) : undefined
      };
    },
    readConfig: function (): Partial<AirVoiceConfig> | null {
      var fn =
        typeof g.__nativeReadConfig === 'function'
          ? g.__nativeReadConfig
          : typeof g.__ios7ReadConfig === 'function'
            ? g.__ios7ReadConfig
            : null;
      if (!fn) return null;
      var raw = fn();
      if (!raw || typeof raw !== 'object') return null;
      return raw;
    }
  };
}
