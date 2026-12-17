import { client, failure, RequestError } from "./client";
import type { Message, Room, Snapshot, TaskProgress, Connection } from "./types";

async function restore(room: string, signal: AbortSignal) {
  const page = await client.page(room, signal);
  if (page.room_id !== room || !page.cursor || page.messages.some((m) => m.room_id !== room))
    throw new RequestError(410);
  for (;;) {
    const after = page.messages.at(-1)?.room_seq;
    if (!after || after >= page.room_watermark) return page;
    const more = await client.page(room, signal, page.cursor, after);
    if (
      more.cursor !== page.cursor ||
      more.room_id !== room ||
      more.messages[0]?.room_seq !== after + 1
    )
      throw new RequestError(410);
    page.messages.push(...more.messages);
    if (more.tasks) page.tasks = { ...page.tasks, ...more.tasks };
  }
}

// Advance only after applying the complete, authorized projection.
function decode(snapshot: {visible_seq: number}, record: string) {
  const lines = record.split("\n");
  const field = (name: string) =>
    lines.find((l) => l.startsWith(name + ": "))?.slice(name.length + 2);
  const cursor = field("id"),
    kind = field("event"),
    data = field("data");
  if (!cursor || !data || !kind) throw new RequestError(410);
  const seq = Number(cursor.split(".", 1)[0]);
  if (seq <= snapshot.visible_seq) return;
  if (seq !== snapshot.visible_seq + 1) throw new RequestError(410);
  return { cursor, seq, kind, data };
}

function apply(snapshot: Snapshot, record: string): Snapshot {
  const event = decode(snapshot, record);
  if (!event) return snapshot;
  const { cursor, seq, kind, data } = event;
  const next = { ...snapshot, cursor, visible_seq: seq };
  if (kind === "task.link") {
    const link = JSON.parse(data);
    if (!link?.task_id || !snapshot.messages.some(m => m.id === link.source_id && m.state === "published"))
      throw new RequestError(410);
    next.tasks = {...snapshot.tasks, [link.source_id]: link.task_id};
    return next;
  }
  if (kind === "cursor") return next;
  if (kind === "message.reaction") {
    // 反应不增加消息序号，按整份服务器快照替换，重放不能叠加。
    const r: Message = JSON.parse(data);
    const i = snapshot.messages.findIndex(m => m.id === r.id && m.state === "published");
    if (i < 0 || r.room_id !== snapshot.room_id || !Array.isArray(r.reactions))
      throw new RequestError(410);
    next.messages = snapshot.messages.slice();
    next.messages[i] = { ...next.messages[i], reactions: r.reactions };
    return next;
  }
  const m: Message = JSON.parse(data);
  if (
    m.room_id !== snapshot.room_id ||
    kind !== "message." + (m.state === "streaming" ? "append" : m.state)
  )
    throw new RequestError(410);
  const index = snapshot.messages.findIndex((old) => old.id === m.id);
  const previous = snapshot.messages[index];
  if (!previous) {
    if (m.room_seq !== snapshot.room_watermark + 1) throw new RequestError(410);
    next.room_watermark = m.room_seq;
    next.messages = [...snapshot.messages, m];
  } else {
    if (
      previous.room_seq !== m.room_seq ||
      m.message_revision !== previous.message_revision + 1 ||
      (previous.state === "streaming" && !m.body?.startsWith(previous.body ?? ""))
    )
      throw new RequestError(410);
    next.messages = snapshot.messages.slice();
    next.messages[index] = m;
  }
  return next;
}

// 只通知列表重新读取授权快照。未读计数与消息正文始终来自服务端。
const delivered = new EventTarget();
export function refreshInbox() {
  delivered.dispatchEvent(new Event("delivered"));
}

export function subscribe(
  room: string,
  preview: boolean,
  update: (state: Room) => void,
  expired: () => void,
) {
  return follow(preview, signal => restore(room, signal),
    (s, signal) => client.events(room, s.cursor, signal), apply, update, expired, undefined, preview ? delivered : undefined);
}

export const finished = (task: TaskProgress) =>
  ["succeeded", "cancelled", "failed", "timed_out"].includes(task.task_state);

type State<T> = {connection: Connection; snapshot?: T; error?: string};

