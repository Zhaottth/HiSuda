import { Camera, X } from "lucide-react";
import { useEffect, useRef, useState } from "react";

// A single still from the system picker. The local preview never enters a message or a request.
export function CameraCapture({ preview }: { preview: (open: boolean) => void }) {
  const picker = useRef<HTMLInputElement>(null);
  const dialog = useRef<HTMLDialogElement>(null);
  const generation = useRef(0);
  const [photo, setPhoto] = useState<Blob>();
  const [url, setUrl] = useState("");
  const [error, warn] = useState("");

  useEffect(() => {
    if (!photo) return;
    const link = URL.createObjectURL(photo);
    setUrl(link);
    return () => URL.revokeObjectURL(link);
  }, [photo]);
  useEffect(() => () => {
    generation.current++;
    preview(false);
  }, [preview]);

  function close() {
    generation.current++;
    dialog.current?.close();
    preview(false);
    setPhoto(undefined);
    setUrl("");
    warn("");
  }

  async function load(file: File) {
    const run = ++generation.current;
    warn("");
    setPhoto(undefined);
    setUrl("");
    preview(true);
    if (!dialog.current!.open) dialog.current!.showModal();
    if (!file.type.startsWith("image/") || file.type === "image/svg+xml" || file.size > 20 * 1024 * 1024) {
      warn("请选择不超过 20 MiB 的照片。");
      return;
    }
    try {
      const image = await createImageBitmap(file);
      try {
        if (generation.current !== run) return;
        const scale = Math.min(1, 4096 / Math.max(image.width, image.height));
        const canvas = document.createElement("canvas");
        canvas.width = Math.max(1, Math.round(image.width * scale));
        canvas.height = Math.max(1, Math.round(image.height * scale));
        const ctx = canvas.getContext("2d");
        if (!ctx) {
          warn("当前浏览器无法预览照片。");
          return;
        }
        ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
        const result = await new Promise<Blob | null>((resolve) =>
          canvas.toBlob(resolve, "image/jpeg", 0.92),
        );
        if (generation.current !== run) return;
        if (result) setPhoto(result);
        else warn("无法生成照片预览，请重拍。");
      } finally {
        image.close();
      }
    } catch {
      if (generation.current === run) warn("无法读取这张照片，请重拍或换一张。");
    }
  }

  return (
    <>
      <input
        ref={picker}
        type="file"
        hidden
        accept="image/*"
        capture="environment"
        aria-label="选择拍摄的照片"
        onChange={(event) => {
          const file = event.currentTarget.files?.[0];
          event.currentTarget.value = "";
          if (file) void load(file);
        }}
      />
      <button
        type="button"
        className="draft-tool"
        aria-label="拍照"
        title="拍照并在本机预览"
        onClick={() => picker.current?.click()}
      >
        <Camera />
      </button>
      <dialog ref={dialog} className="camera-preview" aria-label="照片预览" onCancel={close}>
        <div className="dialog">
          <header>
            <h2>照片预览</h2>
            <button className="icon" aria-label="关闭照片" onClick={close}><X /></button>
          </header>
          {error ? (
            <p role="alert">{error}</p>
          ) : url ? (
            <img src={url} alt="本机照片" />
          ) : (
            <p role="status">正在读取照片…</p>
          )}
          <p>照片仅在本机预览，当前聊天只支持发送文字。</p>
          <footer>
            <button onClick={() => picker.current?.click()}>重拍</button>
            {url && <a href={url} download="hisuda-photo.jpg">保存到本机</a>}
          </footer>
        </div>
      </dialog>
    </>
  );
}
