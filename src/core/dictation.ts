import type { AudioPort } from '../port/audio-port.ts';
import type { LogPort } from '../port/http-port.ts';
import type { TlsClientPort } from '../port/tls-port.ts';
import type {
  AirVoiceConfig,
  DictationMode,
  VoiceCancelPayload,
  VoiceStartPayload,
  VoiceStopPayload
} from '../shared/types.ts';

var DEFAULT_WAKE_PREFIXES = ['问一下', '翻译成英文', '翻译成中文', '润色'];

var AUTH_REQUIRED_ASR_DOMAINS = [
  'siliconflow.cn',
  'siliconflow.com',
  'groq.com',
  'openai.com',
  'deepseek.com',
  'openrouter.ai',
  'aliyuncs.com',
  'baidubce.com',
  'volces.com',
  'zhipuai.cn',
  'moonshot.cn'
];

function cleanConfigString(val: unknown): string {
  if (typeof val !== 'string') return '';
  return val.replace(/^[\s\uFEFF\xA0]+|[\s\uFEFF\xA0]+$/g, '');
}

export function cleanApiKeyValue(val: unknown): string {
  var s = cleanConfigString(val);
  if (!s) return '';
  while (/^bearer\s+/i.test(s)) {
    s = s.replace(/^bearer\s+/i, '').replace(/^[\s\uFEFF\xA0]+|[\s\uFEFF\xA0]+$/g, '');
  }
  return s;
}

function pickFirstString(src: Record<string, unknown>, keys: string[], isApiKey: boolean): string {
  for (var i = 0; i < keys.length; i++) {
    var k = keys[i];
    if (Object.prototype.hasOwnProperty.call(src, k)) {
      var cleaned = isApiKey ? cleanApiKeyValue(src[k]) : cleanConfigString(src[k]);
      if (cleaned) return cleaned;
    }
  }
  return '';
}

export function requiresCloudAsrApiKey(asrUrl: string): boolean {
  var lower = cleanConfigString(asrUrl).toLowerCase();
  if (!lower) return false;
  var schemeIdx = lower.indexOf('://');
  var rest = schemeIdx >= 0 ? lower.slice(schemeIdx + 3) : lower;
  var slashIdx = rest.indexOf('/');
  var hostPort = slashIdx >= 0 ? rest.slice(0, slashIdx) : rest;
  var colonIdx = hostPort.indexOf(':');
  var host = colonIdx >= 0 ? hostPort.slice(0, colonIdx) : hostPort;
  for (var i = 0; i < AUTH_REQUIRED_ASR_DOMAINS.length; i++) {
    var dom = AUTH_REQUIRED_ASR_DOMAINS[i];
    if (host === dom || (host.length > dom.length && host.slice(host.length - dom.length - 1) === '.' + dom)) {
      return true;
    }
  }
  return false;
}

function extractUpstreamErrorDetail(bodyText: string | undefined): string {
  var raw = cleanConfigString(bodyText || '');
  if (!raw) return '';
  if (raw.charAt(0) === '{') {
    try {
      var parsed = JSON.parse(raw) as {
        message?: unknown;
        detail?: unknown;
        error?: unknown;
      };
      if (parsed && typeof parsed.error === 'object' && parsed.error !== null) {
        var errObj = parsed.error as { message?: unknown; code?: unknown };
        if (typeof errObj.message === 'string' && cleanConfigString(errObj.message)) {
          return cleanConfigString(errObj.message);
        }
      }
      if (typeof parsed.error === 'string' && cleanConfigString(parsed.error)) {
        return cleanConfigString(parsed.error);
      }
      if (typeof parsed.message === 'string' && cleanConfigString(parsed.message)) {
        return cleanConfigString(parsed.message);
      }
      if (typeof parsed.detail === 'string' && cleanConfigString(parsed.detail)) {
        return cleanConfigString(parsed.detail);
      }
    } catch (_e) {
      // fall through to truncated raw text
    }
  }
  return raw.length > 160 ? raw.slice(0, 160) + '...' : raw;
}

