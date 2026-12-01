/** Pinova Bot admin page (QA 172, GĐ5): the shapes the server returns. */

export interface PromptLayer {
  layerIndex: 0 | 1 | 2 | 3 | 4 | 5;
  id: string;
  nameVi: string;
  locked: boolean;
  tokenBudget: number;
  templateText: string;
  variables: string[];
}

export interface PersonaSetting {
  presetId: 'companion' | 'concise' | 'expert' | 'concierge';
  nameVi: string;
  descriptionVi: string;
  promptInstructionVi?: string;
}

export interface GuardrailPolicy {
  blockPromptInjection: boolean;
  requireDisambiguationOnMultiVehicle: boolean;
  enforceQa137Format: boolean;
  conductPolicy: { enabled: boolean } & Record<string, unknown>;
  [key: string]: unknown;
}

export interface ToolDefinition {
  name: string;
  labelVi: string;
  executionSide: 'server' | 'client_action';
  riskLevel: 1 | 2 | 3;
  enabled: boolean;
  allowedTiers: ('free' | 'pro' | 'ultra')[];
  disabledInSafeMode: boolean;
}

export interface PinovaConfigVersion {
  versionId: string;
  status: 'draft' | 'published' | 'archived';
  basedOnVersionId: string | null;
  releaseNote: string;
  createdBy: string;
  approvedBy: string | null;
  createdAt: string;
  publishedAt: string | null;
  modelConfig: { temperature: number };
  layers: PromptLayer[];
  persona: PersonaSetting;
  guardrails: GuardrailPolicy;
  tools: ToolDefinition[];
  rollbackReason?: string;
  rolledBackAt?: string;
}

export interface KillSwitchState {
  mode: 'normal' | 'safe_mode' | 'disabled';
  reason: string;
  fallbackMessageVi: string;
  updatedBy: string;
  updatedAt: string;
  appliesWithinSeconds?: number;
}

/** A question Pinova Bot answered with general knowledge (QA 164), masked. */
export interface GeneralQuestion {
  id: string;
  summary: string;
  botReply: string;
  maskedUser: string;
  versionId: string | null;
  count: number;
  firstAt: string;
  lastAt: string;
  reviewStatus: 'pending' | 'added_to_kb' | 'approved' | 'dismissed';
  actionTaken: string;
  reviewedBy?: string;
  reviewedAt?: string;
}

export interface KnowledgeEntry {
  id: string;
  title: string;
  body: string;
  keywords: string[];
  enabled: boolean;
  source: 'builtin' | 'admin';
}

export interface RuntimeStatus {
  geminiConfigured: boolean;
  model: string | null;
  botVersion: string;
  dailyLimits: Record<string, number>;
  killSwitchTtlSeconds: number;
  versionsTtlSeconds: number;
}

export interface PinovaOverview {
  activeVersionId: string;
  draftVersionId: string;
  previousVersionId: string | null;
  killSwitch: KillSwitchState;
  versions: PinovaConfigVersion[];
  personaPresets: PersonaSetting[];
  guardrailSwitches: string[];
  questions: GeneralQuestion[];
  questionsUnavailable?: boolean;
  knowledgeEntries: KnowledgeEntry[];
  runtimeStatus: RuntimeStatus;
}

export interface PlaygroundTrace {
  versionId: string;
  killSwitchMode: string;
  guardrailDecision: string;
  totalTokensEstimated?: number;
  layerTraces?: { layerIndex: number; nameVi: string; tokenBudget: number; tokensUsed: number }[];
  retrievedKnowledge?: { id: string; title: string }[];
  calledTools?: string[];
  gateDecisions?: { tool: string; decision: string; reason?: string }[];
}

export interface PlaygroundReply {
  reply: string;
  actions?: { name: string; args: Record<string, unknown> }[];
  trace?: PlaygroundTrace;
  timingsMs?: Record<string, number>;
  unscriptedEscalation?: boolean;
  emergencyBypass?: boolean;
  source?: string;
}

export interface PlaygroundResult {
  primary: PlaygroundReply;
  versionA?: string;
  comparison?: PlaygroundReply;
  versionB?: string;
}
