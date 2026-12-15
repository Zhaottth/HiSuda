import { FileText, X } from "lucide-react";
import { useRef, useState } from "react";

export const draftBytes = 1024;

export async function readLocalText(file: File, limit = draftBytes): Promise<{ body: string } | { error: string }> {
  if (!/\.(txt|md|csv)$/i.test(file.name)) return { error: "请选择 TXT、MD 或 CSV 文本文件。" };
  if (file.size > limit) return { error: `文件超过 ${limit / 1024} KiB，请选取较短的内容。` };
  try {
    const data = await file.arrayBuffer();
    const body = new TextDecoder("utf-8", { fatal: true }).decode(data).replace(/\r\n?/g, "\n");
    if (!body.trim() || body.includes("\0")) return { error: "文件为空或含有非文本内容。" };
    return { body };
  } catch (error) {
    return {
      error:
        error instanceof TypeError
          ? "无法识别编码，请使用 UTF-8 文本。"
          : "无法读取文件，请重新选择。",
    };
  }
}

export function DraftImport({
  draft,
  close,
  insert,
}: {
  draft: string;
  close: () => void;
  insert: (text: string) => void;
}) {
  const fileInput = useRef<HTMLInputElement>(null);
  const [error, warn] = useState("");
  const [text, preview] = useState("");
  const combined = draft ? draft + "\n" + text : text;
  const tooLong = text && new TextEncoder().encode(combined).length > draftBytes;
  async function read(file?: File) {
    preview("");
    warn("");
    if (!file) return;
    const result = await readLocalText(file);
    if (fileInput.current?.files?.[0] !== file) return;
    if ("error" in result) warn(result.error);
    else preview(result.body);
  }
  return (
    <dialog
      aria-label="从文件导入文字"
      ref={(el) => {
        if (el && !el.open) el.showModal();
      }}
      onCancel={close}
    >
      <div className="dialog file-import">
        <header>
          <h2>从文件导入文字</h2>
          <button aria-label="关闭" className="icon" onClick={close}>
            <X />
          </button>
        </header>
        <p>仅把文字追加到草稿，原文件不会上传。确认内容后再发送。</p>
        <input
          hidden
          type="file"
          ref={fileInput}
          accept=".txt,.md,.csv"
          onChange={(e) => void read(e.currentTarget.files?.[0])}
        />
        <button className="pick" onClick={() => fileInput.current?.click()}>
          <FileText size={19} />
          {text ? "重新选择" : "选择文件"}
        </button>
        <small>TXT、MD 或 CSV · UTF-8 · 最多 1 KiB</small>
        {text && <pre dir="auto">{text}</pre>}
        {(error || tooLong) && (
          <p role="alert">{error || "加上原草稿超过 1 KiB，请先缩短草稿。"}</p>
        )}
        <button
          className="primary full"
          disabled={!text || !!tooLong}
          onClick={() => insert(combined)}
        >
          加入草稿
        </button>
      </div>
    </dialog>
  );
}
