import type { AudioPort, AudioStartResult, AudioStopResult } from '../port/audio-port.ts';

function buildSilentMono16kWav(durationMs: number): Buffer {
  const sampleRate = 16000;
  const channels = 1;
  const bitsPerSample = 16;
  const numSamples = Math.max(160, Math.floor((sampleRate * durationMs) / 1000));
  const dataSize = numSamples * channels * (bitsPerSample / 8);
  const wav = Buffer.alloc(44 + dataSize);

  wav.write('RIFF', 0, 'ascii');
  wav.writeUInt32LE(36 + dataSize, 4);
  wav.write('WAVE', 8, 'ascii');
  wav.write('fmt ', 12, 'ascii');
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(channels, 22);
  wav.writeUInt32LE(sampleRate, 24);
  wav.writeUInt32LE(sampleRate * channels * (bitsPerSample / 8), 28);
  wav.writeUInt16LE(channels * (bitsPerSample / 8), 32);
  wav.writeUInt16LE(bitsPerSample, 34);
  wav.write('data', 36, 'ascii');
  wav.writeUInt32LE(dataSize, 40);
  return wav;
}

export interface NodeAudioAdapter extends AudioPort {
  getWavBuffer(wavHandle: string): Buffer | undefined;
}

export function createNodeAudio(): NodeAudioAdapter {
  let recording = false;
  let startedAt = 0;
  let seq = 0;
  const buffers = new Map<string, Buffer>();

  return {
    startRecording(): AudioStartResult {
      recording = true;
      startedAt = Date.now();
      return { ok: true };
    },
    stopRecording(): AudioStopResult {
      if (!recording) {
        return { ok: false, wavHandle: '', byteLength: 0, durationMs: 0, error: 'Not currently recording' };
      }
      recording = false;
      const durationMs = Math.min(60000, Math.max(100, Date.now() - startedAt));
      const handle = `wav-${++seq}`;
      const wav = buildSilentMono16kWav(durationMs);
      buffers.set(handle, wav);
      return {
        ok: true,
        wavHandle: handle,
        byteLength: wav.length,
        durationMs
      };
    },
    cancelRecording(): boolean {
      const wasRecording = recording;
      recording = false;
      buffers.clear();
      return wasRecording;
    },
    releaseWav(wavHandle: string): void {
      buffers.delete(wavHandle);
    },
    getWavBuffer(wavHandle: string): Buffer | undefined {
      return buffers.get(wavHandle);
    }
  };
}
