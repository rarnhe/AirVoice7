import type { AirVoiceConfig } from '../shared/types.ts';

export interface TlsMultipartAudio {
  fieldName: string;
  fileName: string;
  mimeType: string;
  wavHandle?: string;
  wavBase64?: string;
}

export interface TlsClientRequest {
  method: string;
  url: string;
  headers?: { [key: string]: string };
  bodyText?: string;
  multipartFields?: { [key: string]: string };
  multipartAudio?: TlsMultipartAudio;
  timeoutMs?: number;
}

export interface TlsClientResponse {
  ok: boolean;
  status: number;
  headers: { [key: string]: string };
  bodyText: string;
  error?: string;
}

export interface TlsClientPort {
  request(req: TlsClientRequest): TlsClientResponse;
  readConfig(): Partial<AirVoiceConfig> | null;
}
