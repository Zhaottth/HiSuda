import { SlidersHorizontal, X } from "lucide-react";
import type { Snapshot } from "../types";
import { Skydive } from "./SkydiveSection";
import { t, type Demo, type Device, type SkySession } from "./types";

export function ComputerMenu({
  open,
  docked,
  device,
  human,
  login,
  demo,
  ready,
  snapshot,
  session,
  onClose,
  onCommand,
  onAssign,
  onRecord,
  onRefresh,
  onFail,
  onSetSession,
}: {
  open: boolean;
  docked: boolean;
  device: Device;
  human: boolean;
  login: boolean;
  demo?: Demo;
  ready: boolean;
  snapshot?: Snapshot;
  session?: SkySession;
  onClose: () => void;
  onCommand: (action: string) => Promise<void>;
  onAssign: () => void;
  onRecord: (action: string) => Promise<void>;
  onRefresh: () => Promise<void>;
  onFail: (e: unknown) => void;
  onSetSession: (session: SkySession) => void;
}) {
  if (!open) return null;
  return (
    <>
      <div
        className="desk-sheet-backdrop"
        aria-hidden="true"
        onClick={onClose}
      />
      <aside
        className="desk-menu"
        role="dialog"
        aria-label={t("云电脑更多选项", "雲端電腦更多選項", "Desktop options")}
      >
        <div className="desk-sheet-handle" aria-hidden="true">
          <span />
        </div>
        <div className="desk-sheet-head">
          <strong>{t("更多选项", "更多選項", "More options")}</strong>
          <button
            type="button"
            className="desk-sheet-close"
            aria-label={t("关闭菜单", "關閉選單", "Close menu")}
            onClick={onClose}
          >
            <X size={18} />
          </button>
        </div>
        <div className="desk-bar">
          {!human && !login && (
            <button
              type="button"
              onClick={() => {
                onClose();
                void onCommand("login").catch(onFail);
              }}
            >
              {t("进入登录保护", "進入登入保護", "Protect login")}
            </button>
          )}
          {!docked && (
            <button
              type="button"
              disabled={human || login || device.mode === "sky"}
              onClick={() => {
                onClose();
                onAssign();
              }}
            >
              {t("回到私聊派任务", "回到私聊指派任務", "Assign in chat")}
            </button>
          )}
          {human && !demo && (
            <button
              type="button"
              onClick={() => {
                if (
                  confirm(
                    t(
                      "录制当前云桌面全屏，最多 30 秒。预览后可丢弃或保存到个人资料。请勿录入敏感信息。",
                      "錄製此桌面全螢幕，最多 30 秒。預覽後可捨棄或儲存。請勿輸入敏感資料。",
                      "Record this entire desktop for up to 30 seconds? You can discard or save the preview. Keep sensitive data out.",
                    ),
                  )
                )
                  void onRecord("record").catch(onFail);
              }}
            >
              {t("录制示范", "錄製示範", "Record demonstration")}
            </button>
          )}
          {human && demo && !demo.VersionID && (
            <>
              <button
                type="button"
                onClick={() =>
                  void onRecord(demo.video ? "save" : "preview").catch(onFail)
                }
              >
                {demo.video
                  ? t("保存到资料", "儲存至資料庫", "Save")
                  : t(
                      "录制中 · 停止并预览",
                      "錄製中 · 停止並預覽",
                      "Recording · Stop and preview",
                    )}
              </button>
              <button
                type="button"
                onClick={() => void onRecord("discard").catch(onFail)}
              >
                {t("丢弃", "捨棄", "Discard")}
              </button>
            </>
          )}
          {human && demo?.VersionID && !demo.body && (
            <button
              type="button"
              onClick={() => void onRecord("learn").catch(onFail)}
            >
              {t(
                "授权分析并生成草稿",
                "授權分析並產生草稿",
                "Analyze and create draft",
              )}
            </button>
          )}
        </div>
        {login && (
          <p className="desk-menu-note">
            {t(
              "已暂停截图与录制，保护当前登录输入。",
              "已暫停截圖與錄製，保護目前登入輸入。",
              "Capture and recording are paused to protect login input.",
            )}
          </p>
        )}
        {demo?.video && !demo.VersionID && (
          <video controls src={"data:video/mp4;base64," + demo.video} />
        )}
        {demo?.body && (
          <p className="desk-menu-note">
            {t("待审阅 · ", "待審閱 · ", "Review · ")}
            {demo.body}
          </p>
        )}
        <details className="desk-advanced">
          <summary>
            <SlidersHorizontal size={14} />
            {t("高级设置", "進階設定", "Advanced settings")}
          </summary>
          <Skydive
            device={device}
            refresh={onRefresh}
            take={() => onCommand("take")}
            fail={onFail}
            snapshot={snapshot}
            ready={ready}
            session={session}
            setSession={onSetSession}
          />
        </details>
      </aside>
    </>
  );
}
