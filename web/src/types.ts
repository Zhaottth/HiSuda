export type Bot = {
  id: string;
  name: string;
  default_dm_id: string;
  revision: number;
  avatar: string;
};

export type Message = {
  id: string;
  room_seq: number;
  room_id: string;
  sender_kind: "user" | "bot" | null;
  state: "streaming" | "published" | "interrupted" | "redacted";
  message_revision: number;
  reply_to_id?: string | null;
  body: string | null;
  created_at?: string;
};

export type Snapshot = {
  room_id: string;
  room_watermark: number;
  visible_seq: number;
  last_read_seq: number;
  cursor: string;
  messages: Message[];
  tasks?: Record<string, string>;
};

export type Connection = "loading" | "preview" | "live" | "reconnecting" | "forbidden" | "error";
export type Room = {
  connection: Connection;
  snapshot?: Snapshot;
  error?: string;
};

export type Preferences = {
  primary_bot_id: string | null;
  reduce_motion: boolean;
  composer_prediction_enabled: boolean;
  composer_feedback_enabled: boolean;
  composer_available: boolean;
  composer_epoch: number;
  version: number;
};

export type Prediction = {
  state: "pending" | "ready" | "skipped" | "cancelled" | "failed";
  prediction_id?: string;
  answer_message_id?: string;
  answer_revision?: number;
  suggestion?: string;
  remaining_ms?: number;
  retry_ms?: number;
};
export type PredictionEvent = "shown" | "dismissed" | "accepted" | "sent_edited" | "sent_unchanged";
export type CancelReason = "edit" | "inactive" | "changed" | "dismissed" | "expired" | "offline";

export type TaskStep = {
  step_id: string;
  title: string;
  status: "pending" | "in_progress" | "blocked" | "completed" | "failed" | "skipped" | "cancelled";
  evidence_refs: string[];
  verification_level?: "observed" | "user_confirmed" | "agent_report";
  updated_at: string;
  child_progress?: {
    progress_ref: string;
    execution_phase: string;
    completed_units?: number;
    total_units?: number;
    unit?: string;
    updated_at: string;
  }[];
};

export type TaskProgress = {
  source_id: string;
  task_id: string;
  task_revision: number;
  plan_revision: number;
  visible_seq: number;
  progress_cursor: string;
  task_state: string;
  adjusted: boolean;
  paused: boolean;
  pause_revision?: number;
  waiting_reason?: string;
  approval_id?: string;
  task_updated_at: string;
  plan_updated_at: string;
  actual_cost_micro?: number;
  completed_steps: number;
  total_steps: number;
  steps: TaskStep[];
};

export type Approval = {
  id: string;
  revision: number;
  tool: string;
  tool_version: string;
  state: string;
  amount_micro: number;
  arguments: {a: number; b: number};
  target: {task: string};
  expires_at: string;
};
