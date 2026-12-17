import { createPortal } from "react-dom";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Check, ChevronDown, Plus, UserMinus, UsersRound, X } from "lucide-react";
import { Avatar, type Look } from "./Avatar";
import { client, failure, type PersonalGroups } from "./client";
import type { Bot } from "./types";
import "./group-chat.css";

type Member = { id: string; name: string; look?: Look };
export type GroupInfo = {
  members: Member[]; quota: boolean; revision: number; manageable: boolean;
  available: Member[]; refresh: () => Promise<PersonalGroups | undefined>;
};
// 列表沿用房间键，群没有 Bot 版本、头像设置和主搭档资格。
export type Conversation = Bot | { group: GroupInfo; name: string; default_dm_id: string };

export function usePersonalGroups(bots: Bot[], show: (bot: Bot) => Look, signal: AbortSignal, expired: () => void) {
  const [view, setView] = useState<PersonalGroups | null>();
  const revision = useRef(0);
  const refresh = useCallback(async () => {
    const n = ++revision.current;
    try {
      const data = await client.personalGroups(signal);
      if (signal.aborted || n !== revision.current) return;
      setView(prev => JSON.stringify(prev) === JSON.stringify(data) ? prev : data);
      return data;
    } catch (e) {
      if (signal.aborted || n !== revision.current) return;
      if (failure(e).status === 401) expired();
      setView(null);
    }
  }, [signal, expired]);
  useEffect(() => { void refresh(); }, [refresh]);
  useEffect(() => {
    const reload = () => { if (!document.hidden) void refresh(); };
    const timer = view ? window.setInterval(reload, 5000) : undefined;
    window.addEventListener("focus", reload);
    document.addEventListener("visibilitychange", reload);
    return () => {
      revision.current++;
      clearInterval(timer);
      window.removeEventListener("focus", reload);
      document.removeEventListener("visibilitychange", reload);
    };
  }, [refresh, !!view]);
  const items = useMemo<Conversation[]>(() => {
    const byId = new Map(bots.map(b => [b.id, b]));
    return [...bots, ...(view?.groups ?? []).map(g => ({
      name: g.title, default_dm_id: g.room_id,
      group: {
        revision: g.revision, manageable: g.manageable, refresh,
        available: bots.filter(b => g.eligible?.includes(b.id) && !g.bots.includes(b.id))
          .map(b => ({id:b.id, name:b.name, look:show(b)})),
        members: g.bots.map(id => {
          const b = byId.get(id);
          return { id, name: b?.name ?? "搭档", look: b && show(b) };
        }),
        quota: !!view?.notices.some(n => n.room_id === g.room_id && n.wave_epoch === g.wave_epoch),
      },
    }))];
  }, [bots, view, show, refresh]);
  return { items, refresh, enabled: !!view, loading: view === undefined };
}

export function GroupAvatar({ group, size }: { group: GroupInfo; size: number }) {
  const count = Math.min(group.members.length, 4);
  return <span className="group-avatar" aria-hidden="true" data-count={count} style={{ width:size, height:size }}>
    {group.members.slice(0, count).map(m => m.look ?
      <Avatar key={m.id} identity={m.id} {...m.look} size={Math.round(size * (count < 3 ? .63 : .49))}/> :
      <UsersRound key={m.id} size={size / 2}/>)}
  </span>;
}

type GroupChange = { operation: "add" | "remove" | "archive"; member?: Member; revision: number };

