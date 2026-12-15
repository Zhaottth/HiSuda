import {
  Camera, Check, ChevronLeft, ChevronRight, CirclePlus, Cloud, Ellipsis, FileText, Folder,
  FolderOpen, ImagePlus, MessageCircle, MinusCircle, Paperclip, PencilLine, Pin, PinOff, Plus,
  Search, Trash2, X,
} from "lucide-react";
import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { Actions, useChatActions } from "./ChatActions";
import { ProjectIcon, ungrouped, type Group, type Groups } from "./ConversationGroups";
import { LocalImage, type Item, type Materials } from "./Library";
import type { Bot } from "./types";
import "./projects.css";

function Sheet({ title, close, children }: { title: string; close: () => void; children: ReactNode }) {
  const ref = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const d = ref.current!;
    d.showModal();
    d.querySelector<HTMLInputElement>("input:not([type=file])")?.focus();
    return () => d.close();
  }, []);
  return (
    <dialog className="project-sheet" aria-label={title} ref={ref} onCancel={close}>
      <header><h2 dir="auto">{title}</h2><button className="icon" aria-label="关闭" onClick={close}><X /></button></header>
      {children}
    </dialog>
  );
}

const categories = ["全部", "你创建的", "与你共享"] as const;

export function Projects({ mobile, close, model, rooms, materials, enter }: {
  mobile: boolean;
  close: () => void;
  model: Groups;
  rooms: Bot[];
  materials: Materials;
  enter: (id: string) => void;
}) {
  const [query, search] = useState("");
  const [category, filter] = useState<typeof categories[number]>("全部");
  const [selected, select] = useState<string>();
  const [sources, tab] = useState(false);
  const [adding, add] = useState(false);
  const menu = useChatActions();
  const groups = model.groups.filter(g => g.project);
  const current = groups.find(g => g.id === selected);
  const target = groups.find(g => g.id === menu.target?.id);
  const matches = groups.filter(g => g.name.toLowerCase().includes(query.trim().toLowerCase()))
    .sort((a, b) => Number(b.project!.pinned) - Number(a.project!.pinned));
  const heading = useRef<HTMLHeadingElement>(null);
  useLayoutEffect(() => {
    heading.current?.focus({ preventScroll: true });
  }, [current?.id, mobile]);
  useLayoutEffect(() => {
    add(false);
    tab(false);
  }, [current?.id]);
  const back = () => current ? select(undefined) : close();
  const available = (g: Group) => rooms.filter(b => g.rooms.includes(b.default_dm_id));
  const edit = (kind: "rename" | "delete") => {
    if (target) model.edit({ kind, group: target });
    menu.close();
  };
  const content = (
    <div className="project-body">
      <header>
        <button className="icon" onClick={back} aria-label={current ? "返回项目" : "返回自定义"}><ChevronLeft /></button>
        <h1 ref={heading} tabIndex={-1}>
          {current && <ProjectIcon name={current.project!.icon} />}
          <span dir="auto">{current?.name ?? "项目"}</span>
        </h1>
        {current ? (
          <button className="icon" aria-label="项目操作" onClick={e => {
            const rect = e.currentTarget.getBoundingClientRect();
            menu.open(current.id, rect.right - 210, rect.bottom + 5);
          }}><Ellipsis /></button>
        ) : (
          <button className="icon" aria-label="新建项目" onClick={() => {
            search(""); filter("全部"); model.edit({ kind: "create", project: true });
          }}><Plus /></button>
        )}
      </header>
      {current ? (
        <>
          <div className="project-tabs">
            <button aria-pressed={!sources} onClick={() => tab(false)}>聊天</button>
            <button aria-pressed={sources} onClick={() => tab(true)}>数据源</button>
          </div>
          {sources ? (
            <Sources key={current.id} materials={materials} ids={current.project!.sources}
              update={ids => model.updateProject(current.id, { sources: ids })} />
          ) : (
            <>
              <div className="project-scroll">
                {available(current).map(b => (
                  <div className="project-line" key={b.id}>
                    <button className="project-row" onClick={() => enter(b.default_dm_id)}>
                      <i><MessageCircle /></i><b dir="auto">{b.name}</b><ChevronRight />
                    </button>
                    <button className="icon" aria-label={"移出项目 " + b.name}
                      onClick={() => model.move(b.default_dm_id, ungrouped)}><MinusCircle /></button>
                  </div>
                ))}
                {!available(current).length && (
                  <div className="project-empty">
                    <MessageCircle /><b>把相关聊天放在一起</b>
                    <p>移入已有会话，继续原来的聊天。</p>
                  </div>
                )}
              </div>
              <button className="project-add" onClick={() => add(true)}><Plus />移入聊天</button>
              {adding && (
                <Sheet title="移入聊天" close={() => add(false)}>
                  <p>会话将从原分组或项目移到这里。主搭档仍留在主位。</p>
                  {rooms.map(b => {
                    const owner = model.groups.find(g => g.id === model.owner(b.default_dm_id))!;
                    return (
                      <button className="project-row" key={b.id} disabled={owner.id === current.id}
                        onClick={() => { model.move(b.default_dm_id, current.id); add(false); }}>
                        <MessageCircle /><span>{b.name}<small>{owner.name}</small></span>
                        {owner.id === current.id && <Check />}
                      </button>
                    );
                  })}
                  {!rooms.length && <p>目前没有可移入的会话。</p>}
                </Sheet>
              )}
            </>
          )}
        </>
      ) : (
        <>
          <div className="project-tabs">
            {categories.map(c => <button key={c} aria-pressed={category === c} onClick={() => filter(c)}>{c}</button>)}
          </div>
          <div className="project-scroll">
            {category === "与你共享" ? (
              <div className="project-empty"><Folder /><b>暂无共享项目</b><p>当前仅支持本页整理，尚未接入项目共享。</p></div>
            ) : matches.length ? matches.map(g => (
              <button className="project-row" key={g.id} {...menu.bind(g.id, undefined, mobile)}
                onClick={() => select(g.id)}>
                <i><ProjectIcon name={g.project!.icon} /></i>
                <span><b dir="auto">{g.name}</b><small>{available(g).length} 个聊天 · {g.project!.sources.length} 份资料</small></span>
                {g.project!.pinned && <Pin aria-label="已置顶" />}<ChevronRight />
              </button>
            )) : (
              <div className="project-empty">
                <FolderOpen /><b>{query.trim() ? "没有匹配的项目" : "还没有项目"}</b>
                {!query.trim() && <p>点右上角加号，把聊天和资料放在一起。</p>}
              </div>
            )}
          </div>
          {category !== "与你共享" && (
            <label className="project-search">
              <Search /><input type="search" aria-label="搜索项目" placeholder="搜索项目" value={query}
                onChange={e => search(e.target.value)} />
            </label>
          )}
        </>
      )}
      <p className="project-note">仅在本页保留，刷新或退出后清空。资料不会自动发送给搭档。</p>
      {target && menu.target && (
        <Actions label="项目菜单" target={menu.target} close={menu.close}>
          <button onClick={() => {
            model.updateProject(target.id, { pinned: !target.project!.pinned });
            menu.close();
          }}>{target.project!.pinned ? <><PinOff />取消置顶</> : <><Pin />置顶</>}</button>
          <button onClick={() => edit("rename")}><PencilLine />项目设置</button>
          <hr />
          <button className="destructive" onClick={() => edit("delete")}><Trash2 />删除项目</button>
        </Actions>
      )}
    </div>
  );
  return mobile ? <main className="projects" aria-label="项目">{content}</main> : (
    <dialog className="projects" aria-label="项目" ref={d => { if (d && !d.open) d.showModal(); }}
      onCancel={e => { e.preventDefault(); back(); }}>{content}</dialog>
  );
}

