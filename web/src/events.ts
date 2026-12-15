import { client, failure, RequestError } from "./client";
import type { Message, Room, Snapshot } from "./types";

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
  }
}

// Advance only after applying the complete, authorized projection.
function apply(snapshot: Snapshot, record: string): Snapshot {
  const lines = record.split("\n");
  const field = (name: string) =>
    lines.find((l) => l.startsWith(name + ": "))?.slice(name.length + 2);
  const cursor = field("id"),
    kind = field("event"),
    data = field("data");
  if (!cursor || !data || !kind) throw new RequestError(410);
  const seq = Number(cursor.split(".", 1)[0]);
  if (seq <= snapshot.visible_seq) return snapshot;
  if (seq !== snapshot.visible_seq + 1) throw new RequestError(410);
  const next = { ...snapshot, cursor, visible_seq: seq };
  if (kind === "cursor") return next;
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

export function subscribe(
  room: string,
  preview: boolean,
  update: (state: Room) => void,
  expired: () => void,
) {
  const lifetime = new AbortController();
  let snapshot: Snapshot | undefined;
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
      snapshot ??= await restore(room, signal);
      signal.throwIfAborted();
      // A single live stream leaves connections available for login, writes and other tabs.
      if (preview) {
        update({ connection: "preview", snapshot });
        snapshot = undefined;
        timer = window.setTimeout(connect, 15000);
        return;
      }
      update({ connection: "loading", snapshot });
      arm();
      const response = await client.events(room, snapshot.cursor, signal);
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
          snapshot = apply(snapshot, record);
          update({ connection: "live", snapshot });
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
  window.addEventListener("offline", offline);
  window.addEventListener("online", online);
  void connect();
  return () => {
    lifetime.abort();
    clearTimeout(timer);
    window.removeEventListener("offline", offline);
    window.removeEventListener("online", online);
  };
}