export function resolveAirVoiceConfig(raw: Partial<AirVoiceConfig> | Record<string, unknown> | null | undefined): AirVoiceConfig {
  var src = (raw || {}) as Record<string, unknown>;
  var rawPrefixes = Array.isArray(src.wakePrefixes)
    ? src.wakePrefixes
    : Array.isArray(src.wake_prefixes)
      ? src.wake_prefixes
      : null;
  var prefixes: string[] = [];
  if (rawPrefixes) {
    for (var i = 0; i < rawPrefixes.length; i++) {
      var p = cleanConfigString(rawPrefixes[i]);
      if (p) prefixes.push(p);
    }
  }
  if (prefixes.length === 0) {
    prefixes = DEFAULT_WAKE_PREFIXES;
  }

  var asrUrl = pickFirstString(src, ['asrUrl', 'asr_url'], false) || 'https://api.siliconflow.cn/v1/audio/transcriptions';
  var asrApiKey = pickFirstString(src, ['asrApiKey', 'asr_api_key', 'apiKey', 'api_key'], true);
  var asrModel = pickFirstString(src, ['asrModel', 'asr_model'], false) || 'FunAudioLLM/SenseVoiceSmall';
  var llmUrl = pickFirstString(src, ['llmUrl', 'llm_url'], false) || 'https://api.deepseek.com/chat/completions';
  var llmApiKey = pickFirstString(src, ['llmApiKey', 'llm_api_key'], true);
  var llmModel = pickFirstString(src, ['llmModel', 'llm_model'], false) || 'deepseek-chat';
  var systemPrompt =
    pickFirstString(src, ['systemPrompt', 'system_prompt'], false) ||
    '你是一个高效的键盘语音输入助手。请直接输出可直接上屏插入的最终文本，不要添加多余的客套话或Markdown代码块围栏。';
  var rawTimeout = typeof src.timeoutMs === 'number' ? src.timeoutMs : typeof src.timeout_ms === 'number' ? src.timeout_ms : 0;

  return {
    asrUrl: asrUrl,
    asrApiKey: asrApiKey,
    asrModel: asrModel,
    llmUrl: llmUrl,
    llmApiKey: llmApiKey,
    llmModel: llmModel,
    systemPrompt: systemPrompt,
    wakePrefixes: prefixes,
    timeoutMs: rawTimeout > 0 ? rawTimeout : 15000
  };
}

export function normalizeDictationText(rawText: string): string {
  var trimmed = (rawText || '').replace(/^\s+|\s+$/g, '');
  if (!trimmed) return '';
  // Strip SenseVoice emotion/event tags such as <|zh|><|NEUTRAL|><|Speech|>
  var cleaned = trimmed.replace(/<\|[^|>]+?\|>/g, '').replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
  return cleaned;
}

export interface WakeMatch {
  matched: boolean;
  prefix: string;
  instruction: string;
}

export function matchWakeInstruction(text: string, wakePrefixes: string[]): WakeMatch {
  var clean = (text || '').replace(/^\s+|\s+$/g, '');
  for (var i = 0; i < wakePrefixes.length; i++) {
    var p = wakePrefixes[i];
    if (!p) continue;
    if (clean.indexOf(p) === 0) {
      var rest = clean.slice(p.length).replace(/^[\s,，:：、。!！?？-]+/, '');
      return {
        matched: true,
        prefix: p,
        instruction: rest || clean
      };
    }
  }
  return { matched: false, prefix: '', instruction: clean };
}

