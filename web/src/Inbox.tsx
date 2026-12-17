import {
  ArrowDown,
  Check,
  ChevronRight,
  Ellipsis,
  Folder,
  FolderPlus,
  ChevronLeft,
  ArrowUp,
  BellDot,
  BellOff,
  Copy,
  ExternalLink,
  Eye,
  EyeOff,
  PencilLine,
  Pin,
  PinOff,
  Plus,
  SlidersHorizontal,
  MessageCircleMore,
  Palette,
  FolderOpen,
  Search,
  X,
} from "lucide-react";
import { GroupAvatar, type Conversation } from "./GroupChat";
import { GroupHeading, GroupMenu, type Groups } from "./ConversationGroups";
import { Actions, useChatActions, useCopy } from "./ChatActions";
import { client, failure } from "./client";
import { useEffect, useLayoutEffect, useRef, useState, type RefObject } from "react";
import { Avatar, botAccent, type Look } from "./Avatar";
import { summary, time } from "./Timeline";
import type { Bot, Room } from "./types";

export type ListFlags = Record<
  string,
  { pin?: boolean; hide?: boolean; mark?: boolean; bookmark?: string }
>;

export function Inbox({
  groups,
  flags,
  change,
  mobile,
  section,
  navigate,
  library,
  openLibrary,
  bots,
  newGroup,
  renamed,
  signal,
  expired,
  primary,
  current,
  rooms,
  drafts,
  show,
  dark,
  hidden,
  query,
  notice,
  enter,
  resume,
  create,
  theme,
  settings,
}: {
  groups: Groups;
  flags: ListFlags;
  change: React.Dispatch<React.SetStateAction<ListFlags>>;
  mobile: boolean;
  section?: "library" | "custom" | "settings";
  navigate: (next?: "library" | "custom" | "settings") => void;
  library: boolean;
  openLibrary: () => void;
  bots: Conversation[];
  newGroup: React.ReactNode;
  renamed: (bot: Bot) => void;
  signal: AbortSignal;
  expired: () => void;
  primary?: Bot;
  current?: string;
  rooms: Record<string, Room>;
  drafts: Record<string, string>;
  show: (bot: Bot) => Look;
  dark: boolean;
  hidden: boolean;
  query: RefObject<HTMLInputElement | null>;
  notice: string;
  enter: (id: string) => void;
  resume?: () => void;
  create: () => void;
  theme: React.ReactNode;
  settings: () => void;
}) {
  const mainRoom = primary && rooms[primary.default_dm_id];
  const receiving = mainRoom?.connection === "live";
  const lastMessage = mainRoom?.snapshot?.messages.at(-1);
  const reply = receiving && lastMessage?.sender_kind === "bot" && lastMessage.state === "streaming"
    ? lastMessage.id
    : undefined;
  const [hint, setHint] = useState<string>();
  const liveBot = useRef<string | undefined>(undefined);
  // Only a newly arriving reply can cue the portrait. Snapshots, reconnects and
  // further chunks of the same reply must not replay the cue.
  useEffect(() => {
    const active = receiving ? primary?.id : undefined;
    const fresh = active && liveBot.current === active && reply && !document.hidden;
    liveBot.current = active;
    setHint(fresh ? reply : undefined);
    if (!fresh) return;
    const clear = () => setHint(undefined);
    const timer = window.setTimeout(clear, 2400);
    document.addEventListener("visibilitychange", clear);
    return () => {
      clearTimeout(timer);
      document.removeEventListener("visibilitychange", clear);
    };
  }, [primary?.id, receiving, reply]);

  const [filter, search] = useState("");
  const [collapsed, collapse] = useState(false);
  const rows = useRef<HTMLDivElement>(null);
  const anchor = useRef<{ id: string; offset: number } | undefined>(undefined);
  const term = filter.trim().toLowerCase();
  const [reveal, slide] = useState<{ id: string; side: "left" | "right" }>();
  const [rename, setRename] = useState<Bot>();
  const actions = useChatActions();
  const { copy, feedback } = useCopy();
  const [beyond, point] = useState<"above" | "below">();
  const matches = bots
    .filter(
      (b) =>
        b.name.toLowerCase().includes(term) &&
        (term || b === primary || !flags[b.default_dm_id]?.hide),
    )
    .sort((a, b) => {
      const latest = (row: Conversation) => Date.parse(rooms[row.default_dm_id]?.snapshot?.messages.at(-1)?.created_at ?? "") || 0;
      return Number(!!flags[b.default_dm_id]?.pin) - Number(!!flags[a.default_dm_id]?.pin) ||
        latest(b) - latest(a);
    });
  const selected = matches.find((b) => b.default_dm_id === actions.target?.id);
  const selectedId = selected?.default_dm_id;
  const group = groups.groups.find(g => g.id === actions.target?.id);
  const [submenu, openMenu] = useState<"move" | "more">();
  useLayoutEffect(() => { openMenu(undefined); }, [actions.target, mobile]);
  const preview = selectedId ? rooms[selectedId]?.snapshot?.messages.at(-1) : undefined;
  const markAction = selectedId && (
    <button onClick={() => toggle(selectedId, "mark")}>
      {flags[selectedId]?.mark ? <><BellOff />取消未读标记</> : <><BellDot />标为未读</>}
    </button>
  );
  const copyAction = selectedId && (
    <button onClick={() => { actions.close(); void copy(selectedId); }}>
      <Copy />复制对话 ID
    </button>
  );
  const windowAction = selectedId && (
    <button onClick={() => {
      actions.close();
      window.open("/#room=" + encodeURIComponent(selectedId), "_blank", "noopener,noreferrer");
    }}>
      <ExternalLink />在新窗口打开
    </button>
  );
  function toggle(id: string, field: "pin" | "hide" | "mark") {
    actions.close();
    slide(undefined);
    change((prev) => ({ ...prev, [id]: { ...prev[id], [field]: !prev[id]?.[field] } }));
  }
  function offscreen() {
    const node = rows.current!;
    const bounds = node.getBoundingClientRect();
    const dots = Array.from(node.querySelectorAll<HTMLElement>(".unread-dot"));
    const above = dots.filter((el) => el.getBoundingClientRect().bottom <= bounds.top).at(-1);
    const below = dots.find((el) => el.getBoundingClientRect().top >= bounds.bottom);
    point(above ? "above" : below ? "below" : undefined);
    return (above ?? below)?.closest<HTMLButtonElement>(".chatrow");
  }
  useLayoutEffect(() => {
    if (hidden) {
      slide(undefined);
      actions.close();
      return;
    }
    offscreen();
    const observer = new ResizeObserver(() => offscreen());
    observer.observe(rows.current!);
    return () => observer.disconnect();
  }, [hidden, rooms, flags, filter, bots, primary, groups.groups]);
  useEffect(() => {
    if (!reveal) return;
    const dismiss = (e: Event) => {
      if (e instanceof KeyboardEvent && e.key !== "Escape") return;
      if (e instanceof PointerEvent && (e.target as Element).closest(".row-wrap[data-side]"))
        return;
      e.stopPropagation();
      slide(undefined);
    };
    document.addEventListener("keydown", dismiss);
    document.addEventListener("pointerdown", dismiss);
    return () => {
      document.removeEventListener("keydown", dismiss);
      document.removeEventListener("pointerdown", dismiss);
    };
  }, [reveal]);
  function swipeAction(id: string, field: "pin" | "hide" | "mark") {
    return {
      // A touch immediately following a horizontal fling may not produce click.
      onPointerUp(e: React.PointerEvent<HTMLButtonElement>) {
        if (
          e.pointerType === "touch" &&
          e.isPrimary &&
          e.currentTarget.contains(document.elementFromPoint(e.clientX, e.clientY))
        )
          toggle(id, field);
      },
      onClick() {
        toggle(id, field);
      },
    };
  }
  function marker(id: string) {
    const snapshot = rooms[id]?.snapshot;
    const delta = snapshot ? snapshot.room_watermark - snapshot.last_read_seq : 0;
    const marked = flags[id]?.mark;
    if (!snapshot || (!delta && !marked)) return null;
    return (
      <em
        className="unread-dot"
        role="img"
        aria-label={delta > 0 ? delta + " 条未读" : "手动标为未读"}
      />
    );
  }
  useLayoutEffect(() => {
    const el = rows.current!;
    if (hidden || !anchor.current) return;
    const saved = anchor.current;
    const row = Array.from(el.querySelectorAll<HTMLElement>("[data-room]")).find(
      (item) => item.dataset.room === saved.id,
    );
    if (row)
      el.scrollTop +=
        row.getBoundingClientRect().top - el.getBoundingClientRect().top - saved.offset;
  }, [hidden, bots]);

  function top() {
    anchor.current = undefined;
    rows.current!.scrollTop = 0;
    collapse(false);
  }
  function track() {
    const node = rows.current!;
    if (!node.clientHeight) return;
    slide(undefined);
    offscreen();
    if (node.scrollTop < 2) return top();
    const first = Array.from(node.querySelectorAll<HTMLElement>("[data-room]")).find(
      (item) => item.getBoundingClientRect().bottom > node.getBoundingClientRect().top,
    );
    if (first)
      anchor.current = {
        id: first.dataset.room!,
        offset: first.getBoundingClientRect().top - node.getBoundingClientRect().top,
      };
    if (node.scrollTop > 48) collapse(true);
  }
  return (
    <>
    <aside
      className="list"
      aria-label="全部聊天"
      data-hero={(!!primary && matches.includes(primary) && !collapsed) || undefined}
      style={primary ? botAccent(show(primary), dark) : undefined}
    >
      <header className="inbox-head">
        {resume ? (
          <button className="icon" aria-label="返回原会话" onClick={resume}>
            <ChevronLeft />
          </button>
        ) : (
          theme
        )}
        <button className="inbox-title" aria-label="全部聊天" onClick={top} title="回到顶部">
          <span className="list-wordmark" aria-hidden="true">
            hi suda
            <i />
          </span>
          {collapsed && <ArrowUp size={16} />}
        </button>
        {newGroup}
        <button className="add-chat" aria-label="创建苏打搭档" onClick={create}>
          <Plus size={21} />
        </button>
      </header>
      <div className="list-body">
        {beyond && (
          <button
            className={"jump-unread " + beyond}
            onClick={() => {
              const row = offscreen();
              row?.scrollIntoView({ block: "center" });
              row?.focus({ preventScroll: true });
            }}
          >
            {beyond === "above" ? <ArrowUp size={16} /> : <ArrowDown size={16} />}更多未读消息
          </button>
        )}
        <div className="rows" ref={rows} onScroll={track}>
          {notice && <p role="alert">{notice}</p>}
          {!matches.length && (
            <p className="empty">{bots.length ? "没有匹配的会话" : "还没有可访问的私聊"}</p>
          )}
          {groups.arrange(matches, primary, !!term).map((bot) => {
            if ("folded" in bot) return (
              <GroupHeading
                key={bot.id}
                group={bot}
                expanded={!!term || !bot.folded}
                {...actions.bind(bot.id, undefined, mobile)}
                onClick={() => {
                  if (term) {
                    search("");
                    if (bot.folded) return;
                  }
                  groups.fold(bot);
                }}
              />
            );
            const id = bot.default_dm_id;
            const room = rooms[id];
            const snapshot = room?.snapshot;
            const last = snapshot?.messages.at(-1);
            const flag = flags[id];
            const allowed = !!snapshot && room.connection !== "forbidden";
            const main = bot === primary;
            const side = allowed && !main && reveal?.id === id ? reveal.side : undefined;
            const status =
              room?.connection === "forbidden"
                ? "无权访问"
                : room?.connection === "error"
                  ? "同步失败"
                  : room?.connection === "reconnecting"
                    ? "连接中断，正在重连"
                    : null;
            return (
              <div key={id} className="row-wrap" data-side={side}>
                {side === "left" && (
                  <div className="row-tools">
                    <button
                      aria-label={flag?.pin ? "取消置顶" : "置顶"}
                      {...swipeAction(id, "pin")}
                    >
                      {flag?.pin ? <PinOff /> : <Pin />}
                    </button>
                    <button
                      className="hide-row"
                      aria-label={flag?.hide ? "恢复显示" : "从列表隐藏"}
                      {...swipeAction(id, "hide")}
                    >
                      {flag?.hide ? <Eye /> : <EyeOff />}
                    </button>
                  </div>
                )}
                {side === "right" && (
                  <div className="row-tools">
                    <button
                      className="mark-row"
                      aria-label={flag?.mark ? "取消未读标记" : "标为未读"}
                      {...swipeAction(id, "mark")}
                    >
                      {flag?.mark ? <BellOff /> : <BellDot />}
                    </button>
                  </div>
                )}
                <button
                  {...(allowed
                    ? actions.bind(
                        id,
                        main
                          ? undefined
                          : (side) => slide((prev) => (prev?.id === id ? undefined : { id, side })),
                      )
                    : {})}
                  data-room={id}
                  aria-current={id === current}
                  className={
                    "chatrow" + (current === id ? " chosen" : "") + (main ? " primary-bot" : "")
                  }
                  onClick={() => {
                    if (reveal) return slide(undefined);
                    enter(id);
                  }}
                >
                  <span className="portrait-wrap">
                    {"group" in bot ? <GroupAvatar group={bot.group} size={48}/> : <Avatar
                      {...show(bot)}
                      identity={bot.id}
                      size={main ? 94 : 48}
                      motion={main && reply ? "working" : "idle"}
                    />}
                    {main && hint && hint === reply && (
                      <span className="reply-hint" role="status">正在回复</span>
                    )}
                    {main && (
                      <svg className="sparkles" viewBox="0 0 150 94" aria-hidden="true">
                        <path
                          fill="currentColor"
                          d="M16 26Q17 35 26 36Q17 37 16 46Q15 37 6 36Q15 35 16 26M131 48Q132 55 139 56Q132 57 131 64Q130 57 123 56Q130 55 131 48"
                        />
                        <path
                          stroke="currentColor"
                          strokeWidth="2.8"
                          strokeLinecap="round"
                          d="M23 64l5-6M122 22l6-8M129 30l10-3"
                        />
                      </svg>
                    )}
                  </span>
                  <div>
                    <section>
                      <b dir="auto">{bot.name}</b>
                      {main && marker(id)}
                      {!main && flag?.pin && <Pin size={14} aria-label="已置顶" />}
                      {!main && flag?.hide && <EyeOff size={14} aria-label="已隐藏" />}
                      {main && <span className="identity">主搭档</span>}
                      {!main && last?.created_at && (
                        <time>{time.format(new Date(last.created_at))}</time>
                      )}
                    </section>
                    <section>
                      <span dir="auto">
                        {status ??
                          (drafts[id]?.trim()
                            ? "草稿 · " + drafts[id]
                            : last
                              ? summary(last)
                              : snapshot
                                ? "暂无消息"
                                : "正在同步")}
                      </span>
                      {main && last?.created_at && (
                        <time>{time.format(new Date(last.created_at))}</time>
                      )}
                      {!main && marker(id)}
                    </section>
                  </div>
                </button>
              </div>
            );
          })}
        </div>
      </div>
      {feedback}
      {group && actions.target && (
        <Actions label="分组操作" target={actions.target} close={actions.close}>
          <GroupMenu group={group} model={groups} mobile={mobile} close={actions.close} />
        </Actions>
      )}
      {selected && selectedId && rooms[selectedId]?.snapshot &&
        rooms[selectedId].connection !== "forbidden" && actions.target && (
        <Actions
          label="会话操作"
          target={actions.target}
          close={actions.close}
          preview={mobile && (
            <section className="press-preview">
              <header>
                {"group" in selected ? <GroupAvatar group={selected.group} size={34}/> : <Avatar {...show(selected)} identity={selected.id} size={34} motion="idle" />}
                <strong dir="auto">{selected.name}</strong>
              </header>
              <p dir="auto" data-sender={preview?.sender_kind}>
                {!preview ? "暂无消息" : preview.state === "published"
                  ? summary(preview) : preview.state === "redacted"
                  ? "消息已删除" : preview.state === "interrupted" ? "回复已中断" : "正在回复"}
              </p>
            </section>
          )}
        >
          {submenu === "move" ? (
            <>
              <button onClick={() => openMenu(undefined)}><ChevronLeft />移动到</button>
              <hr />
              {groups.groups.map(g => (
                <button key={g.id} disabled={groups.owner(selectedId) === g.id}
                  onClick={() => { groups.move(selectedId, g.id); actions.close(); }}>
                  <Folder /><span dir="auto">{g.name}</span>
                  {groups.owner(selectedId) === g.id && <Check className="tail" />}
                </button>
              ))}
              <hr />
              <button onClick={() => { actions.close(); groups.edit({ kind: "create", room: selectedId }); }}>
                <FolderPlus />创建分组
              </button>
            </>
          ) : (
            <>
              <div className="row-menu" inert={submenu === "more"}>
              {mobile && markAction}
              {selected !== primary && (
                <>
                  <button onClick={() => toggle(selectedId, "pin")}>
                    {flags[selectedId]?.pin ? <><PinOff />取消置顶</> : <><Pin />置顶</>}
                  </button>
                  <button onClick={() => openMenu("move")}>
                    <Folder />{mobile ? "移动到" : "移至"}<ChevronRight className="tail" />
                  </button>
                </>
              )}
              {!mobile && <>{markAction}{windowAction}<hr /></>}
              {!("group" in selected) && <button onClick={() => { actions.close(); setRename(selected); }}>
                <PencilLine />重命名搭档
              </button>}
              {!mobile && <><hr />{copyAction}<hr /></>}
              {selected !== primary && (
                <button className={mobile && !flags[selectedId]?.hide ? "destructive" : ""}
                  onClick={() => toggle(selectedId, "hide")}>
                  {flags[selectedId]?.hide ? <><Eye />恢复显示</> : <><EyeOff />从列表隐藏</>}
                </button>
              )}
              </div>
              {mobile && (
                <div className="row-more" data-expanded={submenu === "more"}>
                  <button aria-expanded={submenu === "more"}
                    onClick={() => openMenu(submenu === "more" ? undefined : "more")}>
                    <Ellipsis />更多<ChevronRight className="tail" />
                  </button>
                  {submenu === "more" && <><hr />{copyAction}{windowAction}</>}
                </div>
              )}
              {!submenu && <small>列表整理仅在本页生效</small>}
            </>
          )}
        </Actions>
      )}
      {rename && rooms[rename.default_dm_id]?.snapshot && (
        <Rename
          bot={rename}
          signal={signal}
          expired={expired}
          close={() => setRename(undefined)}
          saved={(updated) => {
            renamed(updated);
            setRename(undefined);
          }}
        />
      )}
      <div className="list-search">
        {!mobile && (
          <>
            <button className="icon" aria-label="设置" onClick={settings}>
              <SlidersHorizontal size={20} />
            </button>
            <button
              className="icon"
              aria-label="资料空间"
              title="资料空间"
              aria-pressed={library}
              onClick={openLibrary}
            >
              <FolderOpen size={20} />
            </button>
          </>
        )}
        <div className="search">
          <button type="button" aria-label="查找会话" onClick={() => query.current?.focus()}>
            <Search size={19} />
          </button>
          <input
            type="search"
            ref={query}
            aria-label="搜索会话"
            placeholder="搜索会话"
            value={filter}
            onChange={(e) => {
              top();
              search(e.target.value);
            }}
          />
        </div>
      </div>
    </aside>
      {mobile && (!hidden || section) && (
        <nav className="mobile-tabs" aria-label="底部导航">
          <button
            aria-current={!section ? "page" : undefined}
            onClick={() => {
              if (section) return navigate();
              search("");
              top();
            }}
          >
            <MessageCircleMore />
            聊天
          </button>
          <button onClick={() => navigate("custom")} aria-current={section === "custom" ? "page" : undefined}>
            <Palette />
            自定义
          </button>
          <button onClick={() => navigate("library")} aria-current={library ? "page" : undefined}>
            <FolderOpen />
            资料空间
          </button>
          <button onClick={settings} aria-current={section === "settings" ? "page" : undefined}>
            <SlidersHorizontal />
            设置
          </button>
        </nav>
      )}
    </>
  );
}

