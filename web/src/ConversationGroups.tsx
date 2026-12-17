import { BookOpen, Folder, HeartPulse, PenLine, Plane, ArrowDown, ArrowUp, ChevronRight, FolderPlus, PencilLine, Trash2, X } from "lucide-react";
import { useLayoutEffect, useRef, useState } from "react";
import type { Bot } from "./types";
import type { Conversation } from "./GroupChat";

// The catch-all group is a position in the list, never a second membership.
export const ungrouped = "group:default";
const icons = {
  默认: [Folder, "currentColor"], 作业: [BookOpen, "#248cef"], 写作: [PenLine, "#ac68eb"],
  健康: [HeartPulse, "#ed525e"], 旅行: [Plane, "#f08329"],
} as const;
type IconName = keyof typeof icons;
type Project = { icon: IconName; pinned: boolean; sources: string[] };
export type Group = { id: string; name: string; folded: boolean; rooms: string[]; project?: Project };
export function ProjectIcon({ name }: { name: IconName }) {
  const [Icon, color] = icons[name];
  return <Icon style={{ color }} size={21} />;
}
export type GroupEdit =
  | { kind: "create"; room?: string; project?: boolean }
  | { kind: "rename" | "delete"; group: Group };

export function useGroups() {
  const [groups, update] = useState<Group[]>([
    { id: ungrouped, name: "未分组", folded: false, rooms: [] },
  ]);
  const [editor, edit] = useState<GroupEdit>();
  const owner = (room: string) => groups.find(g => g.rooms.includes(room))?.id ?? ungrouped;

  function arrange(bots: Conversation[], primary: Bot | undefined, searching: boolean): (Conversation | Group)[] {
    const rows: (Conversation | Group)[] = primary && bots.includes(primary) ? [primary] : [];
    const regular = bots.filter(bot => bot !== primary);
    if (!regular.some(bot => owner(bot.default_dm_id) !== ungrouped))
      return [...rows, ...regular];
    for (const group of groups) {
      const members = regular.filter(bot => owner(bot.default_dm_id) === group.id);
      if (!members.length && (searching || group.project)) continue;
      rows.push(group);
      if (searching || !group.folded) rows.push(...members);
    }
    return rows;
  }

  function move(room: string, destination: string, list = groups) {
    update(list.map(group => {
      const rooms = group.rooms.filter(id => id !== room);
      if (group.id !== destination) return { ...group, rooms };
      if (destination !== ungrouped) rooms.push(room);
      return { ...group, rooms, folded: false };
    }));
  }

  function updateProject(id: string, patch: Partial<Project>) {
    update(list => list.map(g => g.id === id && g.project
      ? { ...g, project: { ...g.project, ...patch } } : g));
  }

  function unlink(id: string) {
    update(list => list.map(g => g.project?.sources.includes(id)
      ? { ...g, project: { ...g.project, sources: g.project.sources.filter(s => s !== id) } } : g));
  }

  function save(name: string, icon: IconName) {
    if (!editor) return;
    if (editor.kind === "create") {
      const id = "group:" + crypto.randomUUID();
      const list = groups.slice();
      list.splice(groups.findIndex(g => g.id === ungrouped), 0, {
        id, name, folded: false, rooms: [],
        project: editor.project ? { icon, sources: [], pinned: false } : undefined,
      });
      if (editor.room) move(editor.room, id, list);
      else update(list);
    } else if (editor.kind === "delete") {
      update(groups.filter(g => g.id !== editor.group.id).map(g =>
        g.id === ungrouped ? { ...g, folded: false } : g));
    } else {
      update(groups.map(g => g.id === editor.group.id
        ? { ...g, name, project: g.project && { ...g.project, icon } } : g));
    }
    edit(undefined);
  }

  function shift(group: Group, by: number) {
    const index = groups.indexOf(group);
    if (!groups[index + by]) return;
    const list = groups.slice();
    list.splice(index, 1);
    list.splice(index + by, 0, group);
    update(list);
  }

  function fold(group: Group) {
    update(groups.map(g => g === group ? { ...g, folded: !g.folded } : g));
  }

  return { groups, owner, arrange, move, editor, edit, save, shift, fold, updateProject, unlink };
}

export type Groups = ReturnType<typeof useGroups>;

