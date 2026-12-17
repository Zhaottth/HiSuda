import { SharedFile } from "./Files";
import { useImperativeHandle, useEffect, useLayoutEffect, useRef, useState } from "react";
import { TaskBox } from "./components/TaskBox";
import { Bookmark, BookmarkMinus, Copy, CopyPlus, Reply, SmilePlus } from "lucide-react";
import { Actions, useChatActions, useCopy } from "./ChatActions";
import { client, failure } from "./client";
import type { Message, Snapshot } from "./types";
import { Avatar, express } from "./Avatar";
import type { Conversation } from "./GroupChat";

export type Reading = {
  id?: string;
  offset?: number;
  seq?: number;
  latest?: number;
};

export const time = new Intl.DateTimeFormat("zh-CN", { hour: "2-digit", minute: "2-digit" });
const date = new Intl.DateTimeFormat("zh-CN", { dateStyle: "medium" });
export function summary(message: Message) {
  return message.state === "redacted" ? "消息已删除" : message.body;
}

// The floating mobile header covers the top of the scrollport.
function inset(node: HTMLElement) {
  return parseFloat(getComputedStyle(node).scrollPaddingTop) || 0;
}

// 只有对应消息的接收证据能推进已读，网络重试仅查询原消息。
function Delivery({ message, signal, expired, live }: {
  message: Message; signal: AbortSignal; expired: () => void; live: boolean;
}) {
  const [label, setLabel] = useState("发送中");
  const { room_id, id } = message;
  useEffect(() => {
    if (!live) return;
    const controller = new AbortController();
    const scope = AbortSignal.any([signal, controller.signal]);
    let timer: number | undefined;
    let delay = 350;
    let checking = false;
    async function check() {
      if (scope.aborted || document.hidden || checking) return;
      checking = true;
      try {
        const result = await client.delivery(room_id, id, scope);
        if (scope.aborted) return;
        if (result.room_id !== room_id || result.id !== id || !result.delivery) return setLabel("接收未确认");
        if (result.delivery === "read") {
          if (result.posted) return setLabel("已读 · 已发到群聊");
          // 接收早于发布，短暂复查原回执，不重发消息。
          setLabel("已读");
          if (message.sender_kind === "user") {
            timer = window.setTimeout(async () => {
              try {
                const receipt = await client.delivery(room_id, id, scope);
                if (!scope.aborted && receipt.id === id && receipt.room_id === room_id && receipt.posted)
                  setLabel("已读 · 已发到群聊");
              } catch { /* 保留已确认的接收状态 */ }
            }, 900);
          }
          return;
        }
        if (result.delivery !== "sending") return setLabel("接收未确认");
      } catch (e) {
        if (scope.aborted) return;
        const status = failure(e).status;
        if (status === 401) return expired();
        if (status === 403 || status === 404) return setLabel("接收未确认");
      } finally { checking = false; }
      timer = window.setTimeout(check, delay);
      delay = Math.min(delay * 1.5, 5000);
    }
    const resume = () => {
      if (!document.hidden) {
        clearTimeout(timer);
        void check();
      }
    };
    document.addEventListener("visibilitychange", resume);
    void check();
    return () => {
      controller.abort();
      clearTimeout(timer);
      document.removeEventListener("visibilitychange", resume);
    };
  }, [room_id, id, signal, expired, live]);
  return <span role="status" className="message-read">{label}</span>;
}

// 旧消息可能存了多次选择，展示每人的最后一个，原始历史保留。
function choices(message: Message) {
  return Array.from(new Map(message.reactions?.map(r => [r.actor,r])).values());
}

