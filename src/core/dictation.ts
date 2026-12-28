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

export function resolveAirVoiceConfig(raw: Partial<AirVoiceConfig> | null | undefined): AirVoiceConfig {
  var src = raw || {};
  var prefixes =
    Array.isArray(src.wakePrefixes) && src.wakePrefixes.length > 0
      ? src.wakePrefixes
      : DEFAULT_WAKE_PREFIXES;
  return {
    asrUrl: typeof src.asrUrl === 'string' && src.asrUrl ? src.asrUrl : 'https://api.siliconflow.cn/v1/audio/transcriptions',
    asrApiKey: typeof src.asrApiKey === 'string' ? src.asrApiKey : '',
    asrModel: typeof src.asrModel === 'string' && src.asrModel ? src.asrModel : 'FunAudioLLM/SenseVoiceSmall',
    llmUrl: typeof src.llmUrl === 'string' && src.llmUrl ? src.llmUrl : 'https://api.deepseek.com/chat/completions',
    llmApiKey: typeof src.llmApiKey === 'string' ? src.llmApiKey : '',
    llmModel: typeof src.llmModel === 'string' && src.llmModel ? src.llmModel : 'deepseek-chat',
    systemPrompt:
      typeof src.systemPrompt === 'string' && src.systemPrompt
        ? src.systemPrompt
        : '你是一个高效的键盘语音输入助手。请直接输出可直接上屏插入的最终文本，不要添加多余的客套话或Markdown代码块围栏。',
    wakePrefixes: prefixes,
    timeoutMs: typeof src.timeoutMs === 'number' && src.timeoutMs > 0 ? src.timeoutMs : 15000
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
