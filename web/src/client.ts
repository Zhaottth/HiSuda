import type { FileList, FileVersion, Bot, Snapshot, TaskProgress, Approval, Preferences, Prediction, PredictionEvent, CancelReason } from "./types";

const errors: Record<number, string> = {
  401: "登录已失效，请重新登录。",
  403: "没有操作权限，请检查授权。",
  404: "会话不存在或已无权访问。",
  409: "请求与原记录冲突，请核对消息。",
  410: "消息已更新，正在重新同步。",
  413: "内容过长，请缩短后再试。",
  422: "输入格式有误，请检查后再试。",
  429: "操作过于频繁，请稍后再试。",
};

export class RequestError extends Error {
  constructor(readonly status: number, readonly code?: string) {
    super(errors[status] ?? "无法确认服务器响应，请检查网络。");
  }
}

export function failure(error: unknown) {
  return error instanceof RequestError ? error : new RequestError(0);
}

async function request(
  path: string,
  signal: AbortSignal,
  headers: HeadersInit,
  method = "GET",
  body?: BodyInit,
) {
  const response = await fetch("/api" + path, {
    method,
    headers,
    body,
    signal,
    mode: "same-origin",
    credentials: "same-origin",
    cache: "no-store",
    redirect: "error",
  });
  if (!response.ok) {
    if (response.status === 503 && path === "/files/library") {
      const result = await response.json();
      throw new RequestError(response.status, result.error?.code);
    }
    throw new RequestError(response.status);
  }
  return response;
}

export async function json<T>(
  path: string,
  signal: AbortSignal,
  data?: object,
  key?: string,
  method = "POST",
  headers: Record<string, string> = {},
): Promise<T> {
  const visual = path.endsWith("/demo") || path.startsWith("/skydive/sessions/");
  const bounded = AbortSignal.any([signal, AbortSignal.timeout(visual ? 85000 : 12000)]);
  const response = data
    ? await request(
        path,
        bounded,
        {
          ...headers,
          "Content-Type": "application/json",
          "Idempotency-Key": key ?? crypto.randomUUID(),
        },
        method,
        JSON.stringify({ version: 1, ...data }),
      )
    : await request(path, bounded, headers);
  return response.json();
}

export type PersonalGroups = {
  groups: { room_id: string; title: string; bots: string[]; speaking: boolean; wave_epoch: number; revision: number; manageable: boolean; eligible: string[] }[];
  notices: { room_id: string; source_id: string; wave_epoch: number; code: "group_quota" }[];
};

const roomPath = (room: string) => "/rooms/" + encodeURIComponent(room);

const taskPath = (id: string) => "/tasks/" + encodeURIComponent(id);
const approvalPath = (id: string) => "/approvals/" + encodeURIComponent(id);

async function hashFile(data: Blob) {
  const hash = await crypto.subtle.digest("SHA-256", await data.arrayBuffer());
  return Array.from(new Uint8Array(hash), b => b.toString(16).padStart(2, "0")).join("");
}

function versionPath(file: FileVersion | string) {
  return typeof file === "string" ? "/files/shared/" + encodeURIComponent(file)
    : "/files/" + encodeURIComponent(file.file_id) + "/versions/" + file.version;
}