export function Timeline({
  locate,
  reading,
  onLeaveLatest,
  bookmark,
  mark,
  resumeMark,
  requests,
  onReply,
  snapshot,
  bot,
  live,
  signal,
  expired,
  confirmed,
  refresh,
}: {
  locate: React.RefObject<((id: string) => void) | null>;
  reading: React.RefObject<Reading>;
  onLeaveLatest?: () => void;
  bookmark?: string;
  mark: (id?: string) => void;
  resumeMark: React.RefObject<string | undefined>;
  requests: Record<string, string>;
  onReply?: (message: Message) => void;
  signal: AbortSignal;
  expired: () => void;
  snapshot: Snapshot;
  bot: Conversation;
  live: boolean;
  confirmed: (pos: number) => void;
  refresh: () => void;
}) {
  const list = useRef<HTMLDivElement>(null);
  const bottom = useRef(0);
  const seen = useRef(new Set<number>());
  const [readError, warn] = useState("");
  const [newer, setNewer] = useState(false);
  const { messages, room_id, last_read_seq, cursor } = snapshot;
  const group = "group" in bot ? bot.group : undefined;
  // 只响应本会话新确认的表情。重开历史和取消表情都不播放。
  const previous = useRef(snapshot);
  useEffect(() => {
    const before = previous.current;
    previous.current = snapshot;
    if (!live || before.room_id !== room_id || before.messages === messages) return;
    const prior = new Map(before.messages.map(m => [m.id, m]));
    for (const m of messages) {
      const old = prior.get(m.id);
      if (!old || m.state !== "published" || old.reactions === m.reactions) continue;
      for (const { actor, emoji } of choices(m)) {
        if (choices(old).some(r => r.actor === actor && r.emoji === emoji)) continue;
        const id = m.sender_kind === "bot" ? m.sender_id : actor;
        if (id && ("group" in bot ? bot.group.members.some(x => x.id === id) : id === bot.id))
          express(id, emoji);
      }
    }
  }, [snapshot, messages, live, room_id, bot]);
  // 旧发言保留署名。只有 members 能参与本轮提及和发言。
  const member = (id?: string) => group?.members.find(m => m.id === id) ?? group?.available.find(m => m.id === id);
  const [reactionError, report] = useState("");
  const pending = useRef(new Map<string, string>());
  const working = useRef(new Set<string>());
  function mineHas(message: Message, emoji: string) {
    return choices(message).some(r => r.emoji === emoji && (message.sender_kind === "user"
      ? r.actor === message.sender_id : group ? !member(r.actor) : r.actor !== message.sender_id));
  }
  // 提交明确的目标状态，重试沿用原键。只从事件流和快照绘制，不写草稿。
  async function react(message: Message, emoji: string) {
    if (working.current.has(message.id) || message.state !== "published" || !live) return;
    const active = !mineHas(message, emoji);
    const op = JSON.stringify([message.id, emoji, active]);
    const key = pending.current.get(op) ?? crypto.randomUUID();
    pending.current.set(op, key);
    working.current.add(message.id);
    report("");
    try {
      const result = await client.react(room_id, message.id, emoji, active, key, signal);
      if (result.id !== message.id) throw new Error();
      pending.current.delete(op);
      pending.current.delete(JSON.stringify([message.id, emoji, !active]));
    } catch (e) {
      if (signal.aborted) return;
      const { status, message: reason } = failure(e);
      if (status === 401) return expired();
      if (status && status < 500) pending.current.delete(op);
      report(status ? reason : "表情未确认，请核对原消息。");
    } finally { working.current.delete(message.id); }
  }
  const latestSent = messages.findLast((message) => message.sender_kind === "user");

  const recentTasks = new Set(messages.flatMap(m => snapshot.tasks?.[m.id] ?? []).slice(-2));
  const actions = useChatActions();
  const { copy, feedback } = useCopy();
  const byId = new Map(messages.map((m) => [m.id, m]));
  // 链接按原问题存储，清单跟在第一条公开回复后。最终成果不能再挂第二份清单。
  const linked = new Map<string, { id: string; source: string }>();
  const anchored = new Set<string>();
  // 无首句的审批可能先显示清单。后来的交付不能移动清单并重置折叠或审批状态。
  const shownWithoutReply = useRef(new Set<string>());
  useLayoutEffect(() => {
    for (const [anchor, task] of linked) {
      if (anchor === task.source) shownWithoutReply.current.add(task.id);
    }
  }, [linked]);
  for (const reply of messages) {
    const source = reply.reply_to_id;
    if (!source || reply.sender_kind !== "bot" || reply.state !== "published" ||
        byId.get(source)?.state !== "published" || anchored.has(source)) continue;
    const id = snapshot.tasks?.[source];
    if (id && !shownWithoutReply.current.has(id)) {
      linked.set(reply.id, { id, source });
      anchored.add(source);
    }
  }
  // 获准免发首句和历史审批没有回复可挂，仍须保留授权操作入口。
  for (const [source, id] of Object.entries(snapshot.tasks ?? {})) {
    if (!anchored.has(source) && byId.get(source)?.state === "published")
      linked.set(source, { id, source });
  }
  const selected = actions.target && byId.get(actions.target.id);
  const marked = bookmark && byId.get(bookmark)?.state === "published";
  const open = !!(selected && selected.state === "published" && selected.body);
  function jump(id: string) {
    const node = list.current!;
    const el = Array.from(node.querySelectorAll<HTMLElement>("[data-message]")).find(
      (item) => item.dataset.message === id,
    );
    if (!el) return;
    node.scrollTop +=
      el.getBoundingClientRect().top - node.getBoundingClientRect().top - inset(node) - 42;
    el.focus({ preventScroll: true });
    remember(node);
  }
  useImperativeHandle(locate, () => jump);
  function remember(node: HTMLElement) {
    if (node.scrollHeight - node.scrollTop - node.clientHeight < 12) {
      bottom.current = node.scrollHeight - node.clientHeight;
      reading.current = {};
      setNewer(false);
      return;
    }
    const top = node.getBoundingClientRect().top + inset(node);
    const first = Array.from(node.querySelectorAll<HTMLElement>("[data-message]")).find(
      (el) => el.getBoundingClientRect().bottom > top,
    );
    if (first)
      reading.current = {
        id: first.dataset.message,
        seq: Number(first.dataset.order),
        offset: first.getBoundingClientRect().top - top,
        latest: reading.current.latest ?? snapshot.room_watermark,
      };
    if (first) onLeaveLatest?.();
  }

  useLayoutEffect(() => {
    const node = list.current!;
    function restore() {
      const { id, seq, offset, latest } = reading.current;
      if (!id) {
        bottom.current = node.scrollHeight - node.clientHeight;
        node.scrollTop = node.scrollHeight;
        return;
      }
      const rows = Array.from(node.querySelectorAll<HTMLElement>("[data-message]"));
      const match = rows.find((el) => el.dataset.message === id && el.dataset.state !== "redacted");
      const row = match ?? rows.find((el) => Number(el.dataset.order) > seq!) ?? rows.at(-1);
      if (row)
        node.scrollTop +=
          row.getBoundingClientRect().top -
          node.getBoundingClientRect().top -
          inset(node) -
          (match ? offset! : 0);
      setNewer(snapshot.room_watermark > latest!);
    }
    restore();
    const resize = new ResizeObserver(restore);
    resize.observe(node);
    return () => resize.disconnect();
  }, [messages, reading, snapshot.room_watermark]);

  useLayoutEffect(() => {
    if (bookmark && !marked) mark(undefined);
    if (resumeMark.current) {
      if (marked && resumeMark.current === bookmark) jump(bookmark);
      resumeMark.current = undefined;
    }
  }, [bookmark, marked, resumeMark]);

  // Only a visible, contiguous terminal prefix may advance the room read receipt.
  useEffect(() => {
    if (!live || open) return;
    const node = list.current!;
    const scope = new AbortController();
    const bounded = AbortSignal.any([scope.signal, signal]);
    let timer: number;
    const report = async () => {
      if (document.hidden) return;
      let pos = last_read_seq;
      while (seen.current.has(pos + 1)) pos++;
      if (pos <= last_read_seq) return;
      try {
        const result = await client.read(room_id, pos, cursor, bounded);
        if (bounded.aborted) return;
        warn("");
        confirmed(result.last_read_seq);
      } catch (error) {
        if (bounded.aborted) return;
        const { status } = failure(error);
        if (status === 401) return expired();
        if (status === 410 || status === 403 || status === 404) return refresh();
        warn("已读状态未同步");
      }
    };
    const observer = new IntersectionObserver(
      (entries) => {
        if (document.hidden) return;
        for (const entry of entries) {
          if (entry.isIntersecting && entry.intersectionRect.height > 0)
            seen.current.add(Number((entry.target as HTMLElement).dataset.seq));
        }
        clearTimeout(timer);
        timer = window.setTimeout(report, 100);
      },
      { root: node, rootMargin: `-${inset(node)}px 0px 0px` },
    );
    function observe() {
      observer.disconnect();
      if (!document.hidden)
        node.querySelectorAll<HTMLElement>("[data-seq]").forEach((el) => observer.observe(el));
    }
    observe();
    document.addEventListener("visibilitychange", observe);
    return () => {
      clearTimeout(timer);
      scope.abort();
      observer.disconnect();
      document.removeEventListener("visibilitychange", observe);
    };
  }, [live, open, room_id, last_read_seq, cursor, expired, signal, refresh, confirmed]);

  return (
    <>
      <div
        className="timeline"
        ref={list}
        tabIndex={0}
        role="log"
        aria-label="私聊消息"
        onScroll={(event) => {
          const node = event.currentTarget;
          // Reflow can generate a scroll event before ResizeObserver runs.
          const end = node.scrollHeight - node.clientHeight;
          if (onLeaveLatest && !reading.current.id && bottom.current !== end) {
            bottom.current = end;
            node.scrollTop = end;
            return;
          }
          remember(node);
        }}
      >
        {marked && (
          <button className="resume-reading" onClick={() => jump(bookmark)}>
            <Bookmark size={14} />
            继续上次阅读
          </button>
        )}
        <div className="sheet">
          {!messages.length && <p className="empty">暂无消息</p>}
          {messages.map((message, index) => {
            const mine = message.sender_kind === "user",
              removed = message.state === "redacted";
            const when = message.created_at && new Date(message.created_at);
            const previous = messages[index - 1];
            const task = linked.get(message.id);
            const parent = message.reply_to_id && byId.get(message.reply_to_id);
            const before = previous?.created_at;
            const day = when && (!before || date.format(new Date(before)) !== date.format(when));
            const speaker = member(message.sender_id);
            const grouped =
              !group && !day &&
              when &&
              before &&
              when.valueOf() - Date.parse(before) < 300000 &&
              previous.sender_kind === message.sender_kind &&
              previous.state === "published" &&
              message.state === "published" &&
              [previous, message].every(
                (m) => m.body && m.body.length <= 90 && !m.body.includes("\n"),
              );
            return (
              <div key={message.id}>
                {when && (day || !before || when.valueOf() - Date.parse(before) >= 300000) && (
                  <div className="stamp">
                    {day && <div className="date">{date.format(when)}</div>}
                    <time className="message-time" dateTime={message.created_at}>
                      {time.format(when)}
                    </time>
                  </div>
                )}
                {!removed && message.via_bot && (
                  <div className="bot-route">消息来自 <bdi>{message.via_bot}</bdi></div>
                )}
                <article
                  tabIndex={-1}
                  data-message={message.id}
                  data-order={message.room_seq}
                  data-state={message.state}
                  data-seq={message.state === "streaming" ? undefined : message.room_seq}
                  className={"msg" + (mine ? " mine" : "") + (grouped ? " grouped" : "")}
                  aria-label={removed ? "已删除" : mine ? "我的消息" : (group ? speaker?.name ?? "搭档" : bot.name) + "的消息"}
                >
                  <div className="content">
                    {group && !mine && !removed && <span className="gc-speaker">
                      {speaker?.look && <Avatar identity={speaker.id} size={21} {...speaker.look}/>}
                      <bdi>{speaker?.name ?? "搭档"}</bdi>
                    </span>}
                    {mine &&
                      message.reply_to_id &&
                      (parent && parent.state === "published" ? (
                        <button className="reply-ref" onClick={() => jump(parent.id)}>
                          <Reply size={14} />
                          <span dir="auto">{parent.body}</span>
                        </button>
                      ) : (
                        <small>原消息不可用</small>
                      ))}
                    <div className="bubble-wrap">
                    <div
                      className="bubble"
                      dir="auto"
                      tabIndex={message.state === "published" ? 0 : undefined}
                      {...(message.state === "published" && message.body
                        ? actions.bind(message.id)
                        : {})}
                    >
                      {group && !removed && message.mentions?.map(id => {
                        const name = member(id)?.name ?? "搭档";
                        return message.body?.includes("@" + name) || message.body?.includes("＠" + name)
                          ? null : <b key={id}>@{name} </b>;
                      })}
                      {mine || removed ? summary(message) : <Answer body={message.body ?? ""} />}
                    </div>
                    {message.state === "published" && message.file_share && <SharedFile id={message.file_share} signal={signal} />}
                    {message.state === "published" && !!message.reactions?.length && (
                      <span className="reaction-stack">
                        {Array.from(new Set(choices(message).map(r => r.emoji))).map(emoji => {
                          const own = mineHas(message, emoji);
                          const actors = choices(message).filter(r => r.emoji === emoji);
                          const count = actors.length > 1 ? " " + actors.length : "";
                          const who = actors.map(r => member(r.actor)?.name ?? (group ? "我" : bot.name)).join("、");
                          return own ? <button key={emoji} className="reaction-badge" title={"取消表情 " + emoji}
                            aria-label={"取消表情 " + emoji} disabled={!live} onClick={() => void react(message, emoji)}>
                            {emoji}{count}
                          </button> : <span key={emoji} className="reaction-badge" title={who} aria-label={who+" 贴了 "+emoji}>{emoji}{count}</span>;
                        })}
                      </span>
                    )}
                    </div>
                    {mine && message.id === latestSent?.id && message.state === "published" && (
                      <Delivery key={message.id} message={message} signal={signal} expired={expired} live={live}/>
                    )}
                    {message.state === "interrupted" && <small>已中断，已保留收到的内容</small>}
                  </div>
                </article>
                {!removed && message.routed_to && (
                  <div className="bot-route">已委派给 <bdi>{message.routed_to}</bdi></div>
                )}
                {task && (
                  <TaskBox key={task.id} id={task.id} source={task.source}
                    signal={signal} expired={expired} recipient={!!message.routed_to} stream={recentTasks.has(task.id)} />
                )}
              </div>
            );
          })}
          {readError && <p role="alert">{readError}</p>}
          {reactionError && <p role="alert">{reactionError}</p>}
        </div>
        {newer && (
          <button
            className="newer"
            onClick={() => {
              const node = list.current!;
              node.scrollTop = node.scrollHeight;
              remember(node);
            }}
          >
            有新消息 ↓
          </button>
        )}
      </div>
      {feedback}
      {actions.target && open && selected && (
        <Actions target={actions.target} label="消息操作" close={actions.close}>
          {live && selected.sender_kind === "bot" && (
            <EmojiPicker active={emoji => mineHas(selected, emoji)} choose={(emoji) => {
              actions.close();
              void react(selected, emoji);
            }} />
          )}
          {onReply && (
            <button
              onClick={() => {
                actions.close();
                onReply(selected);
              }}
            >
              <Reply />
              回复
            </button>
          )}
          <button
            onClick={() => {
              actions.close();
              void copy(selected.body!);
            }}
          >
            <Copy />
            复制
          </button>
          {requests[selected.id] && (
            <button
              onClick={() => {
                actions.close();
                void copy(requests[selected.id]);
              }}
            >
              <CopyPlus />
              复制请求 ID
            </button>
          )}
          <hr />
          <button
            onClick={() => {
              const next = bookmark === selected.id ? undefined : selected.id;
              mark(next);
              actions.close();
            }}
          >
            {bookmark === selected.id ? (
              <>
                <BookmarkMinus />
                移除阅读标记
              </>
            ) : (
              <>
                <Bookmark />
                下次从这里继续
              </>
            )}
          </button>
        </Actions>
      )}
    </>
  );
}

