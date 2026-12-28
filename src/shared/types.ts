export type HostKind = 'ios7' | 'node';

export type DictationMode = 'idle' | 'recording' | 'processing';

export interface AppManifestMeta {
  name: string;
  displayName: string;
  version: string;
  defaultPort: number;
  proxyPort?: number;
  defaultTitle: string;
  runtimeDir: string;
}

export interface ItemEntry {
  name: string;
  size: number;
  mtimeMs: number;
  isDirectory: boolean;
}

export interface HealthPayload {
  ok: boolean;
  status: string;
  mode: DictationMode;
  enabled: boolean;
  host: HostKind;
  appName: string;
  version: string;
  baseDir: string;
  itemCount: number;
}

export interface ItemsListPayload {
  host: HostKind;
  baseDir: string;
  items: ItemEntry[];
}

export interface ItemWritePayload {
  ok: boolean;
  name: string;
  viaFilePath: boolean;
}

export interface AirVoiceConfig {
  asrUrl: string;
  asrApiKey: string;
  asrModel: string;
  llmUrl: string;
  llmApiKey: string;
  llmModel: string;
  systemPrompt: string;
  wakePrefixes: string[];
  timeoutMs: number;
}

export interface VoiceStartPayload {
  status: 'recording' | 'error';
  error?: string;
}

export interface VoiceStopPayload {
  status: 'ok' | 'error';
  text: string;
  rawText?: string;
  mode?: 'dictation' | 'assistant';
  wakePrefix?: string;
  wavBytes?: number;
  error?: string;
}

export interface VoiceCancelPayload {
  status: 'cancelled';
}
