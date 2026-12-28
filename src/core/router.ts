import type { HttpRequest, HttpResponse, LogPort, RouteHandler } from '../port/http-port.ts';
import type { StoragePort } from '../port/storage-port.ts';
import type { TlsClientPort } from '../port/tls-port.ts';
import type { HealthPayload, HostKind, ItemWritePayload, ItemsListPayload } from '../shared/types.ts';
import type { DictationService } from './dictation.ts';
import {
  decodeBase64Utf8,
  encodeUtf8Base64,
  joinPosixPath,
  parseQueryParam,
  sanitizeFileName
} from '../shared/codec.ts';

export interface RouterDependencies {
  hostKind: HostKind;
  appName: string;
  version: string;
  storage: StoragePort;
  log: LogPort;
  indexHtmlBase64: string;
  dictation?: DictationService;
  tls?: TlsClientPort;
  isEnabled?: () => boolean;
}

function jsonResponse(status: number, payload: unknown): HttpResponse {
  return {
    status: status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store'
    },
    bodyText: JSON.stringify(payload)
  };
}

export function createAppRouter(deps: RouterDependencies): RouteHandler {
  var cachedHtml: string | null = null;

  function renderHtml(): string {
    if (cachedHtml === null) {
      cachedHtml = decodeBase64Utf8(deps.indexHtmlBase64);
    }
    return cachedHtml;
  }

  return function handleRequest(req: HttpRequest): HttpResponse {
    var method = (req.method || 'GET').toUpperCase();
    var reqPath = req.path || '/';

    // Optional TLS 1.3 upgrade proxy prefix forwarding (/https://... or /http://...)
    if (deps.tls && (reqPath.indexOf('/https://') === 0 || reqPath.indexOf('/http://') === 0)) {
      var targetUrl = reqPath.slice(1) + (req.query ? '?' + req.query : '');
      var fwdHeaders: { [key: string]: string } = {};
      var srcHeaders = req.headers || {};
      var hKeys = Object.keys(srcHeaders);
      for (var i = 0; i < hKeys.length; i++) {
        var hk = hKeys[i];
        var low = hk.toLowerCase();
        if (low === 'host' || low === 'connection' || low === 'content-length') continue;
        fwdHeaders[hk] = srcHeaders[hk];
      }
      var upstream = deps.tls.request({
        method: method,
        url: targetUrl,
        headers: fwdHeaders,
        bodyText: req.bodyText || undefined,
        timeoutMs: 15000
      });
      if (!upstream.ok && upstream.status <= 0) {
        return jsonResponse(502, { status: 'error', error: upstream.error || 'Upstream TLS request failed' });
      }
      return {
        status: upstream.status || 502,
        headers: upstream.headers || { 'Content-Type': 'application/json; charset=utf-8' },
        bodyText: upstream.bodyText
      };
    }

    if (method === 'GET' && (reqPath === '/' || reqPath === '/index.html')) {
      return {
        status: 200,
        headers: {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store',
          'Content-Security-Policy': "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'"
        },
        bodyText: renderHtml()
      };
    }

    if (method === 'GET' && (reqPath === '/health' || reqPath === '/api/health')) {
      var base = deps.storage.baseDir();
      deps.storage.mkdirp(base);
      var entries = deps.storage.listDir(base);
      var currentMode = deps.dictation ? deps.dictation.currentMode() : 'idle';
      var enabled = deps.isEnabled ? deps.isEnabled() : true;
      var health: HealthPayload = {
        ok: true,
        status: 'ok',
        mode: currentMode,
        enabled: enabled,
        host: deps.hostKind,
        appName: deps.appName,
        version: deps.version,
        baseDir: base,
        itemCount: entries.length
      };
      return jsonResponse(200, health);
    }

    if (method === 'POST' && reqPath === '/start') {
      if (!deps.dictation) {
        return jsonResponse(503, { status: 'error', error: 'Dictation service unavailable' });
      }
      if (deps.isEnabled && !deps.isEnabled()) {
        return jsonResponse(403, { status: 'error', error: 'AirVoice7 is toggled OFF' });
      }
      var startRes = deps.dictation.start();
      return jsonResponse(startRes.status === 'recording' ? 200 : 500, startRes);
    }

    if (method === 'POST' && reqPath === '/stop') {
      if (!deps.dictation) {
        return jsonResponse(503, { status: 'error', error: 'Dictation service unavailable' });
      }
      var overrideB64: string | undefined = undefined;
      if (req.bodyText && req.bodyText.charAt(0) === '{') {
        try {
          var parsedBody = JSON.parse(req.bodyText) as { wavBase64?: string };
          if (typeof parsedBody.wavBase64 === 'string' && parsedBody.wavBase64.length > 0) {
            overrideB64 = parsedBody.wavBase64;
          }
        } catch (_e) {
          // ignore non-JSON body
        }
      }
      var stopRes = deps.dictation.stop(overrideB64);
      return jsonResponse(stopRes.status === 'ok' ? 200 : 502, stopRes);
    }

    if (method === 'POST' && reqPath === '/cancel') {
      if (!deps.dictation) {
        return jsonResponse(200, { status: 'cancelled' });
      }
      return jsonResponse(200, deps.dictation.cancel());
    }

    if (method === 'GET' && reqPath === '/api/items') {
      var listDir = deps.storage.baseDir();
      deps.storage.mkdirp(listDir);
      var payload: ItemsListPayload = {
        host: deps.hostKind,
        baseDir: listDir,
        items: deps.storage.listDir(listDir)
      };
      return jsonResponse(200, payload);
    }

    if (method === 'GET' && reqPath === '/api/items/download') {
      var dlName = sanitizeFileName(parseQueryParam(req.query || '', 'name'));
      if (!dlName) {
        return jsonResponse(400, { error: 'Missing or invalid name parameter' });
      }
      var target = joinPosixPath(deps.storage.baseDir(), dlName);
      var st = deps.storage.stat(target);
      if (!st.exists || !st.isFile) {
        return jsonResponse(404, { error: 'Item not found' });
      }
      return {
        status: 200,
        headers: {
          'Content-Type': 'application/octet-stream',
          'Content-Disposition': 'attachment; filename="' + dlName + '"',
          'Cache-Control': 'no-store'
        },
        filePath: target
      };
    }

    if (method === 'POST' && reqPath === '/api/items') {
      var name = sanitizeFileName(parseQueryParam(req.query || '', 'name'));
      if (!name) {
        return jsonResponse(400, { error: 'Missing or invalid name query parameter' });
      }
      var append = parseQueryParam(req.query || '', 'append') === '1';
      var root = deps.storage.baseDir();
      deps.storage.mkdirp(root);
      var destPath = joinPosixPath(root, name);

      var ok = false;
      var viaFilePath = false;
      if (req.bodyFilePath) {
        viaFilePath = true;
        ok = deps.storage.moveFile(req.bodyFilePath, destPath, append);
      } else if (typeof req.bodyBase64 === 'string' && req.bodyBase64.length > 0) {
        ok = deps.storage.writeBase64(destPath, req.bodyBase64, append);
      } else {
        ok = deps.storage.writeBase64(destPath, encodeUtf8Base64(req.bodyText || ''), append);
      }

      if (!ok) {
        deps.log.error('Failed to persist item: ' + name);
        return jsonResponse(500, { error: 'Failed to persist item' });
      }
      var written: ItemWritePayload = { ok: true, name: name, viaFilePath: viaFilePath };
      return jsonResponse(200, written);
    }

    if (method === 'DELETE' && reqPath === '/api/items') {
      var delName = sanitizeFileName(parseQueryParam(req.query || '', 'name'));
      if (!delName) {
        return jsonResponse(400, { error: 'Missing or invalid name query parameter' });
      }
      var delPath = joinPosixPath(deps.storage.baseDir(), delName);
      if (!deps.storage.remove(delPath)) {
        return jsonResponse(404, { error: 'Item not found or delete failed' });
      }
      return jsonResponse(200, { ok: true, name: delName });
    }

    return jsonResponse(404, { error: 'Not found', path: reqPath });
  };
}
