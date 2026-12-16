import { useImperativeHandle, useEffect, useLayoutEffect, useRef, useState } from "react";
import { TaskBox } from "./components/TaskBox";
import { Bookmark, BookmarkMinus, Copy, CopyPlus, Reply, SmilePlus } from "lucide-react";
import { Actions, useChatActions, useCopy } from "./ChatActions";
import { client, failure } from "./client";
import type { Bot, Message, Snapshot } from "./types";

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
  onReply?: (message: Message, emoji?: string) => void;
  signal: AbortSignal;
  expired: () => void;
  snapshot: Snapshot;
  bot: Bot;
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

  const recentTasks = new Set(messages.flatMap(m => snapshot.tasks?.[m.id] ?? []).slice(-2));
  const actions = useChatActions();
  const { copy, feedback } = useCopy();
  const byId = new Map(messages.map((m) => [m.id, m]));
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
            const parent = message.reply_to_id && byId.get(message.reply_to_id);
            const before = previous?.created_at;
            const day = when && (!before || date.format(new Date(before)) !== date.format(when));
            const grouped =
              !day &&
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
                <article
                  tabIndex={-1}
                  data-message={message.id}
                  data-order={message.room_seq}
                  data-state={message.state}
                  data-seq={message.state === "streaming" ? undefined : message.room_seq}
                  className={"msg" + (mine ? " mine" : "") + (grouped ? " grouped" : "")}
                  aria-label={removed ? "已删除" : mine ? "我的消息" : bot.name + "的消息"}
                >
                  <div className="content">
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
                    <div
                      className="bubble"
                      dir="auto"
                      tabIndex={message.state === "published" ? 0 : undefined}
                      {...(message.state === "published" && message.body
                        ? actions.bind(message.id)
                        : {})}
                    >
                      {mine || removed ? summary(message) : <Answer body={message.body ?? ""} />}
                    </div>
                    {message.state === "interrupted" && <small>已中断，已保留收到的内容</small>}
                  </div>
                </article>
                {!removed && snapshot.tasks?.[message.id] && (
                  <TaskBox key={snapshot.tasks[message.id]} id={snapshot.tasks[message.id]} source={message.id}
                    signal={signal} expired={expired}
                    stream={recentTasks.has(snapshot.tasks[message.id])} />
                )}
              </div>
            );
          })}
          {readError && <p role="alert">{readError}</p>}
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
          {onReply && selected.sender_kind === "bot" && (
            <EmojiReplies choose={(emoji) => {
              actions.close();
              onReply(selected, emoji);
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

function EmojiReplies({ choose }: { choose: (emoji: string) => void }) {
  const [expanded, expand] = useState(false);
  const emojis = ["👍", "😂", "👎", "❤️", "🎉"];
  if (expanded) emojis.push("🙏", "👏", "😮", "🤔", "✨", "💡");
  return (
    <>
      <div className="emoji-replies" role="group" aria-label="表情回复">
        {emojis.map(emoji => (
          <button key={emoji} title={"引用回复，填入草稿 " + emoji}
            aria-label={"引用回复 " + emoji} onClick={() => choose(emoji)}>{emoji}</button>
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
