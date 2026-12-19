import { useEffect, useRef, useState } from "react";
import { client, json } from "../client";
import type { Snapshot } from "../types";
import { get, t, type Device, type SkyQuota, type SkySession } from "./types";

export function Skydive({
  device,
  snapshot,
  ready,
  session,
  setSession,
  refresh,
  take,
  fail,
}: {
  device: Device;
  snapshot?: Snapshot;
  ready: boolean;
  session?: SkySession;
  setSession: (session: SkySession) => void;
  refresh: () => Promise<void>;
  take: () => Promise<void>;
  fail: (err: unknown) => void;
}) {
  const [quota, setQuota] = useState<SkyQuota>();
  const choices =
    snapshot?.messages
      .filter(
        (m) =>
          m.state === "published" &&
          m.sender_kind === "user" &&
          snapshot.tasks?.[m.id],
      )
      .reverse() ?? [];
  const source = choices[0];
  const task = source && snapshot?.tasks?.[source.id];
  const [blocked, setBlocked] = useState("");
  const [pending, setPending] = useState<"start" | "resume">();
  const [operation, setOperation] = useState("");
  const busy = !!operation;
  const sending = operation === "observe";
  const scope = useRef<HTMLDivElement>(null);
  useEffect(() => {
    setPending(undefined);
    setBlocked("");
  }, [device.id, device.control_epoch, task, ready, session?.revision]);
  useEffect(() => {
    if (pending) scope.current?.scrollIntoView({ block: "nearest" });
  }, [pending]);
  const [observation, setObservation] = useState("");
  const [instruction, setInstruction] = useState("");
  const [speed, setSpeed] = useState("balanced");
  const route = "/skydive/sessions";
  useEffect(() => {
    void get<{ skydive: SkyQuota }>("/billing/entitlements")
      .then((v) => setQuota(v.skydive))
      .catch(() => setQuota(undefined));
  }, [device.control_epoch]);
  async function action(op: string) {
    const path = route + "/" + session?.id;
    if (op === "start" || op === "resume") {
      if (pending !== op || !ready || !quota?.entitled) return;
    }
    setPending(undefined);
    setBlocked("");
    setOperation(op);
    try {
      if (op === "arm") {
        if (!ready || !quota?.entitled || !quota.keyframe || busy) return;
        setObservation("");
        setSession(
          await get<SkySession>(route, {
            device_id: device.id,
            control_epoch: device.control_epoch,
            scope: "control",
            audio: false,
            surface: "X11:18",
            speed,
            consent: true,
          }),
        );
      } else if (op === "start") {
        if (!task || !source || !ready) return;
        const current = await client.progress(
          task,
          new AbortController().signal,
        );
        if (
          current.task_id !== task ||
          current.source_id !== source.id ||
          current.paused ||
          !["running", "waiting"].includes(current.task_state) ||
          current.approval_id
        ) {
          setBlocked(
            t(
              "该任务暂不能协作。请检查任务进度和审批。",
              "該任務暫時無法協作。請檢查進度和審批。",
              "Check task status and approvals before starting.",
            ),
          );
          return;
        }
        setBlocked("");
        const started = await get<SkySession>(route, {
          task_id: task,
          task_revision: current.task_revision,
          device_id: device.id,
          control_epoch: device.control_epoch,
          scope: "view",
          audio: false,
          surface: "X11:18",
          consent: true,
        });
        setSession(started);
      } else if (op === "observe") {
        setObservation("");
        const res = await get<{ text: string }>(path + "/actions", {
          action: op,
          revision: session?.revision,
          kind: "keyframe",
          consent: true,
          instruction: instruction.trim(),
        });
        const current = await get<SkySession>(path);
        if (current.state === "active") setObservation(res.text);
        setSession(current);
      } else {
        setObservation("");
        setSession(
          await get<SkySession>(path + "/actions", {
            action: op,
            revision: session?.revision,
            consent: op === "resume" || op === "manual",
          }),
        );
        if (op === "manual") await take();
      }
    } catch (err) {
      await refresh().catch(fail);
      fail(err);
      setBlocked(
        op === "observe"
          ? t(
              "未能确认分析结果。请先核对用量，不要重复发送。",
              "無法確認分析結果。請先核對用量，避免重複傳送。",
              "Analysis unconfirmed. Check usage before sending again.",
            )
          : t(
              "操作未完成，请检查任务、授权和剩余额度。",
              "操作未完成，請檢查任務、授權與剩餘額度。",
              "Check the task, access and remaining quota.",
            ),
      );
      return;
    } finally {
      setOperation((current) => (current === op ? "" : current));
    }
    await refresh().catch(fail);
  }
  useEffect(() => {
    if (!session || session.state === "stopped") return;
    const ac = new AbortController();
    let timer: number | undefined;
    const poll = async () => {
      try {
        const v = await json<SkySession>(route + "/" + session.id, ac.signal);
        if (ac.signal.aborted) return;
        setSession(
          v.speed && v.state === "paused" ? { ...v, state: "stopped" } : v,
        );
        if (v.state === "stopped" || v.state === "paused") {
          setObservation("");
          await refresh();
        }
      } catch (e) {
        if (!ac.signal.aborted) fail(e);
      }
      if (!ac.signal.aborted && session.speed)
        timer = window.setTimeout(poll, 1000);
    };
    void poll();
    return () => {
      ac.abort();
      window.clearTimeout(timer);
    };
  }, [device.control_epoch, session?.id, session?.state]);
  const armed = session?.state === "armed";
  const available = quota?.entitled && quota.keyframe;
  return (
    <section className="desk-sky">
      <strong>{t("实验性加速与画面分析", "實驗性加速與畫面分析", "Experimental acceleration & analysis")}</strong>
      {session?.review === "pending" && (
        <div className="sky-speed">
          <strong>{t("单步审核", "單步審核", "Review one step")}</strong>
          <small>
            {t(
              "已暂停自动批量操作。请核对当前画面后决定是否接管。",
              "已暫停自動批次操作。請核對目前畫面後決定是否接管。",
              "Automatic batch paused. Check the screen before continuing.",
            )}
          </small>
          <div className="desk-bar">
            <button type="button" disabled={busy} onClick={() => void action("declined")}>
              {t("拒绝", "拒絕", "Decline")}
            </button>
            <button
              type="button"
              disabled={busy || !ready || device.mode !== "watch"}
              onClick={() => void action("manual")}
            >
              {t("批准本人接管", "批准本人接管", "Approve manual control")}
            </button>
          </div>
        </div>
      )}
      {available &&
        session?.review !== "pending" &&
        (!session || session.state === "stopped") &&
        ["watch", "stopped"].includes(device.mode) && (
          <div className="sky-speed">
            <label>
              {t("执行节奏", "執行節奏", "Execution pace")}
              <select
                aria-label={t("操作速度", "操作速度", "Pace")}
                value={speed}
                onChange={(e) => setSpeed(e.target.value)}
              >
                <option value="demo">{t("演示", "示範", "Demo")} · 400 ms</option>
                <option value="balanced">{t("均衡", "均衡", "Balanced")} · 160 ms</option>
                {quota.fast && (
                  <option value="fast">{t("快速", "快速", "Fast")} · 60 ms</option>
                )}
              </select>
            </label>
            <small>
              {t(
                "仅下一条私聊（2 分钟内有效），允许分析当前云桌面画面并操作低风险控件。",
                "僅下一則私訊（2 分鐘內有效），允許分析雲端桌面並操作低風險控制項。",
                "Applies to your next private message within 2 min for low-risk controls.",
              )}
            </small>
            <button
              type="button"
              className="sky-primary"
              disabled={busy || !ready}
              onClick={() => void action("arm")}
            >
              {t("开启单次加速", "開啟單次加速", "Enable once")}
            </button>
          </div>
        )}
      {session?.speed && (
        <p role="status">
          {armed
            ? t("已就绪，请回私聊派任务", "已就緒，請回私訊指派任務", "Ready for next message")
            : session.state === "active"
              ? t("加速运行中", "加速執行中", "Accelerated")
              : t("加速已结束", "加速已結束", "Acceleration ended")}{" "}
          · {session.used} tokens
          {!!session.unknown && t(" · 用量待核", " · 用量待核", " · Pending")}
        </p>
      )}
      {session?.state === "active" && session.scope !== "control" && (
        <div className="desk-bar">
          <input
            aria-label={t("观察指令", "觀察指令", "Instruction")}
            value={instruction}
            onChange={(e) => setInstruction(e.target.value)}
            placeholder={t("输入想观察的问题…", "輸入想觀察的問題…", "Ask about this screen…")}
          />
          <button
            type="button"
            className="sky-primary"
            disabled={busy || !ready}
            onClick={() => void action("observe")}
          >
            {sending
              ? t("分析中…", "分析中…", "Analyzing…")
              : t("分析当前画面", "分析目前畫面", "Analyze screen")}
          </button>
          <button type="button" disabled={busy} onClick={() => void action("pause")}>
            {t("暂停", "暫停", "Pause")}
          </button>
          <button type="button" className="halt" disabled={busy} onClick={() => void action("stop")}>
            {t("结束", "結束", "Stop")}
          </button>
        </div>
      )}
      {session?.state === "paused" && !session.speed && (
        <div className="desk-bar">
          <button
            type="button"
            disabled={busy || !ready}
            onClick={() => setPending("resume")}
          >
            {t("继续分析", "繼續分析", "Resume")}
          </button>
          <button type="button" className="halt" disabled={busy} onClick={() => void action("stop")}>
            {t("结束", "結束", "Stop")}
          </button>
        </div>
      )}
      {!session?.speed && (!session || session.state === "stopped") && quota?.entitled && task && (
        <div className="desk-bar">
          <button
            type="button"
            disabled={busy || !ready}
            onClick={() => setPending("start")}
          >
            {t("开启画面分析", "開啟畫面分析", "Start screen analysis")}
          </button>
        </div>
      )}
      {pending && (
        <div ref={scope} className="sky-consent">
          <p>
            {t(
              "授权对当前云桌面画面进行单次分析（不开麦克风、不代操作），按次使用独立额度。",
              "授權對目前雲端桌面進行單次分析（不錄音、不代操作），按次使用獨立額度。",
              "Allow screen analysis for this desktop (no audio or input; separate quota applies).",
            )}
          </p>
          <div className="desk-bar">
            <button type="button" onClick={() => setPending(undefined)}>
              {t("取消", "取消", "Cancel")}
            </button>
            <button
              type="button"
              className="sky-primary"
              disabled={busy}
              onClick={() => void action(pending)}
            >
              {t("确认授权", "確認授權", "Confirm")}
            </button>
          </div>
        </div>
      )}
      {observation && <p className="sky-step">{observation}</p>}
      {blocked && <p role="alert">{blocked}</p>}
      {!quota?.entitled && (
        <p className="desk-menu-note">
          {t("当前账号未开通实验性加速额度。", "目前帳號未開通實驗性加速額度。", "Experimental acceleration is not enabled on this account.")}
        </p>
      )}
    </section>
  );
}
