import { useRef, useState, useEffect, useCallback } from "react";
import {
  Monitor,
  X,
  CircleStop,
  Maximize2,
  Minimize2,
  MoreHorizontal,
  MonitorPlay,
  RefreshCw,
  PanelRightClose,
  ZoomIn,
  Scan,
  Smartphone,
} from "lucide-react";
import { failure } from "./client";
import type { Bot, Snapshot } from "./types";
import { ComputerActionOverlay } from "./computer/ActionOverlay";
import { MobileKeyboardBar } from "./computer/MobileKeyboardBar";
import { ComputerMenu } from "./computer/ComputerMenu";
import {
  actionLabel,
  get,
  locale,
  names,
  t,
  type Demo,
  type DesktopActionEvent,
  type Device,
  type Frame,
  type RippleItem,
  type SkySession,
  type TrailItem,
  type ViewMode,
} from "./computer/types";
import "./computer.css";

export { ComputerActionOverlay, MobileKeyboardBar, ComputerMenu };
export type { DesktopActionEvent, RippleItem, TrailItem };

function useIsMobile() {
  const [mobile, setMobile] = useState(() =>
    typeof window !== "undefined"
      ? window.matchMedia("(max-width: 740px)").matches
      : false,
  );
  useEffect(() => {
    if (typeof window === "undefined") return;
    const mq = window.matchMedia("(max-width: 740px)");
    const onChange = () => setMobile(mq.matches);
    mq.addEventListener("change", onChange);
    return () => mq.removeEventListener("change", onChange);
  }, []);
  return mobile;
}

