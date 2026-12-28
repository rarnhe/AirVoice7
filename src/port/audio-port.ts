export interface AudioStartResult {
  ok: boolean;
  error?: string;
}

export interface AudioStopResult {
  ok: boolean;
  wavHandle: string;
  byteLength: number;
  durationMs: number;
  error?: string;
}

export interface AudioPort {
  startRecording(): AudioStartResult;
  stopRecording(): AudioStopResult;
  cancelRecording(): boolean;
  releaseWav(wavHandle: string): void;
}