function Rename({
  bot,
  signal,
  expired,
  close,
  saved,
}: {
  bot: Bot;
  signal: AbortSignal;
  expired: () => void;
  close: () => void;
  saved: (bot: Bot) => void;
}) {
  const [version, ready] = useState("");
  const [name, edit] = useState(bot.name);
  const [error, warn] = useState("");
  const [busy, setBusy] = useState(false);
  const [retry, setRetry] = useState<string>();
  const form = useRef<HTMLDialogElement>(null);
  function failed(err: unknown) {
    const { status, message } = failure(err);
    if (status === 401) return expired();
    if (status === 409) ready("");
    warn(status === 409 ? "搭档资料已变动，请刷新列表后重新修改。" : message);
  }
  useEffect(() => {
    const controller = new AbortController();
    const scope = AbortSignal.any([controller.signal, signal]);
    form.current!.showModal();
    client.renameVersion(bot, scope).then(ready, (err) => {
      if (!scope.aborted) failed(err);
    });
    return () => controller.abort();
  }, [bot, signal]);
  return (
    <dialog
      ref={form}
      onCancel={(e) => {
        e.preventDefault();
        if (!busy) close();
      }}
      aria-label="重命名搭档"
    >
      <form
        className="form dialog"
        onSubmit={async (e) => {
          e.preventDefault();
          if (busy || !version || !name.trim()) return;
          setBusy(true);
          const key = retry ?? crypto.randomUUID();
          try {
            const response = await client.rename(bot.id, name.trim(), version, key, signal);
            if (!signal.aborted && response.id === bot.id) saved(response);
          } catch (err) {
            if (signal.aborted) return;
            const status = failure(err).status;
            setRetry(!status || status >= 500 ? key : undefined);
            failed(err);
          } finally {
            setBusy(false);
          }
        }}
      >
        <header>
          <h2>重命名搭档</h2>
          <button type="button" disabled={busy} aria-label="关闭" onClick={close}>
            <X />
          </button>
        </header>
        <label>
          搭档名称
          <input
            autoFocus
            required
            maxLength={80}
            value={name}
            readOnly={busy || !!retry}
            onChange={(e) => edit(e.target.value)}
          />
        </label>
        {error && <p role="alert">{error}</p>}
        <button
          className="primary"
          disabled={!version || busy || !name.trim() || name.trim() === bot.name}
        >
          {retry ? "核对原请求" : "保存"}
        </button>
      </form>
    </dialog>
  );
}
