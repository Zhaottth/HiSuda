import { Computer, ComputerPane } from "./Computer";
import { useComposerPrediction } from "./useComposerPrediction";
import { Personal } from "./Personal";
import { CameraCapture } from "./CameraCapture";
import { Library, useMaterials } from "./Library";
import { GroupEditor, useGroups } from "./ConversationGroups";
import { Projects } from "./Projects";
import { Inbox, type ListFlags } from "./Inbox";
import { DraftImport, draftBytes } from "./DraftImport";
import { Timeline, type Reading } from "./Timeline";
import {
  ChevronLeft,
  Menu,
  PanelLeft,
  Monitor,
  Palette,
  Settings as Gear,
  Phone,
  VolumeOff,
  Maximize,
  Clock3,
  Star,
  Search,
  FolderOpen,
  Bookmark,
  ChevronRight,
  Plus,
  CirclePlus,
  Mic,
  ArrowUp,
  Check,
  Sparkles,
  Moon,
  Ellipsis,
  RefreshCw,
  Sun,
  X,
} from "lucide-react";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type FormEvent,
} from "react";
import { flushSync } from "react-dom";
import {
  Avatar,
  PhotoEditor,
  botAccent,
  botColors,
  colorNames,
  shapes,
  type BotColor,
  type Look,
} from "./Avatar";
import lightIcon from "./assets/hisoda_icon.svg";
import darkIcon from "./assets/hisoda_icon_dark.svg";
import { client, failure } from "./client";
import { subscribe } from "./events";
import type { Bot, Room, Preferences, Snapshot } from "./types";
import { useNearbyGaze } from "./useNearbyGaze";

import { useGroupMentions } from "./Mentions";
import { GroupSettings, NewGroup, usePersonalGroups, type Conversation } from "./GroupChat";

const FEATURES = {
  scheduledTasks: false,
  voiceCall: false,
  autoRead: false,
} as const;

const show = (bot: Bot): Look => {
  const [shape, color, digest] = bot.avatar.split("/");
  return {
    photo: digest && /^[a-f0-9]{64}$/.test(digest) ? client.photo(bot.id, digest) : undefined,
    shape: shapes.find((s) => s === shape) ?? "圆角方形",
    color: (Object.keys(botColors) as BotColor[]).find((c) => c === color) ?? "晴空蓝",
  };
};

const small = matchMedia("(max-width: 740px)");
const channels = new BroadcastChannel("hisuda-session");
const states = {
  live: "已连接",
  loading: "正在同步",
  preview: "正在同步",
  reconnecting: "连接中断，正在重连",
  forbidden: "无权访问",
  error: "同步失败",
};

export function App() {
  const [dark, theme] = useState(() => matchMedia("(prefers-color-scheme: dark)").matches);
  const [bots, setBots] = useState<Bot[]>();
  const [busy, setBusy] = useState(true);
  const [notice, setNotice] = useState("");
  const session = useRef(new AbortController());
  useLayoutEffect(() => {
    document.documentElement.dataset.theme = dark ? "dark" : "light";
  }, [dark]);

  const clear = useCallback((message: string) => {
    session.current.abort();
    session.current = new AbortController();
    history.replaceState(null, "");
    setBots(undefined);
    setBusy(false);
    setNotice(message);
  }, []);
  const expired = useCallback(() => clear("登录已失效，请重新登录。"), [clear]);

  async function discover(signal: AbortSignal) {
    try {
      const { bots } = await client.bots(signal);
      if (!signal.aborted) setBots(bots);
    } catch (error) {
      if (!signal.aborted && failure(error).status !== 401) setNotice(failure(error).message);
    } finally {
      if (!signal.aborted) setBusy(false);
    }
  }

  useEffect(() => {
    void discover(session.current.signal);
    channels.onmessage = () => clear("其他标签页已切换登录状态。");
    const restore = (event: PageTransitionEvent) => {
      if (event.persisted) location.reload();
    };
    window.addEventListener("pageshow", restore);
    return () => {
      window.removeEventListener("pageshow", restore);
      session.current.abort();
      channels.onmessage = null;
    };
  }, [clear]);

  async function login(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy) return;
    const data = new FormData(event.currentTarget);
    setBusy(true);
    setNotice("");
    const { signal } = session.current;
    try {
      await client.login(String(data.get("email")).trim(), String(data.get("password")), signal);
      if (signal.aborted) return;
      channels.postMessage("changed");
      await discover(signal);
    } catch (error) {
      if (signal.aborted) return;
      const { status, message } = failure(error);
      setNotice(status === 401 ? "邮箱或密码不正确。" : message);
      setBusy(false);
    }
  }

  async function logout() {
    clear("");
    setBusy(true);
    channels.postMessage("changed");
    const { signal } = session.current;
    try {
      await client.logout(signal);
    } catch (error) {
      if (!signal.aborted && failure(error).status !== 401)
        setNotice("未确认退出，请在网络恢复后重新退出。");
    } finally {
      if (!signal.aborted) setBusy(false);
    }
  }

  const mark = (
    <img
      className="brand-mark"
      src={dark ? darkIcon : lightIcon}
      width={36}
      height={36}
      alt="Hi Suda"
    />
  );
  const toggle = (
    <button
      aria-label={dark ? "浅色模式" : "深色模式"}
      className="icon"
      onClick={() => theme(!dark)}
    >
      {dark ? <Sun size={20} /> : <Moon size={20} />}
    </button>
  );
  if (!bots)
    return (
      <main className="login">
        {toggle}
        <form className="form" onSubmit={login}>
          <div className="portrait">
            {mark}
            <h1>登录 Hi Suda</h1>
          </div>
          <label>
            邮箱
            <input type="email" autoComplete="username" required name="email" />
          </label>
          <label>
            密码
            <input
              type="password"
              autoComplete="current-password"
              required
              name="password"
              maxLength={256}
            />
          </label>
          {notice && <p role="alert">{notice}</p>}
          {notice.startsWith("未确认退出") && (
            <button type="button" disabled={busy} onClick={logout}>
              重新退出
            </button>
          )}
          <button className="primary" disabled={busy}>
            {busy ? "正在验证…" : "登录"}
          </button>
        </form>
      </main>
    );
  return (
    <Workspace
      initial={bots}
      dark={dark}
      signal={session.current.signal}
      expired={expired}
      toggle={toggle}
      logout={logout}
    />
  );
}