export function Computer({
  bot,
  mobile,
  snapshot,
  assign,
  onOpen,
}: {
  bot: Bot;
  mobile: boolean;
  snapshot?: Snapshot;
  assign: () => void;
  onOpen?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [device, setDevice] = useState<Device>();
  const [checking, setChecking] = useState(true);
  const [unknownPower, setUnknownPower] = useState(true);
  const display = useRef<HTMLDivElement>(null);
  const [ready, setReady] = useState(false);
  const [disconnected, setDisconnected] = useState(false);

  const human = device?.mode === "human";
  const login = device?.mode === "login";
  const base = "/devices/" + device?.id;
  const epoch = device?.control_epoch;

  useEffect(() => {
    let current = true;
    let polling = false;
    const poll = async () => {
      if (polling) return;
      polling = true;
      try {
        const { devices } = await get<{ devices: Device[] }>("/devices");
        if (!current) return;
        const next = devices.find(
          (d) => d.bot_id === bot.id && d.state === "active",
        );
        setDevice((old) =>
          old && old.id === next?.id && old.control_epoch > next.control_epoch
            ? old
            : next,
        );
        setUnknownPower(false);
      } catch {
        if (current) setUnknownPower(true);
      } finally {
        polling = false;
        if (current) setChecking(false);
      }
    };
    void poll();
    const timer = window.setInterval(poll, 2600);
    return () => {
      current = false;
      window.clearInterval(timer);
    };
  }, [bot.id]);

  // 侧栏缩略图只读流（未打开大窗且桌面端非登录保护时）
  const previewStreaming = !!device && !open && !onOpen && !login && !mobile;
  useEffect(() => {
    if (!previewStreaming || !display.current) return;
    const node = document.createElement("div");
    node.style.height = "100%";
    display.current.appendChild(node);
    let closed = false;
    let disconnect = () => {};
    setReady(false);
    setDisconnected(false);
    void import("@novnc/novnc")
      .then(({ default: RFB }) => {
        if (closed) return;
        const v = new RFB(
          node,
          "wss://" + location.host + "/api" + base + "/" + epoch + "/view",
        );
        v.viewOnly = true;
        v.scaleViewport = true;
        v.addEventListener("connect", () => {
          if (!closed) {
            setDisconnected(false);
            setReady(true);
          }
        });
        v.addEventListener("disconnect", () => {
          disconnect = () => {};
          if (!closed) {
            setReady(false);
            setDisconnected(true);
          }
        });
        disconnect = () => v.disconnect();
      })
      .catch(() => {
        if (!closed) setDisconnected(true);
      });
    return () => {
      closed = true;
      disconnect();
      node.remove();
    };
  }, [previewStreaming, epoch, base]);

  return (
    <>
      <button
        type="button"
        className={"capability computer-card" + (mobile ? " compact" : "")}
        onClick={() => {
          if (onOpen) onOpen();
          else setOpen(true);
        }}
      >
        <span className="computer-title">
          <Monitor size={18} />
          {t("搭档的电脑", "搭檔的電腦", "Companion computer")}
          <small>
            {checking || unknownPower
              ? t("检查中", "檢查中", "Checking")
              : human || login
                ? t("人工控制中", "人工控制中", "Manual control")
                : device
                  ? t("运行中", "執行中", "Running")
                  : t("休眠中", "休眠中", "Sleeping")}
          </small>
        </span>
        {previewStreaming && (
          <div className="computer-preview" ref={display}>
            {!ready && (
              <span>
                {disconnected
                  ? t("画面已断开", "畫面已中斷", "Disconnected")
                  : t("正在连接…", "正在連線…", "Connecting…")}
              </span>
            )}
          </div>
        )}
      </button>
      {open && (
        <ComputerPane
          bot={bot}
          snapshot={snapshot}
          assign={() => {
            setOpen(false);
            assign();
          }}
          docked={false}
          onClose={() => setOpen(false)}
        />
      )}
    </>
  );
}

export function ComputerPane({
  bot,
  snapshot,
  assign,
  docked,
  onClose,
  onActiveChange,
}: {
  bot: Bot;
  snapshot?: Snapshot;
  assign: () => void;
  docked: boolean;
  onClose: () => void;
  onActiveChange?: (active: boolean) => void;
}) {
  const isMobile = useIsMobile();
  const dialog = useRef<HTMLDialogElement>(null);
  const stageRef = useRef<HTMLDivElement>(null);
  const screenRef = useRef<HTMLDivElement>(null);
  const display = useRef<HTMLDivElement>(null);
  const [device, setDevice] = useState<Device>();
  const [note, setNote] = useState("");
  const [ready, setReady] = useState(false);
  const [checking, setChecking] = useState(true);
  const [unknownPower, setUnknownPower] = useState(true);
  const [starting, setStarting] = useState(false);
  const [disconnected, setDisconnected] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [landscape, setLandscape] = useState(false);
  const [viewMode, setViewMode] = useState<ViewMode>("fit");
  const [zoomScale, setZoomScale] = useState(1);
  const [pan, setPan] = useState({ x: 0, y: 0 });
  const [active, setActive] = useState<{
    device: string;
    session: SkySession;
  }>();
  const [menu, setMenu] = useState(false);
  const [demo, setDemo] = useState<Demo>();
  const last = useRef<Frame | undefined>(undefined);
  const frameAt = useRef(0);
  const busy = useRef(false);

  // 触控/指针手势状态：单击、双击/长按、放大平移、双指缩放
  const drag = useRef<
    | {
        x: number;
        y: number;
        clientX: number;
        clientY: number;
        pointerType: string;
        panStart: { x: number; y: number };
        moved: boolean;
        panning: boolean;
        longPressed: boolean;
      }
    | undefined
  >(undefined);
  const pointers = useRef<Map<number, { x: number; y: number }>>(new Map());
  const pinchStart = useRef<
    | {
        dist: number;
        scale: number;
        midX: number;
        midY: number;
        panX: number;
        panY: number;
      }
    | undefined
  >(undefined);
  const longPressTimer = useRef<number | undefined>(undefined);
  const lastTap = useRef<{ at: number; x: number; y: number } | undefined>(
    undefined,
  );

  // 实时 AI 光标、点击波纹、拖动轨迹与底部悬浮动作胶囊状态
  const [aiCursor, setAiCursor] = useState<
    { x: number; y: number; visible: boolean } | undefined
  >(undefined);
  const [ripples, setRipples] = useState<RippleItem[]>([]);
  const [trails, setTrails] = useState<TrailItem[]>([]);
  const [pill, setPill] = useState<string | undefined>(undefined);
  const seqId = useRef(1);
  const pillTimer = useRef<number | undefined>(undefined);

  const pushRipple = useCallback(
    (x: number, y: number, source: "ai" | "human", double?: boolean) => {
      const id = seqId.current++;
      setRipples((prev) => [...prev.slice(-8), { id, x, y, source, double }]);
      window.setTimeout(() => {
        setRipples((prev) => prev.filter((r) => r.id !== id));
      }, 720);
    },
    [],
  );

  const pushTrail = useCallback(
    (x: number, y: number, toX: number, toY: number, source: "ai" | "human") => {
      const id = seqId.current++;
      setTrails((prev) => [...prev.slice(-4), { id, x, y, toX, toY, source }]);
      window.setTimeout(() => {
        setTrails((prev) => prev.filter((tr) => tr.id !== id));
      }, 850);
    },
    [],
  );

  const showPill = useCallback((text: string) => {
    setPill(text);
    if (pillTimer.current !== undefined) window.clearTimeout(pillTimer.current);
    pillTimer.current = window.setTimeout(() => {
      setPill(undefined);
      pillTimer.current = undefined;
    }, 2000);
  }, []);

  const clearLongPress = useCallback(() => {
    if (longPressTimer.current !== undefined) {
      window.clearTimeout(longPressTimer.current);
      longPressTimer.current = undefined;
    }
  }, []);

  useEffect(() => {
    return () => {
      if (pillTimer.current !== undefined) window.clearTimeout(pillTimer.current);
      clearLongPress();
    };
  }, [clearLongPress]);

  useEffect(() => {
    onActiveChange?.(!!device);
  }, [device, onActiveChange]);

  function clampPan(nextX: number, nextY: number, scale: number) {
    if (scale <= 1.01) return { x: 0, y: 0 };
    const rect = screenRef.current?.getBoundingClientRect();
    const maxX = rect ? ((scale - 1) * rect.width) / 2 : 240;
    const maxY = rect ? ((scale - 1) * rect.height) / 2 : 160;
    return {
      x: Math.max(-maxX, Math.min(maxX, nextX)),
      y: Math.max(-maxY, Math.min(maxY, nextY)),
    };
  }

  function applyViewMode(mode: ViewMode) {
    setViewMode(mode);
    if (mode === "fit") {
      setZoomScale(1);
      setPan({ x: 0, y: 0 });
    } else {
      setZoomScale((s) => (s > 1.15 ? s : 1.85));
    }
  }

  async function toggleLandscape() {
    const next = !landscape;
    setLandscape(next);
    const orient = (
      screen as Screen & {
        orientation?: {
          lock?: (mode: string) => Promise<void>;
          unlock?: () => void;
        };
      }
    ).orientation;
    if (next) {
      try {
        if (!document.fullscreenElement && stageRef.current?.requestFullscreen) {
          await stageRef.current.requestFullscreen();
        }
      } catch {
        // 浏览器不支持或拒绝全屏时自动降级为横屏沉浸样式
      }
      try {
        await orient?.lock?.("landscape");
      } catch {
        // 桌面或 iOS 不支持方向锁定时优雅降级
      }
    } else {
      try {
        orient?.unlock?.();
      } catch {
        // ignore
      }
      try {
        if (document.fullscreenElement) await document.exitFullscreen();
      } catch {
        // ignore
      }
    }
  }

  function point(
    e:
      | React.PointerEvent<HTMLButtonElement>
      | React.WheelEvent<HTMLButtonElement>,
  ) {
    const b = e.currentTarget.getBoundingClientRect();
    if (!b.width || !b.height) return undefined;
    const x = Math.floor(((e.clientX - b.left) * 1920) / b.width),
      y = Math.floor(((e.clientY - b.top) * 1080) / b.height);
    return x < 0 || x >= 1920 || y < 0 || y >= 1080 ? undefined : { x, y };
  }

  const base = "/devices/" + device?.id;
  const human = device?.mode === "human";
  const login = device?.mode === "login";
  const session =
    device && active?.device === device.id ? active.session : undefined;
  const epoch = device?.control_epoch;

  function fail(e: unknown) {
    const error = failure(e);
    if (locale === "zh-CN") setNote(error.message);
    else if (error.status === 403)
      setNote(
        t(
          "无权操作",
          "沒有操作權限，請檢查授權。",
          "Check your access to this desktop.",
        ),
      );
    else if (error.status === 409)
      setNote(
        t(
          "状态已更新",
          "狀態已變更，請先核對畫面。",
          "State changed. Check the display before continuing.",
        ),
      );
    else
      setNote(
        t(
          "操作未确认",
          "操作未確認，請檢查連線。",
          "Action unconfirmed. Check your connection.",
        ),
      );
  }

  async function load() {
    const list = await get<{ devices: Device[] }>("/devices");
    const found = list.devices.find(
      (d) => d.bot_id === bot.id && d.state === "active",
    );
    setUnknownPower(false);
    setDevice(found);
    if (!found)
      setNote(
        t(
          "还没有可观看的云桌面。",
          "目前沒有可用的雲端桌面。",
          "No active desktop.",
        ),
      );
    else setNote("");
  }

  function checkPower() {
    setChecking(true);
    setUnknownPower(true);
    void load()
      .catch(fail)
      .finally(() => setChecking(false));
  }

  async function start() {
    setUnknownPower(true);
    setNote(
      t("正在检查个人云电脑…", "正在檢查雲端電腦…", "Checking cloud computer…"),
    );
    async function commandJob(action: string, params: object) {
      const job = await get<{ status_url: string }>("/boxes", {
        bot_id: bot.id,
        action,
        ...params,
      });
      for (let i = 0; i < 50; i++) {
        await new Promise((resolve) => setTimeout(resolve, 450));
        const r = await get<{ state: string; result: Device }>(
          job.status_url.slice(4),
        );
        if (r.state === "succeeded") return r.result;
        if (!["prepared", "dispatching"].includes(r.state)) break;
      }
      throw Error();
    }
    const b = await commandJob("open", {
      cpu_millicores: 1000,
      memory_mib: 1024,
    });
    setNote(t("正在启动桌面…", "正在啟動桌面…", "Starting desktop…"));
    await commandJob("desktop", {
      box_id: b.box_id,
      generation: b.generation,
      locale,
    });
    await load();
  }

  // 设备状态轮询
  useEffect(() => {
    let current = true;
    let polling = false;
    const poll = async () => {
      if (polling) return;
      polling = true;
      try {
        const { devices } = await get<{ devices: Device[] }>("/devices");
        if (!current) return;
        const next = devices.find(
          (d) => d.bot_id === bot.id && d.state === "active",
        );
        setDevice((old) =>
          old && old.id === next?.id && old.control_epoch > next.control_epoch
            ? old
            : next,
        );
        setUnknownPower(false);
        if (next) setNote((n) => (n ? "" : n));
      } catch {
        if (current) setUnknownPower(true);
      } finally {
        polling = false;
        if (current) setChecking(false);
      }
    };
    void poll();
    const timer = window.setInterval(poll, 2600);
    return () => {
      current = false;
      window.clearInterval(timer);
    };
  }, [bot.id]);

  // 弹窗模式挂载 showModal
  useEffect(() => {
    if (!docked && dialog.current && !dialog.current.open) {
      dialog.current.showModal();
    }
  }, [docked]);

  // 监听浏览器全屏状态
  useEffect(() => {
    const onFs = () => {
      const fs = !!document.fullscreenElement;
      setIsFullscreen(fs);
      if (!fs) setLandscape(false);
    };
    document.addEventListener("fullscreenchange", onFs);
    return () => document.removeEventListener("fullscreenchange", onFs);
  }, []);

  // noVNC 只读流
  const streaming = !!device;
  useEffect(() => {
    if (!streaming || !display.current) return;
    const node = document.createElement("div");
    node.style.height = "100%";
    display.current.appendChild(node);
    let closed = false;
    let disconnect = () => {};
    setReady(false);
    setDisconnected(false);
    last.current = undefined;
    void import("@novnc/novnc")
      .then(({ default: RFB }) => {
        if (closed) return;
        const v = new RFB(
          node,
          "wss://" + location.host + "/api" + base + "/" + epoch + "/view",
        );
        v.viewOnly = true;
        v.scaleViewport = true;
        v.addEventListener("connect", () => {
          if (!closed) {
            setDisconnected(false);
            setReady(true);
          }
        });
        v.addEventListener("disconnect", () => {
          disconnect = () => {};
          if (!closed) {
            setReady(false);
            setDisconnected(true);
          }
        });
        disconnect = () => v.disconnect();
      })
      .catch(() => {
        if (!closed) setDisconnected(true);
      });
    return () => {
      closed = true;
      disconnect();
      node.remove();
    };
  }, [streaming, epoch, base, attempt]);

  // 实时 AI 动作光标事件流（SSE）
  useEffect(() => {
    if (!streaming || !device || !epoch || human || login) {
      setAiCursor((prev) => (prev ? { ...prev, visible: false } : undefined));
      return;
    }
    if (typeof EventSource === "undefined") return;
    const es = new EventSource("/api" + base + "/" + epoch + "/actions");
    const onAction = (e: MessageEvent) => {
      try {
        const ev = JSON.parse(e.data) as DesktopActionEvent;
        showPill(actionLabel(ev));
        if (
          typeof ev.x === "number" &&
          typeof ev.y === "number" &&
          (ev.x > 0 ||
            ev.y > 0 ||
            ev.kind === "move" ||
            ev.kind === "click" ||
            ev.kind === "double" ||
            ev.kind === "drag" ||
            ev.kind === "scroll")
        ) {
          if (
            ev.kind === "drag" &&
            typeof ev.to_x === "number" &&
            typeof ev.to_y === "number"
          ) {
            if (ev.phase === "done") {
              setAiCursor({ x: ev.to_x, y: ev.to_y, visible: true });
            } else {
              setAiCursor({ x: ev.x, y: ev.y, visible: true });
              pushRipple(ev.x, ev.y, "ai");
              pushTrail(ev.x, ev.y, ev.to_x, ev.to_y, "ai");
              window.setTimeout(() => {
                setAiCursor({ x: ev.to_x!, y: ev.to_y!, visible: true });
                pushRipple(ev.to_x!, ev.to_y!, "ai");
              }, 120);
            }
          } else {
            setAiCursor({ x: ev.x, y: ev.y, visible: true });
            if (ev.phase !== "done") {
              if (ev.kind === "click") pushRipple(ev.x, ev.y, "ai");
              else if (ev.kind === "double") pushRipple(ev.x, ev.y, "ai", true);
            }
          }
        }
      } catch {
        // ignore malformed event
      }
    };
    es.addEventListener("action", onAction as EventListener);
    return () => {
      es.removeEventListener("action", onAction as EventListener);
      es.close();
    };
  }, [
    streaming,
    device?.id,
    epoch,
    base,
    human,
    login,
    pushRipple,
    pushTrail,
    showPill,
  ]);

  async function command(action: string) {
    if (!device) return;
    setDemo(undefined);
    setNote(t("正在确认控制权…", "正在確認控制權…", "Checking control…"));
    const d = await get<Device>(base + "/desktop", { action, epoch });
    setDevice((old) =>
      old && old.id === d.id && old.control_epoch > d.control_epoch ? old : d,
    );
    setNote("");
  }

  async function send(input: object) {
    if (!device || (!human && !login) || !ready || busy.current) return;
    busy.current = true;
    try {
      const prior = login
        ? { frame: "0".repeat(64), ack: last.current?.ack ?? device.input_seq }
        : last.current && performance.now() - frameAt.current < 500
          ? last.current
          : await get<Frame>(base + "/desktop", { action: "frame", epoch });
      const next = await get<Frame>(base + "/desktop", {
        action: "input",
        epoch,
        frame: prior.frame,
        seq: Math.max(prior.ack, device.input_seq) + 1,
        ...input,
      });
      // 对齐服务端 500 ms 取帧间隔。窗口重绘后用新帧，禁止自动补点。
      frameAt.current = performance.now();
      last.current = next;
      setNote("");
    } catch (e) {
      last.current = undefined;
      if (failure(e).status === 409) await load().catch(fail);
      fail(e);
    } finally {
      busy.current = false;
    }
  }

  async function sendText(text: string) {
    if (!text) return;
    showPill(t("正在输入文字", "正在輸入文字", "Typing"));
    for (const ch of text) {
      const code =
        ch === "\n"
          ? 65293
          : ch === "\t"
            ? 65289
            : ch.charCodeAt(0);
      if (code >= 32 && code <= 65535) {
        await send({ kind: "key", key: code });
      }
    }
  }

  async function sendKey(key: number) {
    showPill(t("正在按键", "正在按鍵", "Pressing key"));
    await send({ kind: "key", key });
  }

  async function sendScroll(direction: "up" | "down") {
    showPill(t("正在滚动页面", "正在捲動頁面", "Scrolling"));
    await send({ kind: direction, x: 960, y: 540 });
  }

  async function record(action: string) {
    const data = await get<Demo>(base + "/demo", {
      action,
      epoch,
      recording: demo?.id ?? "",
      seconds: 30,
      surface: "X11:18",
    });
    setDemo(
      action === "discard"
        ? undefined
        : { ...demo, ...data, id: demo?.id ?? data.id },
    );
  }

  const statusText = !device
    ? ""
    : login ||
        human ||
        device.mode === "stopped" ||
        device.mode === "transferring"
      ? names[device.mode]
      : !ready
        ? t("连接中", "連線中", "Connecting")
        : session?.state === "armed"
          ? t("等待指令", "等待指令", "Ready")
          : device.mode === "sky"
            ? t("实时协作", "即時協作", "Live session")
            : t("运行中", "執行中", "Running");

  const stage = (
    <div
      ref={stageRef}
      className={
        "computer-stage" +
        (isMobile ? " is-mobile" : "") +
        (landscape ? " is-landscape" : "")
      }
      lang={locale}
    >
      <header className="desk-header">
        <span className="desk-title">
          <Monitor size={18} />
          <strong>
            {bot.name} · {t("云电脑", "雲端電腦", "Cloud computer")}
          </strong>
          {device && (
            <small
              role="status"
              className={
                "desk-status" +
                (human || login
                  ? " is-manual"
                  : device.mode === "stopped"
                    ? " is-stopped"
                    : "")
              }
            >
              {statusText}
            </small>
          )}
        </span>
        <div className="desk-controls">
          {device && (
            <button
              type="button"
              className="halt"
              onClick={() => void command("stop").catch(fail)}
            >
              <CircleStop size={15} />
              <span>{t("立即停止", "立即停止", "Stop")}</span>
            </button>
          )}
          {!isMobile && (
            <button
              type="button"
              aria-label={
                isFullscreen
                  ? t("退出全屏", "退出全螢幕", "Exit full screen")
                  : t("全屏", "全螢幕", "Full screen")
              }
              title={
                isFullscreen
                  ? t("退出全屏", "退出全螢幕", "Exit full screen")
                  : t("全屏", "全螢幕", "Full screen")
              }
              onClick={() => {
                if (document.fullscreenElement)
                  void document.exitFullscreen().catch(fail);
                else void stageRef.current?.requestFullscreen().catch(fail);
              }}
            >
              {isFullscreen ? <Minimize2 size={16} /> : <Maximize2 size={16} />}
            </button>
          )}
          <button
            type="button"
            aria-label={t("更多选项", "更多選項", "More options")}
            title={t("更多选项", "更多選項", "More options")}
            aria-expanded={menu}
            onClick={() => setMenu(!menu)}
          >
            <MoreHorizontal size={18} />
          </button>
          <button
            type="button"
            aria-label={
              docked
                ? t("收起分屏", "收合分割畫面", "Collapse panel")
                : t("关闭画面", "關閉畫面", "Close display")
            }
            title={
              docked
                ? t("收起分屏", "收合分割畫面", "Collapse panel")
                : t("关闭画面", "關閉畫面", "Close display")
            }
            onClick={() => {
              if (landscape) void toggleLandscape();
              if (!docked && dialog.current?.open) dialog.current.close();
              else onClose();
            }}
          >
            {docked ? <PanelRightClose size={18} /> : <X size={18} />}
          </button>
        </div>
      </header>
      {device ? (
        <>
          {isMobile && (
            <div
              className="desk-view-tools"
              role="toolbar"
              aria-label={t("观看模式", "觀看模式", "View mode")}
            >
              <button
                type="button"
                aria-pressed={viewMode === "fit"}
                onClick={() => applyViewMode("fit")}
              >
                <Scan size={15} />
                <span>{t("适合屏幕", "符合螢幕", "Fit")}</span>
              </button>
              <button
                type="button"
                aria-pressed={viewMode === "zoom"}
                onClick={() => applyViewMode("zoom")}
              >
                <ZoomIn size={15} />
                <span>
                  {viewMode === "zoom"
                    ? t(
                        `放大 ${Math.round(zoomScale * 100)}%`,
                        `放大 ${Math.round(zoomScale * 100)}%`,
                        `Zoom ${Math.round(zoomScale * 100)}%`,
                      )
                    : t("局部放大", "局部放大", "Zoom")}
                </span>
              </button>
              <button
                type="button"
                aria-pressed={landscape}
                onClick={() => void toggleLandscape()}
              >
                <Smartphone size={15} />
                <span>
                  {landscape
                    ? t("退出横屏", "退出橫螢幕", "Exit landscape")
                    : t("横屏全屏", "橫螢幕全螢幕", "Landscape")}
                </span>
              </button>
            </div>
          )}
          <div
            ref={screenRef}
            className={
              "desk-screen" + (viewMode === "zoom" ? " is-zoomed" : "")
            }
            tabIndex={device.mode === "sky" ? 0 : undefined}
            onPointerDown={() => {
              if (device.mode === "sky") void command("take").catch(fail);
            }}
            onKeyDown={(e) => {
              if (device.mode === "sky" && !e.repeat && e.key !== "Tab") {
                e.preventDefault();
                void command("take").catch(fail);
              }
            }}
          >
            <div
              className="desk-screen-viewport"
              style={{
                transform: `translate3d(${pan.x}px, ${pan.y}px, 0) scale(${zoomScale})`,
              }}
            >
              <div ref={display} className="desk-novnc" hidden={!ready && disconnected} />
              {!ready && (
                <span className="desk-wait" role="status">
                  <Monitor size={30} />
                  {disconnected
                    ? t(
                        "画面中断，请重新连接",
                        "畫面中斷，請重新連線",
                        "Display disconnected. Reconnect to continue.",
                      )
                    : t(
                        "正在等待云桌面画面…",
                        "正在等待雲端桌面畫面…",
                        "Waiting for the desktop…",
                      )}
                </span>
              )}
              <ComputerActionOverlay
                botName={bot.name}
                cursor={aiCursor}
                ripples={ripples}
                trails={trails}
                pill={pill}
              />
              {(human || login) && ready && (
                <button
                  type="button"
                  className="desk-input"
                  aria-label={t("云电脑输入", "雲端電腦輸入", "Desktop input")}
                  onPointerDown={(e) => {
                    if (e.pointerType === "mouse" && e.button !== 0) return;
                    e.currentTarget.setPointerCapture(e.pointerId);
                    pointers.current.set(e.pointerId, {
                      x: e.clientX,
                      y: e.clientY,
                    });
                    if (pointers.current.size === 2) {
                      clearLongPress();
                      drag.current = undefined;
                      const pts = Array.from(pointers.current.values());
                      pinchStart.current = {
                        dist: Math.hypot(
                          pts[1].x - pts[0].x,
                          pts[1].y - pts[0].y,
                        ),
                        scale: zoomScale,
                        midX: (pts[0].x + pts[1].x) / 2,
                        midY: (pts[0].y + pts[1].y) / 2,
                        panX: pan.x,
                        panY: pan.y,
                      };
                      return;
                    }
                    if (!e.isPrimary) return;
                    const pt = point(e);
                    if (!pt) return;
                    drag.current = {
                      x: pt.x,
                      y: pt.y,
                      clientX: e.clientX,
                      clientY: e.clientY,
                      pointerType: e.pointerType,
                      panStart: { ...pan },
                      moved: false,
                      panning: false,
                      longPressed: false,
                    };
                    if (e.pointerType === "touch") {
                      clearLongPress();
                      longPressTimer.current = window.setTimeout(() => {
                        const cur = drag.current;
                        if (cur && !cur.moved && !cur.panning) {
                          cur.longPressed = true;
                          pushRipple(cur.x, cur.y, "human", true);
                          showPill(t("正在双击", "正在雙擊", "Double-clicking"));
                          void send({ kind: "double", x: cur.x, y: cur.y });
                        }
                      }, 480);
                    }
                  }}
                  onPointerMove={(e) => {
                    if (pointers.current.has(e.pointerId)) {
                      pointers.current.set(e.pointerId, {
                        x: e.clientX,
                        y: e.clientY,
                      });
                    }
                    if (pointers.current.size === 2 && pinchStart.current) {
                      const pts = Array.from(pointers.current.values());
                      const dist = Math.hypot(
                        pts[1].x - pts[0].x,
                        pts[1].y - pts[0].y,
                      );
                      const ratio =
                        pinchStart.current.dist > 10
                          ? dist / pinchStart.current.dist
                          : 1;
                      const nextScale = Math.max(
                        1,
                        Math.min(3, pinchStart.current.scale * ratio),
                      );
                      const midX = (pts[0].x + pts[1].x) / 2;
                      const midY = (pts[0].y + pts[1].y) / 2;
                      setZoomScale(nextScale);
                      setViewMode(nextScale > 1.05 ? "zoom" : "fit");
                      setPan(
                        clampPan(
                          pinchStart.current.panX +
                            (midX - pinchStart.current.midX),
                          pinchStart.current.panY +
                            (midY - pinchStart.current.midY),
                          nextScale,
                        ),
                      );
                      return;
                    }
                    const cur = drag.current;
                    if (!cur || !e.isPrimary) return;
                    const dx = e.clientX - cur.clientX;
                    const dy = e.clientY - cur.clientY;
                    if (Math.hypot(dx, dy) > 10) {
                      cur.moved = true;
                      clearLongPress();
                      if (cur.pointerType === "touch" && zoomScale > 1.05) {
                        cur.panning = true;
                        setPan(
                          clampPan(
                            cur.panStart.x + dx,
                            cur.panStart.y + dy,
                            zoomScale,
                          ),
                        );
                      }
                    }
                  }}
                  onPointerCancel={(e) => {
                    pointers.current.delete(e.pointerId);
                    if (pointers.current.size < 2) pinchStart.current = undefined;
                    clearLongPress();
                    drag.current = undefined;
                  }}
                  onPointerUp={(e) => {
                    pointers.current.delete(e.pointerId);
                    if (pointers.current.size < 2 && pinchStart.current) {
                      pinchStart.current = undefined;
                      clearLongPress();
                      drag.current = undefined;
                      return;
                    }
                    if (!e.isPrimary) return;
                    clearLongPress();
                    const from = drag.current;
                    drag.current = undefined;
                    if (!from || from.panning || from.longPressed) return;
                    const to = point(e);
                    if (!to) return;
                    const dist = Math.hypot(to.x - from.x, to.y - from.y);
                    const isDrag =
                      from.pointerType === "touch" ? dist > 18 : dist > 6;
                    if (isDrag) {
                      pushRipple(from.x, from.y, "human");
                      pushTrail(from.x, from.y, to.x, to.y, "human");
                      pushRipple(to.x, to.y, "human");
                      void send({
                        kind: "drag",
                        x: from.x,
                        y: from.y,
                        to_x: to.x,
                        to_y: to.y,
                      });
                      return;
                    }
                    const now = performance.now();
                    const prevTap = lastTap.current;
                    if (
                      from.pointerType === "touch" &&
                      prevTap &&
                      now - prevTap.at < 320 &&
                      Math.hypot(from.x - prevTap.x, from.y - prevTap.y) < 42
                    ) {
                      lastTap.current = undefined;
                      pushRipple(from.x, from.y, "human", true);
                      void send({ kind: "double", x: from.x, y: from.y });
                      return;
                    }
                    if (from.pointerType === "touch") {
                      lastTap.current = { at: now, x: from.x, y: from.y };
                    }
                    pushRipple(from.x, from.y, "human");
                    void send({ kind: "click", x: from.x, y: from.y });
                  }}
                  onWheel={(e) => {
                    const at = point(e);
                    if (at && e.deltaY)
                      void send({
                        kind: e.deltaY < 0 ? "up" : "down",
                        ...at,
                      });
                  }}
                  onKeyDown={(e) => {
                    const special: Record<string, number> = {
                      Enter: 65293,
                      Backspace: 65288,
                      Tab: 65289,
                      Escape: 65307,
                      ArrowLeft: 65361,
                      ArrowUp: 65362,
                      ArrowRight: 65363,
                      ArrowDown: 65364,
                    };
                    const key =
                      e.key.length === 1
                        ? e.key.charCodeAt(0)
                        : /^F([1-9]|1[0-2])$/.test(e.key)
                          ? 65469 + Number(e.key.slice(1))
                          : special[e.key];
                    if (key && !e.ctrlKey && !e.metaKey && !e.altKey) {
                      e.preventDefault();
                      void send({ kind: "key", key });
                    }
                  }}
                />
              )}
            </div>
          </div>
          {disconnected && (
            <button
              type="button"
              className="desk-reconnect"
              onClick={() => {
                setDisconnected(false);
                void load()
                  .then(() => setAttempt((n) => n + 1))
                  .catch((e) => {
                    setDisconnected(true);
                    fail(e);
                  });
              }}
            >
              <RefreshCw size={15} />
              {t("重新连接画面", "重新連線", "Reconnect display")}
            </button>
          )}
          {isMobile && (human || login) && (
            <MobileKeyboardBar
              disabled={!ready}
              onSendText={sendText}
              onSendKey={sendKey}
              onScroll={sendScroll}
            />
          )}
          <div className="desk-footer">
            <div className="desk-switch">
              <button
                type="button"
                aria-pressed={!human && !login}
                disabled={!human && !login}
                onClick={() => void command("return").catch(fail)}
              >
                <MonitorPlay size={15} />
                {t("仅观看", "僅觀看", "Watch")}
              </button>
              <button
                type="button"
                aria-pressed={human || login}
                disabled={human || login || device.mode === "transferring"}
                onClick={() => void command("take").catch(fail)}
              >
                {t("接管操作", "接管操作", "Take control")}
              </button>
            </div>
          </div>
          <ComputerMenu
            open={menu}
            docked={docked}
            device={device}
            human={human}
            login={login}
            demo={demo}
            ready={ready}
            snapshot={snapshot}
            session={session}
            onClose={() => setMenu(false)}
            onCommand={command}
            onAssign={() => {
              dialog.current?.close();
              assign();
            }}
            onRecord={record}
            onRefresh={load}
            onFail={fail}
            onSetSession={(s) => setActive({ device: device.id, session: s })}
          />
        </>
      ) : (
        <div className="desk-empty">
          <Monitor size={32} />
          <p>
            {checking
              ? t("正在检查开机状态…", "正在檢查開機狀態…", "Checking power…")
              : t(
                  "启动专属云电脑后，可在这里实时观看搭档操作，并随时接管。",
                  "啟動專屬雲端電腦後，可即時觀看搭檔操作並隨時接管。",
                  "Start your companion's cloud desktop to watch live and take over anytime.",
                )}
          </p>
          <button
            type="button"
            className="desk-primary"
            disabled={checking || starting}
            onClick={() => {
              if (unknownPower) return checkPower();
              setStarting(true);
              void start()
                .catch(fail)
                .finally(() => setStarting(false));
            }}
          >
            {checking
              ? t("正在检查开机状态…", "正在檢查開機狀態…", "Checking power…")
              : starting
                ? t("正在开机…", "正在開機…", "Starting…")
                : unknownPower
                  ? t("重新检查状态", "重新檢查狀態", "Check again")
                  : t(
                      "启动个人云桌面",
                      "啟動個人雲端桌面",
                      "Start cloud desktop",
                    )}
          </button>
        </div>
      )}
      {note && (
        <div className="desk-note" role="status">
          {note}
        </div>
      )}
    </div>
  );

  if (docked) {
    return (
      <div
        className="computer computer-docked"
        aria-label={t("云电脑", "雲端電腦", "Cloud computer")}
      >
        {stage}
      </div>
    );
  }

  return (
    <dialog
      ref={dialog}
      lang={locale}
      className={
        "computer computer-modal" +
        (isMobile ? " is-mobile-sheet" : "") +
        (landscape ? " is-landscape" : "")
      }
      onClose={onClose}
      aria-label={t("云电脑", "雲端電腦", "Cloud computer")}
    >
      {stage}
    </dialog>
  );
}