function Sources({ materials, ids, update }: {
  materials: Materials; ids: string[]; update: (ids: string[]) => void;
}) {
  const [sheet, show] = useState<"添加数据源" | "从空间添加" | "添加文本" | Item>();
  const [error, warn] = useState("");
  const [busy, lock] = useState(false);
  const picker = useRef<HTMLInputElement>(null);
  const selected = materials.files.filter(f => ids.includes(f.id));
  const close = () => { show(undefined); warn(""); lock(false); };
  const link = (more: string[]) => { update([...new Set([...ids, ...more])]); close(); };

  function choose(kind: "camera" | "photo" | "file") {
    const input = picker.current!;
    input.accept = kind === "file" ? ".txt,.md,.csv,.png,.jpg,.jpeg,.webp" : "image/jpeg,image/png,image/webp";
    if (kind === "camera") input.setAttribute("capture", "environment");
    else input.removeAttribute("capture");
    input.multiple = kind !== "camera";
    input.click();
  }
  async function load(files: File[], input: HTMLInputElement) {
    lock(true);
    warn("");
    const result = await materials.importFiles(files, () => picker.current === input);
    if (picker.current !== input) return;
    lock(false);
    if (result.error) return warn(result.error);
    if (result.items.length) link(result.items.map(item => item.id));
  }

  return (
    <>
      <div className="project-scroll">
        {selected.map(item => (
          <button key={item.id} className="project-row" onClick={() => show(item)}>
            <i>{typeof item.data === "string" ? <FileText /> : <LocalImage file={item.data} />}</i>
            <span><b dir="auto">{item.name}</b><small>{item.folder || "资料空间"}</small></span>
            <ChevronRight />
          </button>
        ))}
        {!selected.length && (
          <div className="project-empty">
            <div><FolderOpen /><Cloud /><Paperclip /></div><b>添加项目资料</b>
            <p>从资料空间、设备或已连接的云盘选取文件，也可以直接添加文本。</p>
          </div>
        )}
      </div>
      <button className="project-add" onClick={() => show("添加数据源")}><CirclePlus />添加数据源</button>
      {sheet && (
        <Sheet key={typeof sheet === "string" ? sheet : sheet.id}
          title={typeof sheet === "string" ? sheet : sheet.name} close={close}>
          {sheet === "添加数据源" && (
            <>
              <input hidden type="file" ref={picker} onChange={e => {
                void load(Array.from(e.currentTarget.files ?? []), e.currentTarget);
                e.currentTarget.value = "";
              }} />
              <fieldset disabled={busy}>
                <button className="pick" onClick={() => choose("camera")}><Camera />拍照</button>
                <button className="pick" onClick={() => choose("photo")}><ImagePlus />添加照片</button>
                <button className="pick" onClick={() => choose("file")}><Cloud />添加文件（设备或云盘）</button>
                <button className="pick" onClick={() => { warn(""); show("从空间添加"); }}><FolderOpen />从空间添加</button>
                <button className="pick" onClick={() => { warn(""); show("添加文本"); }}><FileText />添加文本</button>
              </fieldset>
              {busy && <p role="status">正在读取所选文件…</p>}
              <p>在系统文件选择器中切换到已连接的云盘。仅导入所选内容到本页资料空间，不同步原件。</p>
              <p>TXT、MD、CSV 最多 32 KiB。PNG、JPG、WebP 最多 4 MiB 和 1200 万像素。本页共 24 份。</p>
            </>
          )}
          {sheet === "从空间添加" && <SpacePicker materials={materials} ids={ids} link={link} />}
          {sheet === "添加文本" && (
            <form className="form" onSubmit={e => {
              e.preventDefault();
              const data = new FormData(e.currentTarget);
              const body = String(data.get("body") ?? "");
              if (!body.trim()) return warn("请填写文本。");
              const name = String(data.get("title") ?? "").trim() || Array.from(body.trim().split("\n")[0]).slice(0, 32).join("");
              void load([new File([body], name + ".txt", { type: "text/plain" })], picker.current!);
            }}>
              <label>标题（可选）<input ref={picker} name="title" maxLength={64} placeholder="例如会议记录" /></label>
              <label>文本<textarea name="body" required rows={7} placeholder="粘贴或输入文本" /></label>
              <button className="primary" disabled={busy}>保存</button>
            </form>
          )}
          {typeof sheet === "object" && (
            <>
              {typeof sheet.data === "string" ? <pre dir="auto">{sheet.data}</pre> : <LocalImage file={sheet.data} />}
              <button className="pick" onClick={() => {
                update(ids.filter(id => id !== sheet.id));
                close();
              }}><MinusCircle />从项目移除</button>
            </>
          )}
          {error && <p role="alert">{error}</p>}
        </Sheet>
      )}
    </>
  );
}

