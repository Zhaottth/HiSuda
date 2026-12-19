import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  CheckCircle2,
  ChevronRight,
  Circle,
  CircleAlert,
  CircleMinus,
  CircleX,
  Pause,
  Play,
  Square,
} from "lucide-react";
import { client, failure, RequestError } from "../client";
import { finished, refreshInbox, subscribeTask } from "../events";
import type { Approval, TaskProgress, TaskStep } from "../types";
import "./TaskBox.css";

const desktopStep: Record<string, string> = {
  view: "查看桌面",
  click: "点击页面元素",
  double: "双击页面元素",
  move: "移动鼠标",
  drag: "拖动元素",
  up: "向上滚动",
  down: "向下滚动",
  key: "按下快捷键",
  type: "输入内容",
  wait: "等待画面响应",
  batch: "执行桌面操作",
  screenshot: "刷新画面",
  stale: "画面已更新，重新确认",
};

function waitingReasonText(task: TaskProgress): string {
  if (task.paused) return "已暂停";
  if (task.waiting_reason === "approval") return "等待批准";
  if (task.waiting_reason === "repeated_tool_error") return "操作连续失败";
  if (task.waiting_reason === "step_limit") return "已达步数上限";
  if (task.waiting_reason === "cost_limit") return "已达额度上限";
  if (task.waiting_reason === "external_result") return "等待外部响应";
  if (task.waiting_reason === "verification_required") return "结果确认中";
  if (task.task_state === "cancelled") return "已停止";
  if (task.task_state === "failed") return "执行失败";
  if (task.task_state === "timed_out") return "已超时";
  if (task.waiting_reason) return "等待处理";
  return "";
}

function formatElapsed(seconds: number, allowSubSecond = false): string {
  const s = Math.max(0, Math.floor(seconds));
  if (s === 0 && allowSubSecond) return "<1s";
  if (s < 60) return `${Math.max(1, s)}s`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60);
  const rem = m % 60;
  return rem ? `${h}h ${rem}m` : `${h}h`;
}

function parseTimeMs(value?: string): number | null {
  if (!value) return null;
  const ms = Date.parse(value);
  return Number.isFinite(ms) ? ms : null;
}

function computeElapsedSeconds(task: TaskProgress, nowMs: number, firstSeenMs: number): number {
  const candidates = [
    parseTimeMs(task.plan_updated_at),
    ...task.steps.map((s) => parseTimeMs(s.updated_at)),
    parseTimeMs(task.task_updated_at),
  ].filter((t): t is number => t !== null);

  const startMs = candidates.length ? Math.min(...candidates) : firstSeenMs;
  if (finished(task)) {
    const endMs = parseTimeMs(task.task_updated_at) ?? nowMs;
    return Math.max(0, Math.round((endMs - startMs) / 1000));
  }
  const effectiveStart = Math.min(startMs, firstSeenMs);
  return Math.max(1, Math.round((nowMs - effectiveStart) / 1000));
}

function ProgressRing({ completed, total }: { completed: number; total: number }) {
  const ratio = total > 0 ? Math.min(1, Math.max(0, completed / total)) : 0;
  const r = 5.5;
  const c = 2 * Math.PI * r;
  const offset = c * (1 - ratio);
  return (
    <svg className="task-ring" width="14" height="14" viewBox="0 0 14 14" aria-hidden="true">
      <circle className="task-ring-track" cx="7" cy="7" r={r} fill="none" strokeWidth="1.6" />
      <circle
        className="task-ring-fill"
        cx="7"
        cy="7"
        r={r}
        fill="none"
        strokeWidth="1.6"
        strokeDasharray={c}
        strokeDashoffset={offset}
        transform="rotate(-90 7 7)"
      />
    </svg>
  );
}

function StepIcon({ status }: { status: TaskStep["status"] }) {
  switch (status) {
    case "completed":
      return <CheckCircle2 className="task-icon task-icon-done" size={16} aria-hidden="true" />;
    case "in_progress":
      return (
        <span className="task-icon task-icon-active" aria-hidden="true">
          <span className="task-pulse-dot" />
        </span>
      );
    case "blocked":
      return <CircleAlert className="task-icon task-icon-blocked" size={16} aria-hidden="true" />;
    case "failed":
      return <CircleX className="task-icon task-icon-failed" size={16} aria-hidden="true" />;
    case "skipped":
    case "cancelled":
      return <CircleMinus className="task-icon task-icon-muted" size={16} aria-hidden="true" />;
    default:
      return <Circle className="task-icon task-icon-pending" size={16} aria-hidden="true" />;
  }
}