// 手动操作只采用服务端当前名单。换版本后需要重新选择，未知结果沿用原键查询。
export function GroupSettings({bot, signal, onArchived, visible}: {
  bot: Extract<Conversation,{group: GroupInfo}>; signal: AbortSignal; onArchived: () => void; visible: boolean;
}) {
  const {group, default_dm_id: room} = bot;
  const [open, setOpen] = useState(false);
  const [confirmation, confirm] = useState<GroupChange>();
  const [busy, lock] = useState(false);
  const [error, warn] = useState("");
  const pending = useRef(new Map<string, string>());
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    if (!visible) setOpen(false);
    else if (open) dialog.current?.showModal();
  }, [open,visible]);
  const close = () => { if (!busy) setOpen(false); };
  async function apply({operation,member,revision}: GroupChange) {
    if (busy || !group.manageable) return;
    if (revision !== group.revision) {
      confirm(undefined); warn("群成员已变更，请重新选择。"); return;
    }
    const request = JSON.stringify([room,revision,operation,member?.id]);
    const key = pending.current.get(request) ?? crypto.randomUUID();
    pending.current.set(request,key);
    lock(true); warn("");
    try {
      const result = await client.changeGroup(room,revision,operation,member?.id ?? "",key,signal);
      if (result.room_id !== room || result.operation !== operation || result.revision <= revision) throw new Error();
      pending.current.delete(request);
      confirm(undefined);
      if (operation === "archive") {
        setOpen(false);
        onArchived();
      }
      const next = await group.refresh();
      if (operation !== "archive" && !next?.groups.some(g => g.room_id === room && g.revision >= result.revision))
        warn("变更已确认，正在同步群成员。");
    } catch (e) {
      if (signal.aborted) return;
      const {status} = failure(e);
      if (status && status < 500) pending.current.delete(request);
      confirm(undefined);
      warn(status === 409 ? "群成员有变化或群内仍在处理消息，请稍后再试。" :
        status === 403 ? "当前没有管理该群的权限。" : "结果未确认，请先核对群成员。");
      await group.refresh();
    } finally { lock(false); }
  }
  return <>
    <button className="gc-title" aria-haspopup="dialog" aria-expanded={open} aria-label={bot.name+" · 群设置"}
      title="群设置" onClick={() => {confirm(undefined); warn(""); setOpen(true); void group.refresh();}}>
      <GroupAvatar group={group} size={32}/><span dir="auto">{bot.name}</span><ChevronDown size={15}/>
    </button>
    {open && visible && createPortal(<dialog ref={dialog} className="gc-settings" aria-label="群设置"
      onCancel={e => {e.preventDefault(); if (!busy && confirmation) confirm(undefined); else close();}}>
      <section className="dialog" aria-busy={busy}>
        <header><h2>群设置</h2><button className="icon" aria-label="关闭群设置" disabled={busy} onClick={close}><X/></button></header>
        <div className="gc-summary"><GroupAvatar group={group} size={54}/>
          <div><strong dir="auto">{bot.name}</strong><small>你和 {group.members.length} 位搭档</small></div>
        </div>
        {confirmation ? <div className="gc-confirm">
          <h3>{confirmation.operation === "archive" ? "移除整个群聊？" : "将"+confirmation.member?.name+"移出群聊？"}</h3>
          <p>{confirmation.operation === "archive" ? "群聊将从聊天列表移除，历史记录保留。搭档和私聊不受影响。" :
            "移出后，这位搭档不会再收到本群的新消息。已有消息和私聊保留。"}</p>
          <div><button disabled={busy} onClick={() => confirm(undefined)}>取消</button>
            <button className="gc-danger" disabled={busy} onClick={() => void apply(confirmation)}>
              {confirmation.operation === "archive" ? "确认移除群聊" : "确认移出"}
            </button></div>
        </div> : <>
          <h3>群成员</h3>
          {group.members.map(m => <div className="gc-person" key={m.id}>
            {m.look && <Avatar identity={m.id} {...m.look} size={38}/>}<bdi>{m.name}</bdi>
            {group.manageable && group.members.length > 1 && <button aria-label={"移出"+m.name}
              disabled={busy} onClick={() => confirm({operation:"remove",member:m,revision:group.revision})}>
              <UserMinus size={15}/>移出</button>}
          </div>)}
          {group.manageable && group.members.length === 1 && <small>群内至少保留一位搭档。也可以直接移除群聊。</small>}
          {group.manageable && group.available.length > 0 && <>
            <h3>添加搭档</h3>
            {group.members.length >= 6 ? <small>群内最多 6 位搭档。</small> :
              group.available.map(m => <div className="gc-person" key={m.id}>
                {m.look && <Avatar identity={m.id} {...m.look} size={38}/>}<bdi>{m.name}</bdi>
                <button aria-label={"添加"+m.name} className="gc-add" disabled={busy}
                  onClick={() => void apply({operation:"add",member:m,revision:group.revision})}>
                  <Plus size={15}/>添加</button>
              </div>)}
          </>}
          {group.manageable && <button className="gc-archive" disabled={busy}
            onClick={() => confirm({operation:"archive",revision:group.revision})}>移除群聊</button>}
        </>}
        {error && <p role="alert">{error}</p>}
      </section>
    </dialog>,document.body)}
  </>;
}

export function NewGroup({ bots, signal, refresh, enter }: {
  bots: Bot[]; signal: AbortSignal;
  refresh: () => Promise<PersonalGroups | undefined>; enter: (id: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [title, setTitle] = useState("");
  const [selected, select] = useState<string[]>([]);
  const [busy, lock] = useState(false);
  const [error, warn] = useState("");
  const pending = useRef(new Map<string, string>());
  async function submit() {
    const body = title.trim();
    if (busy || !body || !selected.length) return;
    const request = JSON.stringify([body, [...selected].sort()]);
    const key = pending.current.get(request) ?? crypto.randomUUID();
    pending.current.set(request, key);
    lock(true); warn("");
    try {
      const { room_id } = await client.createGroup(body, selected, key, signal);
      const view = await refresh();
      if (!view?.groups.some(g => g.room_id === room_id)) {
        warn("暂时无法打开，请在聊天列表核对。");
        return;
      }
      pending.current.delete(request);
      setOpen(false);
      select([]); setTitle("");
      enter(room_id);
    } catch (e) {
      warn(failure(e).status ? failure(e).message : "结果未确认，请先核对聊天列表。");
      if ([401, 403].includes(failure(e).status)) await refresh();
    } finally { lock(false); }
  }
  return <>
    <button className="icon" title="新建群聊" aria-label="新建群聊" onClick={() => {warn(""); setOpen(true);}}>
      <UsersRound size={20}/>
    </button>
    {open && createPortal(<dialog ref={el => {if (el && !el.open) el.showModal();}} aria-label="新建群聊"
      onCancel={e => {e.preventDefault(); if (!busy) setOpen(false);}}>
      <form className="dialog new-group" onSubmit={e => {e.preventDefault(); void submit();}}>
        <header><h2>新建群聊</h2><button type="button" className="icon" aria-label="取消" disabled={busy} onClick={() => setOpen(false)}><X/></button></header>
        <label>群名称<input aria-label="群名称" value={title} maxLength={64} disabled={busy} placeholder="例如，周末出发" onChange={e => setTitle(e.target.value)}/></label>
        <small>选择 1 至 6 名搭档，成员相同会打开已有群聊。</small>
        <div className="gc-picks">{bots.map(b => <button key={b.id} type="button" aria-pressed={selected.includes(b.id)}
          disabled={busy || (!selected.includes(b.id) && selected.length >= 6)}
          onClick={() => select(old => old.includes(b.id) ? old.filter(v => v !== b.id) : [...old, b.id])}>
          {selected.includes(b.id) && <Check size={15}/>}{b.name}</button>)}</div>
        {error && <p role="alert">{error}</p>}
        <button className="primary" disabled={busy || !title.trim() || !selected.length}>创建群聊</button>
      </form>
    </dialog>, document.body)}
  </>;
}