export function subscribeTask(
  id: string, source: string, stream: boolean,
  update: (state: State<TaskProgress>) => void, expired: () => void,
) {
  const verify = (task: TaskProgress) => {
    if (task.task_id !== id || task.source_id !== source || !task.progress_cursor ||
        task.steps.length !== task.total_steps || task.plan_revision < 1)
      throw new RequestError(410);
    return task;
  };
  return follow(!stream, async signal => verify(await client.progress(id, signal)),
    (s, signal) => client.taskEvents(id, s.progress_cursor, signal),
    (s, record) => {
      const e = decode(s, record);
      if (!e) return s;
      if (e.kind !== "task.updated") throw new RequestError(410);
      const next = verify({...JSON.parse(e.data), visible_seq: e.seq, progress_cursor: e.cursor});
      if (next.task_revision < s.task_revision || next.plan_revision < s.plan_revision)
        return {...s, visible_seq: e.seq, progress_cursor: e.cursor};
      return next;
    }, update, expired, finished);
}

function follow<T extends object>(
  preview: boolean, load: (signal: AbortSignal) => Promise<T>,
  open: (s: T, signal: AbortSignal) => Promise<Response>,
  reduce: (s: T, record: string) => T, update: (state: State<T>) => void,
  expired: () => void, complete?: (s: T) => boolean, refresh?: EventTarget,
) {
  const lifetime = new AbortController();
  let snapshot: T | undefined;
  let stream: AbortController;
  let timer: number | undefined;
  let delay = 400;

  async function connect() {
    timer = undefined;
    stream = new AbortController();
    const signal = AbortSignal.any([stream.signal, lifetime.signal]);
    let watchdog: number | undefined;
    const arm = () => {
      clearTimeout(watchdog);
      watchdog = window.setTimeout(() => stream.abort(), 15000);
    };
    try {
      snapshot ??= await load(signal);
      signal.throwIfAborted();
      // A single live stream leaves connections available for login, writes and other tabs.
      if (complete?.(snapshot)) return update({ connection: "preview", snapshot });
      if (preview) {
        update({ connection: "preview", snapshot });
        snapshot = undefined;
        timer = window.setTimeout(connect, 15000);
        return;
      }
      update({ connection: "loading", snapshot });
      arm();
      const response = await open(snapshot, signal);
      if (!response.body || !response.headers.get("content-type")?.startsWith("text/event-stream"))
        throw new RequestError(422);
      const reader = response.body
        .pipeThrough(new TextDecoderStream("utf-8", { fatal: true }))
        .getReader();
      update({ connection: "live", snapshot });
      let pending = "";
      for (;;) {
        const { done, value } = await reader.read();
        signal.throwIfAborted();
        if (done) throw new RequestError(0);
        arm();
        pending += value;
        let end: number;
        while ((end = pending.indexOf("\n\n")) >= 0) {
          const record = pending.slice(0, end);
          pending = pending.slice(end + 2);
          if (record.startsWith(":") || record.startsWith("retry:")) continue;
          snapshot = reduce(snapshot, record);
          update({ connection: "live", snapshot });
          if (complete?.(snapshot)) return;
        }
        if (pending.length > 256 * 1024) throw new RequestError(410);
        delay = 400;
      }
    } catch (error) {
      if (lifetime.signal.aborted) return;
      const { status, message } = failure(error);
      if (status === 401) return expired();
      if (status === 403 || status === 404)
        return update({ connection: "forbidden", error: message });
      if (status === 410 || error instanceof SyntaxError) snapshot = undefined;
      else if (status && status < 500 && status !== 429)
        return update({ connection: "error", error: message });
      update({ snapshot, connection: "reconnecting", error: message });
      timer = window.setTimeout(connect, delay);
      delay = Math.min(10000, delay * 2);
    } finally {
      clearTimeout(watchdog);
      stream.abort();
    }
  }
  const offline = () => stream?.abort();
  const online = () => {
    if (timer === undefined) return;
    clearTimeout(timer);
    void connect();
  };
  refresh?.addEventListener("delivered", online);
  window.addEventListener("offline", offline);
  window.addEventListener("online", online);
  void connect();
  return () => {
    lifetime.abort();
    clearTimeout(timer);
    refresh?.removeEventListener("delivered", online);
    window.removeEventListener("offline", offline);
    window.removeEventListener("online", online);
  };
}