function partToStepStatus(state: string): TaskStep["status"] {
  if (state === "succeeded") return "completed";
  if (state === "running") return "in_progress";
  if (state === "failed" || state === "timed_out") return "failed";
  if (state === "cancelled") return "cancelled";
  if (state === "waiting") return "blocked";
  return "pending";
}

function formatLiveActivity(text: string): string {
  const trimmed = text.trim();
  if (!trimmed) return "正在处理";
  if (trimmed.startsWith("正在")) return trimmed;
  return `正在${trimmed}`;
}

export interface TaskBoxViewProps {
  task: TaskProgress;
  approval?: Approval;
  busy?: boolean;
  notice?: string;
  error?: string;
  nowMs?: number;
  initialExpanded?: boolean;
  onPause?: () => void;
  onResume?: () => void;
  onCancel?: () => void;
  onOpenApproval?: () => void;
  onDecideApproval?: (answer: "approve" | "deny") => void;
  onDismissApproval?: () => void;
}

export function TaskBoxView({
  task,
  approval,
  busy = false,
  notice = "",
  error = "",
  nowMs: controlledNowMs,
  initialExpanded,
  onPause,
  onResume,
  onCancel,
  onOpenApproval,
  onDecideApproval,
  onDismissApproval,
}: TaskBoxViewProps) {
  const closed = finished(task);
  const parts = task.part_states;
  const parallel = Boolean(parts && parts.length > 1);
  const isComputer = Array.isArray(task.computer_steps);
  const trace = task.computer_steps
    ?.map((kind, i) => (kind === "view" && i > 0 ? "核对画面" : desktopStep[kind]))
    .filter((v): v is string => Boolean(v));

  const isMultiStep = task.steps.length >= 2 || task.total_steps >= 2;
  const pendingApproval = Boolean(approval && task.approval_id === approval.id && !task.paused && !closed);
  const needsApproval = Boolean(task.approval_id && !task.paused && !closed);
  const needsAttention = Boolean(
    needsApproval ||
      pendingApproval ||
      task.paused ||
      task.computer_review === "pending" ||
      task.computer_fenced ||
      task.waiting_reason === "approval"
  );
  const shouldShowCardByDefault = isMultiStep || parallel || needsAttention;

  const [expanded, setExpanded] = useState<boolean>(
    initialExpanded !== undefined ? initialExpanded : shouldShowCardByDefault
  );
  const [confirmOp, setConfirmOp] = useState<"pause" | "cancel">();
  const [tickNow, setTickNow] = useState<number>(() => controlledNowMs ?? Date.now());
  const firstSeenRef = useRef<number>(controlledNowMs ?? Date.now());
  const prevDefaultCardRef = useRef<boolean>(shouldShowCardByDefault);
  const listRef = useRef<HTMLOListElement>(null);

  // 当任务从单步升级为多步/并行/需审批时，自动展开卡片；单步完成后保持收敛
  useEffect(() => {
    if (!prevDefaultCardRef.current && shouldShowCardByDefault) {
      setExpanded(true);
    }
    prevDefaultCardRef.current = shouldShowCardByDefault;
  }, [shouldShowCardByDefault]);

  // 运行中每秒更新耗时
  useEffect(() => {
    if (controlledNowMs !== undefined) {
      setTickNow(controlledNowMs);
      return;
    }
    if (closed || task.paused) return;
    const timer = window.setInterval(() => setTickNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [closed, task.paused, controlledNowMs]);

  const currentStep = task.steps.find((s) => s.status === "in_progress" || s.status === "blocked");
  useLayoutEffect(() => {
    const ol = listRef.current;
    const item = ol?.querySelector<HTMLElement>('[data-status="in_progress"], [data-status="blocked"]');
    if (
      ol &&
      item &&
      (item.offsetTop < ol.scrollTop || item.offsetTop + item.offsetHeight > ol.scrollTop + ol.clientHeight)
    ) {
      ol.scrollTop = item.offsetTop - item.offsetHeight;
    }
  }, [expanded, currentStep?.step_id, task.plan_revision]);

  const now = controlledNowMs ?? tickNow;
  const elapsedSeconds = computeElapsedSeconds(task, now, firstSeenRef.current);
  const waitText = waitingReasonText(task);

  const total = parallel ? parts!.length : Math.max(task.total_steps, task.steps.length);
  const completed = parallel
    ? parts!.filter((s) => s === "succeeded").length
    : task.completed_steps;

  // 自然语言状态提示（清理所有工程/调试文案）
  const computerStatusNote = task.computer_fenced
    ? "已切换为手动控制，自动操作已暂停"
    : task.computer_review === "pending"
      ? "有待确认的桌面操作，请在云电脑中确认后继续"
      : task.computer_review
        ? "批量桌面操作已停止"
        : task.computer_budget || task.waiting_reason === "cost_limit"
          ? "已达本次任务额度上限，已自动停止"
          : "";

  const abnormalNote =
    computerStatusNote ||
    (task.output_truncated
      ? "回复达到长度上限，内容可能不完整"
      : task.waiting_reason === "verification_required"
        ? "结果确认中，请稍候"
        : closed && task.task_state !== "succeeded"
          ? waitText || "任务未完成"
          : error || notice);

  // 构建步骤列表项（兼容常规步骤、并行分工、以及仅含云电脑轨迹的场景）
  type DisplayRow = { id: string; title: string; status: TaskStep["status"]; reason?: string };
  let displayRows: DisplayRow[] = [];
  if (parallel && parts) {
    displayRows = parts.map((state, idx) => ({
      id: `part-${idx}`,
      title: `并行分工 ${idx + 1}`,
      status: partToStepStatus(state),
      reason: state === "failed" ? "执行失败" : state === "timed_out" ? "已超时" : undefined,
    }));
  } else if (task.steps.length > 0) {
    displayRows = task.steps.map((step) => ({
      id: step.step_id,
      title: step.title,
      status: step.status,
      reason:
        step.status === "blocked" || step.status === "failed"
          ? waitText || (step.status === "failed" ? "执行失败" : "等待处理")
          : undefined,
    }));
  } else if (trace && trace.length > 0) {
    const recent = trace.slice(-6);
    displayRows = recent.map((label, idx) => ({
      id: `trace-${idx}`,
      title: label,
      status:
        !closed && idx === recent.length - 1
          ? task.paused
            ? "blocked"
            : "in_progress"
          : closed && task.task_state === "failed" && idx === recent.length - 1
            ? "failed"
            : "completed",
    }));
  }

  const hasExpandableDetail =
    displayRows.length > 0 || !closed || needsApproval || Boolean(abnormalNote);

  // 1. 纯单步操作（非并行、无审批、未暂停），包括普通云电脑单步：默认不弹大卡
  const isCompactMode = !shouldShowCardByDefault && !confirmOp;
  if (isCompactMode && !expanded) {
    const compactLabel = !closed
      ? isComputer
        ? `正在操作云电脑 · ${formatElapsed(elapsedSeconds)}`
        : `已运行 ${formatElapsed(elapsedSeconds)}`
      : abnormalNote
        ? abnormalNote
        : `已完成 · 用时 ${formatElapsed(elapsedSeconds, true)}`;

    return (
      <div className="task-box task-box-compact" data-state={task.task_state}>
        <button
          type="button"
          className={`task-top-bar${abnormalNote && closed ? " is-alert" : ""}`}
          aria-expanded={false}
          disabled={!hasExpandableDetail}
          onClick={() => hasExpandableDetail && setExpanded(true)}
        >
          {!closed && <span className="task-mini-dot" aria-hidden="true" />}
          <span className="task-top-text">{compactLabel}</span>
          {hasExpandableDetail && <ChevronRight className="task-chevron" size={14} aria-hidden="true" />}
        </button>
      </div>
    );
  }

  // 2. 四层极简卡片结构（多步骤 / 并行 / 等待审批接管 / 单步被用户主动展开）
  const topLabel = !closed
    ? task.paused
      ? "已暂停"
      : needsApproval
        ? "等待批准"
        : isCompactMode
          ? isComputer
            ? `正在操作云电脑 · ${formatElapsed(elapsedSeconds)}`
            : `已运行 ${formatElapsed(elapsedSeconds)}`
          : `已工作 ${formatElapsed(elapsedSeconds)}`
    : task.task_state === "succeeded"
      ? isCompactMode
        ? `已完成 · 用时 ${formatElapsed(elapsedSeconds, true)}`
        : `已工作 ${formatElapsed(elapsedSeconds, true)}`
      : waitText || "任务已结束";

  const showStepCounter = !closed && total >= 2;

  const liveActivityText = currentStep
    ? formatLiveActivity(currentStep.title)
    : trace && trace.length > 0
      ? formatLiveActivity(trace[trace.length - 1])
      : isComputer
        ? "正在连接云电脑"
        : "正在处理任务";

  const panelId = `plan-${task.task_id}`;

  return (
    <section className="task-box" aria-label="任务进度" data-state={task.task_state}>
      {/* Layer 1: 卡片外部上方折叠状态行 */}
      <button
        type="button"
        className="task-top-bar"
        aria-expanded={expanded}
        aria-controls={panelId}
        onClick={() => setExpanded((v) => !v)}
      >
        <span className="task-top-text">{topLabel}</span>
        <ChevronRight
          className={`task-chevron${expanded ? " is-open" : ""}`}
          size={14}
          aria-hidden="true"
        />
        {showStepCounter && (
          <span className="task-top-progress" aria-live="polite">
            <ProgressRing completed={completed} total={total} />
            <span>
              {completed}/{total} 步
            </span>
          </span>
        )}
      </button>

      {/* Layer 2: 干净白底圆角卡片本体（仅步骤列表，无右侧冗余标签、无 details 调试信息） */}
      {expanded && displayRows.length > 0 && (
        <div id={panelId} className="task-card">
          <ol ref={listRef} className="task-steps">
            {displayRows.map((row) => (
              <li key={row.id} className="task-step" data-status={row.status}>
                <StepIcon status={row.status} />
                <span className="task-step-body">
                  <span className="task-step-title">{row.title}</span>
                  {row.reason && <span className="task-step-reason">{row.reason}</span>}
                </span>
              </li>
            ))}
          </ol>
        </div>
      )}

      {/* Layer 3: 卡片外部下方单行实时动态 + 极轻操作 */}
      {!closed && (
        <div className="task-footer">
          {confirmOp ? (
            <div className="task-inline-confirm" role="status">
              <span>{confirmOp === "pause" ? "暂停当前任务？" : "停止当前任务？"}</span>
              <div className="task-inline-actions">
                <button
                  type="button"
                  className="task-link-btn"
                  disabled={busy}
                  onClick={() => setConfirmOp(undefined)}
                >
                  取消
                </button>
                <button
                  type="button"
                  className="task-pill-btn task-pill-primary"
                  disabled={busy}
                  onClick={() => {
                    const op = confirmOp;
                    setConfirmOp(undefined);
                    if (op === "pause") onPause?.();
                    else onCancel?.();
                  }}
                >
                  {confirmOp === "pause" ? "确认暂停" : "确认停止"}
                </button>
              </div>
            </div>
          ) : (
            <>
              <div className="task-live" aria-live="polite">
                <span className="task-live-text">
                  {task.paused ? "任务已暂停，可随时继续" : liveActivityText}
                </span>
                {!task.paused && (
                  <span className="task-live-time">
                    {formatElapsed(elapsedSeconds)}
                    <ChevronRight size={13} aria-hidden="true" />
                  </span>
                )}
              </div>
              <div className="task-controls">
                {task.paused ? (
                  <button
                    type="button"
                    className="task-icon-btn"
                    disabled={busy}
                    title="继续任务"
                    aria-label="继续任务"
                    onClick={() => onResume?.()}
                  >
                    <Play size={14} aria-hidden="true" />
                  </button>
                ) : (
                  <button
                    type="button"
                    className="task-icon-btn"
                    disabled={busy}
                    title="暂停任务"
                    aria-label="暂停任务"
                    onClick={() => {
                      onDismissApproval?.();
                      setConfirmOp("pause");
                    }}
                  >
                    <Pause size={14} aria-hidden="true" />
                  </button>
                )}
                <button
                  type="button"
                  className="task-icon-btn"
                  disabled={busy}
                  title="停止任务"
                  aria-label="停止任务"
                  onClick={() => {
                    onDismissApproval?.();
                    setConfirmOp("cancel");
                  }}
                >
                  <Square size={12} aria-hidden="true" />
                </button>
              </div>
            </>
          )}
        </div>
      )}

      {/* 等待审批时才展示干净的审批操作条 */}
      {needsApproval && !pendingApproval && (
        <div className="task-approval-bar" role="status">
          <span>需要你的批准以继续执行</span>
          <button
            type="button"
            className="task-pill-btn task-pill-primary"
            disabled={busy}
            onClick={() => onOpenApproval?.()}
          >
            查看审批
          </button>
        </div>
      )}

      {pendingApproval && approval && (
        <div className="task-approval-bar" role="status">
          <span>
            允许执行一次计算（{approval.arguments.a} × {approval.arguments.b}）？
          </span>
          <div className="task-inline-actions">
            <button
              type="button"
              className="task-link-btn"
              disabled={busy}
              onClick={() => onDecideApproval?.("deny")}
            >
              拒绝
            </button>
            <button
              type="button"
              className="task-pill-btn task-pill-primary"
              disabled={busy}
              onClick={() => onDecideApproval?.("approve")}
            >
              批准
            </button>
          </div>
        </div>
      )}

      {/* 异常 / 接管 / 审核轻提示 */}
      {abnormalNote && abnormalNote !== topLabel && (
        <div className="task-status-note" role="status">
          {abnormalNote}
        </div>
      )}
    </section>
  );
}

export function TaskBox({
  id,
  source,
  signal,
  expired,
  stream,
  recipient,
}: {
  id: string;
  source: string;
  signal: AbortSignal;
  expired: () => void;
  stream: boolean;
  recipient: boolean;
}) {
  const [task, show] = useState<TaskProgress>();
  const [approval, review] = useState<Approval>();
  const [notice, notify] = useState("");
  const [error, warn] = useState("");
  const [busy, lock] = useState(false);
  const ended = useRef(expired);
  ended.current = expired;

  function accept(next: TaskProgress) {
    if (next.task_id !== id || next.source_id !== source) throw new RequestError(410);
    show((old) =>
      old &&
      (old.visible_seq > next.visible_seq ||
        old.task_revision > next.task_revision ||
        old.plan_revision > next.plan_revision)
        ? old
        : next
    );
  }

  useEffect(() => {
    const stop = subscribeTask(
      id,
      source,
      stream,
      (state) => {
        if (signal.aborted) return;
        if (state.snapshot) accept(state.snapshot);
        else {
          show(undefined);
          review(undefined);
        }
        notify(state.connection === "reconnecting" ? "正在重新连接" : state.error || "");
      },
      () => ended.current()
    );
    signal.addEventListener("abort", stop);
    return () => {
      signal.removeEventListener("abort", stop);
      stop();
    };
  }, [id, source, signal, stream]);

  useEffect(() => {
    if (recipient && stream && task?.task_state === "succeeded") refreshInbox();
  }, [recipient, stream, task?.task_state]);

  async function run(request: () => Promise<void>) {
    if (busy || signal.aborted) return;
    lock(true);
    warn("");
    try {
      await request();
    } catch (e) {
      if (signal.aborted) return;
      const f = failure(e);
      if (f.status === 401) return ended.current();
      if (f.status === 403 || f.status === 404) {
        show(undefined);
        review(undefined);
      }
      warn(f.status === 409 ? "任务状态已更新，请稍后重试" : f.message);
    } finally {
      lock(false);
    }
  }

  if (!task) return notice || error ? <small className="task-issue" role="status">{notice || error}</small> : null;

  const progress = async () => {
    try {
      accept(await client.progress(id, signal, task.progress_cursor));
    } catch (e) {
      if (failure(e).status !== 410) throw e;
      accept(await client.progress(id, signal));
    }
  };

  const control = (op: "pause" | "resume" | "cancel") =>
    run(async () => {
      await client.control(task, op, signal);
      review(undefined);
      await progress();
    });

  const openApproval = () =>
    run(async () => {
      if (!task.approval_id) return;
      const a = await client.approval(task.approval_id, signal);
      if (
        a.id !== task.approval_id ||
        a.target.task !== id ||
        a.tool !== "multiply_integers" ||
        a.tool_version !== "1" ||
        a.state !== "pending" ||
        a.amount_micro !== 0
      ) {
        throw new RequestError(409);
      }
      review(a);
    });

  const decide = (answer: "approve" | "deny") =>
    run(async () => {
      if (!approval || task.approval_id !== approval.id) return;
      await client.decide(approval, answer, signal);
      review(undefined);
      await progress();
    });

  return (
    <TaskBoxView
      task={task}
      approval={approval}
      busy={busy}
      notice={notice}
      error={error}
      onPause={() => void control("pause")}
      onResume={() => void control("resume")}
      onCancel={() => void control("cancel")}
      onOpenApproval={() => void openApproval()}
      onDecideApproval={(answer) => void decide(answer)}
      onDismissApproval={() => review(undefined)}
    />
  );
}
