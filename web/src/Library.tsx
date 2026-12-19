import { type CSSProperties, useEffect, useRef, useState } from "react";
import {
  Bookmark,
  ChevronLeft,
  ChevronRight,
  Ellipsis,
  FilePlus2,
  FileText,
  FolderOpen,
  FolderPlus,
  LayoutGrid,
  List,
  ListFilter,
  Menu,
  Plus,
  Search,
  Star,
  X,
} from "lucide-react";
import type { Bot } from "./types";
import { readLocalText } from "./DraftImport";
import "./library.css";
import { StoredFiles } from "./Files";

export type Item = {
  id: string;
  name: string;
  saved: number;
  favorite: boolean;
  folder: string;
  data: File | string;
};
const categories = ["推荐", "收藏", "图像", "全部"] as const;
const date = new Intl.DateTimeFormat("zh-CN", {
  month: "short",
  day: "numeric",
  hour: "2-digit",
  minute: "2-digit",
});
const root = "";
const maxFiles = 24;
const maxImageBytes = 4 * 1024 * 1024;
export function LocalImage({ file }: { file: File }) {
  const [src, setSrc] = useState<string>();
  const [failed, fail] = useState(false);
  useEffect(() => {
    const url = URL.createObjectURL(file);
    setSrc(url);
    return () => URL.revokeObjectURL(url);
  }, [file]);
  return failed ? (
    <span>无法预览</span>
  ) : (
    <img src={src} alt="" loading="lazy" onError={() => fail(true)} />
  );
}

async function readItem(file: File): Promise<{ error: string } | { data: File | string }> {
  if (!/\.(png|jpe?g|webp)$/i.test(file.name)) {
    const text = await readLocalText(file, 32 * 1024);
    return "error" in text ? text : { data: text.body };
  }
  if (file.size > maxImageBytes) return { error: "单张图片不能超过 4 MiB。" };
  if (!/^image\/(png|jpeg|webp)$/.test(file.type)) return { error: "图片格式与扩展名不符。" };
  const url = URL.createObjectURL(file);
  try {
    const img = new Image();
    await new Promise<void>((resolve, reject) => {
      img.onload = () => resolve();
      img.onerror = reject;
      img.src = url;
    });
    if (!img.naturalWidth || !img.naturalHeight || img.naturalWidth * img.naturalHeight > 12000000)
      return { error: "图片尺寸无效或超过 1200 万像素。" };
    return { data: file };
  } catch {
    return { error: "无法读取图片，请检查文件。" };
  } finally {
    URL.revokeObjectURL(url);
  }
}

// Shared for the lifetime of the authenticated workspace. Projects reference the same items.
export function useMaterials() {
  const [files, setFiles] = useState<Item[]>([]);
  const [folders, setFolders] = useState<string[]>([]);

  async function importFiles(chosen: File[], active: () => boolean, folder = root) {
    const items: Item[] = [];
    if (files.length + chosen.length > maxFiles)
      return { error: "本页最多保留 24 份资料。", items };
    for (const file of chosen) {
      const result = await readItem(file);
      if (!active()) return { items: [] };
      if ("error" in result) return { error: result.error, items: [] };
      items.push({ id: crypto.randomUUID(), name: file.name, data: result.data,
        folder, saved: Date.now(), favorite: false });
    }
    if (items.length) setFiles(prev => [...items, ...prev]);
    return { items };
  }
  return { files, folders, setFiles, setFolders, importFiles };
}

export type Materials = ReturnType<typeof useMaterials>;