function buildAssistantUserPrompt(prefix: string, instruction: string): string {
  if (prefix.indexOf('翻译成英文') === 0) {
    return '请将以下内容准确翻译成自然流畅的英文，仅输出译文：\n' + instruction;
  }
  if (prefix.indexOf('翻译成中文') === 0) {
    return '请将以下内容准确翻译成自然流畅的中文，仅输出译文：\n' + instruction;
  }
  if (prefix.indexOf('润色') === 0) {
    return '请润色以下文本，使其通顺得体，仅输出润色后的结果：\n' + instruction;
  }
  return instruction;
}

export interface DictationServiceDependencies {
  audio: AudioPort;
  tls: TlsClientPort;
  log: LogPort;
}

export interface DictationService {
  currentMode(): DictationMode;
  start(): VoiceStartPayload;
  stop(overrideWavBase64?: string): VoiceStopPayload;
  cancel(): VoiceCancelPayload;
}

export function createDictationService(deps: DictationServiceDependencies): DictationService {
  var mode: DictationMode = 'idle';
  var activeEpoch = 0;

  return {
    currentMode: function (): DictationMode {
      return mode;
    },
    start: function (): VoiceStartPayload {
      activeEpoch++;
      var res = deps.audio.startRecording();
      if (!res.ok) {
        mode = 'idle';
        deps.log.error('Audio start failed: ' + (res.error || 'unknown'));
        return { status: 'error', error: res.error || 'Failed to start AudioQueue recording' };
      }
      mode = 'recording';
      return { status: 'recording' };
    },
    cancel: function (): VoiceCancelPayload {
      activeEpoch++;
      mode = 'idle';
      deps.audio.cancelRecording();
      return { status: 'cancelled' };
    },
    stop: function (overrideWavBase64?: string): VoiceStopPayload {
      var myEpoch = ++activeEpoch;
      mode = 'processing';
      var audioRes = deps.audio.stopRecording();
      var handle = audioRes.wavHandle || '';

      try {
        if (!audioRes.ok && !overrideWavBase64) {
          mode = 'idle';
          return {
            status: 'error',
            text: '',
            error: audioRes.error || 'No active recording buffer'
          };
        }

        var cfg = resolveAirVoiceConfig(deps.tls.readConfig());
        if (!cfg.asrApiKey && requiresCloudAsrApiKey(cfg.asrUrl)) {
          var missingKeyMsg = '请先在 /var/mobile/Library/AirVoice7/config.json 配置 asrApiKey';
          deps.log.error('ASR precheck failed for ' + cfg.asrUrl + ': ' + missingKeyMsg);
          mode = 'idle';
          return {
            status: 'error',
            text: '',
            wavBytes: audioRes.byteLength,
            error: missingKeyMsg
          };
        }

        var asrHeaders: { [key: string]: string } = {};
        if (cfg.asrApiKey) {
          asrHeaders['Authorization'] = 'Bearer ' + cfg.asrApiKey;
        }

        var asrResp = deps.tls.request({
          method: 'POST',
          url: cfg.asrUrl,
          headers: asrHeaders,
          multipartFields: {
            model: cfg.asrModel
          },
          multipartAudio: {
            fieldName: 'file',
            fileName: 'speech.wav',
            mimeType: 'audio/wav',
            wavHandle: handle || undefined,
            wavBase64: overrideWavBase64
          },
          timeoutMs: cfg.timeoutMs
        });

        if (myEpoch !== activeEpoch) {
          return { status: 'error', text: '', error: 'Cancelled during ASR request' };
        }

        if (!asrResp.ok || asrResp.status < 200 || asrResp.status >= 300) {
          mode = 'idle';
          var upstreamDetail = extractUpstreamErrorDetail(asrResp.bodyText);
          if (asrResp.status === 401) {
            deps.log.error(
              'ASR HTTP 401 Unauthorized from ' +
                cfg.asrUrl +
                (upstreamDetail ? ' | upstream: ' + upstreamDetail : '')
            );
            return {
              status: 'error',
              text: '',
              wavBytes: audioRes.byteLength,
              error: 'ASR 鉴权失败(401): 请检查 config.json 中 asrApiKey 是否有效'
            };
          }
          if (upstreamDetail) {
            deps.log.error('ASR HTTP ' + asrResp.status + ' from ' + cfg.asrUrl + ' | upstream: ' + upstreamDetail);
          }
          return {
            status: 'error',
            text: '',
            wavBytes: audioRes.byteLength,
            error: asrResp.error || 'ASR HTTP ' + asrResp.status
          };
        }

        var asrJson: { text?: string } = {};
        try {
          asrJson = JSON.parse(asrResp.bodyText || '{}') as { text?: string };
        } catch (_err) {
          asrJson = { text: asrResp.bodyText || '' };
        }

        var cleanText = normalizeDictationText(typeof asrJson.text === 'string' ? asrJson.text : '');
        if (!cleanText) {
          mode = 'idle';
          return {
            status: 'ok',
            text: '',
            rawText: '',
            mode: 'dictation',
            wavBytes: audioRes.byteLength
          };
        }

        var wake = matchWakeInstruction(cleanText, cfg.wakePrefixes);
        if (!wake.matched) {
          mode = 'idle';
          return {
            status: 'ok',
            text: cleanText,
            rawText: cleanText,
            mode: 'dictation',
            wavBytes: audioRes.byteLength
          };
        }

        // Step 2: AI Assistant routing via DeepSeek / OpenAI-compatible chat completions
        var llmHeaders: { [key: string]: string } = {
          'Content-Type': 'application/json; charset=utf-8'
        };
        var effectiveLlmKey = cfg.llmApiKey || cfg.asrApiKey;
        if (effectiveLlmKey) {
          llmHeaders['Authorization'] = 'Bearer ' + effectiveLlmKey;
        }

        var llmBody = JSON.stringify({
          model: cfg.llmModel,
          stream: false,
          messages: [
            { role: 'system', content: cfg.systemPrompt },
            { role: 'user', content: buildAssistantUserPrompt(wake.prefix, wake.instruction) }
          ]
        });

        var llmResp = deps.tls.request({
          method: 'POST',
          url: cfg.llmUrl,
          headers: llmHeaders,
          bodyText: llmBody,
          timeoutMs: cfg.timeoutMs
        });

        if (myEpoch !== activeEpoch) {
          return { status: 'error', text: '', error: 'Cancelled during LLM request' };
        }

        if (!llmResp.ok || llmResp.status < 200 || llmResp.status >= 300) {
          mode = 'idle';
          // Graceful fallback to raw recognized text if LLM fails
          deps.log.error('LLM HTTP failed (' + llmResp.status + '), falling back to ASR text');
          return {
            status: 'ok',
            text: cleanText,
            rawText: cleanText,
            mode: 'dictation',
            wakePrefix: wake.prefix,
            wavBytes: audioRes.byteLength
          };
        }

        var replyText = '';
        try {
          var parsed = JSON.parse(llmResp.bodyText || '{}') as {
            choices?: Array<{ message?: { content?: string }; text?: string }>;
          };
          if (parsed.choices && parsed.choices.length > 0) {
            var first = parsed.choices[0];
            replyText =
              first.message && typeof first.message.content === 'string'
                ? first.message.content
                : typeof first.text === 'string'
                  ? first.text
                  : '';
          }
        } catch (_parseErr) {
          replyText = '';
        }

        var finalReply = (replyText || '').replace(/^\s+|\s+$/g, '') || cleanText;
        mode = 'idle';
        return {
          status: 'ok',
          text: finalReply,
          rawText: cleanText,
          mode: 'assistant',
          wakePrefix: wake.prefix,
          wavBytes: audioRes.byteLength
        };
      } finally {
        if (handle) {
          deps.audio.releaseWav(handle);
        }
        if (myEpoch === activeEpoch && mode === 'processing') {
          mode = 'idle';
        }
      }
    }
  };
}