type Session = { signal: AbortSignal; expired: () => void };
function Workspace({
  initial,
  dark,
  signal,
  expired,
  toggle,
  logout,
}: Session & {
  initial: Bot[];
  dark: boolean;
  toggle: React.ReactNode;
  logout: () => void;
}) {
  const [bots, setBots] = useState(initial);
  const personal = usePersonalGroups(bots, show, signal, expired);
  const conversations = personal.items;
  const [selected, select] = useState<string | undefined>(() => {
    const room = new URLSearchParams(location.hash.slice(1)).get("room") ?? history.state?.room;
    return typeof room === "string" && room ? room : undefined;
  });
  useLayoutEffect(() => {
    if (location.hash.startsWith("#room=")) {
      history.replaceState({ room: selected }, "", location.pathname + location.search);
      if (!selected) {
        warn("会话不存在或已无权访问。");
        setInbox(true);
      }
    }
  }, []);
  const groups = useGroups();
  const materials = useMaterials();
  const [section, setSection] = useState<"library" | "custom" | "settings" | "projects" | undefined>(
    history.state?.section,
  );
  const library = section === "library";
  const settings = section === "settings" || section === "custom" || section === "projects";
  const [inbox, setInbox] = useState(!!history.state?.inbox);
  const query = useRef<HTMLInputElement>(null);
  const [flags, change] = useState<ListFlags>({});
  const resumeMark = useRef<string | undefined>(undefined);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [rooms, setRooms] = useState<Record<string, Room>>({});
  const [dialog, open] = useState<"create" | "look" | "primaryLook">();
  const [notice, warn] = useState("");
  const [narrow, resize] = useState(small.matches);
  const [preferences, setPreferences] = useState<Preferences>();
  const primary = bots.find(
    (b) =>
      b.id === preferences?.primary_bot_id && rooms[b.default_dm_id]?.connection !== "forbidden",
  );
  const chosen = conversations.find((b) => b.default_dm_id === selected);
  const [folded, fold] = useState(false);
  const active = !preferences || (selected && !chosen) || library || (narrow && (inbox || settings)) ? undefined : (chosen ?? primary);
  const needsChoice =
    !!preferences &&
    !primary &&
    bots.some((b) => rooms[b.default_dm_id]?.connection !== "forbidden");
  const current = active?.default_dm_id;
  // 新回复可能同时完成了建群。只读最新列表，不从聊天正文触发任何操作。
  const latest = current && active ? rooms[current]?.snapshot?.messages.at(-1) : undefined;
  const lastReply = latest?.sender_kind === "bot" && latest.state === "published" ? latest.id : undefined;
  useEffect(() => {
    if (lastReply && personal.enabled) void personal.refresh();
  }, [lastReply, personal.enabled, personal.refresh]);
  const reduced = preferences?.reduce_motion === true;
  useNearbyGaze(current, settings || !!dialog || needsChoice, reduced);
  const [saving, setSaving] = useState(false);
  const [preferenceError, setPreferenceError] = useState("");
  const loadPreferences = useCallback(async () => {
    try {
      const value = await client.account(signal);
      if (!signal.aborted)
        setPreferences((prev) => (prev && prev.version > value.version ? prev : value));
    } catch (error) {
      if (!signal.aborted && failure(error).status === 401) expired();
      else setPreferenceError("未能读取聊天设置。");
    }
  }, [signal, expired]);
  useEffect(() => {
    void loadPreferences();
    const reload = () => void loadPreferences();
    window.addEventListener("focus", reload);
    preferenceChanges?.addEventListener("message", reload);
    return () => {
      window.removeEventListener("focus", reload);
      preferenceChanges?.removeEventListener("message", reload);
    };
  }, [loadPreferences]);
  useEffect(() => {
    if (selected && !chosen && !personal.loading) {
      warn("会话不存在或已无权访问。");
      select(undefined);
      setInbox(true);
    } else if (active && !chosen) select(active.default_dm_id);
  }, [active, chosen, selected, personal.loading]);

  async function update(changes: Parameters<typeof client.preferences>[1]) {
    if (saving || !preferences) return;
    setSaving(true);
    setPreferenceError("");
    try {
      const result = await client.preferences(preferences.version, changes, signal);
      if (!signal.aborted) {
        setPreferences((prev) => (prev && prev.version > result.version ? prev : result));
        preferenceChanges?.postMessage("changed");
        return true;
      }
    } catch (error) {
      setPreferenceError(failure(error).message);
      await loadPreferences();
    } finally {
      setSaving(false);
    }
  }
  function enter(room: string) {
    setSection(undefined);
    if (flags[room]?.mark) change((prev) => ({ ...prev, [room]: { ...prev[room], mark: false } }));
    if (small.matches && !history.state?.room) history.pushState({ room }, "");
    else history.replaceState({ room }, "");
    select(room);
    setInbox(false);
    fold(false);
  }
  function back() {
    if (!small.matches) {
      fold((prev) => !prev);
      return;
    }
    history.pushState({ room: current, inbox: true }, "");
    select(current);
    setInbox(true);
  }

  useLayoutEffect(() => {
    if (narrow && !inbox && current)
      document.querySelector<HTMLElement>(".threadhead .back")?.focus({ preventScroll: true });
  }, [current, inbox, narrow]);
  useEffect(() => {
    const reset = () => {
      select(history.state?.room);
      setInbox(!!history.state?.inbox);
      setSection(history.state?.section);
    };
    const escape = (event: KeyboardEvent) => {
      if (
        event.key === "Escape" &&
        !document.querySelector("dialog[open]") &&
        (history.state?.section || (small.matches && history.state?.inbox && !query.current?.value))
      )
        history.back();
    };
    window.addEventListener("keydown", escape);
    const change = () => resize(small.matches);
    window.addEventListener("popstate", reset);
    small.addEventListener("change", change);
    return () => {
      window.removeEventListener("popstate", reset);
      window.removeEventListener("keydown", escape);
      small.removeEventListener("change", change);
    };
  }, []);

  const refresh = useCallback(async () => {
    try {
      const result = await client.bots(signal);
      if (signal.aborted) return;
      setBots(result.bots);
      void loadPreferences();
      setRooms({});
      warn("");
    } catch (error) {
      if (signal.aborted) return;
      if (failure(error).status === 401) return expired();
      warn(failure(error).message);
    }
  }, [signal, expired, loadPreferences]);

  // 主动刷新会清空快照，更新搭档列表时需要重连。群轮次和额度变化无需重连。
  const roomKeys = JSON.stringify(conversations.map(c => c.default_dm_id));
  useEffect(() => {
    const ids: string[] = JSON.parse(roomKeys);
    const keep = new Set(ids);
    function retain<T>(values: Record<string, T>) {
      if (Object.keys(values).every(id => keep.has(id))) return values;
      return Object.fromEntries(Object.entries(values).filter(([id]) => keep.has(id)));
    }
    setRooms(retain);
    setDrafts(retain);
    const stops = ids.map(id =>
      subscribe(
        id,
        id !== current,
        (room) => {
          if (!signal.aborted)
            setRooms((prev) => {
              const read = prev[id]?.snapshot?.last_read_seq ?? 0;
              const snapshot = room.snapshot;
              return {
                ...prev,
                [id]:
                  snapshot && read > snapshot.last_read_seq
                    ? { ...room, snapshot: { ...snapshot, last_read_seq: read } }
                    : room,
              };
            });
        },
        expired,
      ),
    );
    return () => stops.forEach((stop) => stop());
  }, [roomKeys, bots, current, signal, expired]);

  if (!preferences && !preferenceError)
    return (
      <p className="empty" role="status">
        正在同步会话…
      </p>
    );
  const visibleUnread = conversations.flatMap((bot) => {
    const id = bot.default_dm_id;
    const snapshot = rooms[id]?.snapshot;
    return snapshot &&
      (!flags[id]?.hide || bot === primary) &&
      (flags[id]?.mark || snapshot.room_watermark > snapshot.last_read_seq)
      ? [id]
      : [];
  });
  function navigate(next: typeof section) {
    if (section === next) return;
    if (next === "settings") void loadPreferences();
    const state = { ...history.state, room: chosen?.default_dm_id, section: next };
    if (!next) state.inbox = true;
    if (section && !next && inbox) return history.back();
    if (section) history.replaceState(state, "");
    else history.pushState(state, "");
    setSection(next);
    if (!next) setInbox(true);
  }
  function openLibrary() {
    if (library) return history.back();
    navigate("library");
  }
  const editingBot = dialog === "primaryLook" ? primary : active && !("group" in active) ? active : undefined;
  function updated(bot: Bot) {
    setBots((prev) => prev.map((b) => (b.id === bot.id && b.revision < bot.revision ? bot : b)));
  }

  return (
    <div
      data-folded={(folded && !narrow) || undefined}
      data-section={section}
      data-reduced={reduced || undefined}
      className={"shell" + (active ? " conversation" : "")}
    >
      <Inbox
        groups={groups}
        flags={flags}
        change={change}
        mobile={narrow}
        section={section === "projects" ? "custom" : section}
        navigate={navigate}
        library={library}
        openLibrary={openLibrary}
        bots={conversations}
        newGroup={personal.enabled && <NewGroup bots={bots} signal={signal} refresh={personal.refresh} enter={enter}/>}
        signal={signal}
        expired={expired}
        renamed={updated}
        rooms={rooms}
        show={show}
        primary={primary}
        current={library ? undefined : (chosen?.default_dm_id ?? current)}
        drafts={drafts}
        dark={dark}
        hidden={narrow ? !!active || !!section : folded}
        query={query}
        notice={notice}
        enter={enter}
        resume={narrow && inbox && chosen ? () => history.back() : undefined}
        create={() => open("create")}
        theme={toggle}
        settings={() => navigate("settings")}
      />
      {preferenceError && !settings && !needsChoice && (
        <p className="pref-error" role="alert">
          {preferenceError}
        </p>
      )}
      <Library
        signal={signal}
        bots={bots}
        accent={primary ? botAccent(show(primary), dark) : undefined}
        materials={materials}
        onRemove={groups.unlink}
        visible={library}
        close={() => history.back()}
        unread={!!visibleUnread.length}
        bookmarks={bots.filter(
          (b) => flags[b.default_dm_id]?.bookmark && rooms[b.default_dm_id]?.snapshot,
        )}
        resume={(id) => {
          resumeMark.current = flags[id]?.bookmark;
          enter(id);
        }}
      />
      {!active && !section && (
        <main className="thread">
          <p className="hello">选择或创建一位搭档开始私聊</p>
        </main>
      )}
      {conversations.map((bot) => {
        const id = bot.default_dm_id;
        return (
          <Chat
            key={id}
            bot={bot}
            primary={bot === primary}
            onArchived={() => {
              if (primary && !small.matches) enter(primary.default_dm_id);
              else {
                history.replaceState({ inbox: true }, "");
                select(undefined);
                setInbox(true);
              }
            }}
            openLibrary={openLibrary}
            goPrimary={primary && primary !== bot ? () => enter(primary.default_dm_id) : undefined}
            sidebar={narrow ? undefined : !folded}
            bookmark={flags[id]?.bookmark}
            mark={(bookmark) => change((prev) => ({ ...prev, [id]: { ...prev[id], bookmark } }))}
            resumeMark={resumeMark}
            otherUnread={visibleUnread.some((room) => room !== id)}
            preferences={preferences}
            draft={drafts[id] ?? ""}
            edit={(text) => setDrafts((prev) => ({ ...prev, [id]: text }))}
            makePrimary={!saving && !("group" in bot) && bot !== primary ? async () => {
              if (confirm("将“" + bot.name + "”设为主搭档？以后从手机图标打开，会先来这里。"))
                await update({ primary_bot_id: bot.id });
            } : undefined}
            visible={id === current}
            menu={settings || !!dialog || needsChoice}
            room={rooms[id]}
            signal={signal}
            expired={expired}
            look={"group" in bot ? undefined : show(bot)}
            dark={dark}
            back={back}
            customize={() => open("look")}
            refresh={refresh}
            confirmed={(pos) =>
              setRooms((prev) => {
                const room = prev[id];
                if (!room?.snapshot || room.snapshot.last_read_seq >= pos) return prev;
                return {
                  ...prev,
                  [id]: { ...room, snapshot: { ...room.snapshot, last_read_seq: pos } },
                };
              })
            }
          />
        );
      })}
      {needsChoice && !saving && (
        <dialog
          aria-label="选择主搭档"
          ref={(el) => {
            if (el && !el.open) el.showModal();
          }}
          onCancel={(event) => event.preventDefault()}
        >
          <div className="dialog">
            <h2>选择一位主搭档</h2>
            <p>以后从手机图标打开，会先来这里。你可以随时更换。</p>
            {bots
              .filter((b) => rooms[b.default_dm_id]?.connection !== "forbidden")
              .map((bot) => (
                <button
                  key={bot.id}
                  className="pick"
                  onClick={async () => {
                    if (await update({ primary_bot_id: bot.id })) enter(bot.default_dm_id);
                  }}
                >
                  <Avatar {...show(bot)} identity={bot.id} />
                  {bot.name}
                </button>
              ))}
            {preferenceError && <p role="alert">{preferenceError}</p>}
            <button onClick={refresh}>刷新会话</button>
          </div>
        </dialog>
      )}
      {section === "projects" ? (
        <Projects
          mobile={narrow}
          model={groups}
          materials={materials}
          rooms={bots.filter(b => {
            const room = rooms[b.default_dm_id];
            return b !== primary && room?.snapshot && room.connection !== "forbidden";
          })}
          enter={enter}
          close={() => navigate("custom")}
        />
      ) : settings && (
        <Personal
          key={section}
          custom={section === "custom"}
          mobile={narrow}
          close={() => history.back()}
          onCustom={() => navigate("custom")}
          projects={() => navigate("projects")}
          refresh={() => {
            history.back();
            void refresh();
          }}
          logout={logout}
          error={preferenceError}
          theme={toggle}
          prediction={preferences && (
            <section aria-label="聊天">
              <div><Sparkles /><span>聊天</span></div>
              <label>
                <span>下一句建议<small>{preferences.composer_available
                  ? "根据本人私聊最近三轮生成，费用计入当前空间模型额度。接受后可编辑。"
                  : "当前空间暂未开放下一句建议。"}</small></span>
                <input type="checkbox" aria-label="下一句建议"
                  disabled={saving || (!preferences.composer_available && !preferences.composer_prediction_enabled)}
                  checked={preferences.composer_prediction_enabled}
                  onChange={(e) => void update({composer_prediction_enabled:e.target.checked})}/>
              </label>
              <label>
                <span>建议使用统计<small>只记录展示、接受、忽略和发送状态，不收集草稿。</small></span>
                <input type="checkbox" aria-label="建议使用统计"
                  disabled={saving || (!preferences.composer_available && !preferences.composer_feedback_enabled)}
                  checked={preferences.composer_feedback_enabled}
                  onChange={(e) => void update({composer_feedback_enabled:e.target.checked})}/>
              </label>
            </section>
          )}
          motion={preferences && (
            <label>
              <Sparkles />
              <span>头像动效<small>跟随系统的减少动态效果设置</small></span>
              <input
                type="checkbox"
                aria-label="头像动效"
                checked={!reduced}
                disabled={saving}
                onChange={(e) => void update({ reduce_motion: !e.target.checked })}
              />
            </label>
          )}
          appearance={primary && (
            <button
              disabled={!rooms[primary.default_dm_id]?.snapshot}
              onClick={() => open("primaryLook")}
            >
              <Avatar identity={primary.id} {...show(primary)} size={40} />
              <span>主搭档头像<small dir="auto">{primary.name}</small></span>
              <ChevronRight />
            </button>
          )}
        />
      )}
      {groups.editor && <GroupEditor model={groups} action={groups.editor} />}
      {dialog &&
        (dialog === "create" || (editingBot && rooms[editingBot.default_dm_id]?.snapshot)) && (
          <Settings
            create={dialog === "create"}
            first={!bots.length}
            key={dialog === "create" ? "new" : editingBot?.id}
            bot={editingBot}
            look={editingBot && show(editingBot)}
            signal={signal}
            expired={expired}
            close={() => open(undefined)}
            save={(bot) => {
              if (dialog !== "create") updated(bot);
              if (dialog === "create") {
                if (!bots.length) void update({ primary_bot_id: bot.id });
                setBots((prev) => prev.some((b) => b.id === bot.id) ? prev : [...prev, bot]);
                enter(bot.default_dm_id);
              }
              open(undefined);
            }}
          />
        )}
    </div>
  );
}

