import type { AudioPort, AudioStartResult, AudioStopResult } from '../port/audio-port.ts';
import { getIos7Bridge } from './cocoa-bridge.ts';

export function createCocoaAudio(): AudioPort {
  var g = getIos7Bridge();
  return {
    startRecording: function (): AudioStartResult {
      if (typeof g.__ios7AudioStart !== 'function') {
        return { ok: false, error: 'Missing native bridge __ios7AudioStart' };
      }
      var res = g.__ios7AudioStart();
      return {
        ok: !!(res && res.ok),
        error: res && res.error ? String(res.error) : undefined
      };
    },
    stopRecording: function (): AudioStopResult {
      if (typeof g.__ios7AudioStop !== 'function') {
        return { ok: false, wavHandle: '', byteLength: 0, durationMs: 0, error: 'Missing native bridge __ios7AudioStop' };
      }
      var res = g.__ios7AudioStop();
      return {
        ok: !!(res && res.ok),
        wavHandle: res && res.wavHandle ? String(res.wavHandle) : '',
        byteLength: res && typeof res.byteLength === 'number' ? res.byteLength : 0,
        durationMs: res && typeof res.durationMs === 'number' ? res.durationMs : 0,
        error: res && res.error ? String(res.error) : undefined
      };
    },
    cancelRecording: function (): boolean {
      if (typeof g.__ios7AudioCancel !== 'function') return false;
      return !!g.__ios7AudioCancel();
    },
    releaseWav: function (wavHandle: string): void {
      if (wavHandle && typeof g.__ios7AudioReleaseWav === 'function') {
        g.__ios7AudioReleaseWav(wavHandle);
      }
    }
  };
}