function SpacePicker({ materials, ids, link }: {
  materials: Materials; ids: string[]; link: (ids: string[]) => void;
}) {
  const [chosen, choose] = useState<string[]>([]);
  const [folder, browse] = useState("");
  const [query, search] = useState("");
  const term = query.trim().toLowerCase();
  const matches = materials.files.filter(f => (!folder || folder === f.folder) && f.name.toLowerCase().includes(term));
  return (
    <>
      <label className="project-search">
        <Search /><input type="search" aria-label="搜索文件" value={query} placeholder="搜索文件" onChange={e => search(e.target.value)} />
      </label>
      <div className="space-files">
        {folder ? (
          <button className="pick" onClick={() => browse("")}><ChevronLeft />{folder}</button>
        ) : !term && materials.folders.map(name => (
          <button className="project-row" key={name} onClick={() => browse(name)}>
            <Folder /><span>{name}</span><ChevronRight />
          </button>
        ))}
        {matches.map(f => {
          const active = chosen.includes(f.id);
          return (
            <button className="project-row" key={f.id} aria-pressed={active || ids.includes(f.id)}
              disabled={ids.includes(f.id)} onClick={() => choose(active ? chosen.filter(id => id !== f.id) : [...chosen, f.id])}>
              <FileText /><span dir="auto">{f.name}<small>{f.folder}</small></span>
              {(active || ids.includes(f.id)) && <Check />}
            </button>
          );
        })}
        {!matches.length && <p>{term ? "没有匹配的文件" : "这里还没有文件。"}</p>}
      </div>
      <button className="primary full" disabled={!chosen.length} onClick={() => link(chosen)}>添加（{chosen.length}）</button>
    </>
  );
}
