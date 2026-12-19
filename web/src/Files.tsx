import { useEffect, useRef, useState } from "react";
import { Check, ChevronRight, CloudUpload, Download, FileText, Image, Link2, Link2Off, Trash2, X } from "lucide-react";
import type { Bot, FileList, FileVersion } from "./types";
import { client, RequestError } from "./client";
import "./files.css";

type Action = "share" | "revoke" | "delete";
const labels = { share: "分享", revoke: "取消分享", delete: "删除版本" };
const size = (n: number) => n < 1024 ? n + " 字节" : n < 1048576 ? (n / 1024).toFixed(1) + " KiB" : (n / 1048576).toFixed(1) + " MiB";

function fileError(e: unknown) {
  if (e instanceof RequestError && e.code === "share_in_use") return "这段私聊已分享另一个文件。请先取消原分享。";
  if (e instanceof RequestError) {
    if ([401, 403, 404].includes(e.status)) return "文件不可用，请检查登录和访问权限。";
    if (e.status === 409) return "版本、分享或存储额度冲突，请刷新后核对。";
    if ([413, 422].includes(e.status)) return "请检查文件内容、类型与大小。";
  }
  return "无法确认文件操作结果，请重新打开资料空间核对。";
}

function Preview({ file, signal, close, manage, recipient, writable }: {
  file: FileVersion | string;
  signal: AbortSignal;
  close: () => void;
  manage?: (action: Action) => Promise<void>;
  recipient?: Bot;
  writable?: boolean;
}) {
  const [view, show] = useState<{name: string; bytes: number; text?: string; url?: string}>();
  const [error, warn] = useState("");
  const [pending, confirm] = useState<Action>();
  const [busy, lock] = useState(false);
  const dialog = useRef<HTMLDialogElement>(null);
  const version = typeof file === "string" ? null : file;
  const [scope] = useState(() => new AbortController());
  const action = version?.room_id ? "revoke" : "share";

  useEffect(() => {
    dialog.current?.showModal();
    const controller = new AbortController();
    const changes = new BroadcastChannel("hisuda-files");
    let url: string | undefined;
    let request: AbortController | undefined;
    function release() {
      request?.abort();
      if (url) URL.revokeObjectURL(url);
      url = undefined;
    }
    async function load() {
      release();
      request = new AbortController();
      const active = AbortSignal.any([signal, controller.signal, request.signal]);
      show(undefined);
      warn("");
      try {
        const {data, name, bytes} = await client.readFile(file, active, "preview");
        const text = data.type.startsWith("text/plain") ? await data.text() : undefined;
        active.throwIfAborted();
        if (data.type === "image/png") url = URL.createObjectURL(data);
        show({name, bytes, text, url});
      } catch (e) {
        if (!active.aborted) { show(undefined); warn(fileError(e)); }
      }
    }
    changes.onmessage = load;
    document.addEventListener("visibilitychange", () => {
      if (document.hidden) {
        release();
        show(undefined);
      } else void load();
    }, {signal: controller.signal});
    void load();
    return () => {
      controller.abort();
      release();
      changes.close();
    };
  }, [file, signal]);
  async function run(choice: Action | "download") {
    if (busy) return;
    lock(true);
    warn("");
    try {
      if (choice === "download") {
        const result = await client.readFile(file, AbortSignal.any([signal, scope.signal]), "download");
        const a = document.createElement("a");
        a.href = URL.createObjectURL(result.data);
        a.download = result.name;
        a.click();
        setTimeout(() => URL.revokeObjectURL(a.href), 1000);
      } else if (manage) {
        await manage(choice);
        close();
      }
    } catch (e) {
      if (e instanceof RequestError && [403, 404].includes(e.status)) show(undefined);
      warn(fileError(e));
    } finally { lock(false); }
  }
  function dismiss() { scope.abort(); close(); }
  return (
    <dialog ref={dialog} className="file-preview" aria-label="文件预览" onCancel={dismiss}>
      <div className="dialog">
        <header>
          <div className="file-symbol"><FileText size={20}/></div>
          <div className="file-name">
            <strong dir="auto">{version?.name ?? view?.name ?? "共享文件"}</strong>
            {view && <small>{version ? "版本 " + version.version + " · " : ""}{size(view.bytes)}
              {version?.room_id ? " · 已分享" : ""}</small>}
          </div>
          <button className="icon" onClick={dismiss} aria-label="关闭预览"><X/></button>
        </header>
        {error && <p role="alert">{error}</p>}
        {!view && !error && <p role="status">正在核对访问权限…</p>}
        {view && <>
          <div className="file-page">
            {view.url ? <img src={view.url} alt={view.name}/> : <pre dir="auto">{view.text}</pre>}
          </div>
          {!view.url && view.bytes > 65536 && <small>仅预览前 64 KiB，下载可查看全文。</small>}
          {pending ? <div className="file-confirm">
            <p>{pending === "delete" ? "永久删除这个版本？聊天中的文件引用也会失效。" :
              pending === "revoke" ? "取消后，聊天中已发出的引用将无法打开。" :
              "允许「" + recipient?.name + "」在与你的私聊中发送这个版本？需要你在聊天中另行提出交付要求。"}</p>
            <button disabled={busy} onClick={() => confirm(undefined)}>返回</button>
            <button className="file-primary" disabled={busy} onClick={() => void run(pending)}>确认{labels[pending]}</button>
          </div> : <div className="file-actions">
            {manage && writable && <button className="file-delete" disabled={busy} aria-label="删除版本" onClick={() => confirm("delete")}><Trash2 size={18}/></button>}
            {manage && recipient && <button disabled={busy} onClick={() => confirm(action)}>
              {version?.room_id ? <Link2Off size={16}/> : <Link2 size={16}/>}{labels[action]}
            </button>}
            <button className="file-primary" disabled={busy} onClick={() => void run("download")}><Download size={16}/>下载</button>
          </div>}
        </>}
      </div>
    </dialog>
  );
}

