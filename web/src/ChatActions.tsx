import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type HTMLAttributes,
  type ReactNode,
} from "react";
import { createPortal } from "react-dom";

type Target = { id: string; x: number; y: number };
export function useChatActions() {
  const [target, setTarget] = useState<Target>();
  const timer = useRef<number | undefined>(undefined);
  const start = useRef<{ x: number; y: number; id: string } | undefined>(undefined);
  const skipClick = useRef(false);
  function cancel() {
    clearTimeout(timer.current);
    start.current = undefined;
  }
  useEffect(() => cancel, []);
  function bind(
    id: string,
    swipe?: (direction: "left" | "right") => void,
    alignBelow = false,
  ): HTMLAttributes<HTMLElement> {
    function show(origin: HTMLElement, x: number, y: number) {
      cancel();
      origin.focus({ preventScroll: true });
      const rect = origin.getBoundingClientRect();
      setTarget(alignBelow ? { id, x: rect.left + 8, y: rect.bottom + 6 } : { id, x, y });
    }
    return {
      "aria-haspopup": "dialog",
      onContextMenu(e) {
        if ((e.target as Element).closest("a") || (!swipe && !window.getSelection()?.isCollapsed))
          return;
        e.preventDefault();
        if (start.current) skipClick.current = true;
        show(e.currentTarget, e.clientX, e.clientY);
      },
      onKeyDown(e) {
        if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) {
          e.preventDefault();
          const rect = e.currentTarget.getBoundingClientRect();
          show(e.currentTarget, rect.left + 20, rect.top + 20);
        }
      },
      onPointerDown(e) {
        cancel();
        skipClick.current = false;
        if (e.pointerType === "mouse" || !e.isPrimary || (e.target as Element).closest("a")) return;
        const { clientX: x, clientY: y, currentTarget: origin } = e;
        if (swipe && x < 20) return;
        start.current = { x, y, id };
        timer.current = window.setTimeout(() => {
          if (!swipe && !window.getSelection()?.isCollapsed) return;
          skipClick.current = true;
          if (origin.isConnected && origin.getClientRects().length) show(origin, x, y);
        }, 500);
      },
      onPointerMove(e) {
        const p = start.current;
        if (!p) return;
        const dx = Math.abs(e.clientX - p.x),
          dy = Math.abs(e.clientY - p.y);
        if (dx + dy > 10) clearTimeout(timer.current);
        if (dy > 10 && dy >= dx) cancel();
      },
      onPointerCancel: cancel,
      onPointerUp(e) {
        const p = start.current;
        cancel();
        if (!p || p.id !== id || !swipe) return;
        const dx = e.clientX - p.x;
        if (Math.abs(dx) > 40 && Math.abs(dx) > Math.abs(e.clientY - p.y) * 1.5) {
          skipClick.current = true;
          swipe(dx > 0 ? "right" : "left");
        }
      },
      onClickCapture(e) {
        if (skipClick.current && e.detail) {
          e.preventDefault();
          e.stopPropagation();
        }
        skipClick.current = false;
      },
    };
  }
  return { target, bind, open: (id: string, x: number, y: number) => setTarget({ id, x, y }),
    close: () => setTarget(undefined) };
}

export function Actions({
  target,
  label,
  close,
  preview,
  children,
}: {
  target: Target;
  label: string;
  close: () => void;
  preview?: ReactNode;
  children: ReactNode;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    function position() {
      const gap = 10;
      const { offsetHeight: h, offsetWidth: w } = dialog;
      dialog.style.left = Math.max(gap, Math.min(target.x, innerWidth - w - gap)) + "px";
      dialog.style.top = Math.max(gap, Math.min(target.y, innerHeight - h - gap)) + "px";
    }
    position();
    const resize = new ResizeObserver(position);
    resize.observe(dialog);
    window.addEventListener("resize", position);
    return () => {
      window.removeEventListener("resize", position);
      resize.disconnect();
      dialog.close();
    };
  }, [target]);
  return createPortal(
    <dialog
      ref={ref}
      aria-label={label}
      className="action-pop"
      onCancel={close}
      onPointerDown={(e) => {
        if (e.target === e.currentTarget) close();
      }}
      onKeyDown={(e) => {
        if (!["ArrowDown", "ArrowUp", "Home", "End"].includes(e.key)) return;
        const buttons = Array.from(
          e.currentTarget.querySelectorAll<HTMLButtonElement>("button:not(:disabled, [inert] button)"),
        );
        if (!buttons.length) return;
        e.preventDefault();
        const next =
          buttons.indexOf(document.activeElement as HTMLButtonElement) +
          (e.key === "ArrowDown" ? 1 : -1);
        buttons[
          e.key === "Home"
            ? 0
            : e.key === "End"
              ? buttons.length - 1
              : (next + buttons.length) % buttons.length
        ].focus();
      }}
    >
      {preview}
      <div>{children}</div>
    </dialog>,
    document.body,
  );
}

export function useCopy() {
  const [notice, setNotice] = useState("");
  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => setNotice(""), 2400);
    return () => clearTimeout(timer);
  }, [notice]);
  async function copy(text: string) {
    try {
      await navigator.clipboard.writeText(text);
      setNotice("已复制");
    } catch {
      setNotice("无法复制，请检查剪贴板权限");
    }
  }
  return {
    copy,
    feedback:
      notice &&
      createPortal(
        <span role="status" className="copy-feedback">
          {notice}
        </span>,
        document.body,
      ),
  };
}