export const client = {
  files: (signal: AbortSignal) => json<FileList>("/files/library", signal),
  async upload(file: File, signal: AbortSignal, progress: (n: number) => void) {
    if (!file.size || file.size > 64 * 1024 * 1024) throw new RequestError(413);
    const media_type = /\.(txt|md|csv)$/i.test(file.name) ? "text/plain" : file.type;
    if (media_type !== "text/plain" && !["image/png", "image/jpeg"].includes(media_type)) throw new RequestError(422);
    if (media_type !== "text/plain" && file.size > 12 * 1024 * 1024) throw new RequestError(413);
    const sha256 = await hashFile(file);
    const start = await json<{ upload_id: string }>("/files/uploads", signal,
      { name: file.name, bytes: file.size, sha256, media_type });
    const path = "/files/uploads/" + encodeURIComponent(start.upload_id);
    const block = 1024 * 1024;
    for (let offset = 0; offset < file.size; offset += block) {
      const part = file.slice(offset, offset + block);
      const result = await request(path + "/content", AbortSignal.any([signal, AbortSignal.timeout(12000)]),
        { "Content-Type": "application/octet-stream", "Upload-Offset": String(offset), "Chunk-SHA256": await hashFile(part) },
        "PUT", part);
      const { received } = await result.json();
      if (received !== offset + part.size) throw new RequestError(409);
      progress(received);
    }
    try {
      return await json<{version_id: string}>(path + "/complete", signal, {});
    } catch (e) {
      // A definite content rejection leaves a staging reservation. Never
      // cancel an unconfirmed commit on disconnect or timeout.
      if (e instanceof RequestError && e.status === 422) await json(path, signal, {}, undefined, "DELETE");
      throw e;
    }
  },
  changeFile(file: FileVersion, signal: AbortSignal, action: "delete" | "share" | "revoke", room?: string) {
    const path = versionPath(file);
    return action === "delete" ? json(path, signal, {}, undefined, "DELETE")
      : json(path + "/" + action, signal, {room_id: room});
  },
  async readFile(file: FileVersion | string, signal: AbortSignal, purpose: "download" | "preview") {
    const path = versionPath(file);
    const permit = await json<{ticket: string; name: string; sha256: string; bytes: number; media_type: string}>(
      path + "/tickets", signal, {purpose});
    const response = await request(path, AbortSignal.any([signal, AbortSignal.timeout(12000)]),
      {"File-Ticket": permit.ticket, "File-Purpose": purpose});
    const data = await response.blob();
    if (purpose === "download" && (data.size !== permit.bytes || await hashFile(data) !== permit.sha256))
      throw new RequestError(409);
    signal.throwIfAborted();
    return {name: permit.name, bytes: permit.bytes, data};
  },
  progress: (id: string, signal: AbortSignal, cursor?: string) =>
    json<TaskProgress>(taskPath(id) + "/progress", signal, undefined, undefined, "GET",
      cursor ? {"Snapshot-Cursor": cursor} : {}),
  taskEvents: (id: string, cursor: string, signal: AbortSignal) =>
    request(taskPath(id) + "/events", signal, {Accept: "text/event-stream", "Last-Event-ID": cursor}),
  control: (task: TaskProgress, action: "pause" | "resume" | "cancel", signal: AbortSignal) =>
    json(taskPath(task.task_id) + "/" + action, signal, {
      expected_revision: task.task_revision,
      pause_revision: action === "resume" ? task.pause_revision : undefined,
    }),
  approval: (id: string, signal: AbortSignal) => json<Approval>(approvalPath(id), signal),
  decide: (approval: Approval, decision: "approve" | "deny", signal: AbortSignal) =>
    json(approvalPath(approval.id) + "/decision", signal, {expected_revision: approval.revision, decision}),
  account: (signal: AbortSignal) => json<Preferences>("/account", signal),
  preferences: (
    expected_revision: number,
    changes: Partial<Pick<Preferences, "reduce_motion" | "primary_bot_id" | "composer_prediction_enabled" | "composer_feedback_enabled">>,
    signal: AbortSignal,
  ) => json<Preferences>("/account", signal, { expected_revision, ...changes }, undefined, "PATCH"),
  predict: (room: string, answer_message_id: string, answer_revision: number, editor_nonce: string, signal: AbortSignal) =>
    json<Prediction>(roomPath(room) + "/composer-predictions", signal, { answer_message_id, answer_revision, editor_nonce }),
  prediction: (id: string, nonce: string, signal: AbortSignal) =>
    json<Prediction>("/composer-predictions/" + encodeURIComponent(id), signal, undefined, undefined, "GET", { "Editor-Nonce": nonce }),
  predictionEvent: (id: string, nonce: string, signal: AbortSignal, event: PredictionEvent) =>
    json("/composer-predictions/" + encodeURIComponent(id) + "/feedback", signal, { event }, undefined, "POST", { "Editor-Nonce": nonce }),
  cancelPrediction: (id: string, nonce: string, signal: AbortSignal, reason: CancelReason) =>
    json("/composer-predictions/" + encodeURIComponent(id) + "/cancel", signal, { reason }, undefined, "POST", { "Editor-Nonce": nonce }),
  async login(email: string, password: string, signal: AbortSignal) {
    const purpose = "login";
    const { challenge } = await json<{ challenge: string }>("/auth/challenges", signal, {
      email,
      purpose,
      channel: "password",
    });
    await json("/auth/password", signal, {
      email,
      password,
      challenge,
      purpose,
      agreement: "dev-1",
    });
  },
  logout: (signal: AbortSignal) => json("/auth/logout", signal, {}),
  personalGroups: (signal: AbortSignal) => json<PersonalGroups>("/groups", signal),
  changeGroup: (room: string, expected_revision: number, operation: "add" | "remove" | "archive", bot_id: string, key: string, signal: AbortSignal) =>
    json<{room_id: string; revision: number; operation: string}>("/groups/" + encodeURIComponent(room) + "/changes", signal, { expected_revision, operation, bot_id }, key),
  createGroup: (title: string, bots: string[], key: string, signal: AbortSignal) =>
    json<{ room_id: string }>("/groups", signal, { title, bots }, key),
  react: (room: string, message_id: string, emoji: string, active: boolean, key: string, signal: AbortSignal) =>
    json<{ id: string }>(roomPath(room) + "/reactions", signal, { message_id, emoji, active }, key),
  bots: (signal: AbortSignal) => json<{ bots: Bot[] }>("/bots", signal),
  async create(name: string, key: string, signal: AbortSignal) {
    return (await json<{ bot: Bot }>("/bots", signal, { name }, key)).bot;
  },
  photo: (id: string, digest: string) =>
    "/api/bots/" + encodeURIComponent(id) + "/avatar/" + digest,
  async avatar(bot: Bot, style: string, photo: string, key: string, signal: AbortSignal) {
    return (
      await json<{ bot: Bot }>(
        "/bots/" + encodeURIComponent(bot.id) + "/avatar",
        signal,
        { expected_revision: bot.revision, style, photo },
        key,
        "PATCH",
      )
    ).bot;
  },
  async renameVersion(bot: Bot, signal: AbortSignal) {
    const { bots } = await json<{ bots: Bot[] }>("/bots/" + encodeURIComponent(bot.id), signal);
    const current = bots[0];
    if (
      !current ||
      current.id !== bot.id ||
      current.default_dm_id !== bot.default_dm_id ||
      current.name !== bot.name
    )
      throw new RequestError(409);
    return String(current.revision);
  },
  async rename(id: string, name: string, version: string, key: string, signal: AbortSignal) {
    return (
      await json<{ bot: Bot }>(
        "/bots/" + encodeURIComponent(id),
        signal,
        { name, expected_revision: Number(version) },
        key,
        "PATCH",
      )
    ).bot;
  },
  send: async (
    room: string,
    body: string,
    key: string,
    signal: AbortSignal,
    reply_to_id?: string,
    mentions?: string[],
  ) => {
    const receipt = await json<{
      state: string;
      message_id: string;
      request_id?: string;
    }>(roomPath(room) + "/messages", signal, { body, reply_to_id, mentions }, key);
    if (receipt.state !== "accepted" || !receipt.message_id || !receipt.request_id)
      throw new RequestError(0);
    return receipt;
  },
  delivery: (room: string, id: string, signal: AbortSignal) =>
    json<{ room_id: string; id: string; posted?: boolean; delivery?: "sending" | "read" | "unconfirmed" }>(
      roomPath(room) + "/messages/" + encodeURIComponent(id), signal,
    ),
  read: (room: string, last_read_seq: number, cursor: string, signal: AbortSignal) =>
    json<{ last_read_seq: number }>(
      roomPath(room) + "/read",
      signal,
      { last_read_seq, cursor },
      undefined,
      "PUT",
    ),
  page: (room: string, signal: AbortSignal, cursor?: string, after?: number) =>
    json<Snapshot>(
      roomPath(room) + "/messages",
      signal,
      undefined,
      undefined,
      "GET",
      cursor ? { "Snapshot-Cursor": cursor, "After-Seq": String(after) } : {},
    ),
  events: (room: string, cursor: string, signal: AbortSignal) =>
    request(roomPath(room) + "/events", signal, {
      Accept: "text/event-stream",
      "Last-Event-ID": cursor,
    }),
};
