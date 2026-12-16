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
