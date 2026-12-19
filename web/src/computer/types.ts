import { json } from "../client";

export type DesktopActionEvent = {
  kind: "move" | "click" | "double" | "drag" | "scroll" | "type" | "key" | string;
  phase?: "start" | "done" | string;
  x?: number;
  y?: number;
  to_x?: number;
  to_y?: number;
  label?: string;
  ts?: number;
  bot_name?: string;
  epoch?: number;
};

export type RippleItem = {
  id: number;
  x: number;
  y: number;
  double?: boolean;
  source: "ai" | "human";
};

export type TrailItem = {
  id: number;
  x: number;
  y: number;
  toX: number;
  toY: number;
  source: "ai" | "human";
};

export type Device = {
  id: string;
  bot_id: string;
  box_id: string;
  generation: number;
  mode: string;
  control_epoch: number;
  input_seq: number;
  state: string;
};

export type Frame = { frame: string; ack: number };

export type Demo = {
  id: string;
  video?: string;
  VersionID?: string;
  body?: string;
  pin?: string;
};

export type SkySession = {
  speed?: string;
  review?: "pending" | "manual" | "declined";
  scope: "view" | "control";
  id: string;
  revision: number;
  state: string;
  used: number;
  reserved: number;
  unknown: number;
  cost_micro: number;
};

export type SkyQuota = {
  keyframe?: boolean;
  fast?: boolean;
  entitled: boolean;
  remaining: number;
  session_tokens: number;
  session_seconds: number;
};

export type ViewMode = "fit" | "zoom";

// 使用客户端首选语言。只传有限枚举，不传完整语言列表。
const language = typeof navigator !== "undefined" ? navigator.language : "zh-CN";
export const locale = /^zh\b/i.test(language)
  ? /-(Hant|HK|TW|MO)\b/i.test(language)
    ? "zh-TW"
    : "zh-CN"
  : "en";

export const t = (cn: string, tw: string, en: string) =>
  locale === "zh-CN" ? cn : locale === "zh-TW" ? tw : en;

export const names: Record<string, string> = {
  watch: t("仅观看", "僅觀看", "View only"),
  human: t("你正在操作", "你正在操作", "You have control"),
  login: t("登录保护", "登入保護", "Login protection"),
  stopped: t("控制已停止", "已停止控制", "Control stopped"),
  transferring: t("正在确认停止", "正在確認停止", "Stopping"),
  sky: t("实时协作", "即時協作", "Live session"),
};

export const get = <T,>(path: string, body?: object) =>
  json<T>(path, new AbortController().signal, body);

export function actionLabel(ev: DesktopActionEvent): string {
  if (ev.label) return ev.label;
  switch (ev.kind) {
    case "click":
      return t("正在点击", "正在點擊", "Clicking");
    case "double":
      return t("正在双击", "正在雙擊", "Double-clicking");
    case "drag":
      return t("正在拖动", "正在拖動", "Dragging");
    case "move":
      return t("正在移动指针", "正在移動游標", "Moving pointer");
    case "scroll":
      return t("正在滚动页面", "正在捲動頁面", "Scrolling");
    case "type":
      return t("正在输入文字", "正在輸入文字", "Typing");
    case "key":
      return t("正在按键", "正在按鍵", "Pressing key");
    default:
      return t("正在操作云电脑", "正在操作雲端電腦", "Working on desktop");
  }
}
