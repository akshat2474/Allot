import { parseTimestampMs } from './core';

export interface AntigravityScanState {
  model: string | null;
}

export function initialAntigravityScanState(): AntigravityScanState {
  return { model: null };
}

export function antigravityRateModel(model: string): string {
  return model
    .trim()
    .replace(/(?:-tiered)?(?:-thinking)?(?:-(?:none|minimal|low|medium|high|xhigh|extra|max))?$/, '');
}

function nonNegativeInt(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null;
}

function readOptionalCount(value: unknown): number | null {
  return value === undefined || value === null ? 0 : nonNegativeInt(value);
}

export function parseAntigravityLine(line: string, state: AntigravityScanState) {
  let raw: Record<string, unknown>;
  try {
    const parsed = JSON.parse(line);
    if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) return [];
    raw = parsed as Record<string, unknown>;
  } catch {
    return [];
  }

  const explicitModel = typeof raw.model === 'string' && raw.model.trim().length > 0 ? raw.model.trim() : null;
  if (explicitModel !== null) state.model = explicitModel;

  const hasUsage =
    raw.input_tokens !== undefined ||
    raw.output_tokens !== undefined ||
    raw.cache_read_tokens !== undefined;
  if (!hasUsage) return [];

  const input = readOptionalCount(raw.input_tokens);
  const cached = readOptionalCount(raw.cache_read_tokens);
  const output = readOptionalCount(raw.output_tokens);
  if (input === null || cached === null || output === null) return [];
  if (input === 0 && cached === 0 && output === 0) return [];

  const timestampMs = parseTimestampMs(raw.created_at);
  if (timestampMs === null) return [];

  const sessionId = typeof raw.session_id === 'string' ? raw.session_id : '';
  const model = explicitModel ?? state.model ?? 'antigravity';
  const rateModel = antigravityRateModel(model);
  const stepIndex = nonNegativeInt(raw.step_index);
  const dedupeKey = sessionId.length > 0 && stepIndex !== null ? `antigravity:${sessionId}:${stepIndex}` : null;

  return [{
    provider: 'antigravity',
    timestampMs,
    model,
    ...(rateModel.length > 0 && rateModel !== model ? { rateModel } : {}),
    sessionId,
    totals: {
      uncachedInputTokens: input,
      cachedInputTokens: cached,
      cacheCreationTokens: 0,
      outputTokens: output,
      reasoningTokens: 0,
    },
    reportedCostUsd: null,
    speed: 'standard',
    dedupeKey,
  }];
}