export function SharedFile({id, signal}: {id: string; signal: AbortSignal}) {
  const [opened, open] = useState(false);
  return <>
    <button className="file-link" onClick={() => open(true)}><FileText size={17}/>查看文件<ChevronRight size={15}/></button>
    {opened && <Preview file={id} signal={signal} close={() => open(false)}/>}
  </>;
}

export function StoredFiles({signal, bots, term}: {signal: AbortSignal; bots: Bot[]; term: string}) {
  const [list, setList] = useState<FileList>();
  const [file, select] = useState<FileVersion>();
  const [notice, report] = useState("");
  const [error, warn] = useState("");
  const [busy, lock] = useState(false);
  const picker = useRef<HTMLInputElement>(null);
  const recipient = bots.find(b => b.default_dm_id === list?.share_room);
  useEffect(() => {
    const ctl = new AbortController();
    const changes = new BroadcastChannel("hisuda-files");
    const active = AbortSignal.any([signal, ctl.signal]);
    const refresh = async () => {
      try {
        const current = await client.files(active);
        if (!active.aborted) {
          setList(current);
          select(prev => current.files.find(f => f.version_id === prev?.version_id));
        }
      } catch (e) {
        if (active.aborted) return;
        setList(undefined);
        select(undefined);
        if (!(e instanceof RequestError && (e.status === 403 || e.code === "volume_unconfigured"))) warn(fileError(e));
      }
    };
    changes.onmessage = refresh;
    void refresh();
    return () => { ctl.abort(); changes.close(); };
  }, [signal]);

  async function add(input: HTMLInputElement) {
    const chosen = input.files?.[0];
    input.value = "";
    if (!chosen || busy) return;
    lock(true);
    report("正在校验文件…");
    warn("");
    try {
      await client.upload(chosen, signal, n => report("已接收 " + size(n) + " / " + size(chosen.size)));
      setList(await client.files(signal));
      report("已保存到你的账户。");
    } catch (e) { report(""); warn(fileError(e)); }
    finally { lock(false); }
  }

  async function manage(action: Action) {
    if (!file) return;
    if (action === "share" && list?.files.some(f => f.room_id === recipient?.default_dm_id && f.version_id !== file.version_id)) {
      throw new RequestError(409, "share_in_use");
    }
    await client.changeFile(file, signal, action, action === "share" ? recipient?.default_dm_id : undefined);
    const changes = new BroadcastChannel("hisuda-files");
    changes.postMessage("refresh");
    changes.close();
    setList(await client.files(signal));
    report(action === "delete" ? "已删除此版本。" : action === "share" ? "已允许私聊分享。返回聊天后可请搭档发送文件。" : "已取消分享。");
  }
  if (!list) return error ? <p role="alert">{error}</p> : null;
  const rows = list.files.filter(f => f.name.toLowerCase().includes(term));
  return <section className="stored-files" aria-label="账户文件">
    <div className="file-head">
      <div className="file-head-title">
        <h2>账户文件</h2>
        <span className="lib-badge">云端版本</span>
      </div>
      {list.write && <button disabled={busy} onClick={() => picker.current?.click()}><CloudUpload size={16}/>上传文件</button>}
    </div>
    <input hidden type="file" ref={picker} accept=".txt,.md,.csv,.png,.jpg,.jpeg" onChange={e => void add(e.currentTarget)}/>
    {notice && <p role="status">{!busy && <Check size={15}/>} {notice}</p>}
    {error && <p role="alert">{error}</p>}
    {!rows.length && <p>{term ? "没有匹配的账户文件" : "可上传文本、PNG 和 JPEG 文件。"}</p>}
    {rows.map(row => <button key={row.version_id} disabled={busy} className="lib-entry" onClick={() => { select(row); report(""); warn(""); }}>
      <i>{row.media_type === "text/plain" ? <FileText size={21}/> : <Image size={21}/>}</i>
      <span className="file-name"><strong dir="auto">{row.name}</strong>
        <small>
          版本 {row.version} · {size(row.bytes)}
          {row.current_version ? "" : " · 历史或冲突副本"}
          {row.room_id && <span className="file-shared-pill">已分享</span>}
        </small>
      </span>
      <ChevronRight size={17}/>
    </button>)}
    {file && <Preview file={file} signal={signal} recipient={recipient} writable={list.write} manage={manage} close={() => select(undefined)}/>}
  </section>;
}