export function GroupHeading({ group, expanded, ...props }: {
  group: Group;
  expanded: boolean;
} & React.ButtonHTMLAttributes<HTMLButtonElement>) {
  return (
    <button {...props} className="group-heading" aria-expanded={expanded}>
      <span dir="auto">{group.name}</span><ChevronRight aria-hidden="true" />
    </button>
  );
}

export function GroupMenu({ group, model, mobile, close }: {
  group: Group;
  model: Groups;
  mobile: boolean;
  close: () => void;
}) {
  const index = model.groups.indexOf(group);
  const custom = group.id !== ungrouped;
  function start(action: GroupEdit) {
    close();
    model.edit(action);
  }
  return (
    <>
      {custom && <button onClick={() => start({ kind: "rename", group })}><PencilLine />重命名</button>}
      <button disabled={!index} onClick={() => { close(); model.shift(group, -1); }}>
        <ArrowUp />上移
      </button>
      <button disabled={index === model.groups.length - 1} onClick={() => { close(); model.shift(group, 1); }}>
        <ArrowDown />下移
      </button>
      {custom && (
        <>
          {!mobile && <hr />}
          <button className="destructive" onClick={() => start({ kind: "delete", group })}>
            <Trash2 />{group.project ? "删除项目" : "删除分组"}
          </button>
        </>
      )}
      {(!mobile || !custom) && (
        <>
          <hr />
          <button onClick={() => start({ kind: "create" })}><FolderPlus />创建分组</button>
        </>
      )}
    </>
  );
}

export function GroupEditor({ model, action }: { model: Groups; action: GroupEdit }) {
  const remove = action.kind === "delete";
  const original = action.kind === "create" ? "" : action.group.name;
  const project = action.kind === "create" ? action.project : !!action.group.project;
  const kind = project ? "项目" : "分组";
  const initial = action.kind === "create" ? "默认" : action.group.project?.icon ?? "默认";
  const [icon, setIcon] = useState<IconName>(initial);
  const [input, change] = useState(original);
  const name = input.trim().normalize();
  const duplicate = name !== original &&
    model.groups.some(g => g.name.toLowerCase() === name.toLowerCase() &&
      (action.kind === "create" || g !== action.group));
  const invalid = !remove && (!name || duplicate || (name === original && icon === initial));
  const title = remove ? "删除" + kind : action.kind === "create" ? "创建" + kind : project ? "项目设置" : "重命名分组";
  const dialog = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const el = dialog.current!;
    el.showModal();
    el.querySelector("input")?.select();
    return () => el.close();
  }, []);
  const cancel = () => model.edit(undefined);
  return (
    <dialog ref={dialog} onCancel={cancel} aria-label={title}>
      <form className="form dialog" onSubmit={e => {
        e.preventDefault();
        if (!invalid) model.save(name, icon);
      }}>
        <header>
          <h2>{title}</h2>
          <button type="button" aria-label="关闭" onClick={cancel}><X /></button>
        </header>
        {remove ? (
          <p>删除「{original}」后，组内会话会移回未分组。搭档和消息都会保留。{project && "只移除项目内的资料引用，资料空间和云端原件保留。"}</p>
        ) : (
          <>
            <label>{kind}名称
              <input autoFocus required maxLength={48} placeholder={kind + "名称"} value={input} onChange={e => change(e.target.value)} />
            </label>
            {project && (
              <div className="project-icons" role="group" aria-label="项目图标">
                {(Object.keys(icons) as IconName[]).map(key => (
                  <button type="button" key={key} aria-pressed={key === icon} onClick={() => {
                    setIcon(key);
                    if (!name || name === icon) change(key === "默认" ? "" : key);
                  }}><ProjectIcon name={key} />{key}</button>
                ))}
              </div>
            )}
            {duplicate && <p role="alert">这个名称已被使用。</p>}
            <small>{kind}仅在本页生效，刷新后清除。</small>
          </>
        )}
        <footer className="group-buttons">
          <button type="button" onClick={cancel}>取消</button>
          <button className={remove ? "destructive" : "primary"} disabled={invalid}>
            {remove ? "确认删除" : action.kind === "create" ? (project ? "创建项目" : "创建") : "保存"}
          </button>
        </footer>
      </form>
    </dialog>
  );
}