export function Library({
  signal,
  bots,
  accent,
  materials,
  onRemove,
  visible,
  close,
  bookmarks,
  unread,
  resume,
}: {
  signal: AbortSignal;
  bots: Bot[];
  accent?: CSSProperties;
  materials: Materials;
  onRemove: (id: string) => void;
  visible: boolean;
  close: () => void;
  bookmarks: Bot[];
  unread: boolean;
  resume: (id: string) => void;
}) {
  const { files, folders, setFiles, setFolders } = materials;
  const [folder, openFolder] = useState(root);
  const [query, search] = useState("");
  const [category, filter] = useState<(typeof categories)[number]>("全部");
  const [grid, setGrid] = useState(false);
  const [byName, sort] = useState(false);
  const [panel, setPanel] = useState<"create" | "folder" | "options" | Item>();
  const [error, warn] = useState("");
  const [busy, lock] = useState(false);
  const picker = useRef<HTMLInputElement>(null);
  const focus = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (visible) focus.current?.focus({ preventScroll: true });
    else {
      setPanel(undefined);
      warn("");
      lock(false);
    }
  }, [visible]);
  if (!visible) return null;
  function browse(name: string) {
    openFolder(name);
    search("");
    filter("全部");
    setPanel(undefined);
    warn("");
  }
  const term = query.trim().toLowerCase();
  const matches = (name: string) => name.toLowerCase().includes(term);
  const findFolders = !folder && category === "全部" ? folders.filter(matches) : [];
  const marks = folder || category === "图像" ? [] : bookmarks.filter((bot) => matches(bot.name));
  const items = files.filter(
    (f) =>
      (!folder || f.folder === folder) &&
      matches(f.name) &&
      (category !== "图像" || f.data instanceof File) &&
      (category !== "收藏" || f.favorite),
  );
  items.sort((a, b) => {
    if (category === "推荐" && a.favorite !== b.favorite) return a.favorite ? -1 : 1;
    return byName ? a.name.localeCompare(b.name, "zh-CN") : b.saved - a.saved;
  });
  const results = category === "推荐" ? items.slice(0, 6) : items;
  async function add(input: HTMLInputElement) {
    lock(true);
    warn("");
    const files = Array.from(input.files ?? []);
    input.value = "";
    const result = await materials.importFiles(files, () => picker.current === input, folder);
    if (picker.current !== input) return;
    lock(false);
    if (result.error) return warn(result.error);
    if (result.items.length) browse(folder);
  }
  function favorite(id: string) {
    setFiles((prev) => prev.map((f) => (f.id === id ? { ...f, favorite: !f.favorite } : f)));
  }
  function toggleLayout() {
    setGrid(!grid);
    setPanel(undefined);
  }
  function options() {
    return (
      <button className="icon" aria-label="显示选项" onClick={() => setPanel("options")}>
        <Ellipsis />
      </button>
    );
  }
  const noResults = !findFolders.length && !marks.length && !results.length;
  const selection = typeof panel === "object" ? panel : undefined;
  const title =
    selection?.name ??
    (panel === "create" ? "添加资料" : panel === "folder" ? "新建空间" : "显示选项");
  return (
    <main className="library" aria-label="资料空间" style={accent}>
      <header className="lib-head">
        <button className="icon lib-return" aria-label="返回聊天" onClick={close}>
          <Menu size={20} />
          {unread && <i className="back-unread" aria-label="其他会话有未读" />}
        </button>
        <h1 tabIndex={-1} ref={focus}>
          资料空间
        </h1>
        <div className="lib-tools">
          <button
            className="lib-add"
            aria-label="创建"
            disabled={busy}
            onClick={() => {
              warn("");
              setPanel("create");
            }}
          >
            <Plus size={21} />
            <span>创建</span>
          </button>
          {options()}
        </div>
      </header>
      <label className="lib-search">
        <Search size={20} />
        <input
          type="search"
          placeholder="搜索"
          aria-label="搜索资料"
          value={query}
          onChange={(e) => search(e.currentTarget.value)}
        />
      </label>
      <div className="lib-filters">
        <div>
          {categories.map((c) => (
            <button key={c} aria-pressed={category === c} onClick={() => filter(c)}>
              {c}
            </button>
          ))}
        </div>
        <div className="lib-views">
          <button aria-label="排序方式" title="排序方式" onClick={() => setPanel("options")}>
            <ListFilter size={20} />
          </button>
          <button aria-label="网格视图" aria-pressed={grid} onClick={() => setGrid(true)}>
            <LayoutGrid size={18} />
          </button>
          <button aria-label="列表视图" aria-pressed={!grid} onClick={() => setGrid(false)}>
            <List size={20} />
          </button>
        </div>
      </div>
      <input
        ref={picker}
        hidden
        type="file"
        multiple
        disabled={busy}
        accept=".txt,.md,.csv,.png,.jpg,.jpeg,.webp"
        onChange={(e) => void add(e.currentTarget)}
      />
      <div className="lib-scroll">
        {error && !panel && <p role="alert">{error}</p>}
        {busy && <p role="status">正在读取本地文件…</p>}
        {folder && (
          <button className="lib-up" onClick={() => browse(root)}>
            <ChevronLeft size={18} />
            空间 / <b>{folder}</b>
          </button>
        )}
        {!folder && category === "全部" && <StoredFiles signal={signal} bots={bots} term={term} />}
        {findFolders.length > 0 && (
          <section className="lib-section">
            <div className="lib-section-head">
              <h2>空间</h2>
            </div>
            {findFolders.map((name) => (
              <button key={name} className="lib-entry" onClick={() => browse(name)}>
                <i>
                  <FolderOpen size={21} />
                </i>
                <b dir="auto">{name}</b>
                <small>{files.filter((f) => f.folder === name).length} 项</small>
                <ChevronRight size={16} />
              </button>
            ))}
          </section>
        )}
        <section className="lib-section">
          <div className="lib-section-head">
            <div className="lib-section-title">
              <h2>本页资料</h2>
              <span className="lib-badge lib-badge-local">仅本页暂存</span>
            </div>
          </div>
          {noResults && (
            <div className="lib-empty">
              <div className="lib-empty-icon">
                <FolderOpen size={26} />
              </div>
              <b>
                {term
                  ? "没有匹配的资料"
                  : category === "收藏"
                    ? "还没有收藏"
                    : category === "图像"
                      ? "还没有图像"
                      : "还没有本页资料"}
              </b>
              {!term && (
                <span className="lib-empty-desc">
                  可从设备或已挂载云盘导入，供本页对话随时引用，不会自动上传。
                </span>
              )}
              {!term && (
                <button onClick={() => setPanel("create")} disabled={busy}>
                  添加到本页
                </button>
              )}
            </div>
          )}
          <div className={grid ? "lib-grid" : "lib-list"}>
            {marks.map((bot) => (
              <button className="lib-entry" key={bot.id} onClick={() => resume(bot.default_dm_id)}>
                <i>
                  <Bookmark size={20} />
                </i>
                <span>
                  <b dir="auto">{bot.name}</b>
                  <small>阅读标记 · 回到原文</small>
                </span>
              </button>
            ))}
            {results.map((item) => (
              <div className="lib-row" key={item.id}>
                <button className="lib-entry" onClick={() => setPanel(item)}>
                  <i>
                    {typeof item.data === "string" ? (
                      <FileText size={22} />
                    ) : (
                      <LocalImage file={item.data} />
                    )}
                  </i>
                  <span>
                    <b dir="auto">{item.name}</b>
                    <small>
                      {item.folder && !folder ? item.folder + " · " : ""}
                      {typeof item.data === "string" ? "文本" : "图像"} · {date.format(item.saved)}
                    </small>
                  </span>
                </button>
                <button
                  className="lib-star icon"
                  aria-label={(item.favorite ? "取消收藏 " : "收藏 ") + item.name}
                  aria-pressed={item.favorite}
                  onClick={() => favorite(item.id)}
                >
                  <Star size={17} fill={item.favorite ? "currentColor" : "none"} />
                </button>
              </div>
            ))}
          </div>
        </section>
        <p className="lib-note">本页资料不会上传，刷新或退出后清空。</p>
      </div>
      {panel && (
        <dialog
          aria-label={title}
          ref={(el) => {
            if (el && !el.open) el.showModal();
          }}
          onCancel={() => {
            setPanel(undefined);
            warn("");
          }}
        >
          <div className="dialog">
            <header>
              <h2>{title}</h2>
              <button
                className="icon"
                aria-label="关闭"
                onClick={() => {
                  setPanel(undefined);
                  warn("");
                }}
              >
                <X />
              </button>
            </header>
            {panel === "create" && (
              <>
                <div className="lib-choices">
                  <button
                    className="lib-choice"
                    onClick={() => {
                      setPanel(undefined);
                      picker.current?.click();
                    }}
                  >
                    <span className="lib-choice-icon">
                      <FilePlus2 size={20} />
                    </span>
                    <span className="lib-choice-text">
                      <strong>选择设备或云端文件</strong>
                      <small>从本机或系统已挂载云盘导入到本页</small>
                    </span>
                    <ChevronRight size={16} />
                  </button>
                  {!folder && (
                    <button className="lib-choice" onClick={() => setPanel("folder")}>
                      <span className="lib-choice-icon folder">
                        <FolderPlus size={20} />
                      </span>
                      <span className="lib-choice-text">
                        <strong>新建空间</strong>
                        <small>按主题整理当前页里的临时资料</small>
                      </span>
                      <ChevronRight size={16} />
                    </button>
                  )}
                </div>
                <p className="lib-hint">
                  支持 UTF-8 文本 TXT、MD、CSV（32 KiB 内）及图片 PNG、JPG、WebP（4 MiB、1200 万像素内）。本页最多 24 份，刷新或退出后清空。
                </p>
              </>
            )}
            {panel === "folder" && (
              <form
                className="form"
                onSubmit={(e) => {
                  e.preventDefault();
                  const name = String(new FormData(e.currentTarget).get("name") ?? "").trim();
                  if (!name || folders.includes(name)) return warn("请填写一个未用过的空间名称。");
                  setFolders((prev) => [name, ...prev]);
                  browse(name);
                }}
              >
                <input
                  name="name"
                  aria-label="空间名称"
                  maxLength={64}
                  required
                  placeholder="空间名称"
                />
                {error && <p role="alert">{error}</p>}
                <button className="primary" type="submit">
                  创建空间
                </button>
              </form>
            )}
            {panel === "options" && (
              <>
                <button
                  className="pick"
                  onClick={() => {
                    sort(!byName);
                    setPanel(undefined);
                  }}
                >
                  {byName ? "按添加时间排序" : "按名称排序"}
                </button>
                <button className="pick" onClick={toggleLayout}>
                  {grid ? "列表视图" : "网格视图"}
                </button>
                <p className="lib-note">推荐优先展示收藏和阅读标记，其余按当前排序取前六项。</p>
              </>
            )}
            {selection && (
              <>
                {typeof selection.data === "string" ? (
                  <pre dir="auto">{selection.data}</pre>
                ) : (
                  <LocalImage file={selection.data} />
                )}
                <button
                  className="pick"
                  onClick={() => {
                    if (!confirm("从本页和引用它的项目中移除这份资料？设备和云端原件会保留。")) return;
                    onRemove(selection.id);
                    setFiles((prev) => prev.filter((f) => f.id !== selection.id));
                    setPanel(undefined);
                  }}
                >
                  从本页移除
                </button>
              </>
            )}
          </div>
        </dialog>
      )}
    </main>
  );
}
