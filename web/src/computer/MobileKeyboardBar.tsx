import { useRef, useState, type FormEvent } from "react";
import { Keyboard, SendHorizontal, ArrowUp, ArrowDown } from "lucide-react";
import { t } from "./types";

const QUICK_KEYS = [
  { label: t("回车", "Enter", "Enter"), key: 65293 },
  { label: t("退格", "退格", "Backspace"), key: 65288 },
  { label: "Esc", key: 65307 },
  { label: "Tab", key: 65289 },
] as const;

export function MobileKeyboardBar({
  disabled,
  onSendText,
  onSendKey,
  onScroll,
}: {
  disabled: boolean;
  onSendText: (text: string) => Promise<void>;
  onSendKey: (key: number) => Promise<void>;
  onScroll: (direction: "up" | "down") => Promise<void>;
}) {
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);

  async function submit(e: FormEvent) {
    e.preventDefault();
    const payload = text;
    if (!payload || disabled || sending) return;
    setSending(true);
    try {
      await onSendText(payload);
      setText("");
    } finally {
      setSending(false);
    }
  }

  return (
    <div
      className="desk-mobile-kb"
      role="region"
      aria-label={t("移动端键盘工具栏", "行動端鍵盤工具列", "Mobile keyboard toolbar")}
    >
      <form className="desk-kb-row" onSubmit={(e) => void submit(e)}>
        <button
          type="button"
          className="desk-kb-focus"
          disabled={disabled}
          aria-label={t("呼出键盘", "呼叫鍵盤", "Open keyboard")}
          title={t("呼出键盘", "呼叫鍵盤", "Open keyboard")}
          onClick={() => inputRef.current?.focus()}
        >
          <Keyboard size={18} />
        </button>
        <input
          ref={inputRef}
          type="text"
          className="desk-kb-input"
          value={text}
          disabled={disabled || sending}
          autoComplete="off"
          autoCorrect="off"
          spellCheck={false}
          enterKeyHint="send"
          placeholder={t(
            "输入文字发送到云电脑…",
            "輸入文字傳送到雲端電腦…",
            "Type text to send to desktop…",
          )}
          aria-label={t("向云电脑输入文字", "向雲端電腦輸入文字", "Type text for desktop")}
          onChange={(e) => setText(e.target.value)}
        />
        <button
          type="submit"
          className="desk-kb-send"
          disabled={disabled || sending || !text}
          aria-label={t("发送文字", "傳送文字", "Send text")}
        >
          <SendHorizontal size={17} />
          <span>{t("发送", "傳送", "Send")}</span>
        </button>
      </form>
      <div className="desk-kb-keys" role="toolbar" aria-label={t("常用快捷键", "常用快速鍵", "Quick keys")}>
        {QUICK_KEYS.map((item) => (
          <button
            key={item.key}
            type="button"
            className="desk-kb-pill"
            disabled={disabled || sending}
            onClick={() => void onSendKey(item.key)}
          >
            {item.label}
          </button>
        ))}
        <button
          type="button"
          className="desk-kb-pill"
          disabled={disabled || sending}
          onClick={() => void onScroll("up")}
        >
          <ArrowUp size={14} />
          <span>{t("滚动上", "向上捲動", "Scroll up")}</span>
        </button>
        <button
          type="button"
          className="desk-kb-pill"
          disabled={disabled || sending}
          onClick={() => void onScroll("down")}
        >
          <ArrowDown size={14} />
          <span>{t("滚动下", "向下捲動", "Scroll down")}</span>
        </button>
      </div>
    </div>
  );
}