function Chat({
  onArchived,
  primary,
  openLibrary,
  goPrimary,
  sidebar,
  bookmark,
  mark,
  resumeMark,
  otherUnread,
  preferences,
  draft,
  edit,
  makePrimary,
  menu,
  bot,
  room,
  visible,
  signal,
  expired,
  back,
  look,
  dark,
  customize,
  refresh,
  confirmed,
}: Session & {
  bot: Conversation;
  onArchived: () => void;
  room?: Room;
  primary: boolean;
  openLibrary: () => void;
  goPrimary?: () => void;
  sidebar?: boolean;
  bookmark?: string;
  mark: (id?: string) => void;
  resumeMark: React.RefObject<string | undefined>;
  otherUnread: boolean;
  preferences?: Preferences;
  draft: string;
  edit: (text: string) => void;
  makePrimary?: () => void;
  menu: boolean;
  visible: boolean;
  back: () => void;
  look?: Look;
  dark: boolean;
  customize: () => void;
  refresh: () => void;
  confirmed: (pos: number) => void;
}) {
  const id = bot.default_dm_id;
  const group = "group" in bot ? bot.group : undefined;
  const snapshot = room?.connection === "preview" ? undefined : room?.snapshot;
  const reading = useRef<Reading>({});
  const locate = useRef<((message: string) => void) | null>(null);
  const [details, showDetails] = useState(false);
  const [audioInfo, explain] = useState<"通话" | "自动朗读">();
  const [overlay, setOverlay] = useState(false);
  const [computerOpen, setComputerOpen] = useState(false);
  const [computerActive, setComputerActive] = useState(false);
  useEffect(() => {
    if (!visible || "group" in bot) return;
    let alive = true;
    const ctrl = new AbortController();
    fetch("/api/devices", { credentials: "same-origin", signal: ctrl.signal })
      .then((r) => (r.ok ? r.json() : null))
      .then((data: { devices?: { bot_id: string; state: string }[] } | null) => {
        if (!alive || !data?.devices) return;
        setComputerActive(data.devices.some((d) => d.bot_id === bot.id && d.state === "active"));
      })
      .catch(() => {});
    return () => {
      alive = false;
      ctrl.abort();
    };
  }, [visible, bot, computerOpen]);
  const [dockWidth, setDockWidth] = useState(520);
  const [resizingDock, setResizingDock] = useState(false);
  const [wideSplit, setWideSplit] = useState(
    () => typeof window !== "undefined" && window.matchMedia("(min-width: 1024px)").matches,
  );
  const workspaceRef = useRef<HTMLDivElement>(null);
  const desktop = sidebar !== undefined;
  useEffect(() => {
    const mq = window.matchMedia("(min-width: 1024px)");
    const sync = () => setWideSplit(mq.matches);
    sync();
    mq.addEventListener("change", sync);
    return () => mq.removeEventListener("change", sync);
  }, []);
  useEffect(() => {
    if (!visible) setComputerOpen(false);
  }, [visible]);
  useEffect(() => {
    if (!visible) {
      showDetails(false);
      explain(undefined);
    }
  }, [visible]);
  const [notice, warn] = useState("");
  const [full, setFull] = useState(!!document.fullscreenElement);
  useEffect(() => {
    if (!visible) return;
    const sync = () => setFull(!!document.fullscreenElement);
    sync();
    document.addEventListener("fullscreenchange", sync);
    return () => document.removeEventListener("fullscreenchange", sync);
  }, [visible]);
  const [sending, setSending] = useState(false);
  const [uncertain, setUncertain] = useState(false);
  const pending = useRef<{ key: string; body: string; reply?: string; mentions?: string[] } | null>(null);
  const [reply, setReply] = useState<string>();
  const [requests, setRequests] = useState<Record<string, string>>({});
  const parent = reply && snapshot?.messages.find((m) => m.id === reply && m.state === "published");
  const sendingNow = useRef(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const [tool, setTool] = useState<"file" | "dictation">();
  const [photoOpen, setPhotoOpen] = useState(false);
  const touch = useRef<React.Touch | null>(null);
  const connection = room?.connection ?? "loading";
  const live = connection === "live";
  useEffect(() => {
    if (!visible || connection === "forbidden") setTool(undefined);
  }, [visible, connection]);
  const mentions = useGroupMentions(group, field, draft, edit, !!group && visible && connection !== "forbidden" && !sending && !uncertain && !menu && !tool);
  const prediction = useComposerPrediction(
    field, signal, preferences, !group && visible && live && !uncertain && !menu && !audioInfo && !photoOpen &&
      !reply && !tool && !details, snapshot?.messages.at(-1), draft, edit,
    () => !reading.current.id, expired,
  );
  const [compact, setCompact] = useState(!desktop);
  useLayoutEffect(() => {
    const node = field.current?.closest(".composewrap");
    if (!node) return;
    const touch = matchMedia("(pointer: coarse)");
    const measure = () => setCompact(!desktop || touch.matches || node.clientWidth < 580);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    touch.addEventListener("change", measure);
    return () => {
      observer.disconnect();
      touch.removeEventListener("change", measure);
    };
  }, [desktop, visible, connection]);
  // Once the chip disappears a second tap can target the timeline below
  // it. Keep focus only for a repeat at the original chip during acceptance.
  const acceptedHint = useRef<DOMRect | null>(null);
  function guardRepeat(event: React.MouseEvent) {
    const bounds = acceptedHint.current;
    if (!bounds || !event.detail || !compact || !prediction.guardClick() ||
        event.clientX < bounds.left || event.clientX > bounds.right ||
        event.clientY < bounds.top || event.clientY > bounds.bottom) return;
    event.preventDefault();
    event.stopPropagation();
  }
  const ghost = !compact && prediction.text;
  const canSend = live && !sending && draft.trim() !== "" && (!reply || !!parent || uncertain);
  const streaming = snapshot?.messages.some((m) => m.state === "streaming");
  useEffect(() => {
    if (connection === "forbidden") {
      reading.current = {};
      if (bookmark) mark(undefined);
      setReply(undefined);
      setRequests({});
      edit("");
      pending.current = null;
      setUncertain(false);
      warn("");
    }
  }, [connection]);
  useLayoutEffect(() => {
    const node = field.current;
    if (!node) return;
    node.style.height = "auto";
    node.style.height = node.scrollHeight + "px";
  }, [draft, visible, !!snapshot, ghost]);

  async function send() {
    if (!canSend || sendingNow.current) return;
    if (new TextEncoder().encode(draft).length > draftBytes)
      return warn("消息超过 1 KiB，请缩短后发送。");
    const attempt = pending.current ?? { key: crypto.randomUUID(), body: draft, reply, mentions: mentions.ids() };
    const committed = prediction.sending(attempt.body);
    sendingNow.current = true;
    pending.current = attempt;
    setSending(true);
    warn("");
    try {
      const receipt = await client.send(id, attempt.body, attempt.key, signal, attempt.reply, attempt.mentions);
      if (signal.aborted || pending.current !== attempt) return;
      pending.current = null;
      const { message_id, request_id } = receipt;
      committed(message_id);
      if (request_id) setRequests((prev) => ({ ...prev, [message_id]: request_id }));
      setReply(undefined);
      setUncertain(false);
      edit("");
    } catch (error) {
      if (signal.aborted || pending.current !== attempt) return;
      const { status, message } = failure(error);
      if (status === 401) return expired();
      const unknown = !status || status >= 500;
      if (!unknown) pending.current = null;
      setUncertain(unknown);
      warn(unknown ? "提交结果未知，可用原请求核对。" : message);
    } finally {
      sendingNow.current = false;
      setSending(false);
    }
  }

  if (!visible) return null;
  const toggleDetails = () => showDetails((opened) => !opened);
  const camera = !group && !desktop && !draft.trim() && !sending && !uncertain;
  const plus = (
    <button
      className="draft-tool"
      title="从文件导入文字"
      aria-label="从文件导入文字"
      disabled={sending || uncertain}
      onClick={() => setTool("file")}
    >
      {desktop ? <Plus size={21} /> : <CirclePlus size={22} />}
    </button>
  );
  const dockedComputer = computerOpen && wideSplit && !group;
  return (
    <>
      <div
        ref={workspaceRef}
        className={"thread-workspace" + (dockedComputer ? " with-computer" : "")}
      >
      <main
        className="thread"
        data-primary={primary || undefined}
        data-group={group ? true : undefined}
        style={look && botAccent(look, dark)}
        onMouseDownCapture={guardRepeat}
        onClickCapture={guardRepeat}
        onTouchStart={(event) => {
          touch.current = event.touches.length === 1 ? event.touches[0] : null;
        }}
        onTouchCancel={() => {
          touch.current = null;
        }}
        onTouchEnd={(event) => {
          const start = touch.current,
            end = event.changedTouches[0];
          touch.current = null;
          if (
            small.matches &&
            start &&
            start.clientX < 48 &&
            end.clientX - start.clientX > 72 &&
            Math.abs(end.clientY - start.clientY) < 44
          )
            back();
        }}
      >
        <header className="threadhead" data-primary={primary || undefined}>
          <button
            className="icon back"
            aria-label={
              sidebar !== undefined
                ? sidebar
                  ? "收起侧栏"
                  : "展开侧栏"
                : primary
                  ? "全部聊天"
                  : "返回会话"
            }
            aria-expanded={sidebar}
            onClick={back}
          >
            {sidebar !== undefined ? (
              <PanelLeft size={20} />
            ) : primary ? (
              <Menu size={22} />
            ) : (
              <ChevronLeft size={24} />
            )}
            {!desktop && <span>{primary ? "聊天" : "返回"}</span>}
            {otherUnread && <i className="back-unread" aria-label="其他会话有未读" />}
          </button>
          <div className="threadtitle">
            <h2>
              {"group" in bot ? (
                <GroupSettings bot={bot} signal={signal} onArchived={onArchived} visible={visible}/>
              ) : <button
                className="facebutton"
                aria-label={
                  bot.name + (primary ? " · 主搭档" : "") + (desktop ? " · 搭档详情" : " · 聊天操作")
                }
                title={desktop ? "查看" + bot.name + "的详情" : "头像与聊天操作"}
                aria-haspopup="dialog"
                aria-expanded={details}
                onClick={toggleDetails}
              >
                <Avatar
                  {...look}
                  identity={bot.id}
                  motion={streaming && live ? "working" : "idle"}
                />
                <span className="partner-name">
                  <span dir="auto">{bot.name}</span>
                  {primary && <small>主搭档</small>}
                </span>
                {desktop && (
                  <ChevronRight className="title-chevron" size={16} aria-hidden="true" />
                )}
              </button>}
            </h2>
            <div className={"thread-meta" + (live && !streaming ? " sr-hint" : "")}>
              <small role="status">{streaming && live ? "正在接收" : states[connection]}</small>
            </div>
          </div>
          <div className="headtools">
            {!group && (
              <button
                className={"icon head-computer" + (computerActive ? " is-active" : "")}
                aria-label={computerOpen ? (desktop ? "收起云电脑分屏" : "关闭云电脑") : (desktop ? "打开云电脑分屏" : "打开云电脑")}
                title={computerActive ? "云电脑 · 运行中" : computerOpen ? "收起云电脑" : "打开云电脑"}
                aria-pressed={computerOpen}
                onClick={() => setComputerOpen((v) => !v)}
              >
                <Monitor size={19} />
                {computerActive && <i className="computer-dot" aria-label="云电脑运行中" />}
              </button>
            )}
            {FEATURES.voiceCall && (
              <button
                className="icon"
                aria-label="通话可用性说明"
                title="通话 · 尚未开放"
                aria-haspopup="dialog"
                onClick={() => explain("通话")}
              >
                <Phone size={20} />
              </button>
            )}
            {group ? (goPrimary && <button className="icon" aria-label="回主搭档" title="回主搭档" onClick={goPrimary}><Star size={19}/></button>) : (!desktop && FEATURES.autoRead) ? (
              <button
                className="icon"
                aria-label="自动朗读可用性说明"
                title="自动朗读 · 尚未开放"
                aria-haspopup="dialog"
                onClick={() => explain("自动朗读")}
              >
                <VolumeOff size={21} />
              </button>
            ) : (
              <button
                className="icon"
                aria-label="更多聊天设置"
                title="更多"
                aria-haspopup="dialog"
                aria-expanded={details}
                onClick={toggleDetails}
              >
                <Ellipsis />
              </button>
            )}
          </div>
        </header>
        {room?.error && !live && connection === "error" && (
          <p className="connection-note" role="alert">
            {room.error}
          </p>
        )}
        {snapshot ? (
          <Timeline
            locate={locate}
            snapshot={snapshot}
            bot={bot}
            live={live && !menu && !audioInfo && !photoOpen && tool !== "file" && !(details && overlay)}
            reading={reading}
            onLeaveLatest={preferences?.composer_prediction_enabled ? prediction.scroll : undefined}
            bookmark={bookmark}
            mark={mark}
            resumeMark={resumeMark}
            requests={requests}
            onReply={
              sending || uncertain
                ? undefined
                : (message) => {
                    setReply(message.id);
                    field.current?.focus({ preventScroll: true });
                  }
            }
            signal={signal}
            expired={expired}
            confirmed={confirmed}
            refresh={refresh}
          />
        ) : (
          <div className="timeline" />
        )}
        {connection !== "forbidden" && (
          <div className="composewrap">
            <div role="status" className="feedback">
              {sending ? "发送中" : notice || (group?.quota && "仅你可见 · 本轮因额度不足结束")}
            </div>
            {reply && (
              <div className="reply-draft">
                <div>
                  <b>
                    {parent
                      ? "回复 " + (parent.sender_kind === "user" ? "自己" : bot.name)
                      : "原消息不可用"}
                  </b>
                  {parent && <span dir="auto">{parent.body}</span>}
                </div>
                <button
                  className="icon"
                  disabled={sending || uncertain}
                  aria-label="取消回复"
                  onClick={() => setReply(undefined)}
                >
                  <X size={18} />
                </button>
              </div>
            )}
            {tool === "file" && (
              <DraftImport
                draft={draft}
                close={() => setTool(undefined)}
                insert={(text) => {
                  if (signal.aborted || sendingNow.current || uncertain) return;
                  edit(text);
                  warn("");
                  flushSync(() => setTool(undefined));
                  field.current?.focus({ preventScroll: true });
                  field.current?.setSelectionRange(text.length, text.length);
                }}
              />
            )}
            {tool === "dictation" && (
              <div className="dictation-tip" role="status">
                <span>
                  用系统听写输入文字。手机点键盘上的麦克风，Windows 按 Win +
                  H。听写可能联网，本站未启麦。
                </span>
                <button
                  className="icon"
                  aria-label="关闭听写提示"
                  onClick={() => setTool(undefined)}
                >
                  <X size={16} />
                </button>
              </div>
            )}
            {prediction.text && compact && (
              <div className="suggestion">
                <button type="button" ref={prediction.hint} dir="auto" onMouseDown={e => e.preventDefault()}
                  aria-label={"使用建议问题，填入草稿，" + prediction.text} onClick={event => {
                    const bounds = event.currentTarget.getBoundingClientRect();
                    if (prediction.accept()) acceptedHint.current = bounds;
                  }}>
                  {prediction.text}
                </button>
                <button type="button" aria-label="忽略建议" onClick={prediction.dismiss}><X size={16}/></button>
              </div>
            )}
            {prediction.text && <span role="status" className="prediction-alert">有下一句建议，可接受或忽略</span>}
            {mentions.menu}
            <div className="composer">
              <div className="compose-line">
                {desktop && plus}
                <textarea
                  aria-label="消息"
                  {...mentions.props}
                  dir="auto"
                  ref={field}
                  rows={1}
                  value={draft}
                  placeholder={ghost || (group ? "发消息，输入 @ 提及成员" : desktop ? "发消息给 " + bot.name : "发消息…")}
                  data-suggestion={ghost ? "true" : undefined}
                  onCompositionStart={e => { prediction.composition(true); mentions.composition(true, e.currentTarget); }}
                  onCompositionEnd={e => { prediction.composition(false); mentions.composition(false, e.currentTarget); }}
                  onBeforeInput={prediction.changed}
                  onDrop={prediction.changed}
                  onPaste={prediction.changed}
                  readOnly={sending || uncertain}
                  onChange={(event) => {
                    prediction.changed();
                    setTool(undefined);
                    edit(event.target.value);
                    mentions.sync(event.currentTarget);
                    warn("");
                  }}
                  onKeyDown={(event) => {
                    if (mentions.key(event) || prediction.key(event)) return;
                    if (
                      event.key === "Enter" &&
                      !event.shiftKey &&
                      !event.nativeEvent.isComposing &&
                      !small.matches
                    ) {
                      event.preventDefault();
                      if (!event.repeat && !uncertain) void send();
                    }
                  }}
                />
                {ghost && <>
                  <button type="button" ref={prediction.hint} className="accept-tab" onMouseDown={e => e.preventDefault()}
                    aria-label={"Tab 接受，" + ghost} onClick={prediction.accept}>Tab 接受</button>
                  <button type="button" className="dismiss-tab" aria-label="忽略建议"
                    onClick={prediction.dismiss}><X size={14}/></button>
                </>}
                <button
                  className="draft-tool"
                  title="使用系统听写"
                  aria-label="系统听写提示"
                  aria-expanded={tool === "dictation"}
                  disabled={sending || uncertain}
                  onClick={() => {
                    setTool(tool === "dictation" ? undefined : "dictation");
                    field.current?.focus({ preventScroll: true });
                  }}
                >
                  <Mic size={18} />
                </button>
                {camera && <CameraCapture preview={setPhotoOpen} />}
                {!desktop && plus}
                {!camera && (
                  <button
                    className={uncertain ? "primary" : "send"}
                    aria-label={uncertain ? "原键核对" : "发送"}
                    disabled={!canSend}
                    onClick={(e) => { if (!e.detail || !prediction.guardClick()) void send(); }}
                  >
                    {uncertain ? "原键核对" : <ArrowUp size={20} strokeWidth={2.5} />}
                  </button>
                )}
              </div>
            </div>
          </div>
        )}
      </main>
      {dockedComputer && !("group" in bot) && (
        <>
          <div
            className={"computer-resizer" + (resizingDock ? " is-dragging" : "")}
            role="separator"
            aria-orientation="vertical"
            aria-label="调节云电脑分屏宽度"
            onPointerDown={(e) => {
              e.currentTarget.setPointerCapture(e.pointerId);
              setResizingDock(true);
            }}
            onPointerMove={(e) => {
              if (!resizingDock || !workspaceRef.current) return;
              const rect = workspaceRef.current.getBoundingClientRect();
              const next = Math.round(rect.right - e.clientX);
              const maxW = Math.max(420, Math.round(rect.width * 0.72));
              setDockWidth(Math.max(380, Math.min(maxW, next)));
            }}
            onPointerUp={() => setResizingDock(false)}
            onPointerCancel={() => setResizingDock(false)}
          />
          <aside className="computer-dock" style={{ width: dockWidth }}>
            <ComputerPane
              bot={bot}
              snapshot={snapshot}
              docked={true}
              onActiveChange={setComputerActive}
              onClose={() => setComputerOpen(false)}
              assign={() => requestAnimationFrame(() => field.current?.focus())}
            />
          </aside>
        </>
      )}
      </div>
      {computerOpen && !wideSplit && !("group" in bot) && (
        <ComputerPane
          bot={bot}
          snapshot={snapshot}
          docked={false}
          onActiveChange={setComputerActive}
          onClose={() => setComputerOpen(false)}
          assign={() => {
            setComputerOpen(false);
            requestAnimationFrame(() => field.current?.focus());
          }}
        />
      )}
      {audioInfo && (
        <dialog
          aria-label={audioInfo + "说明"}
          ref={(node) => {
            if (node && !node.open) node.showModal();
          }}
          onCancel={() => explain(undefined)}
        >
          <div className="dialog audio-info">
            <header>
              <h2>{audioInfo}</h2>
              <button className="icon" aria-label="关闭说明" onClick={() => explain(undefined)}>
                <X />
              </button>
            </header>
            <p>{audioInfo === "通话"
              ? "当前版本尚未开放实时通话或电话外呼。输入框的麦克风用于查看听写方法，文字会先进入草稿。"
              : "当前版本尚未开放自动朗读。你可以选中消息文字，使用设备自带的朗读功能。"}</p>
          </div>
        </dialog>
      )}
      {details && look && !("group" in bot) && (
        <CompanionDetails
          bot={bot}
          primary={primary}
          look={look}
          snapshot={snapshot}
          bookmark={bookmark}
          status={streaming && live ? "正在接收" : states[connection]}
          setOverlay={setOverlay}
          mobile={!desktop}
          full={full}
          fullscreen={() => {
            showDetails(false);
            void (
              full ? document.exitFullscreen() : document.documentElement.requestFullscreen()
            ).catch(() => warn("浏览器未允许切换全屏。"));
          }}
          sync={() => {
            showDetails(false);
            void refresh();
          }}
          close={() => showDetails(false)}
          openComputer={() => {
            showDetails(false);
            setComputerOpen(true);
          }}
          assign={() => {
            showDetails(false);
            requestAnimationFrame(() => field.current?.focus());
          }}
          customize={customize}
          makePrimary={makePrimary}
          openLibrary={openLibrary}
          goPrimary={goPrimary}
          jump={(id) => {
            if (overlay) showDetails(false);
            requestAnimationFrame(() => locate.current?.(id));
          }}
        />
      )}
    </>
  );
}

function Settings({
  bot,
  first,
  create,
  look,
  save,
  close,
  signal,
  expired,
}: Session & {
  bot?: Bot;
  first: boolean;
  create: boolean;
  look?: Look;
  save: (bot: Bot) => void;
  close: () => void;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const [original] = useState(bot);
  const crop = useRef<HTMLCanvasElement>(null);
  const [upload, setUpload] = useState(!!look?.photo && !create);
  const [ready, setReady] = useState(false);
  const [next, choose] = useState<Look>(() =>
    create || !look ? { shape: "圆角方形", color: "晴空蓝" } : look,
  );
  const [busy, lock] = useState(false);
  const [error, warn] = useState("");
  const key = useRef(crypto.randomUUID());
  const [unknown, freeze] = useState(false);
  useEffect(() => {
    ref.current!.showModal();
  }, []);
  const [name, setName] = useState("");
  const [created, setCreated] = useState<Bot>();
  const frozen = busy || unknown || !!created;
  const blocked = busy || (create ? !name.trim() : !original || (upload && !ready));
  function dismiss() {
    if (created) save(created);
    else close();
  }
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (blocked) return;
    lock(true);
    let target = create ? created : original;
    try {
      if (!target) {
        target = await client.create(name.trim(), key.current, signal);
        if (signal.aborted) return;
        // Creation and avatar edits have independent authorization and receipts.
        setCreated(target);
        key.current = crypto.randomUUID();
      }
      const photo = upload ? crop.current!.toDataURL("image/jpeg", 0.9).split(",")[1] : "";
      const style = next.shape + "/" + next.color;
      const saved = create && !target.avatar && style === "圆角方形/晴空蓝"
        ? target
        : await client.avatar(target, style, photo, key.current, signal);
      if (!signal.aborted) save(saved);
    } catch (error) {
      if (signal.aborted) return;
      const { status, message } = failure(error);
      if (status === 401) return expired();
      const unknown = !status || status >= 500;
      freeze(unknown);
      if (!unknown) key.current = crypto.randomUUID();
      const reason = unknown ? "结果未知，请核对原请求。" : message;
      warn(create && target ? "搭档已创建。头像" + (unknown ? reason : "未保存。" + reason) : reason);
      lock(false);
    }
  }
  const preview = (
    <div className="portrait bot-preview">
      <Avatar shape={next.shape} color={next.color} greet="搭档" />
    </div>
  );
  return (
    <dialog
      aria-labelledby="settings"
      className={create ? "create-bot" : undefined}
      ref={ref}
      onCancel={(event) => {
        if (busy) event.preventDefault();
        else dismiss();
      }}
    >
      <div className="dialog">
        <header>
          <h2 id="settings">{create ? "创建苏打搭档" : "更改头像"}</h2>
          <button className="icon" aria-label="关闭" disabled={busy} onClick={dismiss}>
            <X />
          </button>
        </header>
        <form className="form" onSubmit={submit}>
          {create && (
            <>
              {preview}
              <label>
                <span>名称</span>
                <input
                  aria-label="搭档名称"
                  placeholder="给你的搭档起个名字"
                  name="name"
                  required
                  maxLength={80}
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  readOnly={frozen}
                />
              </label>
            </>
          )}
          <fieldset disabled={frozen} className="edit-look">
            {create ? <span>头像</span> : (
              <div className="avatar-tabs">
                <button type="button" aria-pressed={!upload} onClick={() => setUpload(false)}>
                  搭档
                </button>
                <button type="button" aria-pressed={upload} onClick={() => setUpload(true)}>
                  上传
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setUpload(false);
                    choose({ shape: look?.shape ?? "圆角方形", color: look?.color ?? "晴空蓝" });
                  }}
                >
                  重置
                </button>
              </div>
            )}
            {upload ? (
              <PhotoEditor canvas={crop} previous={look?.photo} ready={setReady} />
            ) : (
              <div className="palette-grid">
                {!create && preview}
              <div className="shapegrid" role="group" aria-label="轮廓">
                {shapes.map((shape) => (
                  <button
                    key={shape}
                    type="button"
                    aria-label={shape}
                    aria-pressed={next.shape === shape}
                    onClick={() => choose({ ...next, shape })}
                  >
                    <Avatar shape={shape} color={next.color} motion="still" />
                  </button>
                ))}
              </div>
              <fieldset className="body-colors" aria-label="颜色">
                <div>
                  {(Object.keys(botColors) as BotColor[]).map((color) => (
                    <button
                      key={color}
                      type="button"
                      aria-label={colorNames[color]}
                      aria-pressed={color === next.color}
                      style={{ "--swatch": botColors[color] } as CSSProperties}
                      data-graphite={color === "石墨黑" ? "" : undefined}
                      onClick={() => choose({ ...next, color })}
                    >
                      {color === next.color && <Check size={16} />}
                    </button>
                  ))}
                </div>
              </fieldset>

              </div>
            )}
          </fieldset>
          {create && (
            <small>
              {first && "首位搭档会设为主搭档。"}创建后可上传静态头像，发送消息需单独授权。
            </small>
          )}
          {error && <p role="alert">{error}</p>}
          <div className="save-actions">
            {create && (
              <button type="button" disabled={busy} onClick={dismiss}>
                {created ? "稍后设置" : "取消"}
              </button>
            )}
            <button className="primary" disabled={blocked}>
              {unknown ? "原键核对" : created ? "重试保存头像" : create ? "创建" : "设置头像"}
            </button>
          </div>
        </form>
      </div>
    </dialog>
  );
}