function EmojiPicker({ active, choose }: { active: (emoji: string) => boolean; choose: (emoji: string) => void }) {
  const [expanded, expand] = useState(false);
  const emojis = ["👍", "😂", "👎", "❤️", "🎉"];
  if (expanded) emojis.push("🙏", "👏", "😮", "🤔", "✨", "💡", "😢");
  return (
    <>
      <div className="emoji-replies" role="group" aria-label="贴表情">
        {emojis.map(emoji => (
          <button key={emoji} title={(active(emoji) ? "取消表情 " : "贴表情 ") + emoji}
            aria-pressed={active(emoji)} aria-label={(active(emoji) ? "取消表情 " : "贴表情 ") + emoji}
            onClick={() => choose(emoji)}>{emoji}</button>
        ))}
        <button aria-label="更多表情" aria-expanded={expanded} onClick={() => expand(!expanded)}>
          <SmilePlus />
        </button>
      </div>
      <hr />
    </>
  );
}

function Answer({ body }: { body: string }) {
  // Keep the original text, including fence markers. Never interpret model HTML.
  return body.split(/(```[\s\S]*?```)/g).map((part, i) =>
    i % 2 ? (
      <code key={i}>{part}</code>
    ) : (
      part.split(/(https?:\/\/[^\s<>"'，。！？）)]+)/g).map((text, j) =>
        j % 2 && URL.canParse(text) ? (
          <a key={i + "-" + j} href={text} target="_blank" rel="noopener noreferrer">
            {text}
          </a>
        ) : (
          text
        ),
      )
    ),
  );
}
