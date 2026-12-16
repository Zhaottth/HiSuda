import type { Bot, Snapshot, TaskProgress, Approval, Preferences, Prediction, PredictionEvent, CancelReason } from "./types";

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
  constructor(readonly status: number) {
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
  body?: string,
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
  if (!response.ok) throw new RequestError(response.status);
  return response;
}

async function json<T>(
  path: string,
  signal: AbortSignal,
  data?: object,
  key?: string,
  method = "POST",
  headers: Record<string, string> = {},
): Promise<T> {
  const bounded = AbortSignal.any([signal, AbortSignal.timeout(12000)]);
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

const roomPath = (room: string) => "/rooms/" + encodeURIComponent(room);

const taskPath = (id: string) => "/tasks/" + encodeURIComponent(id);
const approvalPath = (id: string) => "/approvals/" + encodeURIComponent(id);

export const client = {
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
  ) => {
    const receipt = await json<{
      state: string;
      message_id: string;
      request_id?: string;
    }>(roomPath(room) + "/messages", signal, { body, reply_to_id }, key);
    if (receipt.state !== "accepted" || !receipt.message_id || !receipt.request_id)
      throw new RequestError(0);
    return receipt;
  },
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