const preferenceChanges =
  typeof BroadcastChannel === "function" ? new BroadcastChannel("hisuda-preferences") : undefined;

function CompanionDetails({
  assign,
  bot,
  primary,
  look,
  snapshot,
  bookmark,
  status,
  setOverlay,
  mobile,
  full,
  fullscreen,
  sync,
  close,
  customize,
  makePrimary,
  openComputer,
  openLibrary,
  goPrimary,
  jump,
}: {
  bot: Bot;
  primary: boolean;
  look: Look;
  assign: () => void;
  snapshot?: Snapshot;
  mobile: boolean;
  full: boolean;
  fullscreen: () => void;
  sync: () => void;
  bookmark?: string;
  status: string;
  setOverlay: (value: boolean) => void;
  close: () => void;
  customize: () => void;
  makePrimary?: () => void;
  openComputer: () => void;
  openLibrary: () => void;
  goPrimary?: () => void;
  jump: (id: string) => void;
}) {
  const panel = useRef<HTMLDialogElement>(null);
  const [search, setSearch] = useState(false);
  const [manage, setManage] = useState(false);
  const [library, showLibrary] = useState(false);
  const [term, setTerm] = useState("");

  useLayoutEffect(() => {
    const node = panel.current!;
    const wide = matchMedia("(min-width: 1100px)");
    function present() {
      if (node.open) node.close();
      setOverlay(!wide.matches);
      if (wide.matches) node.show();
      else node.showModal();
    }
    present();
    wide.addEventListener("change", present);
    return () => {
      wide.removeEventListener("change", present);
      node.close();
    };
  }, [setOverlay]);
  useEffect(() => {
    if (!snapshot) {
      setTerm("");
      setSearch(false);
    }
  }, [snapshot]);
  const needle = term.toLocaleLowerCase().trim();
  const matches = search && snapshot
    ? snapshot.messages
        .filter((m) => m.state === "published" && m.body?.toLocaleLowerCase().includes(needle))
        .reverse()
    : [];
  const marked = snapshot?.messages.find((m) => m.id === bookmark && m.state === "published");
  const controls = (
    <button
      className="icon"
      aria-label="管理搭档"
      title="管理搭档"
      aria-expanded={manage}
      onClick={() => setManage(!manage)}
    >
      {mobile ? <Ellipsis size={22} /> : <Gear size={18} />}
    </button>
  );
  const computer = <Computer bot={bot} mobile={mobile} snapshot={snapshot} assign={assign} onOpen={openComputer} />;
  const libraryLink = (
    <button onClick={openLibrary}>
      <FolderOpen size={19} />
      资料库
      <ChevronRight size={16} />
    </button>
  );
  return (
    <dialog
      ref={panel}
      aria-label="搭档详情"
      className="details"
      onCancel={close}
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault();
          close();
        }
      }}
    >
      <header>
        {!mobile && controls}
        <button className="icon" aria-label="关闭详情" onClick={close}>
          {mobile ? <ChevronLeft size={22} /> : <X size={19} />}
        </button>
        {mobile && controls}
      </header>
      {manage && (
        <div className="detail-group manage">
          <button disabled={!snapshot} onClick={customize}>
            <Palette size={18} />编辑头像
          </button>
          {makePrimary && (
            <button disabled={!snapshot} onClick={makePrimary}>
              <Star size={18} />设为主搭档
            </button>
          )}
          <button disabled={!snapshot} onClick={() => {
            setManage(false);
            setSearch(true);
          }}>
            <Search size={18} />查找消息
          </button>
          {!mobile && document.fullscreenEnabled && (
            <button onClick={fullscreen}>
              <Maximize size={18} />{full ? "退出全屏" : "全屏阅读"}
            </button>
          )}
          <button onClick={sync}>
            <RefreshCw size={18} />重新同步
          </button>
          {goPrimary && (
            <button onClick={goPrimary}>
              <ChevronLeft size={18} />回主搭档
            </button>
          )}
        </div>
      )}
      <div className="companion">
        <button aria-label="更改头像" disabled={!snapshot} onClick={customize}>
          <Avatar identity={bot.id} {...look} size={mobile ? 106 : 92} />
          {primary && <Star className="primary-star" size={16} fill="currentColor" />}
        </button>
        <h2 dir="auto">{bot.name}</h2>
        <small className="sr-hint">{primary ? "主搭档" : "私聊"}</small>
        {status !== states.live && <small role="status">{status}</small>}
        {mobile && <button className="edit-profile" disabled={!snapshot} onClick={customize}>编辑</button>}
      </div>
      {!mobile && (
        <div className="detail-views">
          <button aria-pressed={!library} onClick={() => showLibrary(false)}>动态</button>
          <button aria-pressed={library} onClick={() => showLibrary(true)}>资料库</button>
        </div>
      )}
      {(mobile || library) && (
        <div className="detail-group resources">
          {libraryLink}
          {mobile && computer}
          {marked && (
            <button onClick={() => jump(marked.id)}>
              <Bookmark size={18} />继续上次阅读<ChevronRight size={16} />
            </button>
          )}
        </div>
      )}
      {((mobile && (FEATURES.scheduledTasks || FEATURES.voiceCall)) || (!mobile && !library)) && (
        <>
          {mobile ? (
            <h3>搭档功能</h3>
          ) : (
            FEATURES.scheduledTasks && <h3>例行任务</h3>
          )}
          <div className={mobile ? "detail-group" : "desktop-activity"}>
            {FEATURES.scheduledTasks && (
              <div className="capability">
                <Clock3 size={19} /><span>定时任务</span><small>未开放</small>
              </div>
            )}
            {!mobile && <h3>电脑</h3>}
            {!mobile && computer}
            {!mobile && FEATURES.voiceCall && <h3>语音聊天</h3>}
            {FEATURES.voiceCall && (
              <div className="capability">
                <Phone size={19} /><span>语音通话</span><small>未开放</small>
              </div>
            )}
          </div>
        </>
      )}
      {search && snapshot && (
        <dialog
          aria-label="查找消息"
          className="message-search"
          ref={(el) => {
            if (el && !el.open) {
              el.showModal();
              el.querySelector("input")?.focus();
            }
          }}
          onKeyDown={(e) => e.stopPropagation()}
          onCancel={(e) => {
            e.stopPropagation();
            setSearch(false);
          }}
        >
          <header>
            <strong>查找消息</strong>
            <button className="icon" aria-label="关闭搜索" onClick={() => setSearch(false)}><X /></button>
          </header>
          <label className="record-search">
            <Search size={16} />
            <input
              type="search"
              value={term}
              aria-label="查找聊天记录"
              placeholder="查找本次会话"
              onChange={(e) => setTerm(e.target.value)}
            />
          </label>
          <h3>{matches.length} 条已发布消息</h3>
          {matches.map((m) => (
            <button className="record" key={m.id} onClick={() => {
              setSearch(false);
              jump(m.id);
            }}>
              <small>{m.sender_kind === "user" ? "我" : bot.name}</small>
              <span dir="auto">{m.body}</span>
            </button>
          ))}
        </dialog>
      )}
    </dialog>
  );
}
